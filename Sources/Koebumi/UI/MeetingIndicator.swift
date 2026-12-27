import AppKit
import Combine
import SwiftUI

/// 会議の録音中に、画面の端に出すつまみと、そこから開く窓。つまみには、録音していることと、録れている音の大きさだけを出す（ボタンを置かない）。
/// 窓には、会話と答えを同じ吹き出しの並びで出す。答えと質問の欄は、答える部品が answers に渡したときだけ出す。
/// 自分で止めていないのに録音が止まったときは、窓を開いて理由を残す。初めての録音では、使い方をつまみの横に 1 回だけ出す
@MainActor
final class MeetingIndicatorController {
    /// 質問に答える部品が、答えと質問の欄を渡す口
    let answers = MeetingWindowAnswers()
    let dock: EdgeDock
    /// 初めての 1 回だけ出す、使い方の案内
    struct Guide {
        /// 出す必要がないか（もう出した、または自分で窓を開いた）
        var isDone: @MainActor () -> Bool
        var finish: @MainActor () -> Void
        /// つまみが出てから案内を出すまでと、出しておく時間（秒）
        var delay = 0.5, duration = 7.0

        static func remembering(_ key: String, in defaults: UserDefaults = .standard) -> Guide {
            Guide(isDone: { defaults.bool(forKey: key) }, finish: { defaults.set(true, forKey: key) })
        }
    }

    /// 答えを answers に渡しているもの
    private(set) var link: MeetingCueLink?
    private let guide: Guide?
    private var guiding: Task<Void, Never>?
    private let controller: MeetingController
    private let navigation: Navigation
    let model: MeetingWindowModel
    /// 止まった理由を、まだ読んでいない
    private var hasNotice = false
    /// 前に確かめたとき、録音中だったか
    private var wasRecording = false
    /// 議事録の画面（一覧か、どれかの会議）が前にあるか
    private let isPageInFront: @MainActor () -> Bool
    private var cancellables: Set<AnyCancellable> = []

