import AppKit
import Combine
import SwiftUI

/// 会議の始まりと終わりの知らせを、ほかのアプリの上に小さく出す。フォーカスを奪わない。ドラッグで動かせる
@MainActor
final class MeetingNoticeController {
    /// テストで差し替えるもの
    struct Environment {
        /// ほかのアプリの知らせの場所
        var others: @MainActor () -> [CGRect] = { OtherNotices.current() }
        var pointer: @MainActor () -> CGPoint = { NSEvent.mouseLocation }
        var isButtonDown: @MainActor () -> Bool = { NSEvent.pressedMouseButtons != 0 }
        /// ほかのアプリの知らせを見直す間隔（秒）
        var interval = 1.0
    }

    let panel = FloatingPanel()
    private let detector: MeetingDetector
    private let settings: SettingsStore
    /// 録音中のつまみと、そこから開く窓。重ならないように置く
    private let avoiding: [NSWindow]
    private let environment: Environment
    private var hosting: FirstMouseHostingView<MeetingNoticeView>?
    private var isShown = false
    /// 動かした位置。アプリが動いている間は、次の知らせも同じところに出す
    private var moved: NSPoint?
    /// ほかのアプリの知らせを避けて下げた分。相手が消えても、押そうとしたときに動かないように、出ている間は戻さない
    private var lowered: CGFloat = 0
    private var isMenuOpen = false
    /// 出した知らせの番号。前の会議の知らせで始めた操作を、次の会議に効かせないために使う
    private var number = 0
    /// 押そうとしている間に置き直しを頼まれたので、離れたら置き直す
    private var needsPlace = false
    /// 出ている間だけ、ほかのアプリの知らせを見直す
    private var watch: Task<Void, Never>?
    var isWatching: Bool { watch != nil }
    private var cancellables: Set<AnyCancellable> = []

    init(detector: MeetingDetector, settings: SettingsStore, avoiding: [NSWindow], _ environment: Environment = Environment()) {
        self.detector = detector
        self.settings = settings
        self.avoiding = avoiding
        self.environment = environment
        panel.hasShadow = false
        // 省略したアプリの名前を、Koebumi が前面でなくても読めるようにする
        panel.allowsToolTipsWhenApplicationIsInactive = true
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
            watch?.cancel()
            watch = nil
            needsPlace = false
            // 消える間は、中身をそのまま見せる。消えたら外して、残り時間を描き続けないようにする
            ScreenPlacement.hide(panel, unless: { [weak self] in self?.isShown ?? false }, then: { [weak self] in self?.removeContent() })
            return
        }
        number += 1
        let number = number
        /// 今も同じ知らせが出ているときだけ行う
        func ifShown(_ action: @escaping @MainActor () -> Void) -> @MainActor () -> Void {
            { [weak self] in if self?.number == number { action() } }
        }
        var view = MeetingNoticeView(notice: notice, settings: settings)
        // メニューを開いている間は、元のボタンを残す。閉じたときに新しくする
        view.number = isMenuOpen ? hosting?.rootView.number ?? number : number
        view.actions = MeetingNoticeView.Actions(
            record: ifShown { [detector] in detector.record() }, dismiss: ifShown { [detector] in detector.dismiss() },
            silence: { [detector] in detector.silence($0) }, turnOff: { [detector] in detector.turnOff() },
            keep: ifShown { [detector] in detector.keepRecording() }, stop: ifShown { [detector] in detector.stopNow() },
            moved: { [weak self] in self?.settle() }, presenting: { [weak self] in self?.menuChanged($0) },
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
        if isNew { lowered = 0 }
        place(on: isNew ? ScreenPlacement.activeScreen : nil, evenIfHeld: isNew)
        startWatching()
        if !panel.isVisible { panel.alphaValue = 0 }
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { context in
            context.duration = Motion.fade.duration
            panel.animator().alphaValue = 1
        }
    }

    private func menuChanged(_ isOpen: Bool) {
        isMenuOpen = isOpen
        guard !isOpen else { return }
        if isShown { hosting?.rootView.number = number } else if !panel.isVisible { removeContent() }
    }

