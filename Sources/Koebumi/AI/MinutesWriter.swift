import Foundation

enum MinutesError: LocalizedError, Equatable {
    case noTranscript
    /// 返事が止まった
    case stalled
    /// 2 回続けて、読めない返事か途中で切れた返事だった
    case unreadable
    case cutOff

    var errorDescription: String? {
        switch self {
        case .noTranscript: return t("書き起こしがないので、議事録を作れません", "There is no transcript to write minutes from")
        case .stalled: return t("AI の返事が止まりました。少し待ってから、もう一度作ってください", "The AI stopped responding. Wait a moment, then try again")
        case .unreadable: return t("AI の返事を議事録として読めませんでした。もう一度作るか、別の AI かモデルを選んでください",
                                   "The AI's response could not be read as minutes. Try again, or choose another AI or model")
        case .cutOff: return t("AI の返事が途中で切れました。もう一度作るか、別の AI かモデルを選んでください",
                               "The AI's response was cut off. Try again, or choose another AI or model")
        }
    }
}

struct MinutesResult: Sendable {
    var minutes: Minutes
    var report = MinutesCheck.Report()
    var usage = MinutesUsage()
    /// 分けた数。1 なら、1 回で全部を渡した
    var parts = 1
    var retries = 0
}

/// 書き起こしとメモから議事録を書く
struct MinutesWriter: Sendable {
    let model: MinutesModel
    var policy = MinutesCheck.Unsupported.standard

    /// 区切りの前の発言を、続きが分かるように次の部分にも渡す数
    static let overlap = 3
    /// 部分を小さくしていって、これより小さくしても入らなければあきらめる
    static let minimumPart = 800

    /// 送った分とやり直しを数える
    private final class Tally: @unchecked Sendable {
        private let lock = NSLock()
        private var stored = (usage: MinutesUsage(), retries: 0)
        var value: (usage: MinutesUsage, retries: Int) { lock.withLock { stored } }
        func add(_ usage: MinutesUsage) { lock.withLock { stored.usage += usage } }
        func retry() { lock.withLock { stored.retries += 1 } }
    }

