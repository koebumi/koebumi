import Combine
import SwiftUI

extension MeetingWindowAnswers.Asking {
    @MainActor
    init(_ cues: MeetingCues, note: String? = nil) {
        self.init(desk: cues.desk, problem: cues.canAsk ? nil : cues.askingProblem ?? cues.status, note: note, canAnswerNow: cues.hasTalk && !cues.isCatchingUp, isCatchingUp: cues.isCatchingUp,
                  ask: { [weak cues] question in
                      guard let cues, cues.canAsk else { return false }
                      cues.ask(question)
                      return true
                  }, answerNow: { [weak cues] in cues?.answerNow() })
    }

    /// 見た目が同じか
    func looks(like other: Self) -> Bool {
        (problem, note, canAnswerNow, isCatchingUp) == (other.problem, other.note, other.canAnswerNow, other.isCatchingUp)
    }
}

extension MeetingCues {
    /// 答えを待っている質問。新しい順。書き始めた答えは含まない
    var pending: [MeetingCue] { isOn && isActive ? shown.filter { $0.state != .finished && $0.answer == nil } : [] }
    /// 自分で頼んで、答えを待っている質問
    var asking: MeetingWindowAnswers.Waiting? {
        guard isOn, isActive else { return nil }
        if isCatchingUp { return .init(text: t("直前の話を聞き取っています", "Catching the last remark")) }
        return pending.first { !$0.isAutomatic }.map { .init(question: $0.question, text: $0.progress) }
    }

    /// 会議の文字を送っているか。自動で答えていない間（対面の会議など）も、頼まれた質問を送っている間は含む
    var isSending: Bool { isAutomatic && preparation == .ready && hearingProblem == nil || isActive && cues.contains { $0.state == .running } }
    /// 端の窓の答えの場所に、案内を出すか
    var hasEdgeNotice: Bool { needsAttention || isOn && askingProblem != nil }
}

/// 質問に答える部品（MeetingCues）を、端の窓（MeetingWindowAnswers）につなぐ。
/// 読む時間は CueGlance だけが数える。窓には、何かが変わるたびに、残り時間を渡し直す
@MainActor
final class MeetingCueLink {
    private let cues: MeetingCues
    let glance: CueGlance
    private weak var answers: MeetingWindowAnswers?
    private let openPage: @MainActor () -> Void
    private var cancellables: Set<AnyCancellable> = []
    private var face = CueFace()
    /// 前に見たときの、答えを待っている質問と、届いた答えの数
    private var pending: Set<Int> = [], arrivals = 0
    private var isThinking = false, isCatchingUp = false
    /// 「資料にありません」を消す
    private var fading: Task<Void, Never>?

    init(_ cues: MeetingCues, to answers: MeetingWindowAnswers, now: @escaping () -> ContinuousClock.Instant = { .now }, openPage: @escaping @MainActor () -> Void) {
        (self.cues, self.answers, self.openPage) = (cues, answers, openPage)
        glance = CueGlance(cues, now: now)
        glance.isCovered = true
        answers.actions = .init(look: { [weak self] in self?.look() }, talk: { [weak self] in self?.talk() }, next: { [weak self] in self?.next() },
                                previous: { [weak self] in self?.previous() }, readBack: { [weak self] in self?.face.isReadingBack = $0 })
        answers.$isPointerInside.removeDuplicates().sink { [weak self] inside in
            guard let self else { return }
            // 窓の中身は、つまみに載せたときに作る。その前に、古い答えを下げる
            if inside { age() }
            if glance.isHovering != inside { glance.isHovering = inside }
        }
        .store(in: &cancellables)
        cues.desk.$listed.sink { [glance] in glance.listed = $0 }.store(in: &cancellables)
        answers.$window.sink { [weak self] in self?.open($0) }.store(in: &cancellables)
        // 知らせは変わる直前に届くので、次の回で読む
        cues.objectWillChange.merge(with: glance.objectWillChange, cues.settings.objectWillChange, answers.$window.map { _ in () }).receive(on: DispatchQueue.main)
            .sink { [weak self] in MainActor.assumeIsolated { self?.update() } }.store(in: &cancellables)
        update()
    }