    private func removeContent() {
        // メニューは、中身の中のボタンから出ている。閉じてから外す
        guard !isShown, !isMenuOpen else { return }
        panel.contentView = nil
        hosting = nil
    }

    private func settle() {
        moved = panel.frame.origin
        place(evenIfHeld: true)
        moved = panel.frame.origin
        stopWatchingIfSettled()
    }

    /// 利用者が置いた所からは動かさないので、もう見直さない
    private func stopWatchingIfSettled() {
        guard moved != nil, !needsPlace else { return }
        watch?.cancel()
        watch = nil
    }

    /// 後から出た、ほかのアプリの知らせにも重ねない。窓が出たことは知らされないので、出ている間だけ見に行く
    private func startWatching() {
        guard watch == nil, isShown, moved == nil || needsPlace else { return }
        watch = Task { [weak self, interval = environment.interval] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(interval), tolerance: .seconds(interval / 5))
                guard !Task.isCancelled, let self else { return }
                self.review()
            }
        }
    }

    private func review() {
        guard isShown, !isHeld else { return }
        let body = MeetingNoticePlacement.body(of: panel.frame)
        if needsPlace || moved == nil && environment.others().contains(where: body.intersects) { place() }
        stopWatchingIfSettled()
    }

    /// 押そうとしているか、メニューを開いている。この間は動かさない
    private var isHeld: Bool {
        isMenuOpen || environment.isButtonDown() || MeetingNoticePlacement.body(of: panel.frame).insetBy(dx: -MeetingNoticeView.closeOverhang, dy: -MeetingNoticeView.closeOverhang)
            .contains(environment.pointer())
    }

    private func place(on screen: NSScreen? = nil, evenIfHeld: Bool = false) {
        guard let hosting else { return }
        hosting.layoutSubtreeIfNeeded()
        let size = hosting.fittingSize
        var target = screen ?? panel.screen ?? NSScreen.main
        if let moved {
            let center = NSPoint(x: moved.x + size.width / 2, y: moved.y + size.height / 2)
            target = NSScreen.screens.first { NSMouseInRect(center, $0.frame, false) } ?? target
        }
        guard let target, size.width > 0 else { return }
        let visible = target.visibleFrame, own = avoiding.filter(\.isVisible).map(\.frame)
        if !evenIfHeld, isHeld, MeetingNoticePlacement.canStay(panel.frame, size: size, in: visible, avoiding: own) {
            needsPlace = true
            startWatching()
            return
        }
        needsPlace = false
        if moved == nil {
            let area = MeetingNoticePlacement.area(visible, on: target.frame, menuBar: target.menuBarHeight)
            let spot = MeetingNoticePlacement.spot(size: size, in: area, avoiding: own, others: environment.others(), lowered: lowered)
            lowered = spot.lowered
            panel.place(spot.frame)
        } else {
            panel.place(MeetingNoticePlacement.frame(size: size, in: visible, moved: moved, avoiding: own))
        }
    }
}

private extension NSScreen {
    /// 隠れている間も分かる範囲での、メニューバーの高さ。カメラのある画面では、その高さと同じ
    var menuBarHeight: CGFloat { max(30, NSStatusBar.system.thickness, safeAreaInsets.top) }
}

/// ほかのアプリが画面に出している、知らせのような小さな窓。持ち主・層・場所・透明度だけで選ぶ。題名は読まないので、画面収録の許可は要らない
enum OtherNotices {
    /// 知らせとみなす大きさ。メニューバーの項目（高さ 38pt まで）と、画面いっぱいの透明な窓は入らない。Granola の知らせは 404×104pt
    static let width: ClosedRange<CGFloat> = 140...640
    static let height: ClosedRange<CGFloat> = 44...300
    /// メニュー、説明の吹き出し、ドラッグ中の絵。すぐに消えるので、これで知らせを動かさない
    private static let passing = Set([CGWindowLevelKey.popUpMenuWindow, .helpWindow, .draggingWindow].map { Int(CGWindowLevelForKey($0)) })

