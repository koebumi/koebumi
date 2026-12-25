import AppKit
import Combine
import SwiftUI

/// 会議の始まりと終わりの知らせを、ほかのアプリの上に小さく出す。フォーカスを奪わない。ドラッグで動かせる
@MainActor
final class MeetingNoticeController {
    let panel = FloatingPanel()
    private let detector: MeetingDetector
    private let settings: SettingsStore
    /// 録音中のつまみと、そこから開く窓。重ならないように置く
    private let avoiding: [NSWindow]
    private var hosting: FirstMouseHostingView<MeetingNoticeView>?
    private var isShown = false
    /// 動かした位置。アプリが動いている間は、次の知らせも同じところに出す
    private var moved: NSPoint?
    private var cancellables: Set<AnyCancellable> = []

    init(detector: MeetingDetector, settings: SettingsStore, avoiding: [NSWindow]) {
        self.detector = detector
        self.settings = settings
        self.avoiding = avoiding
        panel.hasShadow = false
        // 画面共有に映りにくくする。macOS 15 以降は映ることがある
        panel.sharingType = .none
        settings.$settings.map(\.voiceBarAppearance).removeDuplicates().sink { [weak self] appearance in
            switch appearance {
            case .theme: self?.panel.appearance = nil
            case .light: self?.panel.appearance = NSAppearance(named: .aqua)
            case .dark: self?.panel.appearance = NSAppearance(named: .darkAqua)
            }
        }
        .store(in: &cancellables)
        detector.$notice.removeDuplicates().sink { [weak self] in self?.show($0) }.store(in: &cancellables)
        // 画面の並びや、録音中のつまみと窓の場所が変わったとき
        let center = NotificationCenter.default
        // 前と同じ場所に出し直されると、動いた知らせは届かないので、隠れたか見えたかも受け取る
        let names = [NSWindow.didMoveNotification, NSWindow.didResizeNotification, NSWindow.didChangeOcclusionStateNotification]
        Publishers.MergeMany([center.publisher(for: NSApplication.didChangeScreenParametersNotification)]
                             + avoiding.flatMap { window in names.map { center.publisher(for: $0, object: window) } })
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in if self?.isShown == true { self?.place() } }
            .store(in: &cancellables)
    }

    private func show(_ notice: MeetingDetector.Notice?) {
        guard let notice else {
            guard isShown else { return }
            isShown = false
            // 消える間は、中身をそのまま見せる
            ScreenPlacement.hide(panel) { [weak self] in self?.isShown ?? false }
            return
        }
        var view = MeetingNoticeView(notice: notice, settings: settings)
        view.actions = MeetingNoticeView.Actions(
            record: { [detector] in detector.record() }, dismiss: { [detector] in detector.dismiss() },
            silence: { [detector] in detector.silence($0) }, turnOff: { [detector] in detector.turnOff() },
            keep: { [detector] in detector.keepRecording() }, stop: { [detector] in detector.stopNow() },
            moved: { [weak self] in self?.settle() },
            resized: { [weak self] in DispatchQueue.main.async { self?.place() } })
        if let hosting {
            hosting.rootView = view
        } else {
            let hosting = FirstMouseHostingView(rootView: view)
            self.hosting = hosting
            panel.contentView = hosting
        }
        MeetingAnnouncement.post(MeetingNoticeView.announcement(notice))
        let isNew = !isShown
        isShown = true
        place(on: isNew ? ScreenPlacement.activeScreen : nil)
        if !panel.isVisible { panel.alphaValue = 0 }
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { context in
            context.duration = Motion.fade.duration
            panel.animator().alphaValue = 1
        }
    }

    private func settle() {
        moved = panel.frame.origin
        place()
        moved = panel.frame.origin
    }

    private func place(on screen: NSScreen? = nil) {
        guard let hosting else { return }
        hosting.layoutSubtreeIfNeeded()
        let size = hosting.fittingSize
        var target = screen ?? panel.screen ?? NSScreen.main
        if let moved {
            let center = NSPoint(x: moved.x + size.width / 2, y: moved.y + size.height / 2)
            target = NSScreen.screens.first { NSMouseInRect(center, $0.frame, false) } ?? target
        }
        guard let visible = target?.visibleFrame, size.width > 0 else { return }
        panel.place(MeetingNoticePlacement.frame(size: size, in: visible, moved: moved, avoiding: avoiding.filter(\.isVisible).map(\.frame)))
    }
}