    func update() {
        think()
        // 録音を止めた後は、窓が消えていく間、中身をそのまま見せる。前の会議の答えは、次の会議が始まるときに CueGlance から消える
        guard let answers, cues.isActive || glance.shown == nil else { return }
        guard cues.isOn, cues.isActive else {
            if cues.isActive { (answers.asking, answers.notice, answers.waiting, answers.isSending, answers.questions) = (nil, nil, nil, false, []) }
            if answers.answer != nil { answers.clear() }
            // オンに戻したときに、前の答えをまた出さない
            if glance.shown != nil { glance.dismiss() }
            face.talk()
            return showFace()
        }
        let asking = MeetingWindowAnswers.Asking(cues)
        if answers.asking.map({ !$0.looks(like: asking) }) ?? true { answers.asking = asking }
        // CueNotices は自分で中身を替えるので、出すか出さないかが変わるときだけ渡す
        if (answers.notice != nil) != cues.hasEdgeNotice {
            answers.notice = cues.hasEdgeNotice ? AnyView(CueNotices(cues: cues, materials: cues.materials, openPage: openPage).environmentObject(Navigation.shared)) : nil
        }
        let waiting = cues.asking
        if answers.waiting != waiting { answers.waiting = waiting }
        let questions = cues.pending.map { $0.question.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        if answers.questions != questions { answers.questions = questions }
        if answers.isSending != cues.isSending { answers.isSending = cues.isSending }
        show(in: answers)
        showFace()
    }

    /// 頼んだか、答えが届いたかを面に伝える。答えを考えているかは、つまみの光にも伝える。質問かを確かめているだけの間は、光らせない（相づちのたびに光る）
    private func think() {
        let waiting = cues.pending, ids = Set(waiting.map(\.id)), catches = cues.isOn && cues.isActive && cues.isCatchingUp
        if catches && !isCatchingUp || waiting.contains(where: { !$0.isAutomatic && !pending.contains($0.id) }) { face.ask() }
        if glance.arrivals != arrivals { face.arrive() }
        let on = !ids.isEmpty || catches
        let arrived = cues.shown.contains { pending.contains($0.id) && $0.answer != nil && $0.outcome.error == nil }
        (pending, isCatchingUp, arrivals) = (ids, catches, glance.arrivals)
        guard on != isThinking || arrived else { return }
        isThinking = on
        answers?.think(on, arrived)
    }

    private func show(in answers: MeetingWindowAnswers) {
        guard glance.shown != nil else {
            if answers.answer != nil { answers.clear() }
            return
        }
        // CueGlanceView は自分で中身を替える。入れ直すと、答えの続きが届くたびに窓全体を描き直す
        if answers.answer == nil { answers.answer = AnyView(CueGlanceView(glance: glance) { [weak self] in self?.close() }) }
        if !cues.settings.settings.meetingCueGlance {
            answers.lower()
        } else if glance.remaining > 0 {
            // 答えだけの窓が先に閉じて、わずかな残りをまた出すことがないように、少し長くする。開いた窓が閉じるときは、残っている分だけを出す
            answers.peek(glance.window == .open ? glance.remaining : max(EdgeHover.peekLeast, glance.remaining + 0.1))
        }
    }

    // MARK: 面

    private func showFace() {
        guard let answers else { return }
        face.settle(hasAnswer: glance.shown != nil, isAsking: cues.asking != nil)
        let isCovered = face.face != .answer
        if glance.isCovered != isCovered { glance.isCovered = isCovered }
        if answers.face != face.face { answers.face = face.face }
        let isOn = cues.isOn && cues.isActive, left = glance.missingLeft
        let status = isOn ? CueFace.status(face.face, hasAnswer: glance.shown != nil, hasNext: glance.hasNext, isThinking: isThinking, isMissing: left > 0,
                                           isPreparing: cues.preparation != .ready && !cues.preparation.isBlocked) : nil
        if answers.status != status { answers.status = status }
        let hasPrevious = isOn && glance.previous != nil
        if answers.hasPrevious != hasPrevious { answers.hasPrevious = hasPrevious }
        fading?.cancel()
        guard status == .missing else { return }
        fading = Task { [weak self] in
            if (try? await Task.sleep(for: .seconds(left + 0.05))) != nil { self?.showFace() }
        }
    }

    /// 窓に出るものが変わる。新しい中身で並ぶ前に、面を決める
    private func open(_ window: EdgeHover.Stage) {
        let isPeeking = glance.window == .peek
        if window == .open, !isPeeking { age() }
        glance.window = window
        // 答えだけの窓から開いたら、読んでいる答えのまま開く
        if window == .open, isPeeking, glance.shown != nil { face.look() }
        showFace()
    }

    private func age() {
        glance.age()
        if glance.shown == nil { showFace() }
    }

    // MARK: 利用者が選ぶ。次の描画までに面を替える

    private func look() {
        guard glance.shown != nil else { return }
        face.look()
        // 隠した答えを先に読み直せるようにする。覆いを外すと、待っている答えに替えるかを判定する。
        glance.look()
        glance.isCovered = false
        update()
    }

    private func talk() {
        if face.face == .answer {
            glance.isCovered = true
            glance.putAway()
            answers?.lower()
        }
        face.talk()
        update()
    }

    private func next() {
        glance.showNext()
        update()
    }

    private func close() {
        glance.close()
        update()
    }

    private func previous() {
        glance.showPrevious()
        if glance.shown != nil { face.look() }
        update()
    }
}
