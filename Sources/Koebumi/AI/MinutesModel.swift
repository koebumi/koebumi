import Foundation

/// 使ったトークン数。評価で費用を出すためのもの
struct MinutesUsage: Codable, Equatable, Sendable {
    /// AI を呼んだ回数
    var calls = 0
    /// 渡した分（キャッシュから読んだ分と、キャッシュに書いた分を含む）
    var input = 0
    var cached = 0
    var cacheWritten = 0
    /// 書いた分（考えた分を含む）
    var output = 0
    var reasoning = 0

    static func += (a: inout Self, b: Self) {
        a.calls += b.calls
        a.input += b.input
        a.cached += b.cached
        a.cacheWritten += b.cacheWritten
        a.output += b.output
        a.reasoning += b.reasoning
    }
}

struct MinutesReply: Sendable {
    var text: String
    /// 長さの上限で切れたか、終わりの印が届かなかった
    var isCut = false
    var usage = MinutesUsage(calls: 1)
}

/// 議事録を書く AI。指示と材料を渡し、決まった形の JSON を受け取る
protocol MinutesModel: Sendable {
    /// 議事録に残す、書いた AI の名前
    var name: String { get }
    /// 1 回に渡す材料の上限（AskHistory.tokens の見積もり。日本語は 1 字で 1）。超える会議は分けて書く
    var partLimit: Int { get }
    /// 1 回の呼び出しを待つ上限。少しずつ届き続けて終わらないときのためのもので、返事が止まったことは各エンジンが先に気づく
    var deadline: Duration { get }
    func reply(system: String, user: String, form: MinutesForm) async throws -> MinutesReply
}

extension MinutesModel {
    var deadline: Duration { .seconds(600) }
}

/// 送りすぎで断られた（429）。待って送り直すのは MinutesWriter がする
struct MinutesRateLimited: Error, Equatable {
    var message: String
    /// サービスが伝えてきた、待つ秒数
    var retryAfter: Double?
    /// サービスが付けた種類の名前（insufficient_quota など）
    var codes: [String] = []

    /// 残高や契約の上限は、待っても直らない。一時的な上限の文にも quota や billing と書くサービスがあるので（Gemini、Groq）、
    /// 種類の名前を先に見て、文の語は、待つ秒数も種類も分からないときだけ見る
    var isOutOfQuota: Bool {
        if !["insufficient_quota", "insufficient_balance", "insufficient_credits", "billing_hard_limit_reached", "billing_not_active", "billing_error", "enforced_spend_limit_reached"].filter(codes.contains).isEmpty { return true }
        return retryAfter == nil && !codes.contains { $0.contains("rate_limit") || $0 == "resource_exhausted" }
            && Self.mentionsBalance(message)
    }

