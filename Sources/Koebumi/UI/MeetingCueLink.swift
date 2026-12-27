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

    /// 会議の文字を送っているか。自動で答えていない間（対面の会議など）も、頼まれた質問を送っている間は含む
    var isSending: Bool { isAutomatic && preparation == .ready && hearingProblem == nil || isActive && cues.contains { $0.state == .running } }

    /// 端の窓の上に出す、質問を送れない理由。1 件ごとの失敗は、会話の中の質問の下に出す
    func edgeNotice(open: @escaping @MainActor () -> Void) -> MeetingWindowAnswers.Notice? {
        typealias Notice = MeetingWindowAnswers.Notice
        guard isOn else { return nil }
        let page = Notice.Choice(title: t("議事録の画面を開く", "Open the meeting"), action: open), again = Notice.Choice(title: t("もう一度", "Try again")) { [weak self] in self?.resume() }
        if preparation == .noMaterials { return Notice(text: CueMaterialStore.needed, choices: materials.items.isEmpty ? [page] : [page, again]) }
        if case .blocked(let reason) = preparation { return Notice(text: reason, choices: [page, again]) }
        if let pause {
            let link = pause.link.map { link in Notice.Choice(title: t("OpenAI のページを開く", "Open OpenAI")) { NSWorkspace.shared.open(link) } }
            let more = pause.isSpending ? Notice.Choice(title: t("続ける", "Continue")) { [weak self] in self?.keepSpending() } : nil
            return Notice(text: pause.reason, choices: [link, more, pause.canResume ? again : nil].compactMap { $0 })
        }
        if let hearingProblem {
            return Notice(text: t("発言を聞き取れないので、自動では答えられません。", "Can’t hear what’s said, so nothing is answered automatically. ") + hearingProblem, choices: [page])
        }
        return askingProblem.map { Notice(text: $0) }
    }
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
    /// 前に見たときの、答えを待っている質問
    private var pending: Set<Int> = []
    private var isThinking = false

    init(_ cues: MeetingCues, to answers: MeetingWindowAnswers, now: @escaping () -> ContinuousClock.Instant = { .now }, openPage: @escaping @MainActor () -> Void) {
        (self.cues, self.answers, self.openPage) = (cues, answers, openPage)
        glance = CueGlance(cues, now: now)
        answers.actions = .init(retry: { [weak self] in self?.retry($0) }, cover: { [glance] in glance.isCovered = $0 })
        answers.$isHeld.removeDuplicates().sink { [glance] in glance.isHovering = $0 }.store(in: &cancellables)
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
            if cues.isActive {
                (answers.asking, answers.notice, answers.isSending, answers.isPreparing) = (nil, nil, false, false)
                answers.show([], unchecked: nil)
            }
            if answers.answer != nil { answers.clear() }
            // オンに戻したときに、前の答えをまた出さない
            if glance.shown != nil { glance.dismiss() }
            follow(answers)
            return
        }
        let asking = MeetingWindowAnswers.Asking(cues)
        if answers.asking.map({ !$0.looks(like: asking) }) ?? true { answers.asking = asking }
        let notice = cues.edgeNotice(open: openPage)
        if answers.notice != notice { answers.notice = notice }
        if answers.isSending != cues.isSending { answers.isSending = cues.isSending }
        let isPreparing = cues.preparation == .reading
        if answers.isPreparing != isPreparing { answers.isPreparing = isPreparing }
        answers.show(cues.cues.filter { $0.isShown || $0.id == cues.failure?.cue }, unchecked: cues.failure)
        show(in: answers)
    }

    /// 答えを考えているかを、つまみの光に伝える。質問かを確かめているだけの間は、光らせない（相づちのたびに光る）
    private func think() {
        let ids = Set(cues.pending.map(\.id)), on = !ids.isEmpty || cues.isOn && cues.isActive && cues.isCatchingUp
        let arrived = cues.shown.contains { pending.contains($0.id) && $0.answer != nil && $0.outcome.error == nil }
        pending = ids
        guard on != isThinking || arrived else { return }
        isThinking = on
        answers?.think(on, arrived)
    }

    private func follow(_ answers: MeetingWindowAnswers) {
        if answers.reading != glance.reading { answers.reading = glance.reading }
        if answers.hasNext != glance.hasNext { answers.hasNext = glance.hasNext }
    }

    private func show(in answers: MeetingWindowAnswers) {
        follow(answers)
        guard let shown = glance.shown else {
            if answers.answer != nil { answers.clear() }
            return
        }
        // 札は自分で中身を替えるので、答えが替わるときだけ渡す
        if answers.answer?.id != shown.id, let card = answers.cards[shown.id] { answers.answer = card }
        if !cues.settings.settings.meetingCueGlance {
            answers.lower()
        } else if glance.remaining > 0 {
            // 答えだけの窓が先に閉じて、わずかな残りをまた出すことがないように、少し長くする。開いた窓が閉じるときは、残っている分だけを出す
            answers.peek(glance.window == .open ? glance.remaining : max(EdgeHover.peekLeast, glance.remaining + 0.1))
        }
    }

    /// 窓に出るものが変わる。新しい中身で並ぶ前に、読んでいる答えを決める
    private func open(_ window: EdgeHover.Stage) {
        if window != .open { glance.isCovered = false }
        glance.window = window
        if let answers, answers.reading != glance.reading { answers.reading = glance.reading }
    }

    private func retry(_ id: Int) {
        cues.retry(id)
        update()
    }
}
