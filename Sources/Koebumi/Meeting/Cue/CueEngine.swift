import Foundation

/// 会話の 1 発言
struct CueTurn: Equatable, Sendable {
    /// 「相手」「自分」「参加者」。指示文が日本語なので、画面の言語にかかわらず日本語で送る
    var speaker: String
    var text: String
}

struct CueRequest: Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        /// 相手の発言が終わった。質問かどうかも判定する
        case automatic
        /// 「今の話から答える」を押した。質問かどうかは判定しない
        case manual
        /// 自分で質問を打った
        case typed
    }

    var kind = Kind.automatic
    /// 直近の会話（古い順）。今の発言は含めない
    var context: [CueTurn]
    /// 相手の発言か、自分で打った質問
    var utterance: String
    var speaker = "相手"

    static let warming = "（準備）「はい」とだけ書いてください。"

    /// 資料の後ろに置く、毎回変わる部分
    func tail(_ instructions: CueInstructions) -> String {
        let isGeneral = instructions.isGeneral
        let sources = isGeneral ? "資料、直近の会話、一般的な知識の順に探して" : "資料から"
        let missing = isGeneral ? "答えられなければ" : "答えが資料になければ"
        switch kind {
        case .automatic:
            return conversation + "\n\n最後の <発言> について、決めた形で出してください。" + instructions.closing
        case .manual:
            return conversation + "\n\n「自分」がカンペを求めています。ここまでの会話から、いま答えが必要なことを 1 つ選び、\(sources)答えてください。"
                + "最後の <発言> が質問かどうかは判定しません。\(CueAnswer.skipMark) は書かず、\(missing)「\(CueAnswer.notFound)」と書いてください。"
        case .typed:
            return "\(recent)\n<質問>\n\(Self.escape(utterance))\n</質問>\n\n「自分」が、<質問> への答えを求めています。\(sources)、決めた形で答えてください。"
                + "\(CueAnswer.skipMark) は書かず、\(missing)「\(CueAnswer.notFound)」と書いてください。"
        }
    }

    private var recent: String {
        let turns = context.map { "\(Self.escape($0.speaker)): \(Self.escape($0.text))" }.joined(separator: "\n")
        return "<直近の会話>\n\(turns.isEmpty ? "（なし）" : turns)\n</直近の会話>"
    }

    private var conversation: String { "\(recent)\n<発言 話者=\"\(Self.escape(speaker))\">\n\(Self.escape(utterance))\n</発言>" }

    /// 会話を囲む印を、発言の中の文字で閉じられないようにする
    private static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "<", with: "＜").replacingOccurrences(of: ">", with: "＞").replacingOccurrences(of: "\"", with: "”")
    }
}

/// 答えの元になったもの
enum CueBasis: Equatable, Sendable {
    /// 資料。原文の一節を見せられる
    case materials
    /// この会議で前に話したこと
    case conversation
    /// 資料にない答え。一般的な知識で答えたか、根拠が分からない
    case outside
}

/// 1 つの発言への結果。時間は、始めてからの秒数
struct CueOutcome: Sendable {
    var isQuestion: Bool?
    var text = ""
    var citations: [CueCitation] = []
    var stopReason: String?
    var judged: Double?
    /// 答えの最初の文字が届いた
    var firstText: Double?
    /// 答えの最初の 1 行が読めるようになった
    var firstLine: Double?
    var completed: Double?
    var calls: [CueCall] = []
    var error: String?
    /// 失敗を直すために開くページ
    var link: URL?
    /// 利用者が何かするまで続く失敗（キー・残高など）
    var needsUser = false
    var isCancelled = false
    /// 上限超過や返事がないために、送り直している
    var isRetrying = false
    /// モデルが書いた出典の番号のうち、資料にないもの
    var invalidSources: [Int] = []

    /// 画面に出してよい答え。まだ 1 行目が書き終わっていなければ nil
    var answer: CueAnswer? {
        guard isQuestion == true, firstLine != nil, let answer = CueAnswer(text, titles: citations.map(\.document)), answer.kind != .notQuestion else { return nil }
        return answer
    }

    /// 何を元にした答えか。資料の答えとするのは、最後まで届き、根拠の行を確かに読めて、番号の一節が資料にあるときだけ。
    /// 根拠の断りは答えの後ろに来ることもあるので、書いている途中は資料の答えと言わない
    var basis: CueBasis {
        guard completed != nil else { return .outside }
        switch CueAnswer(text, titles: citations.map(\.document))?.mark {
        case .general, .unclear: return .outside
        case .conversation: return .conversation
        case nil: return citations.isEmpty ? .outside : .materials
        }
    }

    var dollars: Double { calls.reduce(0) { $0 + $1.dollars } }
}

/// 発言が質問かを決めて答えるもの。テストと画像の書き出しでは、決まった返事をするものに替える
protocol CueAnswering: Sendable {
    /// 資料をキャッシュに入れる
    func warm() async throws
    /// 進むたびに onProgress に渡す。失敗と取り消しも、CueOutcome に書いて返す
    func run(_ request: CueRequest, onProgress: @escaping @Sendable (CueOutcome) -> Void) async -> CueOutcome
}

