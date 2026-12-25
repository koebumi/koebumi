import AppKit
import Combine
import SwiftUI

/// 会議の録音中に、画面の端に出すつまみと、そこから開く窓。つまみには、録音していることと経過時間だけを出す（ボタンを置かない）。
/// 窓には、書き起こし・最新の答え・質問の欄を出す。答えと質問は、答える部品が answers に渡したときだけ出す。
/// 自分で止めていないのに録音が止まったときは、窓を開いて理由を残す
@MainActor
final class MeetingIndicatorController {
    /// 質問に答える部品が、答えと質問の欄を渡す口
    let answers = MeetingWindowAnswers()
    let dock: EdgeDock
    private let controller: MeetingController
    private let navigation: Navigation
    private let model: MeetingWindowModel
    /// 止まった理由を、まだ読んでいない
    private var hasNotice = false
    /// 議事録の画面（一覧か、どれかの会議）が前にあるか
    private let isPageInFront: @MainActor () -> Bool
    private var cancellables: Set<AnyCancellable> = []

    /// stop を渡すと、窓の「止める」で録音の代わりにそれを呼ぶ（見本用）
    init(controller: MeetingController, settings: SettingsStore, navigation: Navigation, store: @escaping @MainActor () -> MeetingStore = { .shared },
         dock: EdgeDock? = nil, isPageInFront: @escaping @MainActor () -> Bool,
         stop: (@MainActor () -> Void)? = nil, open: @escaping @MainActor () -> Void) {
        let dock = dock ?? EdgeDock(.remembering("MeetingEdgePosition"))
        self.controller = controller
        self.navigation = navigation
        self.dock = dock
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
        answers.peek = { [weak dock] in dock?.setPeeking($0) }
        // 窓を開くと、答えの場所にもポインタが載る。答えだけを出している間も同じ
        dock.state.$isPointerInWindow.removeDuplicates().sink { [answers] in answers.isPointerInside = $0 }.store(in: &cancellables)
        controller.$startedAt.compactMap { $0 }.sink { [model] in model.start = $0 }.store(in: &cancellables)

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
        guard shouldShow else { return dock.hide() }
        if !hasNotice, model.reason != nil { model.reason = nil }
        dock.show()
        if dock.hover.isHeld != hasNotice { dock.setHeld(hasNotice) }
    }
}

/// 質問に答える部品が、会議の窓に渡すもの。何も渡さなければ、答えの場所も質問の欄も出さない
@MainActor
final class MeetingWindowAnswers: ObservableObject {
    /// 質問の欄と「今の話から」のボタン
    struct Asking {
        /// 今は送れない理由。欄の下に出し、Enter を押しても送らない
        var problem: String?
        /// 「今の話から」を押せるか
        var canAnswerNow = true
        /// 打った文を渡す。受け取ったら true を返す。false なら、打った文を欄に残す
        var ask: @MainActor (String) -> Bool
        var answerNow: @MainActor () -> Void
    }

    /// 最新の答え。nil なら、場所ごと出さない
    @Published private(set) var answer: AnyView?
    /// nil なら、質問の欄を出さない
    @Published var asking: Asking?
    /// 答えを出している窓に、ポインタが載っているか。載っている間は、答えを替えない
    @Published fileprivate(set) var isPointerInside = false
    fileprivate var peek: @MainActor (Bool) -> Void = { _ in }

    /// 最新の答えを出す。閉じていれば、答えだけの窓を開く。中身だけが変わるとき（続きが届いたなど）は、opens を false にする
    func show(_ answer: some View, opens: Bool = true) {
        self.answer = AnyView(answer)
        if opens { peek(true) }
    }

    /// 答えだけの窓を閉じる。答えは、開いた窓には残る
    func lower() { peek(false) }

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
    /// 打ちかけの質問。窓を閉じても残す
    @Published var question = ""
    /// 最後に録音を始めた時刻。消える間も、止める前の時間を出しておく
    @Published var start: Date?
    var actions = Actions()

    func stop(because reason: String) {
        self.reason = reason
        stoppedAfter = start.map { Date().timeIntervalSince($0) }
        isConfirming = false
    }
}

// MARK: - つまみ

/// つまみの中身。点と経過時間だけ
struct MeetingTabContent: View {
    @ObservedObject var controller: MeetingController
    @ObservedObject var model: MeetingWindowModel