    func write(_ input: MinutesInput) async throws -> MinutesResult {
        var input = input
        input.utterances = input.utterances.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }.sorted { $0.start < $1.start }
        guard !input.utterances.isEmpty else { throw MinutesError.noTranscript }
        let prompt = MinutesPrompt(input), check = MinutesCheck(prompt, policy: policy), tally = Tally()
        var limit = model.partLimit
        while true {
            do {
                let (draft, parts, report) = try await draft(prompt, check: check, limit: limit, tally: tally)
                var (minutes, final) = check.minutes(draft, engine: model.name)
                if minutes.title.isEmpty { minutes.title = minutes.topics.first?.heading ?? "" }
                final.sources += report.sources
                final.invalidSources += report.invalidSources
                return MinutesResult(minutes: minutes, report: final, usage: tally.value.usage, parts: parts, retries: tally.value.retries)
            } catch LLMError.contextTooLong {
                // 見積もりより小さいモデルや、1 分に送れる量の少ない契約だった。半分にしてやり直す
                let whole = prompt.input.utterances.reduce(0) { $0 + AskHistory.tokens(prompt.line($1)) }
                limit = min(limit, whole) / 2
                guard limit >= Self.minimumPart else { throw LLMError.contextTooLong }
            }
        }
    }

    private func draft(_ prompt: MinutesPrompt, check: MinutesCheck, limit: Int, tally: Tally) async throws -> (MinutesDraft, Int, MinutesCheck.Report) {
        let preface = prompt.preface(limit: limit)
        let parts = Self.split(prompt.input.utterances.map(prompt.line), limit: limit - AskHistory.tokens(preface))
        var report = MinutesCheck.Report()
        guard parts.count > 1 else {
            return (try await ask(prompt.system, prompt.user(parts[0], preface: preface), prompt.form, tally), 1, report)
        }
        var drafts: [MinutesDraft] = []
        for (i, part) in parts.enumerated() {
            let written = try await ask(prompt.system, prompt.user(part, preface: preface, part: (i, parts.count)), prompt.form, tally, mayBeEmpty: true)
            drafts.append(check.partial(written, report: &report))
        }
        // 途中のまとめも 1 回に入り切らなければ、隣どうしをまとめることを繰り返す
        while drafts.count > 1 {
            var merged: [MinutesDraft] = []
            for group in Self.groups(drafts, limit: limit - AskHistory.tokens(preface)) {
                guard group.count > 1 else {
                    merged += group
                    continue
                }
                do {
                    let written = try await ask(prompt.mergeSystem, prompt.mergeUser(group, preface: preface), prompt.form, tally, mayBeEmpty: true)
                    merged.append(check.partial(written, report: &report))
                } catch LLMError.contextTooLong {
                    merged.append(.joined(group))
                }
            }
            drafts = merged
        }
        return (drafts[0], parts.count, report)
    }

    /// 1 回呼ぶ。読めない返事、途中で切れた返事、止まった返事は、1 回だけやり直す
    private func ask(_ system: String, _ user: String, _ form: MinutesForm, _ tally: Tally, mayBeEmpty: Bool = false) async throws -> MinutesDraft {
        var failure: Error = MinutesError.unreadable
        var hint = ""
        for attempt in 0..<2 {
            if attempt > 0 { tally.retry() }
            do {
                let sent = user + hint
                let reply = try await Self.within(model.deadline) { [model] in try await model.reply(system: system, user: sent, form: form) }
                tally.add(reply.usage)
                try Task.checkCancellation()
                if reply.isCut {
                    failure = MinutesError.cutOff
                    hint = "\n\n前の返事は長すぎて途中で切れました。大事な行に絞り、短く書いてください。"
                } else if let draft = MinutesDraft(json: reply.text), mayBeEmpty || !draft.isEmpty {
                    return draft
                } else {
                    failure = MinutesError.unreadable
                }
            } catch let error where Self.retryFailure(error) != nil {
                failure = Self.retryFailure(error)!
            }
        }
        throw failure
    }

    /// もう一度送れば直るかもしれない失敗なら、2 回目も失敗したときに出す理由。それ以外は nil
    static func retryFailure(_ error: Error) -> Error? {
        switch error {
        case LLMError.interrupted: return MinutesError.cutOff
        case LLMError.badResponse: return MinutesError.unreadable
        case MinutesError.stalled: return error
        case let error as URLError where error.code == .timedOut: return MinutesError.stalled
        case let error as URLError where error.code == .networkConnectionLost: return error
        default: return nil
        }
    }

    /// deadline を過ぎたら取り消して、止まったことにする
    static func within<T: Sendable>(_ deadline: Duration, _ body: @escaping @Sendable () async throws -> T) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask(operation: body)
            group.addTask {
                try await Task.sleep(for: deadline)
                throw MinutesError.stalled
            }
            defer { group.cancelAll() }
            return try await group.next()!
        }
    }

    // MARK: - 分け方

    /// 発言の切れ目で、だいたい同じ大きさに分ける。最後だけが数行になると、その部分のまとめが薄くなるため
    static func split(_ lines: [String], limit: Int) -> [[String]] {
        let limit = max(limit, 200)
        // 1 発言だけで入り切らなければ、同じ番号のまま文字数で分ける
        let lines = lines.flatMap { line -> [String] in
            guard AskHistory.tokens(line) > limit / 2 else { return [line] }
            let end = line.firstIndex(of: "]").map { line.index(after: $0) } ?? line.startIndex
            let head = String(line[..<end]), body = Array(line[end...]), size = max(50, limit / 2 - 20)
            return stride(from: 0, to: body.count, by: size).map { head + String(body[$0..<min($0 + size, body.count)]) }
        }
        let sizes = lines.map { AskHistory.tokens($0) + 1 }, total = sizes.reduce(0, +)
        guard total > limit else { return [lines] }
        var overlapSize = 0
        for i in sizes.indices { overlapSize = max(overlapSize, sizes[max(0, i - overlap + 1)...i].reduce(0, +)) }
        // 前の部分と重ねる分を引く。長い発言が続くときは、重ねない
        let overlapped = overlapSize < limit / 4 ? overlap : 0
        let room = limit - (overlapped > 0 ? overlapSize : 0)
        let target = Double(total) / (Double(total) / Double(room)).rounded(.up)
        var parts: [[String]] = [], start = 0, size = 0, done = 0
        for i in lines.indices {
            if i > start, size + sizes[i] > room || Double(done) >= target * Double(parts.count + 1) {
                parts.append(Array(lines[max(0, start - (parts.isEmpty ? 0 : overlapped))..<i]))
                start = i
                size = 0
            }
            size += sizes[i]
            done += sizes[i]
        }
        parts.append(Array(lines[max(0, start - (parts.isEmpty ? 0 : overlapped))...]))
        return parts
    }

    /// 1 回でまとめる途中のまとめの組。必ず 2 つ以上を組にして、数が減るようにする
    static func groups(_ drafts: [MinutesDraft], limit: Int) -> [[MinutesDraft]] {
        var groups: [[MinutesDraft]] = [], size = 0
        for draft in drafts {
            let tokens = AskHistory.tokens(draft.outline)
            if let last = groups.last, last.count < 2 || size + tokens <= limit {
                groups[groups.count - 1].append(draft)
                size += tokens
            } else {
                groups.append([draft])
                size = tokens
            }
        }
        return groups
    }
}
