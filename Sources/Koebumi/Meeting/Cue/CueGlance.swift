import Combine
import SwiftUI

/// 会議のアプリを見ている間に出す、最新の答え 1 つ。
/// 読んでいる途中で勝手に替えない。読み終わるまでの秒数（文の長さで 8〜20 秒）の間と、ポインタを載せている間は、次の答えがあることだけを知らせる。
/// 秒数は、答えが端の窓か右の列に見えている間だけ数える。開いた窓が会話を出している間は、見えていない
@MainActor
final class CueGlance: ObservableObject {
    @Published private(set) var shown: MeetingCue?
    /// まだ出していない答えがある
    @Published private(set) var hasNext = false
    /// もう見せ終わった答え。窓を開き直しても、左から見せる動きを繰り返さない
    var played: Set<Int> = []
    /// 端の窓に、ポインタを載せているか
    var isHovering = false { didSet { if isHovering != oldValue { changed() } } }
    /// 端の窓に、今出ているもの
    var window = EdgeHover.Stage.closed { didSet { if window != oldValue { changed() } } }
    /// 開いた窓が会話を出していて、答えが隠れているか
    var isCovered = false {
        didSet {
            guard isCovered != oldValue else { return }
            // 隠したときに待っていた答えには、隠れている間は替えない。「答えを見る」で、隠した答えに戻れるように
            kept = isCovered ? Set(answers.map(\.id)) : []
            changed()
        }
    }
    /// 右の列で読める中で、いちばん新しい答え
    var listed: Int? { didSet { if listed != oldValue { changed() } } }

    private let now: () -> ContinuousClock.Instant
    private var answers: [MeetingCue] = []
    /// ほかの答えに替えた答えの、読めた秒数。もう出さない答えは .infinity。残りは今の長さで決めるので、譲った答えも、後から伸びた答えも、また出る
    private var read: [Int: Double] = [:]
    /// 今の答えが見えていた秒数。since は数え始めた時刻（止めている間は nil）
    private var used = 0.0, since: ContinuousClock.Instant?
    private var kept: Set<Int> = []
    /// 今見えている答えと、答えごとの、最後に見えていた時刻
    private var visible: Int?
    private var seen: [Int: ContinuousClock.Instant] = [:]
    /// 最後に出した答え。閉じた後に、また出せる
    private var last: Int?
    /// 答えが届いた数。相手の質問への「資料にありません」は数えない
    private(set) var arrivals = 0
    private var known: Set<Int> = []
    /// 相手の質問の答えが資料にないと分かった時刻
    private var missed: ContinuousClock.Instant?
    private var timer: Task<Void, Never>?
    private var cancellable: AnyCancellable?

    /// now はテストだけが変える
    init(_ cues: MeetingCues, now: @escaping () -> ContinuousClock.Instant = { .now }) {
        self.now = now
        cancellable = cues.$cues.sink { [weak self] in self?.receive($0) }
    }

    /// 最後に見てからこれだけたった答えは、窓を開いたときに出さない（秒）
    static let forgets = 60.0
    /// 開いた窓で、相手の質問の答えが資料にないことを伝える時間（秒）
    static let missing = 5.0

    /// 読み終わるまで替えない秒数。声に出して読む速さ（1 秒に 6〜7 字）に、見つける時間を足す
    static func holding(_ answer: CueAnswer?) -> Double {
        // 「資料にありません」は一目で読める
        guard let answer, answer.kind == .answer else { return 5 }
        return min(20, max(8, 4 + Double(answer.text.count) / 6.5))
    }

    private var elapsed: Double { used + (since.map { (now() - $0) / .seconds(1) } ?? 0) }
    /// 今の答えを読み終わるまでの、残りの秒数。答えは出した後にも伸びるので、今の長さで決める
    var remaining: Double { shown.map { max(0, Self.holding($0.answer) - elapsed) } ?? 0 }
    /// 今の文を読めた秒数。長く出ていても、後から伸びる分はまだ読めていない
    private var readable: Double { elapsed.isFinite ? min(elapsed, Self.holding(shown?.answer)) : elapsed }
    private var isVisible: Bool { shown.map { window == .peek || window == .open && !isCovered || $0.id <= listed ?? -1 } ?? false }
    /// 閉じるか下げるかした、最後の答え。今も出していれば nil
    var previous: MeetingCue? { shown == nil ? answers.last { $0.id == last } : nil }
    /// 「資料にありません」を伝えている残りの秒数
    var missingLeft: Double { missed.map { max(0, Self.missing - (now() - $0) / .seconds(1)) } ?? 0 }
    /// 読み終わっていない中で、次に出す答え。自分で頼んだものを先にする
    private var next: MeetingCue? {
        let waiting = answers.filter { $0.id != shown?.id && Self.holding($0.answer) - read[$0.id, default: 0] > 0.5 }
        return waiting.last { !$0.isAutomatic } ?? waiting.last
    }

    func receive(_ cues: [MeetingCue]) {
        answers = cues.filter { $0.isShown && $0.answer != nil }
        // 送り直して答えが消えた札は、答えが届いたらまた出す
        read = read.filter { id, _ in answers.contains { $0.id == id } }
        seen = seen.filter { id, _ in answers.contains { $0.id == id } }
        let new = answers.filter { !known.contains($0.id) }
        known = Set(answers.map(\.id))
        arrivals += new.count { !$0.isUnanswerable }
        if new.contains(where: \.isUnanswerable) { missed = now() } else if answers.isEmpty { missed = nil }
        if let id = shown?.id {
            // 書いている途中の答えは、同じ札の中で続きを足す。次の会議が始まって消えた答えは下げる
            if let same = answers.first(where: { $0.id == id }) {
                if same.answer != shown?.answer || same.state != shown?.state || same.outcome.basis != shown?.outcome.basis {
                    (used, since) = (readable, since.map { _ in now() })
                    shown = same
                }
            } else {
                shown = nil
            }
        }
        changed()
    }