    /// stop を渡すと、窓の「止める」で録音の代わりにそれを呼ぶ（見本用）
    init(controller: MeetingController, settings: SettingsStore, navigation: Navigation, store: @escaping @MainActor () -> MeetingStore = { .shared },
         dock: EdgeDock? = nil, guide: Guide? = nil, isPageInFront: @escaping @MainActor () -> Bool,
         stop: (@MainActor () -> Void)? = nil, open: @escaping @MainActor () -> Void) {
        let dock = dock ?? EdgeDock(.remembering("MeetingEdgePosition"))
        self.controller = controller
        self.navigation = navigation
        self.dock = dock
        self.guide = guide
        self.isPageInFront = isPageInFront
        model = MeetingWindowModel()
        model.actions = .init(
            stop: stop ?? { controller.stop() },
            open: { [weak dock] in
                dock?.close()
                open()
            },
            dismiss: { controller.stopReason = nil },
            pin: { [weak dock] in dock?.setPinned($0) },
            press: { [weak dock] in
                dock?.pressed()
                dock?.released()
            },
            keep: { [weak dock] in dock?.keepOpen($0, $1) })
        model.actions.menu = { [weak self] in self?.presentMenu() }
        // 答えだけの窓と、会話の窓の、答えの字の場所をそろえる
        dock.height = { [model] stage in
            switch stage {
            case .open: model.reason == nil ? MeetingWindowView.height : nil
            case .peek: model.isGuiding ? nil : MeetingWindowView.height
            case .closed: nil
            }
        }
        dock.lift = { [weak dock, model, answers] size in
            guard let dock, !model.isGuiding, model.reason == nil else { return 0 }
            let room = dock.state.room, height = min(MeetingWindowView.height, room), isLow = room < MeetingWindowView.height, next = answers.hasNext ? ChatPeek.next : 0
            return ChatPeek.lift(height, answer: size.height - ChatPeek.inset(isLow: isLow) * 2 - next, notice: answers.notices(controller).isEmpty ? 0 : ChatMetrics.notice, isLow: isLow, hasNext: answers.hasNext)
        }
        dock.arranged = { [answers] in answers.arranged?() }
        dock.setContent(tab: MeetingTabContent(controller: controller, model: model, answers: answers),
                        window: MeetingWindowView(controller: controller, model: model, answers: answers, store: store))

        settings.$settings.map(\.voiceBarAppearance).removeDuplicates().receive(on: RunLoop.main).sink { [weak dock] appearance in
            switch appearance {
            case .theme: dock?.appearance = nil
            case .light: dock?.appearance = NSAppearance(named: .aqua)
            case .dark: dock?.appearance = NSAppearance(named: .darkAqua)
            }
        }
        .store(in: &cancellables)
        answers.peek = { [weak self] in self?.peek(for: $0) }
        answers.lowerPeek = { [weak self] in
            // 案内が出ている間に、前の答えを下げられても、案内は閉じない
            if let self, !model.isGuiding { self.dock.endPeek() }
        }
        answers.think = { [weak dock] in dock?.think($0, arrived: $1) }
        // 答えだけの窓は、どこに載せても答えを替えない。開いた窓では、答えの吹き出しか、つまみに載せている間
        dock.state.$isPointerInside.combineLatest(dock.state.$touch, answers.$pointed, dock.state.$shown)
            .map { inside, touch, pointed, shown in shown == .open ? pointed != nil || touch != .none : inside }.removeDuplicates()
            .sink { [answers] in answers.isHeld = $0 }.store(in: &cancellables)
        dock.state.$shown.removeDuplicates().sink { [weak self] in self?.show($0) }.store(in: &cancellables)
        dock.state.closed.sink { [weak self] in self?.link?.glance.finish() }.store(in: &cancellables)
        // つまみに触れるか、窓を開いたら、案内はもう要らない
        dock.state.$isExpanded.filter { $0 }.sink { [weak self] _ in self?.endGuide() }.store(in: &cancellables)
        dock.state.$shown.filter { $0 == .open }.sink { [weak self] _ in self?.learned() }.store(in: &cancellables)
        controller.$warnings.filter { !$0.isEmpty }.sink { [weak self] _ in self?.endGuide() }.store(in: &cancellables)
        controller.$startedAt.compactMap { $0 }.sink { [model] in model.start = $0 }.store(in: &cancellables)
        settings.$settings.map { if case .cloud(let provider) = SpeechEngineChoice($0) { provider.title } else { nil } }.removeDuplicates()
            .sink { [model] in model.audioDestination = $0 }.store(in: &cancellables)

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
    }

    /// 窓に出るものが変わる。新しい中身で並ぶ前に呼ばれる
    private func show(_ stage: EdgeHover.Stage) {
        let old = answers.window
        answers.window = stage
        // 答えだけの窓から開くなら、その字の場所を、開いた窓の中での場所にする
        let top = old == .peek && !model.isGuiding ? dock.openFrame.map { $0.maxY - (dock.windowFrame.maxY - ChatPeek.inset(isLow: dock.state.room < MeetingWindowView.height)) } : nil
        let entry = stage == .open ? answers.reading.map { MeetingWindowAnswers.Entry(cue: $0, top: top) } : nil
        if answers.entry != entry { answers.entry = entry }
    }

    /// つまみの VoiceOver の操作から、「…」と同じメニューを出す。録音は、メニューの中で選んでから止める
    private func presentMenu() {
        // 操作の返事を先に返す。メニューが閉じるまで返さないと、VoiceOver が待たされる
        DispatchQueue.main.async { [weak self] in
            guard let self, dock.isShown else { return }
            let tab = dock.tabFrame, visible = NSScreen.screens.first { $0.frame.intersects(tab) }?.visibleFrame ?? tab
            popUp(tab, visible, ChatSent(answers, model))
        }
    }

    /// メニューを出す。閉じるまで戻らないので、テストでは差し替える
    lazy var popUp: @MainActor (_ button: CGRect, _ visible: CGRect, _ sent: ChatSent) -> Void = { [weak self] in
        guard let self else { return }
        ChatMenu.present(button: $0, visible: $1, sent: $2, isPinned: dock.state.isPinned, start: controller.startedAt ?? model.start, actions: model.actions)
    }