    /// macOS の通知の窓は画面いっぱいで、通知が出ている間だけ一覧に現れる。通知そのものの場所は分からないので、出る範囲（右上）を埋まっているとみなす。
    /// 実測では、幅 344pt で右の端から 16pt、下の端はメニューバーの 83pt 下
    static let banner = CGSize(width: 360, height: 100)

    @MainActor static func current() -> [CGRect] {
        // 座標の元になる主画面は、いつも並びの最初にある
        guard let main = NSScreen.screens.first,
              let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return [] }
        return frames(list, besides: ProcessInfo.processInfo.processIdentifier, mainHeight: main.frame.height,
                      screens: EdgeScreen.all, isNotificationCenter: isNotificationCenter)
    }

    /// 持ち主の名前は言語で変わるので、bundle ID で見分ける
    static func isNotificationCenter(_ owner: pid_t) -> Bool {
        NSRunningApplication(processIdentifier: owner)?.bundleIdentifier == "com.apple.notificationcenterui"
    }

    /// list は、CGWindowListCopyWindowInfo が返す形のもの。答えは AppKit の座標
    static func frames(_ list: [[String: Any]], besides own: pid_t, mainHeight: CGFloat, screens: [EdgeScreen] = [], isNotificationCenter: (pid_t) -> Bool = { _ in false }) -> [CGRect] {
        list.compactMap { window in
            guard let owner = window[kCGWindowOwnerPID as String] as? Int, owner != Int(own),
                  let layer = window[kCGWindowLayer as String] as? Int, layer > 0, !passing.contains(layer),
                  (window[kCGWindowAlpha as String] as? Double ?? 1) > 0.05,
                  let bounds = window[kCGWindowBounds as String] as? NSDictionary, let rect = CGRect(dictionaryRepresentation: bounds) else { return nil }
            let frame = flipped(rect, mainHeight: mainHeight)
            if isNotificationCenter(pid_t(owner)) { return bannerArea(of: frame, screens: screens) }
            return width.contains(rect.width) && height.contains(rect.height) ? frame : nil
        }
    }

    /// 通知センターの窓がある画面の、通知が出る範囲
    private static func bannerArea(of window: CGRect, screens: [EdgeScreen]) -> CGRect? {
        guard let screen = EdgePlacement.screen(at: CGPoint(x: window.midX, y: window.midY), in: screens) else { return nil }
        return CGRect(x: screen.visible.maxX - banner.width, y: screen.visible.maxY - banner.height, width: banner.width, height: banner.height)
    }

    /// 主画面の左上が原点で下が大きい座標を、主画面の左下が原点で上が大きい AppKit の座標に直す
    static func flipped(_ rect: CGRect, mainHeight: CGFloat) -> CGRect {
        CGRect(x: rect.minX, y: mainHeight - rect.maxY, width: rect.width, height: rect.height)
    }
}

enum MeetingNoticePlacement {
    /// 音声バーと、その上の札が出る範囲（画面の下中央）。いちばん長い知らせ（幅 490pt ほど）と、2 行の札（上まで 160pt ほど）が入る
    static let voiceBar = CGSize(width: 520, height: 170)
    /// 見える端と、画面の右と上の端との間
    static let edge: CGFloat = 16
    /// ほかのアプリの知らせとの間。左上にはみ出す「×」が入る
    static let gap: CGFloat = 8
    /// 知らせの窓の、まわりの透明な余白
    private static let margin = VoiceBarView.margin

    /// 窓のうち、余白を除いた見える所
    static func body(of frame: CGRect) -> CGRect { frame.insetBy(dx: margin, dy: margin) }

    /// 動かしていない知らせを置く範囲。メニューバーを自動で隠す設定では、visibleFrame が画面の上の端まで届く。出てきたメニューバーを覆わないように、その高さを除く
    static func area(_ visible: CGRect, on screen: CGRect, menuBar: CGFloat) -> CGRect {
        guard visible.maxY >= screen.maxY else { return visible }
        return CGRect(x: visible.minX, y: visible.minY, width: visible.width, height: max(0, visible.height - menuBar))
    }

