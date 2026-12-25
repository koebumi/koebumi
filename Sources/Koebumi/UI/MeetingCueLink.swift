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
/// どの答えを、いつ替えるかは CueGlance が決め、答えだけの窓をいつ閉じるかは窓が決める。窓には、CueGlance の残り時間を渡す
@MainActor
final class MeetingCueLink {
    private let cues: MeetingCues
    let glance: CueGlance
    private weak var answers: MeetingWindowAnswers?
    private let openPage: @MainActor () -> Void
    /// 最後に出した答え。turn は CueGlance のもの
    private var last: (turn: Int, answer: CueAnswer?, isComplete: Bool)?
    private var cancellables: Set<AnyCancellable> = []

    init(_ cues: MeetingCues, to answers: MeetingWindowAnswers, now: @escaping () -> ContinuousClock.Instant = { .now }, openPage: @escaping @MainActor () -> Void) {
        (self.cues, self.answers, self.openPage) = (cues, answers, openPage)
        glance = CueGlance(cues, now: now)
        answers.$isPointerInside.removeDuplicates().sink { [glance] in if glance.isHovering != $0 { glance.isHovering = $0 } }.store(in: &cancellables)
        cues.desk.$listed.sink { [glance] in glance.listed = $0 }.store(in: &cancellables)
        answers.$canShow.sink { [weak self, glance] in
            glance.canShow = $0
            // 出せるようになったら、読み終わっていない答えを、残りの秒数だけ出し直す
            if $0 { self?.last = nil }
        }.store(in: &cancellables)
        // 知らせは変わる直前に届くので、次の回で読む
        cues.objectWillChange.merge(with: glance.objectWillChange, cues.settings.objectWillChange, answers.$canShow.map { _ in () }).receive(on: DispatchQueue.main)
            .sink { [weak self] in MainActor.assumeIsolated { self?.update() } }.store(in: &cancellables)
        update()
    }

    private func update() {
        // 録音を止めた後は、窓が消えていく間、中身をそのまま見せる。前の会議の答えは、次の会議が始まるときに CueGlance から消える
        guard let answers, cues.isActive || glance.shown == nil else { return }
        guard cues.isOn, cues.isActive else {
            if cues.isActive { (answers.asking, answers.notice) = (nil, nil) }
            if answers.answer != nil { answers.clear() }
            last = nil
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

    private func show(in answers: MeetingWindowAnswers) {
        guard let cue = glance.shown else {
            if answers.answer != nil { answers.clear() }
            last = nil
            return
        }
        let opens = cues.settings.settings.meetingCueGlance
        let isNew = glance.turn != last?.turn
        guard isNew || cue.answer != last?.answer || cue.isComplete != last?.isComplete else {
            // 出している間に、設定で消した
            if !opens { answers.lower() }
            return
        }
        last = (glance.turn, cue.answer, cue.isComplete)
        let seconds = max(EdgeHover.peekLeast, glance.remaining)
        // 右の列か窓で読み終わった答えは、開いた窓でだけ見せる
        let isUnread = isNew && opens && glance.remaining > 0
        // CueGlanceView は自分で中身を替える。入れ直すと、答えの続きが届くたびに窓全体を描き直す
        if answers.answer == nil { answers.show(CueGlanceView(glance: glance), opens: isUnread, for: seconds) } else { answers.renew(opens: isUnread, for: seconds) }
    }
}
