import Combine
import Foundation

struct AnswerCardContent: Equatable {
    var question: String
    var answer: String
    /// 回答が届いている途中か（answer が少しずつ伸びる間 true にする）
    var isStreaming = false
    /// 質問したときに選択していた文。続けて質問したときに AI に渡す
    var selection: String? = nil
    /// 最後まで届かなかったときの知らせ（answer は届いた分）
    var interruption: String? = nil
    /// 続けて質問したときの、前のやり取り（古い順）
    var previous: [AskTurn] = []
    /// 回答した AI の送信先
    var destination: AskDestination? = nil
    /// この質問の履歴。続けて質問したときに、履歴から会話をたどれるようにする
    var itemID: UUID? = nil

    /// 次の質問の前のやり取りになるもの
    var turns: [AskTurn] {
        previous + [AskTurn(question: question, answer: answer, selection: selection, destination: destination, isPartial: interruption != nil)]
    }
}

/// 回答カードの中身。DictationController に置くと、回答が届くたびに音声バーとメイン画面まで描き直すので分ける
@MainActor
final class AnswerCardModel: ObservableObject {
    @Published var content: AnswerCardContent?
}

/// エンジンから届く回答を、画面に出す回数を抑えて渡す。届くのは別のスレッドで、1 秒に 100 回を超えることもある
final class AnswerFeed: Sendable {
    private struct State {
        var latest: @Sendable () -> String? = { nil }
        /// 最後に画面に出した文
        var shown: String?
        var isScheduled = false
        var isClosed = false
        var shownAt = ContinuousClock.now - .seconds(1)
    }

    private let state = Locked(State())
    private let show: @MainActor @Sendable (String?) -> Void

    init(show: @escaping @MainActor @Sendable (String?) -> Void) { self.show = show }

    /// 1 秒に 20 回まで。長い回答は文字の配置に時間がかかるので、10 回までにする
    static func interval(length: Int) -> Duration { length > 12_000 ? .milliseconds(100) : .milliseconds(50) }

    func receive(_ read: @escaping @Sendable () -> String?) {
        let wait: Duration? = state.withLock { s in
            guard !s.isClosed else { return nil }
            s.latest = read
            guard !s.isScheduled else { return nil }
            s.isScheduled = true
            return max(.zero, Self.interval(length: s.shown?.utf8.count ?? 0) - (.now - s.shownAt))
        }
        guard let wait else { return }
        Task { @MainActor in
            if wait > .zero { try? await Task.sleep(for: wait) }
            // 出す直前に、待っている間に届いた分まで取り出す
            let read: (@Sendable () -> String?)? = state.withLock { s in
                s.isScheduled = false
                s.shownAt = .now
                return s.isClosed ? nil : s.latest
            }
            guard let text = read.map({ $0() }) else { return }
            let changed = state.withLock { s in
                defer { s.shown = text }
                return s.shown != text
            }
            if changed { show(text) }
        }
    }

    /// これ以上は出さない。まだ出していないものも含めて、最後に届いた文を返す
    @discardableResult
    func close() -> String? {
        let read = state.withLock { s in
            s.isClosed = true
            return s.latest
        }
        return read()
    }
}