    /// 押そうとしている知らせを、今の場所に残せるか。大きさが変わらず、画面の中にあり、Koebumi の窓と重ならなければ残す
    static func canStay(_ frame: CGRect, size: CGSize, in visible: CGRect, avoiding own: [CGRect]) -> Bool {
        frame.size == size && visible.contains(body(of: frame)) && !own.contains(where: frame.intersects)
    }

    static func voiceBarArea(in visible: CGRect) -> CGRect {
        CGRect(x: visible.midX - voiceBar.width / 2, y: visible.minY, width: voiceBar.width, height: voiceBar.height)
    }

    /// 動かしていなければ右上。動かしていれば、画面の中に収め、音声バーの範囲に入っていたら、その上へずらす
    private static func frame(size: CGSize, in visible: CGRect, moved: CGPoint?) -> CGRect {
        var origin = moved ?? corner(size, in: visible)
        origin.x = max(visible.minX, min(origin.x, visible.maxX - size.width))
        origin.y = max(visible.minY, min(origin.y, visible.maxY - size.height))
        let bar = voiceBarArea(in: visible)
        if CGRect(origin: origin, size: size).intersects(bar) { origin.y = bar.maxY }
        return CGRect(origin: origin, size: size)
    }

    private static func corner(_ size: CGSize, in visible: CGRect) -> CGPoint {
        CGPoint(x: visible.maxX + margin - edge - size.width, y: visible.maxY + margin - edge - size.height)
    }

    /// 動かしていない知らせの場所。own は Koebumi の窓、others はほかのアプリの知らせ、lowered は前に避けて下げた分。
    /// others と重なるなら、どれとも重ならなくなるまで、そのすぐ下へ下げる。空きがなければ、画面の中に収めることを優先する
    static func spot(size: CGSize, in visible: CGRect, avoiding own: [CGRect], others: [CGRect], lowered: CGFloat = 0) -> (frame: CGRect, lowered: CGFloat) {
        let corner = corner(size, in: visible)
        let usual = frame(size: size, in: visible, moved: CGPoint(x: corner.x, y: corner.y - lowered), avoiding: own)
        guard others.contains(where: body(of: usual).intersects) else { return (usual, lowered) }
        var place = usual
        while true {
            let tops = others.filter(body(of: place).intersects).map { $0.minY - gap + margin } + own.filter(place.intersects).map(\.minY)
            guard let top = tops.min() else { return (place, corner.y - place.minY) }
            place.origin.y = top - size.height
            guard place.minY >= visible.minY, !place.intersects(voiceBarArea(in: visible)) else { return (usual, lowered) }
        }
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
        /// メニューを出す前と、閉じた後
        var presenting: @MainActor (Bool) -> Void = { _ in }
        var resized: @MainActor () -> Void = {}
    }

    var notice: MeetingDetector.Notice
    @ObservedObject var settings: SettingsStore
    var actions = Actions()

    /// 出した知らせの番号。変わると、ボタンを作り直す。押している途中で別の会議に替わっても、離したときに新しい会議へ効かない
    var number = 0
    /// `--snapshot` で、ポインタを載せたときを描く
    var previewsHover = false
    /// ポインタが載っている知らせの番号。次の知らせには引き継がない
    @State private var hovered: Int?
    private var isHovering: Bool { hovered == number }
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    static let size = CGSize(width: 380, height: 64)
    static let radius: CGFloat = 20
    /// 「×」が、知らせの角からはみ出す幅。透明な余白に収まる
    static let closeOverhang: CGFloat = 6

    var body: some View {
        Group {
            switch notice {
            case .started(let app): started(app)
            case .ending(let end): ending(end)
            }
        }
        .id(number)
        .frame(width: Self.size.width, height: Self.size.height)
        .modifier(NoticeSurface(appearance: settings.settings.voiceBarAppearance))
        .background(PointerTracker { hovered = $0 ? number : nil }.padding(-Self.closeOverhang).accessibilityHidden(true))
        .fixedSize()
        .padding(VoiceBarView.margin)
        .onGeometryChange(for: CGSize.self, of: \.size) { _ in actions.resized() }
    }