    /// 質問に答える部品を、窓につなぐ
    func connect(_ cues: MeetingCues, now: @escaping () -> ContinuousClock.Instant = { .now }) {
        link = MeetingCueLink(cues, to: answers, now: now) { [model] in model.actions.open() }
    }

    /// 録音中の会議か一覧を開いていれば、経過時間も止めるボタンもそこにある。別の会議を読んでいるときは出す
    private var isRecordingInFront: Bool { isPageInFront() && (navigation.meeting == nil || navigation.meeting == controller.meetingID) }
    private var shouldShow: Bool { hasNotice || (controller.phase == .recording && !isRecordingInFront) }

    /// 自分で止めていないのに録音が止まった理由を、窓を開いて出す。閉じるか、議事録の画面を開くまで残す。nil なら消す
    func show(stopReason: String?) {
        hasNotice = stopReason != nil
        if let stopReason {
            model.stop(because: stopReason)
            MeetingAnnouncement.post(stopReason)
        }
        update()
    }

    func update() {
        // 議事録の画面の上端にも同じ理由が出る
        if hasNotice, isPageInFront() { hasNotice = false }
        // 消える間は、中身をそのまま見せる
        guard shouldShow else {
            guiding?.cancel()
            // 自分で止めたときだけ、チェックを見せてから消す。録音中の画面を開いただけのときや、理由の窓を閉じたときは、そのまま消す
            let isDone = wasRecording && controller.phase != .recording && controller.stopReason == nil && !hasNotice
            wasRecording = controller.phase == .recording
            return dock.hide(isDone: isDone)
        }
        wasRecording = controller.phase == .recording
        if !hasNotice, model.reason != nil { model.reason = nil }
        let isNew = !dock.isShown
        dock.show()
        if dock.hover.isHeld != hasNotice { dock.setHeld(hasNotice) }
        if isNew {
            // 隠れている間に届いた答えを出す
            link?.update()
            startGuide()
        }
    }

    /// 答えだけの窓を出す。案内が出ていれば、答えに替える
    private func peek(for seconds: Double) {
        guiding?.cancel()
        model.isGuiding = false
        dock.peek(for: seconds)
    }

    // MARK: 初めての案内

    private func startGuide() {
        guiding?.cancel()
        model.isGuiding = false
        guard let guide, !guide.isDone(), !hasNotice else { return }
        guiding = Task { [weak self] in
            try? await Task.sleep(for: .seconds(guide.delay))
            // 警告や答えを優先し、次の録音に回す
            guard !Task.isCancelled, let self, dock.hover.stage == .closed, !dock.hover.isInside, !dock.hover.isDragging, controller.warnings.isEmpty, !guide.isDone() else { return }
            model.isGuiding = true
            guide.finish()
            dock.peek(for: .infinity)
            try? await Task.sleep(for: .seconds(guide.duration))
            if !Task.isCancelled { endGuide() }
        }
    }

    /// 消えていく間は、案内の文をそのまま見せる
    private func endGuide() {
        guiding?.cancel()
        guard model.isGuiding, dock.hover.stage == .peek else { return }
        // 状態を変えている途中で呼ばれるので、次の回で閉じる
        DispatchQueue.main.async { [weak self] in
            if let self, model.isGuiding { dock.endPeek() }
        }
    }

    /// 自分で窓を開いた。止まった理由を出すために開いたときは、数えない
    private func learned() {
        guiding?.cancel()
        if let guide, !dock.hover.isHeld, !hasNotice, !guide.isDone() { guide.finish() }
    }
}

