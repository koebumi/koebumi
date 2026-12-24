import AppKit
import Combine
import SwiftUI

/// 会議の録音中に、ほかのアプリの上に出す小さな窓。経過時間と止めるボタンだけを置く。
/// フォーカスを奪わない。押すと議事録の画面を開き、ドラッグで動かせる
@MainActor
final class MeetingIndicatorController {
    let panel = FloatingPanel()
    private let controller: MeetingController
    private let hosting: FirstMouseHostingView<MeetingIndicatorView>
    /// 議事録の画面が前にあるか
    private let isPageInFront: @MainActor () -> Bool
    /// 動かした位置。アプリが動いている間は、次の会議でも同じところに出す
    private var moved: NSPoint?
    private var cancellables: Set<AnyCancellable> = []

    init(controller: MeetingController, settings: SettingsStore, navigation: Navigation,
         isPageInFront: @escaping @MainActor () -> Bool, open: @escaping @MainActor () -> Void) {
        self.controller = controller
        self.isPageInFront = isPageInFront
        hosting = FirstMouseHostingView(rootView: MeetingIndicatorView(controller: controller, settings: settings))
        panel.hasShadow = false
        panel.contentView = hosting
        // 画面共有に映りにくくする。macOS 15 以降は映ることがあるので、画面の文では約束しない
        panel.sharingType = .none
        hosting.rootView.open = open
        hosting.rootView.moved = { [weak self] in self?.settle() }
        hosting.rootView.onResize = { [weak self] in DispatchQueue.main.async { self?.place() } }

        settings.$settings.map(\.voiceBarAppearance).removeDuplicates().receive(on: RunLoop.main).sink { [weak self] appearance in
            switch appearance {
            case .theme: self?.panel.appearance = nil
            case .light: self?.panel.appearance = NSAppearance(named: .aqua)
            case .dark: self?.panel.appearance = NSAppearance(named: .darkAqua)
            }
        }
        .store(in: &cancellables)

        // 前にある画面が変わるもの。どれも変わった後の状態を読みたいので、次の回で確かめる
        let center = NotificationCenter.default
        let windows = [NSApplication.didBecomeActiveNotification, NSApplication.didResignActiveNotification, NSWindow.didBecomeMainNotification,
                       NSWindow.didResignMainNotification, NSWindow.willCloseNotification, NSWindow.didMiniaturizeNotification]
            .map { center.publisher(for: $0).map { _ in () }.eraseToAnyPublisher() }
        Publishers.MergeMany(windows + [controller.$phase.map { _ in () }.eraseToAnyPublisher(), navigation.$selection.map { _ in () }.eraseToAnyPublisher()])
            .receive(on: RunLoop.main)
            .sink { [weak self] in self?.update() }
            .store(in: &cancellables)
        // 画面を外したり、並べ方を変えたりしたとき
        center.publisher(for: NSApplication.didChangeScreenParametersNotification).receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.place() }
            .store(in: &cancellables)
    }

    private var shouldShow: Bool { controller.phase == .recording && !isPageInFront() }

    func update() {
        guard shouldShow else {
            ScreenPlacement.hide(panel) { [weak self] in self?.shouldShow ?? false }
            return
        }
        // 消える途中なら、出し直す
        if panel.isVisible, panel.alphaValue == 1 { return }
        if !panel.isVisible {
            panel.alphaValue = 0
            place(on: ScreenPlacement.activeScreen)
        }
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { context in
            context.duration = Motion.fade.duration
            panel.animator().alphaValue = 1
        }
    }

    /// 動かし終えたところで、画面の外と、音声バーの場所を避ける
    private func settle() {
        moved = panel.frame.origin
        place()
        moved = panel.frame.origin
    }

    private func place(on screen: NSScreen? = nil) {
        hosting.layoutSubtreeIfNeeded()
        let size = hosting.fittingSize
        let visible: NSRect?
        if let moved {
            let center = NSPoint(x: moved.x + size.width / 2, y: moved.y + size.height / 2)
            visible = (NSScreen.screens.first { NSMouseInRect(center, $0.frame, false) } ?? screen ?? panel.screen ?? NSScreen.main)?.visibleFrame
        } else {
            visible = (screen ?? panel.screen ?? NSScreen.main)?.visibleFrame
        }
        guard let visible, size.width > 0 else { return }
        panel.place(MeetingIndicatorPlacement.frame(size: size, in: visible, moved: moved))
    }
}

enum MeetingIndicatorPlacement {
    /// 音声バーと、その上の札が出る範囲（画面の下中央）。いちばん長い知らせ（幅 490pt ほど）と、2 行の札（上まで 160pt ほど）が入る
    static let voiceBar = CGSize(width: 520, height: 170)
    /// 右上は通知が出るので、その下に置く
    static let top: CGFloat = 130