    // MARK: メニュー

    enum MenuItem {
        case dismiss, silence, turnOff

        var title: String {
            switch self {
            case .dismiss: return t("この会議では記録しない", "Don’t record this meeting")
            case .silence: return t("このアプリでは聞かない", "Don’t ask for this app")
            // 終わりの知らせと自動の停止も切れる
            case .turnOff: return t("会議の検知をオフにする", "Turn off meeting detection")
            }
        }

        /// 選ぶと何が起きるか
        var help: String {
            switch self {
            case .dismiss: return t("この知らせを閉じます。次の会議では、また聞きます", "Closes this notice. You’ll be asked again at the next meeting")
            case .silence: return t("このアプリの会議では、もう聞きません。設定の「会議」で戻せます", "You won’t be asked about this app again. You can undo this in Settings › Meetings")
            case .turnOff: return t("会議の始まりと終わりを知らせなくなり、会議が終わっても録音は自動で止まりません。設定の「会議」で戻せます",
                                    "You won’t be told when meetings start or end, and recordings won’t stop by themselves. You can undo this in Settings › Meetings")
            }
        }
    }

    /// 名前が分からないときは、別のアプリと見分けられていないことがある。まとめて「聞かない」にしないように、そのボタンは出さない
    static func menu(_ app: MeetingApp) -> [MenuItem] { app.name?.isEmpty == false ? [.dismiss, .silence, .turnOff] : [.dismiss, .turnOff] }

    // MARK: 文

    static func startedTitle(_ app: MeetingApp) -> String {
        guard let name = app.name, !name.isEmpty else { return t("会議が始まったようです", "A meeting seems to have started") }
        return t("\(name) で会議が始まったようです", "A meeting seems to have started in \(name)")
    }

    /// 画面に出す 1 行目と 2 行目。アプリの名前は 2 行目に分ける
    static var detected: String { t("会議を検知しました", "Meeting detected") }
    static func detail(_ app: MeetingApp) -> String { app.name.flatMap { $0.isEmpty ? nil : $0 } ?? question }

    static var question: String { t("記録しますか？", "Record it?") }
    static var endingTitle: String { t("会議が終わったようです", "The meeting seems to be over") }

    static func remaining(_ seconds: Int) -> String {
        t("\(seconds) 秒後に録音を止めます", seconds == 1 ? "Recording stops in 1 second" : "Recording stops in \(seconds) seconds")
    }

    /// 画面に出す文。英語は、2 つのボタンの横に入るように短くする
    static var shortEndingTitle: String { t("会議が終わったようです", "Meeting ended?") }
    static func shortRemaining(_ seconds: Int) -> String { t("\(seconds) 秒後に録音を止めます", "Stopping in \(seconds)s") }