    var body: some View {
        let start = controller.startedAt ?? model.start ?? Date()
        VStack(spacing: 6) {
            // 直してほしいことがあるときは、点を「!」に替える
            Group {
                if model.reason != nil || !controller.warnings.isEmpty {
                    SymbolBadge(symbol: "exclamationmark", size: 14)
                } else {
                    StatusDot(color: Palette.text, pulsing: false).background(PulseRing())
                }
            }
            .frame(width: 14, height: 14)
            Group {
                if model.reason != nil {
                    if let time = model.stoppedAfter { Text(playbackTime(time)).monospacedDigit() }
                } else {
                    ElapsedTime(start: start)
                }
            }
            .font(.ui(10.5, .semibold))
            .foregroundStyle(Palette.text)
            .fixedSize()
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

/// 録音中の点から広がる輪。つまみは会議の間ずっと出ているので、毎フレーム描き直す SwiftUI の繰り返しを使わず、Core Animation に任せる
/// （閉じている間の CPU は、SwiftUI の繰り返しでは 1 コアの 2〜3% だった）
private struct PulseRing: NSViewRepresentable {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeNSView(context: Context) -> Ring { Ring() }
    func updateNSView(_ ring: Ring, context: Context) { ring.isMoving = !reduceMotion }

    final class Ring: NSView {
        private let ring = CALayer()
        var isMoving = false { didSet { if isMoving != oldValue { restart() } } }

        init() {
            super.init(frame: .zero)
            wantsLayer = true
            ring.opacity = 0
            layer?.addSublayer(ring)
        }

        @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

        override func layout() {
            super.layout()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            ring.frame = bounds
            ring.cornerRadius = bounds.width / 2
            CATransaction.commit()
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            tint()
            restart()
        }

        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            tint()
        }

        private func tint() {
            effectiveAppearance.performAsCurrentDrawingAppearance { ring.backgroundColor = NSColor(Palette.text).cgColor }
        }

        private func restart() {
            ring.removeAllAnimations()
            guard isMoving, window != nil else { return }
            let scale = CABasicAnimation(keyPath: "transform.scale"), fade = CABasicAnimation(keyPath: "opacity"), group = CAAnimationGroup()
            (scale.fromValue, scale.toValue) = (1, 2.6)
            (fade.fromValue, fade.toValue) = (0.35, 0)
            group.animations = [scale, fade]
            group.duration = 1.2
            group.timingFunction = CAMediaTimingFunction(name: .easeOut)
            group.repeatCount = .infinity
            group.isRemovedOnCompletion = false
            ring.add(group, forKey: "pulse")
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

    static let transcriptHeight: CGFloat = 190

    var body: some View {
        Group {
            if let reason = model.reason {
                stopped(reason)
            } else if dock.shown == .peek {
                if let answer = answers.answer { CappedHeight(limit: 240) { answer.padding(.horizontal, 15).padding(.vertical, 12) } }
            } else {
                recording
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(t("会議の書き起こし", "Meeting transcript"))
        // 窓から離れるか Esc で、止めるのをやめる
        .onChange(of: dock.isPointerInWindow) { _, inside in if !inside { model.isConfirming = false } }
        .onReceive(dock.escaped) { model.isConfirming = false }
        .onChange(of: model.isConfirming, initial: true) { _, confirming in model.actions.watchEscape(confirming) }
        .onDisappear { model.isConfirming = false }
    }

    private var recording: some View {
        VStack(alignment: .leading, spacing: 0) {
            MeetingWindowHeader(model: model)
            if !controller.warnings.isEmpty {
                CappedHeight(limit: 140) {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(Array(controller.warnings.enumerated()), id: \.offset) { _, warning in message(warning.message) }
                    }
                    .padding(.horizontal, 15)
                    .padding(.top, 2)
                    .padding(.bottom, 8)
                }
            }
            Group {
                if let id = controller.meetingID {
                    MeetingWindowTranscript(id: id, store: store(), drafts: controller.drafts).id(id)
                } else {
                    // 止めた後の、消えていく間
                    Color.clear
                }
            }
            // 警告が長いときも、小さい画面に収める
            .frame(height: controller.warnings.isEmpty ? Self.transcriptHeight : 130)
            // 文が増えても動かないように、書き起こしの外に置く
            if let answer = answers.answer {
                CappedHeight(limit: 200) { answer.padding(.horizontal, 12).padding(.vertical, 10) }
                    .background(RoundedRectangle(cornerRadius: 11, style: .continuous).fill(Palette.card))
                    .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
                    .padding(.horizontal, 9)
                    .padding(.top, 2)
                    .padding(.bottom, answers.asking == nil ? 9 : 0)
            }
            if let asking = answers.asking { ask(asking) }
        }
    }

    private func ask(_ asking: MeetingWindowAnswers.Asking) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                EdgeTextField(placeholder: t("質問を打つ", "Type a question"), text: $model.question) { asking.problem == nil && asking.ask($0) }
                Button(t("今の話から", "From this talk"), action: asking.answerNow)
                    .buttonStyle(.aside)
                    .disabled(asking.problem != nil || !asking.canAnswerNow)
                    .help(t("相手の直前の話に答えます", "Answers the last thing said"))
                    .fixedSize()
            }
            if let problem = asking.problem {
                Text(problem).font(.ui(12)).foregroundStyle(Palette.textSecondary).fixedSize(horizontal: false, vertical: true).padding(.horizontal, 2)
            }
        }
        .padding(9)
    }

    private func message(_ text: String) -> some View {
        HStack(alignment: .top, spacing: 9) {
            SymbolBadge(symbol: "exclamationmark", size: 15)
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
                message(reason).padding(.top, 5)
                IconButton(symbol: "xmark", help: t("閉じる", "Close")) { model.actions.dismiss() }
            }
            Button(t("議事録の画面を開く", "Open the meeting")) { model.actions.open() }
                .buttonStyle(.aside(compact: true))
                .padding(.leading, 24)
        }
        .padding(.leading, 14)
        .padding(.trailing, 8)
        .padding(.top, 8)
        .padding(.bottom, 14)
    }
}

/// 窓のいちばん上。「記録を止める」は、つまみから遠い側に置く。押すと、同じ行で確かめる
struct MeetingWindowHeader: View {
    @ObservedObject var model: MeetingWindowModel
    @EnvironmentObject private var dock: EdgeDock.State
    @AccessibilityFocusState private var keepFocused: Bool