enum MeetingNoticePlacement {
    /// 音声バーと、その上の札が出る範囲（画面の下中央）。いちばん長い知らせ（幅 490pt ほど）と、2 行の札（上まで 160pt ほど）が入る
    static let voiceBar = CGSize(width: 520, height: 170)
    /// 右上は通知が出るので、その下に置く
    static let top: CGFloat = 130

    static func voiceBarArea(in visible: CGRect) -> CGRect {
        CGRect(x: visible.midX - voiceBar.width / 2, y: visible.minY, width: voiceBar.width, height: voiceBar.height)
    }

    /// 動かしていなければ右の端。動かしていれば、画面の中に収め、音声バーの範囲に入っていたら、その上へずらす
    private static func frame(size: CGSize, in visible: CGRect, moved: CGPoint?) -> CGRect {
        var origin = moved ?? CGPoint(x: visible.maxX - size.width, y: visible.maxY - top - size.height)
        origin.x = max(visible.minX, min(origin.x, visible.maxX - size.width))
        origin.y = max(visible.minY, min(origin.y, visible.maxY - size.height))
        let bar = voiceBarArea(in: visible)
        if CGRect(origin: origin, size: size).intersects(bar) { origin.y = bar.maxY }
        return CGRect(origin: origin, size: size)
    }

    /// others（録音中のつまみと、開いた窓）と重なるなら、すぐ下、上、横の順に、空いている所へ置く
    static func frame(size: CGSize, in visible: CGRect, moved: CGPoint?, avoiding others: [CGRect]) -> CGRect {
        let usual = frame(size: size, in: visible, moved: moved)
        guard others.contains(where: usual.intersects) else { return usual }
        let all = others.reduce(CGRect.null) { $0.union($1) }
        let points = [CGPoint(x: usual.minX, y: all.minY - size.height), CGPoint(x: usual.minX, y: all.maxY),
                      CGPoint(x: all.minX - size.width, y: usual.minY), CGPoint(x: all.maxX, y: usual.minY)]
        // 音声バーの範囲や画面の端を避けた結果、また重なることがある
        return points.lazy.map { frame(size: size, in: visible, moved: $0) }.first { place in !others.contains(where: place.intersects) } ?? usual
    }
}

struct MeetingNoticeView: View {
    struct Actions {
        var record: @MainActor () -> Void = {}
        var dismiss: @MainActor () -> Void = {}
        var silence: @MainActor (MeetingApp) -> Void = { _ in }
        var turnOff: @MainActor () -> Void = {}
        var keep: @MainActor () -> Void = {}
        var stop: @MainActor () -> Void = {}
        var moved: @MainActor () -> Void = {}
        var resized: @MainActor () -> Void = {}
    }

    var notice: MeetingDetector.Notice
    @ObservedObject var settings: SettingsStore
    var actions = Actions()

    var body: some View {
        Group {
            switch notice {
            case .started(let app): started(app)
            case .ending(let end): ending(end)
            }
        }
        .padding(.leading, 14)
        .padding(.trailing, 9)
        .padding(.vertical, 11)
        .frame(width: 312)
        .modifier(BarSurface(appearance: settings.settings.voiceBarAppearance))
        .fixedSize()
        .padding(VoiceBarView.margin)
        .onGeometryChange(for: CGSize.self, of: \.size) { _ in actions.resized() }
    }

    // MARK: メニュー

    enum MenuItem {
        case silence, turnOff