    /// 止めるまでの残りの割合。1 から 0 へ減る
    static func fraction(until end: Date, from now: Date) -> Double { min(1, max(0, end.timeIntervalSince(now) / MeetingDetection.countdown)) }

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
        row {
            message(Self.detected, detail: Self.detail(app), help: app.name)
        } buttons: {
            startedButtons(app)
        }
        .overlay(alignment: .topLeading) {
            if isHovering || previewsHover {
                CloseButton(help: MenuItem.dismiss.title, action: actions.dismiss)
                    .offset(x: -Self.closeOverhang, y: -Self.closeOverhang)
                    .transition(.entrance(scale: 0.8))
            }
        }
        .motion(.hover, value: isHovering)
    }

    func startedButtons(_ app: MeetingApp) -> some View {
        HStack(spacing: 0) {
            Button(action: actions.record) {
                HStack(spacing: 8) {
                    KoebumiMark(size: 20)
                    Text(t("記録する", "Record"))
                }
                .frame(width: 120)
            }
            .buttonStyle(NoticeButtonStyle())
            .accessibilityLabel(t("記録する", "Record"))
            .accessibilityHint(t("この会議の録音を始めます", "Starts recording this meeting"))
            divider
            MenuButton(trailing: true, isUnshared: true, entries: {
                Self.menu(app).map { item in
                    .item(item.title, help: item.help) {
                        switch item {
                        case .dismiss: actions.dismiss()
                        case .silence: actions.silence(app)
                        case .turnOff: actions.turnOff()
                        }
                    }
                }
            }, isPresenting: actions.presenting) {
                Image(systemName: "chevron.down")
                    .font(.system(size: 10, weight: .semibold))
                    .frame(width: 28)
            }
            .buttonStyle(NoticeButtonStyle())
            .help(t("ほかの操作", "More options"))
            .accessibilityLabel(t("ほかの操作", "More options"))
            .accessibilityHint(t("記録しないときの選び方を、メニューで開きます", "Opens a menu of ways to not record"))
        }
    }

    // MARK: 終わり

    private func ending(_ end: Date) -> some View {
        // 数字と線を同じ時刻から描き、残りがずれないようにする。「視差効果を減らす」がオンなら、線も 1 秒ごとに減らす
        let start = end.addingTimeInterval(-MeetingDetection.countdown)
        return row {
            TimelineView(.periodic(from: start, by: 1)) { context in
                let seconds = Self.seconds(until: end, from: context.date)
                message(Self.shortEndingTitle, detail: Self.shortRemaining(seconds))
                    // 読み上げは、短くしていない文にする
                    .accessibilityLabel(Self.endingTitle + t("。", ". ") + Self.remaining(seconds))
            }
        } buttons: {
            endingButtons
        }
        .overlay(alignment: .bottomLeading) {
            TimelineView(.periodic(from: start, by: reduceMotion ? 1 : 0.25)) { context in
                Rectangle()
                    .fill(Palette.textTertiary)
                    // 角の丸みで切れる所を除いた幅で測り、最後の数秒も見えるようにする
                    .frame(width: Self.lineInset + (Self.size.width - Self.lineInset * 2) * Self.fraction(until: end, from: context.date), height: 3)
            }
            .frame(width: Self.size.width, height: Self.size.height, alignment: .bottomLeading)
            .clipShape(RoundedRectangle(cornerRadius: Self.radius, style: .continuous))
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }

    var endingButtons: some View {
        HStack(spacing: 0) {
            Button(action: actions.keep) { Text(t("続ける", "Keep recording")).padding(.horizontal, 11) }
                .buttonStyle(NoticeButtonStyle())
                .accessibilityHint(t("録音を止めずに続けます", "The recording won’t stop"))
            divider
            Button(action: actions.stop) { Text(t("今すぐ止める", "Stop now")).padding(.horizontal, 11) }
                .buttonStyle(NoticeButtonStyle())
                .accessibilityHint(t("録音を止めて、議事録を作り始めます", "Stops recording and starts writing the minutes"))
        }
    }

    private static let lineInset: CGFloat = 10

    // MARK: 部品

    /// 文の左と右、ボタンの右の余白
    private static let textLeading: CGFloat = 28, textTrailing: CGFloat = 8, buttonsTrailing: CGFloat = 8
    /// 幅 buttons のボタンの横で、文に使える幅
    static func textRoom(besides buttons: CGFloat) -> CGFloat { size.width - textLeading - textTrailing - buttons - buttonsTrailing }

    /// 左から、取っ手、2 行の文、1 つの枠に並べたボタン
    private func row(@ViewBuilder message: () -> some View, @ViewBuilder buttons: () -> some View) -> some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        return HStack(spacing: 0) {
            HStack(spacing: 0) {
                Capsule()
                    .strokeBorder(Palette.textTertiary.opacity(0.7), style: StrokeStyle(lineWidth: 1, dash: [2, 2]))
                    .frame(width: 4, height: 36)
                    .padding(.leading, 13)
                    .padding(.trailing, Self.textLeading - 13 - 4)
                    .accessibilityHidden(true)
                message()
            }
            .frame(maxHeight: .infinity)
            buttons()
                .frame(height: 48)
                .clipShape(shape)
                .overlay(shape.strokeBorder(Palette.controlBorder, lineWidth: 1).allowsHitTesting(false))
                .fixedSize()
                .padding(.trailing, Self.buttonsTrailing)
        }
    }

    private var divider: some View { Rectangle().fill(Palette.controlBorder).frame(width: 1) }

    private func message(_ title: String, detail: String, help: String? = nil) -> some View {
        lines(title, detail: detail)
            .padding(.trailing, Self.textTrailing)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            // 取っ手の上でもつかめるように、左へ広げる
            .overlay(PanelHandle(click: {}, moved: actions.moved, help: help).padding(.leading, -Self.textLeading).accessibilityHidden(true))
            .accessibilityElement(children: .combine)
    }

    func lines(_ title: String, detail: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(title)
                .font(.ui(14, .medium))
                .foregroundStyle(Palette.text)
            Text(detail)
                .font(.ui(13.5))
                .monospacedDigit()
                .foregroundStyle(Palette.textSecondary)
        }
        .lineLimit(1)
    }
}