/// Luna を 1 回だけ呼び、質問でなければ決めた印だけを返させる
final class CueEngine: CueAnswering {
    /// 資料のキャッシュは、最後に読んでから 30 分もつ。これだけ使っていなければ温め直す（秒）
    static let rewarmsAfter = 1500.0

    let materials: CueMaterials
    let instructions: CueInstructions
    private let client: CueOpenAIClient
    /// 送る資料。毎回作り直さず、同じ文字列を使う
    private let numbered: String
    private let titles: [String]

    init(materials: CueMaterials, instructions: CueInstructions = .materialsOnly, client: CueOpenAIClient) {
        self.materials = materials
        self.instructions = instructions
        self.client = client
        numbered = materials.numberedText
        titles = materials.documents.map(\.title)
    }

    private func body(_ tail: String) -> [String: Any] { OpenAIRequest.body(rules: instructions.rules, materials: numbered, tail: tail) }

    func warm() async throws { _ = try await warmCalls() }

    /// 最後の記録が、うまくいった呼び出し。その前は、途中で切れて送り直した試み
    func warmCalls() async throws -> [CueCall] {
        let calls = Locked<[CueCall]>([])
        _ = try await client.stream(body(CueRequest.warming), role: "warm", calls: calls, limit: CueOpenAIClient.warmLimit) { _ in }
        return calls.value
    }

    func run(_ request: CueRequest, onProgress: @escaping @Sendable (CueOutcome) -> Void) async -> CueOutcome {
        let state = Locked(CueOutcome()), calls = Locked<[CueCall]>([])
        let start = ContinuousClock.now
        /// 判定が出てから外に伝える
        func update(_ change: (inout CueOutcome) -> Void) {
            let now = state.withLock { state -> CueOutcome in
                change(&state)
                if state.isQuestion == true, state.firstLine == nil, CueAnswer.hasFirstLine(state.text) { state.firstLine = start.elapsed }
                return state
            }
            if now.isQuestion != nil { onProgress(now) }
        }
        func receive(_ text: String) {
            update {
                $0.text = text
                $0.isRetrying = false
                $0.firstText = $0.firstText ?? start.elapsed
                guard let cue = CueAnswer(text, titles: titles) else { return }
                // 印は後から出てくることもあるので、届くたびに決め直す
                if request.kind == .automatic {
                    $0.isQuestion = cue.kind != .notQuestion
                    $0.judged = $0.judged ?? start.elapsed
                }
                cite(cue, &$0)
            }
        }
        do {
            try Task.checkCancellation()
            if request.kind != .automatic { state.withLock { $0.isQuestion = true } }
            let reply = try await client.stream(body(request.tail(instructions)), role: "answer", calls: calls, onRetry: {
                // 判定の前でも伝える。続きの発言が来たときに、取り消さないため
                onProgress(state.withLock { $0.isRetrying = true; return $0 })
            }, onText: receive)
            state.withLock { $0.stopReason = reply.stopReason }
            switch reply.stopReason {
            case "refusal", "content_filter": throw LLMError.refused
            case "max_output_tokens": throw LLMError.unavailable(t("答えが長さの上限で切れました", "The answer was cut off at the length limit"))
            case "completed", nil: break
            case .some: throw LLMError.interrupted
            }
            guard let cue = CueAnswer(reply.text, titles: titles) else { throw LLMError.badResponse }
            // 質問かどうかを聞いていないのに、質問ではないと返した
            if request.kind != .automatic, cue.kind == .notQuestion {
                throw LLMError.unavailable(t("答えることが見つかりませんでした", "Couldn’t find anything to answer"))
            }
            update {
                $0.completed = start.elapsed
                $0.isRetrying = false
                // 1 行だけの答えは、書き終わったときに読めるようになる
                if $0.isQuestion == true { $0.firstLine = $0.firstLine ?? $0.completed }
            }
        } catch {
            let isCancelled = Task.isCancelled, failure = error as? OpenAIFailure
            update {
                $0.isCancelled = isCancelled
                $0.isRetrying = false
                $0.completed = start.elapsed
                guard !isCancelled else { return }
                $0.error = error.localizedDescription
                $0.link = failure?.link
                $0.needsUser = failure?.needsUser ?? false
            }
        }
        var outcome = state.value
        outcome.calls = calls.value
        return outcome
    }

    /// 出典の番号を、原文の一節にする
    private func cite(_ cue: CueAnswer, _ outcome: inout CueOutcome) {
        guard cue.kind == .answer else {
            (outcome.citations, outcome.invalidSources) = ([], [])
            return
        }
        outcome.citations = cue.sources.compactMap { materials.citation(number: $0) }
        outcome.invalidSources = cue.sources.filter { materials.citation(number: $0) == nil }
    }
}

extension ContinuousClock.Instant {
    /// この時刻からの秒数
    var elapsed: Double { (ContinuousClock.now - self) / .seconds(1) }
}