    var body: some View {
        HStack(spacing: 6) {
            if dock.side == .right {
                far
                Spacer(minLength: 0)
                near
            } else {
                near
                Spacer(minLength: 0)
                far
            }
        }
        .padding(.horizontal, 9)
        .frame(height: 44)
        .onChange(of: model.isConfirming, initial: true) { _, confirming in if confirming { keepFocused = true } }
    }

    /// 1 回目に押した所には、ボタンを置かない。続けて 2 回押しても止まらない
    @ViewBuilder
    private var far: some View {
        if model.isConfirming {
            Text(t("記録を止めますか？", "Stop recording?"))
                .font(.ui(12.5, .medium))
                .foregroundStyle(Palette.text)
                .fixedSize()
                .padding(.horizontal, 7)
        } else {
            Button { model.isConfirming = true } label: { Label(t("記録を止める", "Stop recording"), systemImage: "stop.fill") }
                .buttonStyle(.aside(.ghost, compact: true))
                .fixedSize()
        }
    }

    @ViewBuilder
    private var near: some View {
        if model.isConfirming {
            if dock.side == .left { yes }
            // はじめに選ばれているのは、続けるほう
            Button(t("続ける", "Keep recording")) { model.isConfirming = false }
                .buttonStyle(.aside(.primary, compact: true))
                .keyboardShortcut(.defaultAction)
                .accessibilityFocused($keepFocused)
                .accessibilityHint(t("録音を止めずに続けます", "The recording won’t stop"))
                .fixedSize()
            if dock.side == .right { yes }
        } else {
            if dock.side == .left { page }
            Button { model.actions.pin(!dock.isPinned) } label: {
                Image(systemName: dock.isPinned ? "pin.fill" : "pin")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(dock.isPinned ? Palette.text : Palette.textSecondary)
                    .frame(width: 26, height: 26)
                    .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(dock.isPinned ? Palette.selection : .clear))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(t("開いたままにする", "Keep open"))
            .accessibilityLabel(t("開いたままにする", "Keep open"))
            .accessibilityAddTraits(dock.isPinned ? .isSelected : [])
            if dock.side == .right { page }
        }
    }

    private var yes: some View {
        Button(t("止める", "Stop")) {
            model.isConfirming = false
            model.actions.stop()
        }
        .buttonStyle(.aside(compact: true))
        .accessibilityHint(t("録音を止めて、残りを書き起こします", "Stops recording and transcribes the rest"))
        .fixedSize()
    }

    private var page: some View {
        IconButton(symbol: "arrow.up.forward.app", help: t("議事録の画面を開く", "Open the meeting")) { model.actions.open() }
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
            .padding(.leading, 15)
            .environment(\.isCompactTranscript, true)
    }
}

/// 中身の高さで置き、limit を超えたら、その高さの中でスクロールする
private struct CappedHeight<Content: View>: View {
    var limit: CGFloat
    @ViewBuilder var content: Content

    var body: some View {
        Cap(limit: limit) {
            ScrollView { content.frame(maxWidth: .infinity, alignment: .leading) }
                .scrollIndicators(.never)
                .scrollBounceBehavior(.basedOnSize)
        }
    }

    private struct Cap: Layout {
        var limit: CGFloat

        func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
            guard let ideal = subviews.first?.sizeThatFits(ProposedViewSize(width: proposal.width, height: nil)) else { return .zero }
            return CGSize(width: proposal.width ?? ideal.width, height: min(limit, ideal.height))
        }

        func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
            subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
        }
    }
}