        var title: String {
            switch self {
            case .silence: return t("このアプリでは聞かない", "Don’t ask for this app")
            // 終わりの知らせと自動の停止も切れる
            case .turnOff: return t("会議の検知をオフにする", "Turn off meeting detection")
            }
        }
    }

    /// 名前が分からないときは、別のアプリと見分けられていないことがある。まとめて「聞かない」にしないように、そのボタンは出さない
    static func menu(_ app: MeetingApp) -> [MenuItem] { app.name?.isEmpty == false ? [.silence, .turnOff] : [.turnOff] }

    // MARK: 文

    static func startedTitle(_ app: MeetingApp) -> String {
        guard let name = app.name, !name.isEmpty else { return t("会議が始まったようです", "A meeting seems to have started") }
        return t("\(name) で会議が始まったようです", "A meeting seems to have started in \(name)")
    }

    static var question: String { t("記録しますか？", "Record it?") }
    static var endingTitle: String { t("会議が終わったようです", "The meeting seems to be over") }

    static func remaining(_ seconds: Int) -> String {
        t("\(seconds) 秒後に録音を止めます", seconds == 1 ? "Recording stops in 1 second" : "Recording stops in \(seconds) seconds")
    }

    static func seconds(until end: Date, from now: Date) -> Int { max(0, Int(end.timeIntervalSince(now).rounded(.up))) }

    /// VoiceOver に、出たときに読ませる文
    static func announcement(_ notice: MeetingDetector.Notice) -> String {
        switch notice {
        case .started(let app): return startedTitle(app) + t("。", ". ") + question
        case .ending(let end): return endingTitle + t("。", ". ") + remaining(seconds(until: end, from: Date()))
        }
    }

    // MARK: 始まり

    private func started(_ app: MeetingApp) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 4) {
                message(Self.startedTitle(app), detail: Self.question)
                IconButton(symbol: "xmark", help: t("この会議では記録しない", "Don’t record this meeting"), action: actions.dismiss)
            }
            HStack(spacing: 4) {
                Button(t("記録する", "Record"), action: actions.record)
                    .buttonStyle(.aside(.primary))
                Spacer(minLength: 0)
                // めったに使わないので、メニューに入れておく
                MenuButton(trailing: true, entries: {
                    Self.menu(app).map { item in
                        switch item {
                        case .silence: .item(item.title) { actions.silence(app) }
                        case .turnOff: .item(item.title, action: actions.turnOff)
                        }
                    }
                }) {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Palette.textSecondary)
                        .frame(width: 26, height: 26)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(t("ほかの操作", "More options"))
                .accessibilityLabel(t("ほかの操作", "More options"))
            }
        }
    }

    // MARK: 終わり

    private func ending(_ end: Date) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            TimelineView(.periodic(from: end.addingTimeInterval(-MeetingDetection.countdown), by: 1)) { context in
                message(Self.endingTitle, detail: Self.remaining(Self.seconds(until: end, from: context.date)))
            }
            HStack(spacing: 8) {
                Button(t("続ける", "Keep recording"), action: actions.keep)
                    .buttonStyle(.aside(.primary))
                    .accessibilityHint(t("録音を止めずに続けます", "The recording won’t stop"))
                Button(t("今すぐ止める", "Stop now"), action: actions.stop)
                    .buttonStyle(.aside)
                    .accessibilityHint(t("録音を止めて、議事録を作り始めます", "Stops recording and starts writing the minutes"))
            }
        }
    }

    private func message(_ title: String, detail: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(.ui(13, .medium))
                .foregroundStyle(Palette.text)
                .fixedSize(horizontal: false, vertical: true)
            Text(detail)
                .font(.ui(12.5))
                .monospacedDigit()
                .foregroundStyle(Palette.textSecondary)
        }
        .padding(.top, 3)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(PanelHandle(click: {}, moved: actions.moved).accessibilityHidden(true))
        .accessibilityElement(children: .combine)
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