    /// × を押した。待たせている答えがあれば、それに替える
    func close() { if hasNext { showNext() } else { dismiss() } }

    /// 窓を自分で閉じた。読み終わりとみなし、続きが届いても出し直さない
    func finish() {
        used = .infinity
        changed()
    }

    /// 全部閉じる。次の新しい答えが来たら、また出す
    func dismiss() {
        for answer in answers { read[answer.id] = .infinity }
        shown = nil
        changed()
    }

    /// 会話を見るために、答えを隠した。もう読んだとみなすが、また見られるように残す
    func putAway() {
        used = .infinity
        since = nil
        changed()
    }

    /// 隠した答えを、また見る。読み返せるように、少なくとも 5 秒は替えない
    func look() {
        used = min(used, Self.holding(shown?.answer) - 5)
        changed()
    }

    /// 閉じた答えを、また出す
    func showPrevious() {
        guard let previous else { return }
        show(previous, afterReading: .infinity)
        refresh()
    }

    /// 窓を開く前に、ずっと前に見た答えを下げる。まだ見ていない答えは残す
    func age() {
        while !isVisible, let id = shown?.id, let at = seen[id], (now() - at) / .seconds(1) >= Self.forgets { close() }
    }

    /// 待たせている答えに替える
    func showNext() {
        guard let next else { return }
        show(next, afterReading: .infinity)
        refresh()
    }

    /// 時間を進めるか止めるかを決め直してから、替えられるかを見る
    private func changed() {
        // 開いた窓では、相手の質問への「資料にありません」に場所を取らせない。見出しで伝える
        if window == .open {
            for cue in answers where cue.isUnanswerable { read[cue.id] = .infinity }
            if shown?.isUnanswerable == true { shown = nil }
        }
        tally()
        refresh()
    }

    private func tally() {
        if let visible { seen[visible] = now() }
        visible = isVisible ? shown?.id : nil
        // 答えだけの窓は、載せている間、窓の時間も止まる。開いた窓は、載せて読むのがふつうなので数える
        let runs = isVisible && !(window == .peek && isHovering)
        guard runs != (since != nil) else { return }
        used = elapsed
        since = runs ? now() : nil
    }

    func refresh() {
        timer?.cancel()
        if let next, !mustWait(next) {
            // 右の列では、前の答えも見えたまま。見えないうちに、もっと新しい答えが来たら、前の自動の答えはもう出さない
            let isDropped = isVisible ? window == .closed : remaining > 0 && shown?.isAutomatic == true
            show(next, afterReading: isDropped ? .infinity : readable)
        }
        let waits = shown != nil && next != nil
        if hasNext != waits { hasNext = waits }
        guard waits, since != nil, remaining > 0 else { return }
        timer = Task { [weak self] in
            guard let self, (try? await Task.sleep(for: .seconds(remaining))) != nil else { return }
            refresh()
        }
    }

    private func mustWait(_ next: MeetingCue) -> Bool {
        guard let shown else { return false }
        if window == .open, !isVisible, kept.contains(next.id) { return true }
        let isNewer = next.id > shown.id
        if !next.isAutomatic, isNewer || shown.isAutomatic { return false }
        // 右の列に足した新しい答えは、もう見えている
        if isNewer, window == .closed, next.id <= listed ?? -1 { return false }
        // 見えていなければ、すぐ替える。ただし、遅れて届いた古い答えのために新しい答えを、自動の答えのために頼んだ答えを、読み残さない
        return isVisible ? isHovering || remaining > 0 : (!isNewer || !shown.isAutomatic) && remaining > 0
    }

    /// seconds は、今の答えを読めた秒数
    private func show(_ cue: MeetingCue, afterReading seconds: Double) {
        if let shown { read[shown.id] = seconds }
        // 自動の答えは、待っている中でいちばん新しいものだけを出す
        if cue.isAutomatic { for old in answers where old.isAutomatic && old.id < cue.id && read[old.id] == nil { read[old.id] = .infinity } }
        shown = cue
        if !cue.isUnanswerable { last = cue.id }
        // また出すときは、どこまで読んだかを探せるように、少なくとも 5 秒は出す
        (used, since) = (min(read[cue.id, default: 0], Self.holding(cue.answer) - 5), nil)
        tally()
    }
}

private extension MeetingCue {
    /// 相手の質問への「資料にありません」。自分で頼んだ質問なら、答えとして出す
    var isUnanswerable: Bool { isAutomatic && answer?.kind == .notInMaterials }
}

/// VoiceOver に読ませる、新しい答え
enum CueAnnouncement {
    /// 会議の声や自分の声に割り込まないよう、低い優先度で 1 回だけ伝える
    @MainActor
    static func post(_ text: String) {
        var announcement = AttributedString(text)
        announcement.accessibilitySpeechAnnouncementPriority = .low
        AccessibilityNotification.Announcement(announcement).post()
    }

    static func text(_ cue: MeetingCue) -> String {
        guard let answer = cue.answer else { return "" }
        guard answer.kind == .answer else { return t("質問の答えは、資料にありません", "The answer isn’t in your documents") }
        // 資料にない答えは、読み上げでも先に伝える
        return (cue.outcome.basis == .outside ? t("資料にない答え。", "Not from your documents. ") : t("質問への答え。", "Answer. ")) + answer.headline
    }
}
