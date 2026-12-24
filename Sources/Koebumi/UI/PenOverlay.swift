import AppKit
import Combine
import SwiftUI

/// ペンを出している間、すべての画面に重ねる透明な層。フォーカスは奪わず、しまうと下のアプリをそのまま操作できる
@MainActor
final class PenOverlay: PenSurface {
    private var panels: [PenPanel] = []
    private weak var pen: PenSession?
    private var screens: AnyCancellable?

    func show(_ pen: PenSession) {
        removePanels()
        self.pen = pen
        for screen in NSScreen.screens {
            guard let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID else { continue }
            let panel = PenPanel(screen: screen)
            let canvas = PenCanvas(display: id)
            canvas.onStroke = { [weak pen] in pen?.add($0, display: id, screen: screen.frame.size) }
            canvas.frame = NSRect(origin: .zero, size: screen.frame.size)
            let hint = PassthroughHostingView(rootView: PenHintView(pen: pen).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .padding(.top, screen.frame.maxY - screen.visibleFrame.maxY + 14))
            hint.frame = canvas.bounds
            hint.autoresizingMask = [.width, .height]
            canvas.addSubview(hint)
            panel.contentView = canvas
            panel.setFrame(screen.frame, display: true)
            panel.alphaValue = 0
            panel.orderFrontRegardless()
            NSAnimationContext.runAnimationGroup { context in
                context.duration = Motion.fade.duration
                panel.animator().alphaValue = 1
            }
            panels.append(panel)
        }
        refresh()
        // 画面をつなぎ替えたら、層の位置と大きさが合わなくなるのでしまう
        screens = NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.pen?.putAway() }
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                             userInfo: [.announcement: PenHintView.text(strokes: 0, images: 0, note: nil), .priority: NSAccessibilityPriorityLevel.high.rawValue])
    }

    func refresh() {
        for canvas in canvases { canvas.strokes = pen?.strokes.filter { $0.display == canvas.display }.map(\.points) ?? [] }
    }

    func finishStroke() { canvases.forEach { $0.finishStroke() } }

    func hide() {
        screens = nil
        // 消えていく間も、下のアプリを操作できるようにする
        let closing = panels
        panels = []
        closing.forEach { $0.ignoresMouseEvents = true }
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = Motion.fade.duration
            closing.forEach { $0.animator().alphaValue = 0 }
        }, completionHandler: {
            MainActor.assumeIsolated { closing.forEach { $0.orderOut(nil) } }
        })
    }

    /// ペンの層と、音声バー・札・回答カード
    var excludedWindows: Set<CGWindowID> {
        Set(NSApp.windows.filter { ($0 is PenPanel || $0 is FloatingPanel) && $0.windowNumber > 0 }.map { CGWindowID($0.windowNumber) })
    }

    private var canvases: [PenCanvas] { panels.compactMap { $0.contentView as? PenCanvas } }

    private func removePanels() {
        panels.forEach { $0.orderOut(nil) }
        panels = []
    }
}

private final class PenPanel: NSPanel {
    init(screen: NSScreen) {
        super.init(contentRect: screen.frame, styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: false)
        isFloatingPanel = true
        // 音声バー（.statusBar）のすぐ下。ペンを出したままでも、バーのボタンを押せる
        level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue - 1)
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = true
        isReleasedWhenClosed = false
        // 透明な所のクリックも、下のアプリに通さずに受け取る
        ignoresMouseEvents = false
        acceptsMouseMovedEvents = true
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
    /// メニューバーの下へ押し下げさせない
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
}

/// 案内は見せるだけで、その上からも線を描ける
private final class PassthroughHostingView<Content: View>: NSHostingView<Content> {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// 1 つの画面の線を描く。座標は、画面の左上が原点
final class PenCanvas: NSView {
    let display: CGDirectDisplayID
    var onStroke: ([CGPoint]) -> Void = { _ in }
    var strokes: [[CGPoint]] = [] {
        didSet { if strokes != oldValue { needsDisplay = true } }
    }
    private var line: [CGPoint] = []
    /// ペン先の印。手前のアプリにならないので、ポインタの形は変えられない。代わりに自分で描く
    private var tip: CGPoint?

