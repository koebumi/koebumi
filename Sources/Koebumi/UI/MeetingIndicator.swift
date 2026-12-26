import AppKit
import Combine
import SwiftUI

/// 会議の録音中に、画面の端に出すつまみと、そこから開く窓。つまみには、録音していることと、録れている音の大きさだけを出す（ボタンを置かない）。
/// 窓には、書き起こし・最新の答え・質問の欄を出す。答えと質問は、答える部品が answers に渡したときだけ出す。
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
    private let model: MeetingWindowModel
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
            watchEscape: { [weak dock] in dock?.watchEscape($0) })
        // 答えの場所の上の端を、答えだけの窓と全体の窓で同じ高さにする
        dock.lead = { [model] stage in
            switch stage {
            case .open: model.reason == nil ? MeetingWindowView.header : nil
            case .peek: model.isGuiding ? nil : 0
            case .closed: nil
            }
        }
        dock.setContent(tab: MeetingTabContent(controller: controller, model: model),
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
        // 窓を開くと、答えの場所にもポインタが載る。答えだけを出している間も同じ
        dock.state.$isPointerInside.removeDuplicates().sink { [answers] in answers.isPointerInside = $0 }.store(in: &cancellables)
        dock.state.$shown.removeDuplicates().sink { [answers] in answers.window = $0 }.store(in: &cancellables)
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

    /// 答えの代わりに出す文
    struct Waiting: Equatable {
        /// 考えている質問
        var question: String?
        var text: String
        var isThinking = false
    }

    /// 最新の答え。閉じている窓は、peek で開く
    @Published var answer: AnyView?
    /// 送れない理由や失敗の案内。答えの上に出す
    @Published var notice: AnyView?
    /// 答えがないときに出す、考えている質問か、待っていること
    @Published var waiting: Waiting?
    /// 相手の発言を送っているか
    @Published var isSending = false
    /// 会議で出て、答えを出した質問。書き起こしの中に印を付ける
    @Published var questions: [String] = []
    /// nil なら、答えの場所も質問の欄も出さない
    @Published var asking: Asking?
    /// 答えを出している窓かつまみに、ポインタが載っているか。載っている間は、答えを替えない
    @Published fileprivate(set) var isPointerInside = false
    /// 端の窓に、今出ているもの
    @Published fileprivate(set) var window = EdgeHover.Stage.closed
    /// 答えだけの窓を、今から何秒出すか。開いていれば、窓が閉じるときに、残りの時間だけ出す。ポインタが載っている間は、時間を止める
    fileprivate(set) var peek: @MainActor (Double) -> Void = { _ in }
    fileprivate var lowerPeek: @MainActor () -> Void = {}
    /// 答えを考えているか。変わったら、つまみの光に伝える。arrived は、答えが届いて終わったか
    fileprivate(set) var think: @MainActor (_ on: Bool, _ arrived: Bool) -> Void = { _, _ in }

    /// 答えだけの窓を、時間を待たずに閉じる。答えは、開いた窓には残る
    func lower() { lowerPeek() }

    /// 答えをなくす
    func clear() {
        lower()
        answer = nil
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
        var watchEscape: @MainActor (Bool) -> Void = { _ in }
    }

    /// 録音が止まった理由
    @Published var reason: String?
    /// 止まったときの経過時間
    @Published var stoppedAfter: TimeInterval?
    /// 止めるかを確かめている
    @Published var isConfirming = false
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
        isConfirming = false
    }
}

// MARK: - つまみ

/// つまみの中身。Koebumi の印と、録れている音の大きさ
struct MeetingTabContent: View {
    @ObservedObject var controller: MeetingController
    @ObservedObject var model: MeetingWindowModel
    @Environment(\.isSnapshot) private var isSnapshot
    @Environment(\.edgeTabPose) private var pose