    /// 出す場所。動かしていなければ右の端。動かしていれば、画面の中に収め、音声バーの範囲に入っていたら、その上へずらす
    static func frame(size: CGSize, in visible: CGRect, moved: CGPoint?) -> CGRect {
        var origin = moved ?? CGPoint(x: visible.maxX - size.width, y: visible.maxY - top - size.height)
        origin.x = max(visible.minX, min(origin.x, visible.maxX - size.width))
        origin.y = max(visible.minY, min(origin.y, visible.maxY - size.height))
        let bar = CGRect(x: visible.midX - voiceBar.width / 2, y: visible.minY, width: voiceBar.width, height: voiceBar.height)
        if CGRect(origin: origin, size: size).intersects(bar) { origin.y = bar.maxY }
        return CGRect(origin: origin, size: size)
    }
}

struct MeetingIndicatorView: View {
    @ObservedObject var controller: MeetingController
    @ObservedObject var settings: SettingsStore
    var open: @MainActor () -> Void = {}
    var moved: @MainActor () -> Void = {}
    /// 経過時間の桁が増えて幅が変わったとき
    var onResize: @MainActor () -> Void = {}
    /// 消える間も、止める前の時間を出しておく
    @State private var lastStart: Date?

    var body: some View {
        HStack(spacing: 0) {
            HStack(spacing: 9) {
                // 直してほしいことがあるときは、点を「!」に替える
                if let warning = controller.warnings.first {
                    SymbolBadge(symbol: "exclamationmark", size: 14).help(warning.message)
                } else {
                    StatusDot(color: Palette.text, pulsing: true).frame(width: 14)
                }
                ElapsedTime(start: controller.startedAt ?? lastStart ?? Date())
                    .font(.ui(13, .medium))
                    .foregroundStyle(Palette.text)
                    .fixedSize()
            }
            .padding(.leading, 11)
            .padding(.trailing, 9)
            .frame(height: 36)
            .overlay(PanelHandle(click: open, moved: moved).accessibilityHidden(true))
            .accessibilityElement(children: .combine)
            .accessibilityLabel(t("会議を録音中", "Recording a meeting"))
            .accessibilityAddTraits(.isButton)
            .accessibilityHint(t("議事録の画面を開きます", "Opens the meeting"))
            .accessibilityAction { open() }
            StopButton { controller.stop() }
        }
        .padding(.trailing, 5)
        .modifier(BarSurface(appearance: settings.settings.voiceBarAppearance))
        .fixedSize()
        .padding(VoiceBarView.margin)
        .onGeometryChange(for: CGSize.self, of: \.size) { _ in onResize() }
        .onChange(of: controller.startedAt, initial: true) { _, start in if let start { lastStart = start } }
    }
}

private struct StopButton: View {
    var action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: "stop.fill")
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(Palette.inverseText)
                .frame(width: 26, height: 26)
                .background(Circle().fill(Palette.inverse.opacity(hovering ? 0.82 : 1)))
                .contentShape(Rectangle().inset(by: -5))
        }
        .buttonStyle(.plain)
        .background(PointerTracker { hovering = $0 }.accessibilityHidden(true))
        .help(t("会議の記録を止める", "Stop recording the meeting"))
        .accessibilityLabel(t("会議の記録を止める", "Stop recording the meeting"))
    }
}

/// 押すと開き、ドラッグするとパネルを動かす場所。フォーカスを奪わないパネルでは、SwiftUI のジェスチャだけでは両方を見分けられない
struct PanelHandle: NSViewRepresentable {
    var click: @MainActor () -> Void
    var moved: @MainActor () -> Void

    func makeNSView(context: Context) -> HandleView { HandleView() }
    func updateNSView(_ view: HandleView, context: Context) {
        view.click = click
        view.moved = moved
    }

    final class HandleView: NSView {
        var click: @MainActor () -> Void = {}
        var moved: @MainActor () -> Void = {}
        /// 押したときの、ポインタの位置とパネルの位置（画面の座標）
        private var start: (pointer: NSPoint, origin: NSPoint)?
        private var dragging = false

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func mouseDown(with event: NSEvent) {
            guard let window else { return }
            start = (window.convertPoint(toScreen: event.locationInWindow), window.frame.origin)
            dragging = false
        }

        override func mouseDragged(with event: NSEvent) {
            guard let window, let start else { return }
            let now = window.convertPoint(toScreen: event.locationInWindow)
            let dx = now.x - start.pointer.x, dy = now.y - start.pointer.y
            // 押したときの手のぶれは、動かしたとみなさない
            guard dragging || hypot(dx, dy) > 3 else { return }
            dragging = true
            window.setFrameOrigin(NSPoint(x: start.origin.x + dx, y: start.origin.y + dy))
        }

        override func mouseUp(with event: NSEvent) {
            guard start != nil else { return }
            start = nil
            if dragging { moved() } else { click() }
        }
    }
}