/// 質問に答える部品が、会議の窓に渡すもの
@MainActor
final class MeetingWindowAnswers: ObservableObject {
    /// 質問の欄と「直前の話に答える」のボタン
    @MainActor struct Asking {
        /// 打ちかけの質問の置き場所
        var desk = CueDesk()
        /// 今は送れない理由。Enter を押しても送らない
        var problem: String?
        /// 欄の下に出す文。端の窓では使わない
        var note: String?
        /// 「直前の話に答える」を押せるか
        var canAnswerNow = true
        /// 「直前の話に答える」を押した後、話の途中を文にしている
        var isCatchingUp = false
        /// 打った文を渡す。受け取ったら true を返す。false なら、打った文を欄に残す
        var ask: @MainActor (String) -> Bool
        var answerNow: @MainActor () -> Void
    }

    /// 質問を送れない理由と、直すためのボタン
    struct Notice: Equatable {
        struct Choice: Equatable {
            var title: String
            var action: @MainActor () -> Void = {}
            static func == (a: Choice, b: Choice) -> Bool { a.title == b.title }
        }
        var text: String
        var choices: [Choice] = []
    }

    /// 窓で起きたこと
    struct Actions {
        /// 作れなかった答えを、もう一度頼む
        var retry: @MainActor (Int) -> Void = { _ in }
        /// 会話を読み返していて、今の答えが隠れているか
        var cover: @MainActor (Bool) -> Void = { _ in }
    }

    /// 閉じた窓でも見せる、今の答え。閉じている窓は、peek で開く
    @Published var answer: ChatCard?
    /// ほかにも、まだ見せていない答えがある
    @Published var hasNext = false
    /// 会話の中に置く答え。増えたか減ったときだけ変わる。中身は cards の札が持つ
    @Published private(set) var chat: [ChatCue] = []
    private(set) var cards: [Int: ChatCard] = [:]
    /// いちばん新しい答え。これだけを目立つ色にする
    @Published private(set) var newest: Int?
    /// 開いた窓で、読む時間が残っている答え。この答えが見える所で、会話を止める
    @Published var reading: Int?
    /// 開いた窓で、ポインタを載せている答え
    @Published var pointed: Int?
    /// 窓を開いたときに、初めから見せる答え
    struct Entry: Hashable {
        var cue: Int
        /// 開いた窓の上の端から、答えの上の端まで。答えだけの窓で読んでいた字の場所
        var top: CGFloat?
    }
    @Published fileprivate(set) var entry: Entry?
    /// 窓を画面に出す前に、entry の答えを決めた場所へ合わせる
    var arranged: (@MainActor () -> Void)?
    var actions = Actions()
    /// 送れない理由。つまみの印と、窓の上の 1 行で知らせる
    @Published var notice: Notice?
    /// 相手の発言を送っているか
    @Published var isSending = false
    /// 資料を読んでいる
    @Published var isPreparing = false
    /// nil なら、質問の欄を出さない
    @Published var asking: Asking?
    /// 答えかつまみに、ポインタが載っているか。載っている間は、答えを替えない
    @Published fileprivate(set) var isHeld = false
    /// 端の窓に、今出ているもの
    @Published fileprivate(set) var window = EdgeHover.Stage.closed

    /// 窓の上に出す知らせ。録音の警告が先
    func notices(_ controller: MeetingController) -> [Notice] { controller.warnings.map { Notice(text: $0.message) } + [notice].compactMap { $0 } }

    /// これまでに届いた答えの数
    private var arrived = 0

    /// 会話の中に置く答えを渡す。古い順。unchecked は、質問か決まる前に失敗したもの
    func show(_ cues: [MeetingCue], unchecked: MeetingCues.Failure?) {
        for cue in cues {
            let reason = unchecked.flatMap { $0.cue == cue.id ? $0.reason : nil }
            if let card = cards[cue.id] { card.show(cue, unchecked: reason) } else { cards[cue.id] = ChatCard(cue, unchecked: reason) }
        }
        let list = cues.map(ChatCue.init)
        if chat != list {
            chat = list
            // 消えていく間の、答えだけの窓が使う札は残る
            let ids = Set(list.map(\.id))
            cards = cards.filter { ids.contains($0.key) }
        }
        // 目立たせるのは、最後に届いた答え。遅れて届いた、前の質問への答えでも同じ
        for cue in cues {
            guard let card = cards[cue.id] else { continue }
            if case .answer = card.look { if card.arrival == nil { (card.arrival, arrived) = (arrived, arrived + 1) } } else { card.arrival = nil }
        }
        let new = cues.compactMap { cards[$0.id] }.filter { $0.arrival != nil }.max { $0.arrival! < $1.arrival! }?.id
        if newest != new { newest = new }
    }