    /// 残高や支払いのことを言っている文か。credential や load balancer、unbalanced は残高ではない
    static func mentionsBalance(_ message: String) -> Bool {
        message.lowercased().contains(#/quota|billing|(?:^|[^a-z])(?:credits?|balance)(?:[^a-z]|$)/#)
    }

    /// 429 のほかの返事で、残高や契約の上限のために断られたか。400 で返す Anthropic の文は「You have reached your specified API usage limits」、
    /// 403 で返す OpenRouter の文は「Key limit exceeded」
    static func isOutOfQuota(_ status: Int, _ message: String) -> Bool {
        guard [400, 403].contains(status) else { return status == 402 }
        return mentionsBalance(message) || message.lowercased().contains(#/usage limit|spend(?:ing)? limit/#) || status == 403 && message.lowercased().contains("limit exceeded")
    }
}

extension MinutesRateLimited {
    /// 429 の返事を読む。1 回の量が 1 分の上限より多いと断られたときは、待っても直らないので nil
    init?(_ data: Data, retryAfter header: Double?) {
        var data = data
        // Gemini の OpenAI 互換の接続先は、[{"error": …}] で返す
        let json = try? JSONSerialization.jsonObject(with: data)
        if let first = (json as? [Any])?.first, let whole = try? JSONSerialization.data(withJSONObject: first) { data = whole }
        let message = HTTP.errorMessage(data)
        guard !message.lowercased().contains("request too large") else { return nil }
        let error = ((json as? [Any])?.first ?? json).flatMap { ($0 as? [String: Any])?["error"] as? [String: Any] }
        let detail = (error?["details"] as? [[String: Any]])?.compactMap { $0["retryDelay"] as? String }.first
        // Anthropic は、来月まで使えない上限の種類も rate_limit_error にして、こちらで分ける
        let kind = (error?["details"] as? [String: Any])?["error_code"]
        self.init(message: message, retryAfter: header ?? detail.flatMap(Self.seconds) ?? message.firstMatch(of: Self.wait).flatMap { Self.seconds(String($0.output.1)) },
                  codes: [error?["code"], error?["type"], error?["status"], kind].compactMap { ($0 as? String)?.lowercased() })
    }

    /// Please try again in 7m12.5s、retry in 2 minutes
    private static let wait = #/(?:try again|retry) (?:in|after) ((?:\d+(?:\.\d+)?\s*[a-z]+\s*)+)/#.ignoresCase()
    private static let duration = #/(\d+(?:\.\d+)?)\s*(ms|milliseconds?|s|secs?|seconds?|m|mins?|minutes?|h|hrs?|hours?|d|days?)(?![a-z])/#

    static func seconds(_ text: String) -> Double? {
        let parts = text.lowercased().matches(of: duration).compactMap { m in
            Double(m.output.1).map { $0 * (m.output.2.hasPrefix("ms") || m.output.2.hasPrefix("mil") ? 0.001 : ["s": 1, "m": 60, "h": 3_600, "d": 86_400][m.output.2.first!]!) }
        }
        return parts.isEmpty ? nil : parts.reduce(0, +)
    }
}

// MARK: - エンジンごとの送り方

/// OpenAI 互換の Chat Completions。JSON スキーマ → JSON → 指定なしの順に、サービスが受け付けるところまで下げる
struct OpenAIMinutesModel: MinutesModel {
    /// 付けて送る指定。断られたものを外していく
    struct Options: Equatable, Sendable {
        enum Shape: Sendable { case schema, object, none }
        var shape = Shape.schema
        var extras: Set<String> = ["stream_options"]

        /// 断られた理由を見て、次に送る指定を決める。指定を変えても直らなければ nil
        func lowered(after message: String) -> Options? {
            let message = message.lowercased()
            func says(_ words: [String]) -> Bool { words.contains { message.contains($0) } }
            var next = self
            if let key = extras.sorted().first(where: { message.contains($0) }) {
                next.extras.remove(key)
                return next
            }
            if says(["response_format", "response format", "schema", "json_object", "json mode", "structured output"]) {
                switch shape {
                case .schema: next.shape = .object
                case .object: next.shape = .none
                case .none: return nil
                }
                return next
            }
            // モデルの名前、キー、残高の誤りは、指定を外しても直らない。会議の文を何度も送らない
            if says(["not found", "not exist", "unknown model", "invalid model", "api key", "api_key"]) || MinutesRateLimited.isOutOfQuota(400, message) { return nil }
            // どの指定が悪いのかを言わないサービスでは、まとめて外して 1 回だけ送り直す。
            // store は外さない（外すと、会議の文と議事録が OpenAI に 30 日残る）
            next.shape = .none
            next.extras.formIntersection(["store"])
            return next == self ? nil : next
        }
    }

    let engine: OpenAICompatibleEngine
    /// gpt-6-luna で、聞き取りの誤りが多い会議と 1 on 1 を測ると、担当の正解は low で 20/25、medium で 23/24。費用は 1.3 倍（1 回 0.3 セント）で、時間は 7 秒ほど延びた
    static let defaultEffort = "medium"
    var effort: String
    /// 次のデータが届くまで 180 秒待つ。考えている間は何も届かないサービスと、読むのに時間のかかる手元のモデルがある。
    /// 送り直しは MinutesWriter が数えるので、ここではしない
    var stream: @Sendable (_ url: URL, _ headers: [String: String], _ body: [String: Any]) async throws -> StreamedResponse = {
        try await HTTP.streamJSON(url: $0, headers: $1, body: $2, timeout: 180, retries: 0, staysOnOrigin: true)
    }
    /// 受け付けられた指定。長い会議の次の部分では、断られると分かっている送り方を繰り返さない
    private let accepted = Locked<Options?>(nil)

    init(engine: OpenAICompatibleEngine, effort: String = defaultEffort) {
        self.engine = engine
        self.effort = effort
    }

    var name: String { "\(engine.service.title) (\(engine.model))" }

    /// この Mac で動くモデルは、既定の文脈が 4,096 トークンほどのことが多い。Ollama は入り切らない分を黙って捨てるので、少なめに渡す
    var partLimit: Int {
        if engine.runsOnThisMac { return 2_200 }
        return engine.service == .groq ? 60_000 : 100_000
    }

    /// JSON スキーマを必ず守るのは、本物の OpenAI だけ
    private var isOpenAI: Bool { engine.service == .openai && AppSettings.isSameURL(engine.baseURL, CompatService.openai.defaultBaseURL) }

    func reply(system: String, user: String, form: MinutesForm) async throws -> MinutesReply {
        let url = try engine.endpoint()
        var options = accepted.value ?? Options(extras: engine.service == .openai ? ["stream_options", "reasoning_effort", "store"] : ["stream_options"])
        while true {
            let response = try await stream(url, engine.headers, body(system: system, user: user, form: form, options))
            if response.status == 200 {
                accepted.value = options
                return try await receive(response)
            }
            let data = try await response.data(), message = HTTP.errorMessage(data)
            if response.status == 429 {
                guard let limited = MinutesRateLimited(data, retryAfter: response.retryAfter) else { throw LLMError.contextTooLong }
                throw limited
            }
            if Self.isTooLong(response.status, message) { throw LLMError.contextTooLong }
            guard [400, 415, 422].contains(response.status), let next = options.lowered(after: message) else { throw LLMError.http(response.status, message) }
            options = next
        }
    }

    private func body(system: String, user: String, form: MinutesForm, _ options: Options) -> [String: Any] {
        // 形の指定を黙って無視するサービスもある。スキーマが効くと分かっているときのほかは、形を文でも伝える
        let system = isOpenAI && options.shape == .schema ? system : system + "\n\n" + form.jsonInstruction
        var body: [String: Any] = ["model": engine.model, "stream": true, "messages": [["role": "system", "content": system], ["role": "user", "content": user]]]
        switch options.shape {
        case .schema: body["response_format"] = ["type": "json_schema", "json_schema": ["name": "minutes", "strict": true, "schema": form.schema]]
        case .object: body["response_format"] = ["type": "json_object"]
        case .none: break
        }
        if options.extras.contains("stream_options") { body["stream_options"] = ["include_usage": true] }
        if options.extras.contains("reasoning_effort") { body["reasoning_effort"] = effort }
        // 書かないと、プロジェクトの設定しだいで、会議の文と議事録が OpenAI に 30 日残る
        if options.extras.contains("store") { body["store"] = false }
        return body
    }

    private func receive(_ response: StreamedResponse) async throws -> MinutesReply {
        var received = OpenAIStream()
        let whole = try await response.events { data in
            _ = try received.receive(data)
            return !received.isDone
        }
        // stream を無視したサーバーの応答は、まとめて届く
        let reply = try whole.map { try OpenAICompatibleEngine.reply(200, $0) } ?? received.finished()
        let usage = whole.flatMap { (try? JSONSerialization.jsonObject(with: $0) as? [String: Any])?["usage"] as? [String: Any] } ?? received.usage
        return MinutesReply(text: reply.text, isCut: reply.isCut, usage: Self.usage(usage ?? [:]))
    }

    static func usage(_ json: [String: Any]) -> MinutesUsage {
        let prompt = json["prompt_tokens_details"] as? [String: Any], completion = json["completion_tokens_details"] as? [String: Any]
        return MinutesUsage(calls: 1, input: json["prompt_tokens"] as? Int ?? 0, cached: prompt?["cached_tokens"] as? Int ?? 0,
                            cacheWritten: prompt?["cache_write_tokens"] as? Int ?? 0,
                            output: json["completion_tokens"] as? Int ?? 0, reasoning: completion?["reasoning_tokens"] as? Int ?? 0)
    }

    static func isTooLong(_ status: Int, _ message: String) -> Bool {
        if status == 413 { return true }
        let message = message.lowercased()
        return status == 400 && ["context_length", "context length", "context window", "maximum context", "too many tokens", "too long"].contains { message.contains($0) }
    }
}

extension OpenAICompatibleEngine {
    /// 文がこの Mac から出ないか。Ollama の「-cloud」「:cloud」で終わるモデルは、接続先が localhost でもクラウドで動く
    var runsOnThisMac: Bool { !destination.service.hasSuffix("-cloud") && Self.isLoopback(baseURL) }

    static func isLoopback(_ url: String) -> Bool {
        guard let host = URLComponents(string: url.trimmingCharacters(in: .whitespaces))?.host?.lowercased() else { return false }
        return host == "localhost" || host.hasSuffix(".localhost") || host == "::1" || host == "[::1]"
            || host.wholeMatch(of: #/127\.\d+\.\d+\.\d+/#) != nil
    }
}

struct ClaudeMinutesModel: MinutesModel {
    /// 送り直しは MinutesWriter が数えるので、stream では送り直さない（MinutesModels.make）
    let engine: ClaudeEngine
    var effort = "medium"

    var name: String { ClaudeModel(rawValue: engine.model)?.title ?? engine.model }
    var partLimit: Int { 100_000 }

    func reply(system: String, user: String, form: MinutesForm) async throws -> MinutesReply {
        var engine = engine
        engine.stream = { [stream = engine.stream] in
            let response = try await stream($0, $1)
            guard response.status == 429 else { return response }
            guard let limited = MinutesRateLimited(try await response.data(), retryAfter: response.retryAfter) else { throw LLMError.contextTooLong }
            throw limited
        }
        do {
            // 届いた分から受け取るのは、返事が止まったことに気づくため。書きかけの議事録は見せない
            let response = try await engine.send(system: system, messages: [["role": "user", "content": user]],
                                                 outputConfig: ["effort": effort, "format": ["type": "json_schema", "schema": form.schema]],
                                                 maxTokens: 32_000, retriesBadSchema: false, onAnswer: { _ in })
            // 形に合わなかった返事は使えない。使った分だけを数え、読めない返事と同じに送り直す
            let isBad = response["stop_reason"] as? String == "schema_enforcement_failed"
            return MinutesReply(text: isBad ? "" : ClaudeEngine.text(of: response), isCut: ClaudeEngine.isCut(response),
                                usage: Self.usage(response["usage"] as? [String: Any] ?? [:]))
        } catch LLMError.http(let status, let message) where OpenAIMinutesModel.isTooLong(status, message) {
            throw LLMError.contextTooLong
        }
    }

    /// Claude の input_tokens には、キャッシュの分が入っていない
    static func usage(_ json: [String: Any]) -> MinutesUsage {
        let cached = json["cache_read_input_tokens"] as? Int ?? 0, written = json["cache_creation_input_tokens"] as? Int ?? 0
        return MinutesUsage(calls: 1, input: (json["input_tokens"] as? Int ?? 0) + cached + written, cached: cached, cacheWritten: written,
                            output: json["output_tokens"] as? Int ?? 0)
    }
}

/// Claude Code。--json-schema は、形を守らせるためにツールを使って 2 往復になり、途中で切れた返事と見分けられなくなるので使わない
struct ClaudeCodeMinutesModel: MinutesModel {
    let engine: ClaudeCodeEngine
    var effort = "medium"

    var name: String { "\(ClaudeModel(rawValue: engine.model)?.title ?? engine.model) (Claude Code)" }
    var partLimit: Int { 100_000 }

    func reply(system: String, user: String, form: MinutesForm) async throws -> MinutesReply {
        var usage = MinutesUsage(calls: 1)
        let text = try await engine.complete(system: system + "\n\n" + form.jsonInstruction, user: user, effort: effort, patience: 180, onAnswer: { _ in }) {
            let json = try? JSONSerialization.jsonObject(with: $0) as? [String: Any]
            usage = ClaudeMinutesModel.usage(json?["usage"] as? [String: Any] ?? [:])
        }
        return MinutesReply(text: text, usage: usage)
    }
}

struct CodexMinutesModel: MinutesModel {
    let model: String
    var effort = "low"
    var server = CodexAppServer.shared

    var name: String { model.isEmpty ? "ChatGPT (Codex)" : "\(model) (Codex)" }
    var partLimit: Int { 100_000 }

    func reply(system: String, user: String, form: MinutesForm) async throws -> MinutesReply {
        // onAnswer を渡すと、書いている間は待ち続ける
        MinutesReply(text: try await server.complete(system: system + "\n\n" + form.jsonInstruction, user: user, model: model, effort: effort,
                                                     schema: form.schema, silence: .seconds(180), onAnswer: { _ in }))
    }
}

// MARK: - 選ぶ

enum MinutesModels {
    /// 設定で選んだ、議事録に使うモデルの名前。空なら既定
    static func model(_ provider: LLMProvider, _ settings: AppSettings) -> String {
        let chosen = settings.minutesModels[key(provider, settings)]?.trimmingCharacters(in: .whitespaces) ?? ""
        return chosen.isEmpty ? defaultModel(provider, settings) : chosen
    }

    /// minutesModels のキー。OpenAI 互換では、サービスごとに分ける
    static func key(_ provider: LLMProvider, _ settings: AppSettings) -> String {
        provider == .openAICompatible ? settings.minutesService.rawValue : provider.rawValue
    }

    static func defaultModel(_ provider: LLMProvider, _ settings: AppSettings) -> String {
        switch provider {
        case .claude, .claudeCode: return ClaudeModel.opus.rawValue
        case .openAICompatible: return settings.minutesService.defaultModel
        case .codex, .appleOnDevice, .none: return ""
        }
    }

    /// 選んである AI。選んでいなければ nil。key はキーチェーンの読み方で、effort は評価で変えるためのもの
    static func make(_ settings: AppSettings, effort: String? = nil, key: (String) -> String = { Keychain.get($0) ?? "" }) -> MinutesModel? {
        guard let provider = settings.minutesProvider else { return nil }
        let model = model(provider, settings)
        switch provider {
        case .none: return nil
        // 試した 30 分の会議では、決まったこと 7 件のうち 1 件しか拾えなかった。多くが抜けた議事録は、ない方が安全なので使わない
        case .appleOnDevice: return nil
        case .claude:
            var engine = ClaudeEngine(apiKey: key("anthropic"), model: model, webSearch: false)
            engine.stream = { try await HTTP.streamJSON(url: ClaudeEngine.endpoint, headers: $0, body: $1, timeout: 120, retries: 0, staysOnOrigin: true) }
            return ClaudeMinutesModel(engine: engine, effort: effort ?? "medium")
        case .claudeCode: return ClaudeCodeMinutesModel(engine: ClaudeCodeEngine(model: model), effort: effort ?? "medium")
        case .codex: return CodexMinutesModel(model: model, effort: effort ?? "low")
        case .openAICompatible:
            let service = settings.minutesService
            return OpenAIMinutesModel(engine: OpenAICompatibleEngine(service: service, baseURL: settings.minutesBaseURL(service), model: model,
                                                                    apiKey: settings.minutesAPIKey(service, read: key)), effort: effort ?? OpenAIMinutesModel.defaultEffort)
        }
    }

    /// 会議の文の送り先。同じ送り先の中でモデルだけを変えても、変わらない。nil なら、どこにも送らない
    static func destination(_ settings: AppSettings) -> String? {
        guard let provider = settings.minutesProvider, provider != .none, provider != .appleOnDevice else { return nil }
        guard provider == .openAICompatible else { return provider.rawValue }
        let service = settings.minutesService, url = settings.minutesBaseURL(service)
        // Ollama では、モデルの名前で、この Mac の中かクラウドかが変わる
        let isLocal = OpenAICompatibleEngine(service: service, baseURL: url, model: model(provider, settings), apiKey: "").runsOnThisMac
        return "\(service.rawValue) \(url) \(isLocal ? "(this Mac)" : "(cloud)")"
    }
}
