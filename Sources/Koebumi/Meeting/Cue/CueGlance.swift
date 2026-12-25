import Combine
import SwiftUI

/// 会議のアプリを見ている間に出す、最新の答え 1 つ。
/// 読んでいる途中で勝手に替えない。出てから読み終わるまでの秒数（文の長さで 8〜20 秒）と、ポインタを載せている間は、次の答えがあることだけを知らせる
@MainActor
final class CueGlance: ObservableObject {
    @Published private(set) var shown: MeetingCue?
    /// もっと新しい答えがある
    @Published private(set) var hasNext = false
    var isHovering = false {
        didSet {
            if isHovering, !oldValue { hoveredAt = now() }
            guard oldValue, !isHovering else { return }
            // 載せている間は、時間を進めない（窓の数え方と同じ）
            if let start = hoveredAt, let shown = shownAt { shownAt = shown + (now() - max(start, shown)) }
            hoveredAt = nil
            refresh()
        }
    }

    private let now: () -> ContinuousClock.Instant
    private var answers: [MeetingCue] = []
    /// 今の答えを出した時刻
    private var shownAt: ContinuousClock.Instant?
    private var hoveredAt: ContinuousClock.Instant?
    /// 今の答えを読み終わるまでの、残りの秒数
    var remaining: Double {
        guard let shownAt else { return 0 }
        return max(0, Self.holding(shown?.answer) - (max(shownAt, hoveredAt ?? now()) - shownAt) / .seconds(1))
    }
    /// 閉じたか、もう出した答えの番号。同じ答えは二度出さない
    private var seen = -1
    private var timer: Task<Void, Never>?
    private var cancellable: AnyCancellable?

    /// now はテストだけが変える
    init(_ cues: MeetingCues, now: @escaping () -> ContinuousClock.Instant = { .now }) {
        self.now = now
        cancellable = cues.$cues.sink { [weak self] in self?.receive($0) }
    }

    /// 読み終わるまで替えない秒数。声に出して読む速さ（1 秒に 6〜7 字）に、見つける時間を足す
    static func holding(_ answer: CueAnswer?) -> Double {
        // 「資料にありません」は一目で読める
        guard let answer, answer.kind == .answer else { return 5 }
        return min(20, max(8, 4 + Double(answer.text.count) / 6.5))
    }

    func receive(_ cues: [MeetingCue]) {
        answers = cues.filter { $0.isShown && $0.answer != nil }
        if let id = shown?.id {
            // 書いている途中の答えは、同じ札の中で続きを足す。次の会議が始まって消えた答えは下げる
            if let same = answers.first(where: { $0.id == id }) {
                if same.answer != shown?.answer || same.state != shown?.state || same.outcome.basis != shown?.outcome.basis { shown = same }
            } else {
                shown = nil
            }
        }
        refresh()
    }

    /// 閉じる。次の新しい答えが来たら、また出す
    func dismiss() {
        seen = max(seen, answers.last?.id ?? -1)
        shown = nil
        refresh()
    }

    /// 待たせている、いちばん新しい答えに替える
    func showNext() { show(answers.last) }

    func refresh() {
        guard let latest = answers.last, latest.id > max(seen, shown?.id ?? -1) else {
            hasNext = false
            return
        }
        // 答えは出した後にも伸びるので、秒数は今の長さで決め直す
        guard let shown, let heldUntil = shownAt.map({ $0 + .seconds(Self.holding(shown.answer)) }), isHovering || now() < heldUntil else { return show(latest) }
        hasNext = true
        timer?.cancel()
        guard !isHovering else { return }
        timer = Task { [weak self] in
            guard let self, (try? await Task.sleep(for: heldUntil - now())) != nil else { return }
            refresh()
        }
    }

    private func show(_ cue: MeetingCue?) {
        guard let cue else { return }
        timer?.cancel()
        shown = cue
        seen = max(seen, cue.id)
        hasNext = false
        shownAt = now()
    }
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