    /// 答えだけの窓を、今から何秒出すか。開いていれば、窓が閉じるときに、残りの時間だけ出す。ポインタが載っている間は、時間を止める
    fileprivate(set) var peek: @MainActor (Double) -> Void = { _ in }
    fileprivate var lowerPeek: @MainActor () -> Void = {}
    /// 答えを考えているか。変わったら、つまみの光に伝える。arrived は、答えが届いて終わったか
    fileprivate(set) var think: @MainActor (_ on: Bool, _ arrived: Bool) -> Void = { _, _ in }

    /// 答えだけの窓を、時間を待たずに閉じる。答えは、開いた窓には残る
    func lower() { lowerPeek() }

    /// 答えをなくす。答えだけの窓は、消えていく間、中身をそのまま見せる
    func clear() {
        lower()
        if window != .peek { answer = nil }
    }
}

/// つまみと窓が分け合う、会議の窓の状態
@MainActor
final class MeetingWindowModel: ObservableObject {
    struct Actions {
        var stop: @MainActor () -> Void = {}
        /// 議事録の画面を開く
        var open: @MainActor () -> Void = {}
        /// 止まった理由を閉じる
        var dismiss: @MainActor () -> Void = {}
        var pin: @MainActor (Bool) -> Void = { _ in }
        /// つまみを押す
        var press: @MainActor () -> Void = {}
        /// ポインタが離れても、窓を閉じない
        var keep: @MainActor (EdgeHover.Keep, Bool) -> Void = { _, _ in }
        /// つまみの横に、「…」と同じメニューを出す
        var menu: @MainActor () -> Void = {}
    }

    /// 録音が止まった理由
    @Published var reason: String?
    /// 止まったときの経過時間
    @Published var stoppedAfter: TimeInterval?
    /// 答えの代わりに、初めての案内を出している
    @Published var isGuiding = false
    /// 最後に録音を始めた時刻。消える間も、止める前の時間を出しておく
    @Published var start: Date?
    /// 書き起こしのために音を送る先。Mac の中で書き起こすなら nil
    @Published var audioDestination: String?
    var actions = Actions()

    func stop(because reason: String) {
        self.reason = reason
        stoppedAfter = start.map { Date().timeIntervalSince($0) }
    }
}

// MARK: - つまみ

/// つまみの中身。Koebumi の印と、録れている音の大きさ
struct MeetingTabContent: View {
    @ObservedObject var controller: MeetingController
    @ObservedObject var model: MeetingWindowModel
    @ObservedObject var answers: MeetingWindowAnswers
    @Environment(\.isSnapshot) private var isSnapshot
    @Environment(\.edgeTabPose) private var pose