/// 知らせの地。音声バーの色の設定に合わせる。後ろの画面が何でも字が読めるように、ガラスにせず不透明に塗る
private struct NoticeSurface: ViewModifier {
    var appearance: VoiceBarAppearance
    @Environment(\.colorScheme) private var theme

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: MeetingNoticeView.radius, style: .continuous)
        content
            // 角に出る「×」に重ならないように、枠線も後ろに引く
            .background {
                shape.fill(Palette.control)
                    .shadow(color: .black.opacity(0.2), radius: 5, y: 2)
                    .overlay(shape.strokeBorder(Palette.controlBorder, lineWidth: 1))
            }
            .environment(\.colorScheme, scheme)
    }

    private var scheme: ColorScheme {
        switch appearance {
        case .theme: return theme
        case .light: return .light
        case .dark: return .dark
        }
    }
}

/// 枠の中のボタン。塗りはなく、載せたときと押したときだけ色が付く
private struct NoticeButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { Segment(configuration: configuration) }

    private struct Segment: View {
        let configuration: ButtonStyleConfiguration
        @State private var isHovering = false

        var body: some View {
            configuration.label
                .font(.ui(14, .medium))
                .lineLimit(1)
                .foregroundStyle(Palette.text)
                .frame(maxHeight: .infinity)
                .background(configuration.isPressed ? Palette.selection : isHovering ? Palette.hover : .clear)
                .contentShape(Rectangle())
                .onHover { isHovering = $0 }
                .motion(.hover, value: isHovering)
                .motion(.press, value: configuration.isPressed)
        }
    }
}

/// 左上の角に出る、丸い「×」
private struct CloseButton: View {
    var help: String
    var action: () -> Void
    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: "xmark")
                .font(.system(size: 8.5, weight: .bold))
                .foregroundStyle(isHovering ? Palette.text : Palette.textSecondary)
                .frame(width: 20, height: 20)
                .background(Circle().fill(Palette.control))
                .overlay(Circle().strokeBorder(Palette.controlBorder, lineWidth: 1))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .shadow(color: .black.opacity(0.2), radius: 2, y: 1)
        .onHover { isHovering = $0 }
        .help(help)
        .accessibilityLabel(help)
    }
}

/// 押すと開き、ドラッグするとパネルを動かす場所。フォーカスを奪わないパネルでは、SwiftUI のジェスチャだけでは両方を見分けられない
struct PanelHandle: NSViewRepresentable {
    var click: @MainActor () -> Void
    var moved: @MainActor () -> Void
    /// 載せたときの説明。この場所が上にあるので、下の字に付けても出ない
    var help: String?

    func makeNSView(context: Context) -> HandleView { HandleView() }
    func updateNSView(_ view: HandleView, context: Context) {
        view.click = click
        view.moved = moved
        view.toolTip = help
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
