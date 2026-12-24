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

// MARK: - エンジンごとの送り方

/// OpenAI 互換の Chat Completions。JSON スキーマ → JSON → 指定なしの順に、サービスが受け付けるところまで下げる
struct OpenAIMinutesModel: MinutesModel {
    let engine: OpenAICompatibleEngine
    var effort = "low"
    /// 次のデータが届くまで 180 秒待つ。考えている間は何も届かないサービスと、読むのに時間のかかる手元のモデルがある
    var stream: @Sendable (_ url: URL, _ headers: [String: String], _ body: [String: Any]) async throws -> StreamedResponse = {
        try await HTTP.streamJSON(url: $0, headers: $1, body: $2, timeout: 180)
    }

    var name: String { "\(engine.service.title) (\(engine.model))" }

    /// この Mac で動くモデルは、既定の文脈が 4,096 トークンほどのことが多い。Ollama は入り切らない分を黙って捨てるので、少なめに渡す
    var partLimit: Int {
        if engine.runsOnThisMac { return 2_200 }
        return engine.service == .groq ? 60_000 : 100_000
    }

    func reply(system: String, user: String, form: MinutesForm) async throws -> MinutesReply {
        let url = try engine.endpoint()
        var body: [String: Any] = [
            "model": engine.model, "stream": true, "stream_options": ["include_usage": true],
            "messages": [["role": "system", "content": system], ["role": "user", "content": user]],
            "response_format": ["type": "json_schema", "json_schema": ["name": "minutes", "strict": true, "schema": form.schema]],
        ]
        if engine.service == .openai {
            body["reasoning_effort"] = effort
            // 書かないと、プロジェクトの設定しだいで、会議の文と議事録が OpenAI に 30 日残る
            body["store"] = false
        }
        while true {
            let response = try await stream(url, engine.headers, body)
            guard response.status != 200 else { return try await receive(response) }
            let data = try await response.data()
            let message = HTTP.errorMessage(data)
            if Self.isTooLong(response.status, message) { throw LLMError.contextTooLong }
            guard [400, 415, 422].contains(response.status), Self.simplify(&body, after: message) else {
                throw LLMError.http(response.status, message)
            }
        }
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

    /// 断られた指定を 1 つ外す。外すものがなければ false
    static func simplify(_ body: inout [String: Any], after message: String) -> Bool {
        let message = message.lowercased()
        for key in ["reasoning_effort", "stream_options", "store"] where message.contains(key) && body[key] != nil {
            body[key] = nil
            return true
        }
        // どの指定が悪いのかを言わないサービスもあるので、まず形の指定を下げる
        switch (body["response_format"] as? [String: Any])?["type"] as? String {
        case "json_schema": body["response_format"] = ["type": "json_object"]
        case .some: body["response_format"] = nil
        case nil:
            guard let key = ["stream_options", "reasoning_effort"].first(where: { body[$0] != nil }) else { return false }
            body[key] = nil
        }
        return true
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
    let engine: ClaudeEngine
    var effort = "medium"

    var name: String { ClaudeModel(rawValue: engine.model)?.title ?? engine.model }
    var partLimit: Int { 100_000 }

    func reply(system: String, user: String, form: MinutesForm) async throws -> MinutesReply {
        do {
            // 届いた分から受け取るのは、返事が止まったことに気づくため。書きかけの議事録は見せない
            let response = try await engine.send(system: system, messages: [["role": "user", "content": user]],
                                                 outputConfig: ["effort": effort, "format": ["type": "json_schema", "schema": form.schema]],
                                                 maxTokens: 32_000, onAnswer: { _ in })
            return MinutesReply(text: ClaudeEngine.text(of: response), isCut: ClaudeEngine.isCut(response),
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
        provider == .openAICompatible ? settings.compatService.rawValue : provider.rawValue
    }

    static func defaultModel(_ provider: LLMProvider, _ settings: AppSettings) -> String {
        switch provider {
        case .claude, .claudeCode: return ClaudeModel.opus.rawValue
        // 手元のモデルやカスタムの接続先では、決まった既定より、整形に設定してあるモデルの方が動く見込みが高い
        case .openAICompatible:
            let service = settings.compatService
            return service.requiresKey && settings.usesDefaultBaseURL(service) ? service.defaultModel : settings.compatModel(service)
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
        case .claude: return ClaudeMinutesModel(engine: ClaudeEngine(apiKey: key("anthropic"), model: model, webSearch: false), effort: effort ?? "medium")
        case .claudeCode: return ClaudeCodeMinutesModel(engine: ClaudeCodeEngine(model: model), effort: effort ?? "medium")
        case .codex: return CodexMinutesModel(model: model, effort: effort ?? "low")
        case .openAICompatible:
            let service = settings.compatService
            return OpenAIMinutesModel(engine: OpenAICompatibleEngine(service: service, baseURL: settings.compatBaseURL(service), model: model,
                                                                    apiKey: key(service.keyAccount)), effort: effort ?? "low")
        }
    }
}