    var body: some View {
        let start = controller.startedAt ?? model.start ?? Date(), problem = controller.warnings.first?.message ?? answers.notice?.text
        VStack(spacing: 8) {
            KoebumiMark(size: 18, lid: pose.lid)
                .rotationEffect(.degrees(pose.mark.angle))
                .scaleEffect(pose.mark.scale)
                .offset(x: pose.mark.x, y: pose.mark.y)
                .opacity(pose.mark.opacity * (model.reason == nil ? 1 : 0.45))
            // 直してほしいことがあるときは、棒を「!」に替える
            Group {
                if model.reason != nil || problem != nil {
                    EdgeAlertBadge().opacity(pose.bars[1] * pose.barOpacity)
                } else if isSnapshot {
                    // Core Animation の層は画像に写らない
                    let level = max(controller.levels.me, controller.levels.others)
                    ZStack {
                        ForEach(Array(EdgeBars.heights([level, level, level]).enumerated()), id: \.offset) { i, height in
                            let place = EdgeBars.place(i, pose, height: height)
                            RoundedRectangle(cornerRadius: EdgeBars.width / 2).fill(Palette.success).frame(width: EdgeBars.width, height: place.height)
                                .offset(x: place.x, y: place.y).opacity(place.opacity)
                        }
                    }
                } else {
                    EdgeLevelBars(level: controller.levels.$me.combineLatest(controller.levels.$others).map { max($0, $1) }.eraseToAnyPublisher(), pose: pose).fixedSize()
                }
            }
            .frame(height: EdgeBars.height)
            .overlay { if pose.checkOpacity > 0 { EdgeCheck(drawn: pose.check).opacity(pose.checkOpacity) } }
        }
        .modifier(TabAccessibility(start: start, warning: problem, reason: model.reason))
        .accessibilityAddTraits(.isButton)
        .accessibilityHint(t("書き起こしの窓を開いたままにするか、閉じます", "Keeps the transcript window open, or closes it"))
        .accessibilityAction { model.actions.press() }
        .accessibilityActions {
            if model.reason == nil {
                // 押し間違えても、1 回では止めない
                Button(t("メニューを開く（記録を止めるなど）", "Open the menu (stop recording and more)")) { model.actions.menu() }
            }
            Button(t("議事録の画面を開く", "Open the meeting")) { model.actions.open() }
        }
    }
}

private struct TabAccessibility: ViewModifier {
    var start: Date
    var warning: String?
    var reason: String?

    func body(content: Content) -> some View {
        if let reason {
            content.accessibilityElement(children: .ignore)
                .accessibilityLabel(t("会議の録音が止まりました", "Meeting recording stopped"))
                .accessibilityValue(reason)
        } else {
            content.modifier(ElapsedAccessibility(label: t("会議を録音中", "Recording a meeting"), start: start, warning: warning))
        }
    }
}

// MARK: - 窓

struct MeetingWindowView: View {
    @ObservedObject var controller: MeetingController
    @ObservedObject var model: MeetingWindowModel
    @ObservedObject var answers: MeetingWindowAnswers
    var store: @MainActor () -> MeetingStore
    @EnvironmentObject private var dock: EdgeDock.State

    /// 会話の窓の高さ。画面が低ければ、入る高さまで縮める
    static let height: CGFloat = 342

    var body: some View {
        Group {
            if let reason = model.reason {
                stopped(reason).frame(width: EdgeWindowMetrics.width)
            } else if dock.shown == .peek {
                if model.isGuiding { MeetingGuideView() } else { ChatPeek(answers: answers, height: min(Self.height, dock.room), notice: answers.notices(controller).isEmpty ? 0 : ChatMetrics.notice, isLow: dock.room < Self.height) }
            } else {
                ChatWindow(controller: controller, model: model, answers: answers, store: store()).frame(width: EdgeWindowMetrics.width, height: min(Self.height, dock.room))
            }
        }
        .environment(\.edgeOpening, dock.opening)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(t("会議の書き起こし", "Meeting transcript"))
    }

    private func message(_ text: String) -> some View {
        HStack(alignment: .top, spacing: 9) {
            EdgeAlertBadge()
            Text(text)
                .font(.ui(12.5))
                .foregroundStyle(Palette.text)
                .lineSpacing(2)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityElement(children: .combine)
    }

    private func stopped(_ reason: String) -> some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack(alignment: .top, spacing: 4) {
                message(reason).padding(.top, 6)
                EdgeIconButton(symbol: "xmark", help: t("閉じる", "Close")) { model.actions.dismiss() }
            }
            Button(t("議事録の画面を開く", "Open the meeting")) { model.actions.open() }
                .buttonStyle(EdgeButtonStyle(kind: .outline))
                .padding(.leading, 25)
        }
        .padding(.leading, 14)
        .padding([.top, .trailing], EdgeWindowMetrics.inset)
        .padding(.bottom, 14)
    }
}