    init(display: CGDirectDisplayID) {
        self.display = display
        super.init(frame: .zero)
        setAccessibilityElement(true)
        setAccessibilityRole(.layoutArea)
        setAccessibilityLabel(t("ペンで描く画面", "Pen drawing area"))
    }

    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        guard trackingAreas.isEmpty else { return }
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect], owner: self))
    }

    override func mouseEntered(with event: NSEvent) { moveTip(location(event)) }
    override func mouseMoved(with event: NSEvent) { moveTip(location(event)) }
    override func mouseExited(with event: NSEvent) { moveTip(nil) }

    override func mouseDown(with event: NSEvent) {
        line = [location(event)]
        moveTip(line[0])
    }

    override func mouseDragged(with event: NSEvent) {
        guard !line.isEmpty else { return }
        let point = location(event)
        line.append(point)
        // なめらかにつなぐと、最後の 3 点の間の形が変わる
        invalidate(PenLayout.bounds(Array(line.suffix(4))))
        moveTip(point)
    }

    override func mouseUp(with event: NSEvent) { finishStroke() }

    func finishStroke() {
        guard !line.isEmpty else { return }
        let points = line
        line = []
        needsDisplay = true
        onStroke(points)
    }

    private func location(_ event: NSEvent) -> CGPoint {
        // 画面の外へ引いた線は、端までにする
        guard let window else { return .zero }
        return PenLayout.local(window.convertPoint(toScreen: event.locationInWindow), in: window.frame)
    }

    private func moveTip(_ point: CGPoint?) {
        for p in [tip, point].compactMap({ $0 }) { invalidate(CGRect(origin: p, size: .zero)) }
        tip = point
    }

    private func invalidate(_ rect: CGRect) { setNeedsDisplay(rect.insetBy(dx: -12, dy: -12)) }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        // 完全に透明な所は、クリックが下のアプリに抜けることがある。見た目では分からない濃さで塗る
        context.setFillColor(CGColor(gray: 0, alpha: 0.02))
        context.fill(dirtyRect)
        PenInk.draw(strokes + (line.isEmpty ? [] : [line]), in: context)
        guard let tip else { return }
        let dot = CGRect(origin: tip, size: .zero).insetBy(dx: -5, dy: -5)
        context.setFillColor(PenInk.color)
        context.setStrokeColor(PenInk.outline)
        context.setLineWidth(2)
        context.addEllipse(in: dot)
        context.drawPath(using: .fillStroke)
    }
}

/// 画面の上に出す、ペンの使い方と描いた数
struct PenHintView: View {
    @ObservedObject var pen: PenSession
    @ObservedObject private var settings = SettingsStore.shared

    var body: some View {
        let text = Self.text(strokes: pen.strokes.count, images: pen.count, note: pen.note)
        HStack(spacing: 10) {
            SymbolBadge(symbol: pen.note == .full ? "exclamationmark" : "pencil.tip", size: 24)
            Text(text)
                .font(.ui(12.5, .medium))
                .foregroundStyle(Palette.text)
                .fixedSize()
        }
        .padding(.leading, 6)
        .padding(.trailing, 16)
        .frame(height: 36)
        .modifier(BarSurface(appearance: settings.settings.voiceBarAppearance))
        .motion(.reveal, value: text)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(text)
    }

    static func text(strokes: Int, images: Int, note: PenSession.Note?) -> String {
        if note == .full {
            return t("画像は \(PenLayout.maximumShots) 枚までなので、いまの線は入りません", "That line was left out. The limit is \(PenLayout.maximumShots) images")
        }
        if strokes == 0 {
            return t("ドラッグで囲むと、話した文の後に画像を貼り付けます。Esc でペンをしまいます",
                     "Circle something to paste it after your words. Press Esc to put the pen away")
        }
        return t("画像 \(images) 枚を、話した文の後に貼り付けます。Esc で線を消します",
                 "\(imageCount(images)) will be pasted after your words. Press Esc to erase the lines")
    }

    /// 音声バーに出す、貼り付ける画像の数
    static func imageCount(_ count: Int) -> String { t("画像 \(count) 枚", count == 1 ? "1 image" : "\(count) images") }
}

/// 許可がなくてペンを使えないことを、音声バーの上に出す札
struct PenNoteCard: View {
    static var text: String {
        t("ペンを使うには、画面収録の許可が必要です。録音は続いています。\n許可したら、Koebumi を開き直してください。",
          "The pen needs Screen Recording permission. You’re still recording.\nAfter allowing it, reopen Koebumi.")
    }

    var body: some View {
        HStack(spacing: 14) {
            Text(Self.text)
                .font(.ui(12.5))
                .foregroundStyle(Palette.text)
                .lineSpacing(2)
                .fixedSize()
            Button(t("設定を開く", "Open Settings")) {
                // 一度も求めていないと、設定の一覧に Koebumi が出ない
                _ = CGRequestScreenCaptureAccess()
                Permissions.openScreenCaptureSettings()
            }
            .buttonStyle(.aside(compact: true))
        }
        .padding(.leading, 18)
        .padding(.trailing, 12)
        .padding(.vertical, 11)
    }
}
