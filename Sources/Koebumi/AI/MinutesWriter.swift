import CryptoKit
import Foundation

enum MinutesError: LocalizedError, Equatable {
    case noTranscript
    /// 返事が止まった
    case stalled
    /// 2 回続けて、読めない返事か途中で切れた返事だった
    case unreadable
    case cutOff
    /// 形の正しい返事だったが、書くことがなかった
    case empty

    var errorDescription: String? {
        switch self {
        case .noTranscript: return t("書き起こしがないので、議事録を作れません", "There is no transcript to write minutes from")
        case .stalled: return t("AI の返事が止まりました。少し待ってから、もう一度作ってください", "The AI stopped responding. Wait a moment, then try again")
        case .unreadable: return t("AI の返事を議事録として読めませんでした。もう一度作るか、別の AI かモデルを選んでください",
                                   "The AI's response could not be read as minutes. Try again, or choose another AI or model")
        case .empty: return t("議事録にする内容がありませんでした。書き起こしは、そのまま読めます", "There was nothing to put in the minutes. You can still read the transcript")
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
    /// 確かめる前の議事録。確かめ方を直したときに、AI を呼ばずに試し直すために評価で残す
    var draft = MinutesDraft()
}

/// 長い会議で、書けた部分。途中で失敗したとき、やり直しではここから先だけを送る。会議の中身なので、メモリの中だけに置く
final class MinutesProgress: Sendable {
    private let written = Locked<[String: MinutesDraft]>([:])

    subscript(key: String) -> MinutesDraft? {
        get { written.withLock { $0[key] } }
        set { written.withLock { $0[key] = newValue } }
    }

    var count: Int { written.withLock { $0.count } }

    /// 同じ AI に同じ指示と材料を渡すときだけ使い回す
    static func key(_ parts: String...) -> String {
        SHA256.hash(data: Data(parts.joined(separator: "\0").utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

/// 書き起こしとメモから議事録を書く
struct MinutesWriter: Sendable {
    let model: MinutesModel
    var policy = MinutesCheck.Unsupported.standard
    var progress: MinutesProgress?
    /// 送りすぎで断られたときに待つ。テストでは待たない
    var pause: @Sendable (Double) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }

    /// 送りすぎで断られたとき、これより長くは待たない（秒）。長く待たせるより、理由を出して後で作ってもらう
    static let longestPause = 120.0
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
                let written = try await draft(prompt, check: check, limit: limit, tally: tally)
                var (minutes, final) = check.minutes(written.draft, engine: model.name)
                guard !minutes.isEmpty else { throw MinutesError.empty }
                minutes.isJoinedOnly = written.isJoinedOnly
                if minutes.title.isEmpty { minutes.title = minutes.topics.first?.heading ?? "" }
                final.sources += written.report.sources
                final.invalidSources += written.report.invalidSources
                return MinutesResult(minutes: minutes, report: final, usage: tally.value.usage, parts: written.parts, retries: tally.value.retries, draft: written.draft)
            } catch LLMError.contextTooLong {
                // 見積もりより小さいモデルや、1 分に送れる量の少ない契約だった。半分にしてやり直す
                let whole = prompt.input.utterances.reduce(0) { $0 + AskHistory.tokens(prompt.line($1)) }
                limit = min(limit, whole) / 2
                guard limit >= Self.minimumPart else { throw LLMError.contextTooLong }
            }
        }
    }

    private struct Written {
        var draft: MinutesDraft
        var parts = 1
        var isJoinedOnly = false
        var report = MinutesCheck.Report()
    }

    private func draft(_ prompt: MinutesPrompt, check: MinutesCheck, limit: Int, tally: Tally) async throws -> Written {
        let preface = prompt.preface(limit: limit)
        let parts = Self.split(prompt.input.utterances.map(prompt.line), limit: limit - AskHistory.tokens(preface))
        guard parts.count > 1 else {
            return Written(draft: try await ask(prompt.system, prompt.user(parts[0], preface: preface), prompt.form, tally))
        }
        var out = Written(draft: MinutesDraft(), parts: parts.count)
        /// 途中のまとめと、つないだだけのところが残っているか
        var drafts: [(draft: MinutesDraft, isJoined: Bool)] = []
        for (i, part) in parts.enumerated() {
            let written = try await ask(prompt.system, prompt.user(part, preface: preface, part: (i, parts.count)), prompt.form, tally, isPart: true)
            // 渡していない番号は、会議にある番号でも、この部分の根拠ではない
            let given = Set(part.compactMap { $0.prefixMatch(of: #/\[(\d+)\]/#).flatMap { Int($0.output.1) } })
            let draft = check.partial(written, given: given, report: &out.report)
            // 雑談だけの部分は空になる。まとめに渡すものはない
            if !draft.isEmpty { drafts.append((draft, false)) }
        }
        // 途中のまとめも 1 回に入り切らなければ、隣どうしをまとめることを繰り返す
        while drafts.count > 1 {
            let groups = Self.groups(drafts.map(\.draft), limit: limit - AskHistory.tokens(preface))
            // どの隣どうしを合わせても入り切らない。送っても断られるか、後ろを黙って捨てられるので、送らずにつなぐ
            guard groups.count < drafts.count else {
                drafts = [(.joined(drafts.map(\.draft)), true)]
                break
            }
            var used = 0
            var merged: [(draft: MinutesDraft, isJoined: Bool)] = []
            for group in groups {
                guard group.count > 1 else {
                    // 組は前から順に作るので、まだ使っていない最初のものが、この 1 つ
                    merged.append(drafts[used])
                    used += 1
                    continue
                }
                used += group.count
                do {
                    let written = try await ask(prompt.mergeSystem, prompt.mergeUser(group, preface: preface), prompt.form, tally, isPart: true)
                    // 中身のある部分をまとめて空になったら、まとめに失敗している
                    guard !written.isEmpty else { throw MinutesError.unreadable }
                    // 前の段でつないだだけのところも、ここでまとめられた
                    merged.append((check.partial(written, given: Set(group.flatMap(\.lines).flatMap(\.sources)), report: &out.report), false))
                } catch let error where Self.canJoin(after: error) {
                    merged.append((.joined(group), true))
                }
            }
            drafts = merged
        }
        (out.draft, out.isJoinedOnly) = drafts.first ?? (MinutesDraft(), false)
        return out
    }

    /// まとめだけができなかったとき。部分はもう書けているので、全部を失敗にせず、つないで出す
    private static func canJoin(after error: Error) -> Bool {
        switch error {
        case LLMError.contextTooLong, MinutesError.cutOff, MinutesError.unreadable: return true
        default: return false
        }
    }

    /// 1 回呼ぶ。読めない返事、途中で切れた返事、止まった返事、サービスの不調は、1 回だけやり直す
    private func ask(_ system: String, _ user: String, _ form: MinutesForm, _ tally: Tally, isPart: Bool = false) async throws -> MinutesDraft {
        let key = isPart && progress != nil ? MinutesProgress.key(model.name, system, user) : nil
        if let key, let draft = progress?[key] { return draft }
        var failure: Error = MinutesError.unreadable
        var hint = ""
        for attempt in 0..<2 {
            if attempt > 0 { tally.retry() }
            do {
                let reply = try await send(system, user + hint, form)
                tally.add(reply.usage)
                try Task.checkCancellation()
                if reply.isCut {
                    failure = MinutesError.cutOff
                    hint = "\n\n前の返事は長すぎて途中で切れました。大事な行に絞り、短く書いてください。"
                } else if let draft = MinutesDraft(json: reply.text) {
                    if let key { progress?[key] = draft }
                    return draft
                } else {
                    failure = MinutesError.unreadable
                }
            } catch let error where Self.retryFailure(error) != nil {
                failure = Self.retryFailure(error)!
                // 混んでいるサービスにすぐ送り直しても、同じ返事が来る
                if attempt == 0, case LLMError.http = error { try await pause(5) }
            }
        }
        throw failure
    }

    /// 送りすぎで断られたら、言われたとおりに待ってから送る。中身のやり直しとは別に、2 回まで
    private func send(_ system: String, _ user: String, _ form: MinutesForm) async throws -> MinutesReply {
        var waits = 0
        while true {
            do {
                return try await Self.within(model.deadline) { [model] in try await model.reply(system: system, user: user, form: form) }
            } catch let limited as MinutesRateLimited {
                waits += 1
                let seconds = limited.retryAfter ?? Double(waits) * 20
                guard waits <= 2, !limited.isOutOfQuota, seconds <= Self.longestPause else { throw limited }
                try await pause(seconds)
            }
        }
    }

    /// もう一度送れば直るかもしれない失敗なら、2 回目も失敗したときに出す理由。それ以外は nil
    static func retryFailure(_ error: Error) -> Error? {
        switch error {
        case LLMError.interrupted: return MinutesError.cutOff
        case LLMError.badResponse: return MinutesError.unreadable
        case LLMError.http(500..., _): return error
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
        // 1 発言だけで入り切らなければ、文の切れ目で分ける。どの部分にも番号・時刻・話者を付け、誰の発言かが分かるようにする
        let lines = lines.flatMap { line -> [String] in
            guard AskHistory.tokens(line) > limit / 2 else { return [line] }
            let head = line.prefixMatch(of: #/\[\d+\] \d+:\d\d (?:(?:自分|相手|Me|Them): )?/#).map { String($0.output) } ?? ""
            return pieces(Array(line.dropFirst(head.count)), size: max(50, limit / 2 - 20 - head.count)).map { head + $0 }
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

    /// size 字までに分ける。後ろの 3 分の 1 に文の切れ目があれば、そこで切る
    private static func pieces(_ body: [Character], size: Int) -> [String] {
        var out: [String] = [], start = 0
        while body.count - start > size {
            let end = start + size
            let stop = (start + size * 2 / 3..<end).last { "。．.！？!?".contains(body[$0]) } ?? (start + size * 2 / 3..<end).last { "、, ".contains(body[$0]) }
            let next = stop.map { $0 + 1 } ?? end
            out.append(String(body[start..<next]))
            start = next
        }
        return out + [String(body[start...])]
    }

    /// 1 回でまとめる途中のまとめの組。合わせて limit を超える組は作らない（どの隣どうしも超えるなら、1 つずつの組になる）
    static func groups(_ drafts: [MinutesDraft], limit: Int) -> [[MinutesDraft]] {
        var groups: [[MinutesDraft]] = [], size = 0
        for draft in drafts {
            let tokens = AskHistory.tokens(draft.outline)
            if !groups.isEmpty, size + tokens <= limit {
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