/// 質問の欄と「直前の話に答える」。録音中の画面の右の列で使う
struct MeetingAskBox: View {
    var asking: MeetingWindowAnswers.Asking
    /// 右の列が狭いときは、「直前の話に答える」を欄の下に置く
    enum Place { case wide, narrow }
    var place: Place
    @ObservedObject private var desk: CueDesk
    /// 最後に質問を送った時刻
    @State private var sentAt = EdgeSettling()

    init(asking: MeetingWindowAnswers.Asking, place: Place = .wide) { (self.asking, self.place, desk) = (asking, place, asking.desk) }

    var body: some View {
        let isBlank = desk.question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                field
                // 打ち始めたら、欄に場所を譲る
                if place != .narrow, isBlank {
                    answerNow.buttonStyle(EdgeButtonStyle(kind: .field)).fixedSize()
                        .edgePlays(.sending, 0.55, onAppear: sentAt.elapsed.map { $0 < 0.2 } ?? false) { EdgeLook(opacity: EdgeReveal.fade($0, after: 0.3)) }
                        .transition(.identity)
                }
            }
            .animation(nil, value: isBlank)
            if place == .narrow { answerNow.buttonStyle(EdgeButtonStyle(kind: .outline)) }
            if let note = asking.note {
                Text(note).font(.ui(12)).foregroundStyle(Palette.textSecondary).fixedSize(horizontal: false, vertical: true).padding(.horizontal, 6).padding(.bottom, 2)
            }
        }
    }

    private var field: some View {
        EdgeTextField(placeholder: t("会議について質問", "Ask about this meeting"), sendTitle: t("質問を送る", "Send the question"), text: $desk.question,
                      canSend: asking.problem == nil) { question in
            guard asking.problem == nil, asking.ask(question) else { return false }
            sentAt.start()
            return true
        }
    }

    private var answerNow: some View {
        Button {
            // 送ると、送るボタンのあった所にこのボタンが出る。続けて 2 回押しても、別の質問を送らない
            guard sentAt.isDone else { return }
            // 打った直後、送るボタンに替わる前に押された 1 回も、別の質問にしない
            guard place == .narrow || desk.question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
            asking.answerNow()
        } label: {
            // 押したことが分かるように、文にしている間は字を替える。幅は変えない
            Text(t("直前の話に答える", "Answer the last remark")).opacity(asking.isCatchingUp ? 0 : 1)
                .overlay { if asking.isCatchingUp { Text(t("聞き取り中…", "Listening…")) } }
        }
        .disabled(asking.problem != nil || !asking.canAnswerNow)
        .help(t("相手の直前の話に答えます", "Answers the last thing said"))
    }
}

/// 初めての録音で、つまみの横に 1 回だけ出す
struct MeetingGuideView: View {
    var body: some View {
        Text(t("乗せると、書き起こしが開きます。\nつかむと、画面の端で動かせます。", "Point here to open the transcript.\nDrag to move it along the screen edge."))
            .font(.ui(13))
            .lineSpacing(3.5)
            .foregroundStyle(Palette.text)
            .padding(.horizontal, 14)
            .padding(.vertical, 11)
    }
}

/// 会議の文字と音を、どこに送っているか
@MainActor
struct ChatSent {
    var text: String, audio: String

    init(_ answers: MeetingWindowAnswers, _ model: MeetingWindowModel) {
        text = answers.isSending ? t("質問に答えるため、質問や直近の会話、資料の文字を OpenAI に送ります。", "To answer questions, the question, the recent conversation and the text of your documents are sent to OpenAI. ")
            : answers.asking != nil ? t("会議の文字は、答えを頼んだときに OpenAI に送ります。", "Meeting text is sent to OpenAI when you ask for an answer. ")
            : t("質問に答える機能はオフです。", "Answering questions is off. ")
        // 書き起こしにクラウドを選んでいるときは、いつも、音を送っていることを書く
        audio = model.audioDestination.map { t("音は、書き起こしのために \($0) に送ります。", "Audio is sent to \($0) for transcription.") } ?? t("音は送りません。", "Audio is never sent.")
    }
}
