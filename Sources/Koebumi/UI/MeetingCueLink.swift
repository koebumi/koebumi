import Combine
import SwiftUI

extension MeetingWindowAnswers.Asking {
    @MainActor
    init(_ cues: MeetingCues, note: String?) {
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

/// 質問に答える部品（MeetingCues）を、端の窓（MeetingWindowAnswers）につなぐ。
/// 読む時間は CueGlance だけが数える。窓には、何かが変わるたびに、残り時間を渡し直す
@MainActor
final class MeetingCueLink {
    private let cues: MeetingCues
    let glance: CueGlance
    private weak var answers: MeetingWindowAnswers?
    private let openPage: @MainActor () -> Void
    private var cancellables: Set<AnyCancellable> = []
    /// 答えを待っている質問。「直前の話に答える」で、話の途中を文にしている間は、番号がまだない
    private var pending: Set<Int> = []
    private var isThinking = false

    init(_ cues: MeetingCues, to answers: MeetingWindowAnswers, now: @escaping () -> ContinuousClock.Instant = { .now }, openPage: @escaping @MainActor () -> Void) {
        (self.cues, self.answers, self.openPage) = (cues, answers, openPage)
        glance = CueGlance(cues, now: now)
        answers.$isPointerInside.removeDuplicates().sink { [glance] in if glance.isHovering != $0 { glance.isHovering = $0 } }.store(in: &cancellables)
        cues.desk.$listed.sink { [glance] in glance.listed = $0 }.store(in: &cancellables)
        answers.$window.sink { [glance] in glance.window = $0 }.store(in: &cancellables)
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
            if cues.isActive { (answers.asking, answers.notice) = (nil, nil) }
            if answers.answer != nil { answers.clear() }
            // オンに戻したときに、前の答えをまた出さない
            if glance.shown != nil { glance.dismiss() }
            return
        }
        let asking = MeetingWindowAnswers.Asking(cues, note: cues.askingProblem ?? cues.status)
        if answers.asking.map({ !$0.looks(like: asking) }) ?? true { answers.asking = asking }
        if answers.notice == nil {
            answers.notice = AnyView(CueNotices(cues: cues, materials: cues.materials, openPage: openPage).padding(.horizontal, EdgeWindowMetrics.inset).padding(.top, EdgeWindowMetrics.inset)
                .environmentObject(Navigation.shared))
        }
        show(in: answers)
    }

    /// 答えを考えているかを、つまみの光に伝える。質問かを確かめているだけの間は、光らせない（相づちのたびに光る）
    private func think() {
        let waiting = cues.isOn && cues.isActive ? Set(cues.shown.filter { $0.state != .finished && $0.answer == nil }.map(\.id)) : []
        let on = !waiting.isEmpty || cues.isOn && cues.isActive && cues.isCatchingUp
        let arrived = cues.shown.contains { pending.contains($0.id) && $0.answer != nil && $0.outcome.error == nil }
        pending = waiting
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
        if answers.answer == nil { answers.answer = AnyView(CueGlanceView(glance: glance)) }
        if !cues.settings.settings.meetingCueGlance {
            answers.lower()
        } else if glance.remaining > 0 {
            // 答えだけの窓が先に閉じて、わずかな残りをまた出すことがないように、少し長くする。開いた窓が閉じるときは、残っている分だけを出す
            answers.peek(glance.window == .open ? glance.remaining : max(EdgeHover.peekLeast, glance.remaining + 0.1))
        }
    }
}
