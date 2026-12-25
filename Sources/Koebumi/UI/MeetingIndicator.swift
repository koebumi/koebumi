import AppKit
import Combine
import SwiftUI

/// 会議の録音中に、ほかのアプリの上に出す小さな窓。経過時間と止めるボタンだけを置く。
/// 自分で止めていないのに録音が止まったときは、同じ場所に理由を残す。
/// フォーカスを奪わない。押すと議事録の画面を開き、ドラッグで動かせる
@MainActor
final class MeetingIndicatorController {
    let panel = FloatingPanel()
    private let controller: MeetingController
    private let hosting: FirstMouseHostingView<MeetingIndicatorView>
    private let navigation: Navigation
    private let notice = MeetingIndicatorNotice()
    /// 止まった理由を、まだ読んでいない
    private var hasNotice = false
    /// 出しているつもりか。消える途中の alphaValue は 1 に見えることがあり、窓からは読み取れない
    private var isShown = false
    /// 議事録の画面（一覧か、どれかの会議）が前にあるか
    private let isPageInFront: @MainActor () -> Bool
    /// 動かした位置（右上の角）。下に答えが出ても、上の端が動かないようにする。アプリが動いている間は、次の会議でも同じところに出す
    private var moved: NSPoint?
    private var cancellables: Set<AnyCancellable> = []

    /// cues を渡すと、下に最新の答えを出す
    init(controller: MeetingController, settings: SettingsStore, navigation: Navigation, cues: MeetingCues? = nil,
         isPageInFront: @escaping @MainActor () -> Bool, open: @escaping @MainActor () -> Void) {
        self.controller = controller
        self.navigation = navigation
        self.isPageInFront = isPageInFront
        hosting = FirstMouseHostingView(rootView: MeetingIndicatorView(controller: controller, settings: settings, notice: notice, glance: cues.map { CueGlance($0) }))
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
        Publishers.MergeMany(windows + [controller.$phase.map { _ in () }.eraseToAnyPublisher(), navigation.$selection.map { _ in () }.eraseToAnyPublisher(),
                                        navigation.$meeting.map { _ in () }.eraseToAnyPublisher()])
            .receive(on: RunLoop.main)
            .sink { [weak self] in self?.update() }
            .store(in: &cancellables)
        // 画面を外したり、並べ方を変えたりしたとき
        center.publisher(for: NSApplication.didChangeScreenParametersNotification).receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.place() }
            .store(in: &cancellables)
    }

    /// 録音中の会議か一覧を開いていれば、経過時間も止めるボタンもそこにある。別の会議を読んでいるときは出す
    private var isRecordingInFront: Bool { isPageInFront() && (navigation.meeting == nil || navigation.meeting == controller.meetingID) }
    private var shouldShow: Bool { hasNotice || (controller.phase == .recording && !isRecordingInFront) }

    /// 自分で止めていないのに録音が止まった理由を出す。閉じるか、議事録の画面を開くまで残す。nil なら消す
    func show(stopReason: String?) {
        hasNotice = stopReason != nil
        if let stopReason {
            notice.reason = stopReason
            MeetingAnnouncement.post(stopReason)
        }
        update()
    }

    func update() {
        // 議事録の画面の上端にも同じ理由が出る
        if hasNotice, isPageInFront() { hasNotice = false }
        guard shouldShow else {
            guard isShown else { return }
            isShown = false
            // 消える間は、中身をそのまま見せる
            ScreenPlacement.hide(panel) { [weak self] in self?.shouldShow ?? false }
            return
        }
        if !hasNotice { notice.reason = nil }
        if isShown { return }
        isShown = true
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
        moved = NSPoint(x: panel.frame.maxX, y: panel.frame.maxY)
        place()
        moved = NSPoint(x: panel.frame.maxX, y: panel.frame.maxY)
    }

    private func place(on screen: NSScreen? = nil) {
        hosting.layoutSubtreeIfNeeded()
        let size = hosting.fittingSize
        let moved = moved.map { NSPoint(x: $0.x - size.width, y: $0.y - size.height) }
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

/// 小さな窓に出す、録音が止まった理由
@MainActor
final class MeetingIndicatorNotice: ObservableObject {
    @Published var reason: String?
}

struct MeetingIndicatorView: View {
    @ObservedObject var controller: MeetingController
    @ObservedObject var settings: SettingsStore
    @ObservedObject var notice: MeetingIndicatorNotice
    var glance: CueGlance? = nil
    var open: @MainActor () -> Void = {}
    var moved: @MainActor () -> Void = {}
    /// 経過時間の桁が増えて幅が変わったとき
    var onResize: @MainActor () -> Void = {}
    /// 消える間も、止める前の時間を出しておく
    @State private var lastStart: Date?

    var body: some View {
        VStack(alignment: .trailing, spacing: 8) {
            Group {
                if let reason = notice.reason { stopped(reason) } else { recording }
            }
            .modifier(BarSurface(appearance: settings.settings.voiceBarAppearance))
            if let glance, notice.reason == nil { MeetingCueGlanceCard(glance: glance, settings: settings, open: open, moved: moved) }
        }
        .fixedSize()
        .padding(VoiceBarView.margin)
        .onGeometryChange(for: CGSize.self, of: \.size) { _ in onResize() }
        .onChange(of: controller.startedAt, initial: true) { _, start in if let start { lastStart = start } }
    }

    private var recording: some View {
        let start = controller.startedAt ?? lastStart ?? Date()
        return HStack(spacing: 0) {
            HStack(spacing: 9) {
                // 直してほしいことがあるときは、点を「!」に替える
                if let warning = controller.warnings.first {
                    SymbolBadge(symbol: "exclamationmark", size: 14).help(warning.message)
                } else {
                    StatusDot(color: Palette.text, pulsing: true).frame(width: 14)
                }
                ElapsedTime(start: start)
                    .font(.ui(13, .medium))
                    .foregroundStyle(Palette.text)
                    .fixedSize()
            }
            .padding(.leading, 11)
            .padding(.trailing, 9)
            .frame(height: 36)
            .overlay(PanelHandle(click: open, moved: moved).accessibilityHidden(true))
            .modifier(ElapsedAccessibility(label: t("会議を録音中", "Recording a meeting"), start: start, warning: controller.warnings.first?.message))
            .accessibilityAddTraits(.isButton)
            .accessibilityHint(t("議事録の画面を開きます", "Opens the meeting"))
            .accessibilityAction { open() }
            StopButton { controller.stop() }
        }
        .padding(.trailing, 5)
    }

    private func stopped(_ reason: String) -> some View {
        HStack(alignment: .top, spacing: 4) {
            HStack(alignment: .top, spacing: 9) {
                SymbolBadge(symbol: "exclamationmark", size: 16)
                Text(reason)
                    .font(.ui(12.5))
                    .foregroundStyle(Palette.text)
                    .lineSpacing(2)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(width: 236, alignment: .leading)
            }
            .padding(.vertical, 5)
            .overlay(PanelHandle(click: open, moved: moved).accessibilityHidden(true))
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(t("会議の録音が止まりました", "Meeting recording stopped"))
            .accessibilityValue(reason)
            .accessibilityAddTraits(.isButton)
            .accessibilityHint(t("議事録の画面を開きます", "Opens the meeting"))
            .accessibilityAction { open() }
            IconButton(symbol: "xmark", help: t("閉じる", "Close"), size: 26) { controller.stopReason = nil }
        }
        .padding(.leading, 12)
        .padding(.trailing, 7)
        .padding(.vertical, 8)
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