    var body: some View {
        let start = controller.startedAt ?? model.start ?? Date()
        VStack(spacing: 8) {
            KoebumiMark(size: 18, lid: pose.lid)
                .rotationEffect(.degrees(pose.mark.angle))
                .scaleEffect(pose.mark.scale)
                .offset(x: pose.mark.x, y: pose.mark.y)
                .opacity(pose.mark.opacity * (model.reason == nil ? 1 : 0.45))
            // 直してほしいことがあるときは、棒を「!」に替える
            Group {
                if model.reason != nil || !controller.warnings.isEmpty {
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
        .modifier(TabAccessibility(start: start, warning: controller.warnings.first?.message, reason: model.reason))
        .accessibilityAddTraits(.isButton)
        .accessibilityHint(t("書き起こしの窓を開いたままにするか、閉じます", "Keeps the transcript window open, or closes it"))
        .accessibilityAction { model.actions.press() }
        .accessibilityActions {
            if model.reason == nil {
                Button(t("記録を止める", "Stop recording")) {
                    model.actions.pin(true)
                    model.isConfirming = true
                }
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
    /// 答えの場所の高さ。書き起こしは、この下から見せる
    @State private var placeHeight: CGFloat = 0
    /// 欄から答えの場所へ飛んでいる、送ったばかりの質問
    @State private var flight: Flight?
    @Environment(\.edgeMoments) private var moments

    /// 質問に答える機能がオンのときと、オフのときの、窓の高さ。中身が変わっても変えない
    static let height: CGFloat = 420, plainHeight: CGFloat = 300
    static let header: CGFloat = 44, field: CGFloat = EdgeWindowMetrics.field + EdgeWindowMetrics.inset * 2
    /// 答えが長くても、書き起こしをこれより低くしない
    static let leastTranscript: CGFloat = 120

    var body: some View {
        Group {
            if let reason = model.reason {
                stopped(reason).frame(width: EdgeWindowMetrics.width)
            } else if dock.shown == .peek, model.isGuiding {
                MeetingGuideView()
            } else {
                recording.frame(width: EdgeWindowMetrics.width)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(t("会議の書き起こし", "Meeting transcript"))
        // 窓とつまみから離れるか Esc で、止めるのをやめる
        .onChange(of: dock.isPointerInside) { _, inside in if !inside { model.isConfirming = false } }
        .onReceive(dock.escaped) { model.isConfirming = false }
        .onChange(of: model.isConfirming, initial: true) { _, confirming in model.actions.watchEscape(confirming) }
        .onDisappear {
            model.isConfirming = false
            // 消えた後の変更は、onChange に届かない
            model.actions.watchEscape(false)
        }
    }

    /// 答えだけの窓は、全体の窓から見出し・書き起こし・欄を除いたもの。答えの場所は同じ部品のままにし、開いても字が動かないようにする
    private var recording: some View {
        let isOpen = dock.shown != .peek, asking = answers.asking, field = asking == nil ? 0 : Self.field
        let height = min(asking == nil ? Self.plainHeight : Self.height, dock.room)
        let hasPlace = isOpen ? MeetingAnswerPlace.isNeeded(controller, answers) : true
        let confirming = model.isConfirming, shownTop = moments[.place].map { CGFloat($0) } ?? placeHeight
        // 見せる高さだけをばねで動かす。書き起こしの余白まで動かすと、並べ直しが続いて発言が跳ねる（withAnimation では、同じ回の変更が全部動いた）
        let growth = isOpen && !dock.opening.isNow && !Motion.isReduced ? EdgeReveal.place : nil
        func dim(_ share: Double) -> EdgeLook { EdgeLook(opacity: EdgeReveal.dim(share)) }
        return VStack(spacing: 0) {
            if isOpen {
                MeetingWindowHeader(model: model, isSending: answers.isSending, canAsk: answers.asking != nil)
                    .edgeOpens(1)
                    .background(EdgePalette.zone.padding(.horizontal, -Self.spill).padding(.top, -Self.spill))
                    .overlay(alignment: .bottom) { if !hasPlace { line } }
                    .accessibilitySortPriority(1)
            }
            ZStack(alignment: .top) {
                if isOpen {
                    transcript
                        .environment(\.transcriptTop, hasPlace ? placeHeight : 0)
                        .environment(\.transcriptFade, .init(top: hasPlace ? shownTop : 0, animation: growth))
                        .environment(\.askedQuestions, answers.questions)
                        .frame(height: max(0, height - Self.header - field))
                        .edgeConfirms(confirming, dim)
                        .accessibilitySortPriority(3)
                }
                if hasPlace {
                    MeetingAnswerPlace(controller: controller, answers: answers, limit: max(60, height - Self.header - field - Self.leastTranscript))
                        .environment(\.isQuestionFlying, (flight ?? stillFlight) != nil)
                        .fixedSize(horizontal: false, vertical: true)
                        .onGeometryChange(for: CGFloat.self, of: \.size.height) { placeHeight = $0 }
                        // 中身は伸びた後の場所に置いたまま、見せる高さだけを広げる。答えだけの窓は、窓の枠が動く
                        .animation(growth) { $0.frame(height: isOpen && shownTop > 0 ? shownTop : nil, alignment: .top) }
                        .clipped()
                        .edgeOpens(0, staysFromPeek: true)
                        .edgeConfirms(confirming && isOpen, dim)
                        .background(EdgePalette.zone.padding(.horizontal, -Self.spill).padding(.top, isOpen ? 0 : -Self.spill).padding(.bottom, isOpen ? 0 : -500))
                        .overlay(alignment: .bottom) { if isOpen { line } }
                        .accessibilitySortPriority(4)
                }
            }
            if isOpen, let asking {
                MeetingAskBox(asking: asking, sent: { fly($0) }).padding(EdgeWindowMetrics.inset).edgeOpens(1).edgeConfirms(confirming, dim).accessibilitySortPriority(2)
            }
        }
        .environment(\.edgeOpening, dock.opening)
        .overlay(alignment: .topLeading) { if isOpen, let flight = flight ?? stillFlight { FlyingQuestion(text: flight.text, from: height - field / 2).id(flight.id) } }
    }

    private struct Flight: Equatable { var id = UUID(), text: String }

    /// 画像の書き出しで、飛んでいる途中を描く
    private var stillFlight: Flight? {
        guard moments[.sending].map({ $0 < EdgeReveal.flightTime }) == true else { return nil }
        return answers.waiting?.question.map { Flight(text: $0) }
    }

    /// 質問を送った。答えの場所がその質問に替わるときだけ、文を飛ばす
    private func fly(_ question: String) {
        guard answers.answer == nil, answers.notice == nil, controller.warnings.isEmpty, !Motion.isReduced else { return }
        let new = Flight(text: question)
        flight = new
        Task {
            try? await Task.sleep(for: .seconds(EdgeReveal.flightTime))
            if flight == new { flight = nil }
        }
    }

    /// 開くときに枠が行き過ぎても、答えの場所の地が途切れないように、外まで塗る長さ
    private static let spill: CGFloat = 40

    private var line: some View { Rectangle().fill(EdgePalette.line).frame(height: 1).padding(.horizontal, -Self.spill).accessibilityHidden(true) }

    @ViewBuilder
    private var transcript: some View {
        if let id = controller.meetingID {
            MeetingWindowTranscript(id: id, store: store(), drafts: controller.drafts).id(id)
        } else {
            // 止めた後の、消えていく間
            Color.clear
        }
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

/// 欄から、答えの場所の質問の行へ飛ぶ文。from は、欄の真ん中の高さ
struct FlyingQuestion: View {
    var text: String
    var from: CGFloat
    @State private var hasStarted = false
    @Environment(\.edgeMoments) private var moments

    /// 欄の字の左の端と、質問の行の左の端・真ん中の高さ
    private static let start: CGFloat = EdgeWindowMetrics.inset + 11, end = CGPoint(x: EdgeAnswerMetrics.inset, y: MeetingWindowView.header + EdgeAnswerMetrics.top + 8.5)

    var body: some View {
        Color.clear.frame(width: 0, height: 0)
            .animation(.linear(duration: EdgeReveal.flightTime)) {
                $0.modifier(Path(time: moments[.sending] ?? (hasStarted ? EdgeReveal.flightTime : 0), text: text, start: CGPoint(x: Self.start, y: from), end: Self.end))
            }
            .onAppear { hasStarted = true }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }

    private struct Path: ViewModifier, Animatable {
        var time: Double
        var text: String
        var start: CGPoint, end: CGPoint
        var animatableData: Double { get { time } set { time = newValue } }

        func body(content: Content) -> some View {
            let (share, lift) = EdgeReveal.flight(time)
            content.overlay(alignment: .leading) {
                Text(text).font(.ui(13.5)).lineLimit(1)
                    .foregroundStyle(Palette.text.mix(with: Palette.textSecondary, by: share))
                    // 書き起こしの上を通る間、下の字と重ねない。着く所と同じ色なので、着くと地は見えなくなる
                    .background { RoundedRectangle(cornerRadius: 9).fill(EdgePalette.zone).padding(.horizontal, -9).padding(.vertical, -6) }
                    .frame(width: EdgeWindowMetrics.width - 60, alignment: .leading)
                    .scaleEffect(EdgeEase.mix(1, 0.89, share), anchor: .leading)
                    .offset(x: EdgeEase.mix(start.x, end.x, share), y: EdgeEase.mix(start.y, end.y, share) - lift)
            }
        }
    }
}

/// 質問の欄と「直前の話に答える」。端の窓と、録音中の画面の右の列で使う
struct MeetingAskBox: View {
    var asking: MeetingWindowAnswers.Asking
    /// 狭い所では、「直前の話に答える」を欄の下に置く
    var isNarrow: Bool
    @ObservedObject private var desk: CueDesk
    /// 打った質問が受け取られた
    var sent: @MainActor (String) -> Void
    /// 最後に質問を送った時刻
    @State private var sentAt: ContinuousClock.Instant?

    init(asking: MeetingWindowAnswers.Asking, isNarrow: Bool = false, sent: @escaping @MainActor (String) -> Void = { _ in }) {
        (self.asking, self.isNarrow, self.sent, desk) = (asking, isNarrow, sent, asking.desk)
    }

    var body: some View {
        let isBlank = desk.question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                field
                // 打ち始めたら、欄に場所を譲る
                if !isNarrow, isBlank {
                    answerNow.buttonStyle(EdgeButtonStyle(kind: .field)).fixedSize()
                        .edgePlays(.sending, 0.55, onAppear: sentAt.map { .now - $0 < .seconds(0.2) } ?? false) { EdgeLook(opacity: EdgeReveal.fade($0, after: 0.3)) }
                        .transition(.identity)
                }
            }
            .animation(nil, value: isBlank)
            if isNarrow { answerNow.buttonStyle(EdgeButtonStyle(kind: .outline)) }
            if let note = asking.note {
                Text(note).font(.ui(12)).foregroundStyle(Palette.textSecondary).fixedSize(horizontal: false, vertical: true).padding(.horizontal, 6).padding(.bottom, 2)
            }
        }
    }

    private var field: some View {
        EdgeTextField(placeholder: t("会議について質問", "Ask about this meeting"), sendTitle: t("質問を送る", "Send the question"), text: $desk.question,
                      canSend: asking.problem == nil) { question in
            guard asking.problem == nil, asking.ask(question) else { return false }
            sentAt = .now
            sent(question)
            return true
        }
    }

    private var answerNow: some View {
        Button {
            // 送ると、送るボタンのあった所にこのボタンが出る。続けて 2 回押しても、別の質問を送らない
            guard sentAt.map({ .now - $0 > .seconds(max(0.6, NSEvent.doubleClickInterval)) }) ?? true else { return }
            // 打った直後、送るボタンに替わる前に押された 1 回も、別の質問にしない
            guard isNarrow || desk.question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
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

/// 窓のいちばん上。「止める」と時間は、つまみから遠い側に置く。押すと、同じ行で確かめる
struct MeetingWindowHeader: View {
    @ObservedObject var model: MeetingWindowModel
    var isSending = false
    /// 質問に答える機能がオンか
    var canAsk = false
    @EnvironmentObject private var dock: EdgeDock.State
    @AccessibilityFocusState private var keepFocused: Bool

    /// つまみのある向き。右が 1
    private var dir: Double { dock.side == .right ? 1 : -1 }

    /// ふだんの行と確認の行を重ねておき、入れ替える。押せるのは、いつも片方だけ
    var body: some View {
        let confirming = model.isConfirming
        ZStack {
            row { far } near: { near }
                .edgeConfirms(confirming) { [dir] in EdgeReveal.header($0, dir: dir) }
                .allowsHitTesting(!confirming)
                .accessibilityHidden(confirming)
            row { question } near: { choices }
                .allowsHitTesting(confirming)
                // 見えない「止める」を、キーボードでも押させない
                .disabled(!confirming)
                .accessibilityHidden(!confirming)
        }
        .padding(.horizontal, EdgeWindowMetrics.inset)
        .frame(height: 44)
        .onChange(of: model.isConfirming, initial: true) { _, confirming in if confirming { keepFocused = true } }
    }

    private func row(@ViewBuilder far: () -> some View, @ViewBuilder near: () -> some View) -> some View {
        HStack(spacing: 4) {
            if dock.side == .right {
                far()
                Spacer(minLength: 0)
                near()
            } else {
                near()
                Spacer(minLength: 0)
                far()
            }
        }
    }

    /// 1 回目に押した所には、ボタンを置かない。続けて 2 回押しても止まらない
    private var question: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(t("記録を止めますか？", "Stop recording?")).font(.ui(13, .semibold)).foregroundStyle(Palette.text).frame(height: 17)
            Text(t("止めると、続きは録れません", "You can’t resume it")).font(.ui(11.5)).foregroundStyle(Palette.textSecondary).frame(height: 15)
        }
        .fixedSize()
        .padding(.horizontal, 6)
        .accessibilityElement(children: .combine)
        .edgeConfirms(model.isConfirming) { [dir] in EdgeReveal.confirmText($0, dir: dir) }
    }

    @ViewBuilder
    private var far: some View {
        if dock.side == .left { elapsed }
        Button { model.isConfirming = true } label: {
            HStack(spacing: 7) {
                RoundedRectangle(cornerRadius: 2, style: .continuous).frame(width: 9, height: 9)
                Text(t("止める", "Stop"))
            }
        }
        .buttonStyle(EdgeButtonStyle())
        .accessibilityLabel(t("記録を止める", "Stop recording"))
        .fixedSize()
        if dock.side == .right { elapsed }
    }

    @ViewBuilder
    private var choices: some View {
        if dock.side == .left { yes }
        // はじめに選ばれているのは、続けるほう
        Button(t("続ける", "Keep recording")) { model.isConfirming = false }
            .buttonStyle(EdgeButtonStyle(kind: .primary))
            .keyboardShortcut(model.isConfirming ? .defaultAction : nil)
            .accessibilityFocused($keepFocused)
            .accessibilityHint(t("録音を止めずに続けます", "The recording won’t stop"))
            .fixedSize()
            .edgeConfirms(model.isConfirming) { [dir] in EdgeReveal.confirmButton($0, 0, dir: dir) }
        if dock.side == .right { yes }
    }

    @ViewBuilder
    private var near: some View {
        // つまみに近いほうから、ページ・固定の順
        if dock.side == .left { page }
        EdgeIconButton(symbol: dock.isPinned ? "pin.fill" : "pin", help: t("開いたままにする", "Keep open"), isOn: dock.isPinned) { model.actions.pin(!dock.isPinned) }
        if dock.side == .right { page }
    }

    @ViewBuilder
    private var elapsed: some View {
        if let start = model.start {
            // 入らないときは、送っていることを、乗せたときの説明だけで伝える
            ViewThatFits(in: .horizontal) {
                if isSending { time(start, showsSending: true) }
                time(start, showsSending: false)
            }
            .font(.ui(12.5))
            .foregroundStyle(Palette.textSecondary)
            // 英語の「Sending speech」まで 360 に入れるため、空きの側には余白を足さない
            .padding(dock.side == .right ? .leading : .trailing, 4)
            // 空きより先に場所を取る
            .layoutPriority(1)
            .help(isSending ? sending : t("録音しています。", "Recording. ") + idle)
            // 経過時間は、つまみの値として読み上げる
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(isSending ? t("録音中。発言を送信中", "Recording. Sending speech") : t("録音中。", "Recording. ") + idle)
            .accessibilityHint(isSending ? sending : "")
        }
    }

    // どちらの文でも、書き起こしにクラウドを選んでいるときは、音を送っていることを書く
    private var sending: String {
        t("相手の発言の文字を OpenAI に送って、質問に答えています。", "What the other side says is sent to OpenAI as text to answer questions. ") + audio
    }

    private var idle: String {
        (canAsk ? t("会議の文字は、答えを頼んだときに OpenAI に送ります。", "Meeting text is sent to OpenAI when you ask for an answer. ")
            : t("質問に答える機能はオフです。", "Answering questions is off. ")) + audio
    }

    private var audio: String {
        model.audioDestination.map { t("音は、書き起こしのために \($0) に送ります。", "Audio is sent to \($0) for transcription.") } ?? t("音は送りません。", "Audio is never sent.")
    }

    private func time(_ start: Date, showsSending: Bool) -> some View {
        HStack(spacing: 9) {
            HStack(spacing: 4) {
                Text(t("録音中", "Recording"))
                ElapsedTime(start: start)
            }
            if showsSending { Text(t("発言を送信中", "Sending speech")) }
        }
        .fixedSize()
    }

    private var yes: some View {
        Button(t("止める", "Stop")) {
            model.isConfirming = false
            model.actions.stop()
        }
        .buttonStyle(EdgeButtonStyle(kind: .outline))
        .accessibilityHint(t("録音を止めて、残りを書き起こします", "Stops recording and transcribes the rest"))
        .fixedSize()
        .edgeConfirms(model.isConfirming) { [dir] in EdgeReveal.confirmButton($0, 1, dir: dir) }
    }

    private var page: some View {
        EdgeIconButton(symbol: "arrow.up.forward.app", help: t("議事録の画面を開く", "Open the meeting")) { model.actions.open() }
    }
}

/// 窓を開いている間だけ、書き起こしを読んで並べる
private struct MeetingWindowTranscript: View {
    var id: UUID
    @ObservedObject var store: MeetingStore
    var drafts: MeetingDrafts
    @StateObject private var document: MeetingDocument

    init(id: UUID, store: MeetingStore, drafts: MeetingDrafts) {
        self.id = id
        self.store = store
        self.drafts = drafts
        _document = StateObject(wrappedValue: MeetingDocument(id, store: store))
    }

    var body: some View {
        LiveTranscriptView(document: document, drafts: drafts, missed: store.meeting(id)?.missed ?? [])
            .environment(\.isCompactTranscript, true)
    }
}
