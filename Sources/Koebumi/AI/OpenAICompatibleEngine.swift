import Foundation

/// OpenAI 互換の Chat Completions API（BYOK）。OpenAI・Groq・OpenRouter・Gemini・Ollama・LM Studio などで動く。
struct OpenAICompatibleEngine: LLMEngine {
    let service: CompatService
    let baseURL: String
    let model: String
    let apiKey: String
    /// 送信。テストでは決まった応答を返すものに差し替える
    var post: @Sendable (_ url: URL, _ headers: [String: String], _ body: [String: Any]) async throws -> (Int, Data) = {
        try await HTTP.postJSON(url: $0, headers: $1, body: $2)
    }
    /// 届いた分から受け取る送信。テストでは決まった応答を返すものに差し替える
    var stream: @Sendable (_ url: URL, _ headers: [String: String], _ body: [String: Any]) async throws -> StreamedResponse = {
        // 5xx は、同じ要求を送り直すより先に、まとめて受け取る方法を試す
        try await HTTP.streamJSON(url: $0, headers: $1, body: $2, retriesServerErrors: false)
    }

    var name: String { service.title }
    var supportsWebSearch: Bool { false }
    var destination: AskDestination {
        // Ollama の「-cloud」「:cloud」で終わるモデルは、接続先が localhost のままでもクラウドで動く
        let name = model.trimmingCharacters(in: .whitespaces).lowercased()
        let isCloud = name.hasSuffix("-cloud") || name.hasSuffix(":cloud")
        return AskDestination(service: service.rawValue + (isCloud ? "-cloud" : ""), url: baseURL)
    }

    /// 例は会話の往復として渡す（Ollama などの小さいモデルでも従いやすい）
    func polish(_ request: PolishRequest) async throws -> String {
        let system = (request.mode == .translate ? Prompts.translateRules : Prompts.polishRules) + "\n\nOutput only the final text, with no preamble, quotes or explanation."
        var history: [[String: String]] = []
        for e in Prompts.examples(for: request) {
            history.append(["role": "user", "content": Prompts.exampleUser(e)])
            history.append(["role": "assistant", "content": e.output])
        }
        return Prompts.cleanOutput(try await chat(system: system, history: history, user: Prompts.smallModelUser(request), json: false))
    }

    /// 前のやり取りに使うトークン数の上限。この Mac で動かすモデルは、既定の文脈が 4,096 トークンほどのことが多い
    var historyLimit: Int { service == .ollama || service == .custom ? 1_500 : 24_000 }

    func ask(_ request: AskRequest, onAnswer: AskProgress?) async throws -> AskOutcome {
        let turns = AskHistory.fit(request.history, limit: historyLimit)
        var request = request
        request.history = turns
        let history = Prompts.previousMessages(turns).flatMap { turn in
            // 回答も、返してほしい JSON の形で見せる
            [["role": "user", "content": turn.user], ["role": "assistant", "content": Self.answerJSON(turn.assistant)]]
        }
        let user = Prompts.askUser(request, embedsHistory: false)
        let reply = if let onAnswer {
            try await streamReply(system: Prompts.askSystemJSON, history: history, user: user, onAnswer: onAnswer)
        } else {
            try await wholeReply(system: Prompts.askSystemJSON, history: history, user: user, json: true)
        }
        return try Prompts.outcome(json: reply.text, isCut: reply.isCut, request: request, onAnswer: onAnswer)
    }

    private static func answerJSON(_ text: String) -> String {
        let data = try? JSONSerialization.data(withJSONObject: ["action": "answer", "text": text, "url": ""], options: [.sortedKeys, .withoutEscapingSlashes])
        return data.map { String(decoding: $0, as: UTF8.self) } ?? text
    }

    func analyzeStyle(samples: [StyleSample], current: StyleProfile) async throws -> StyleAnalysis {
        let raw = try await chat(system: Prompts.styleSystem, user: Prompts.styleUser(samples: samples, current: current), json: true)
        return try JSONDecoder().decode(StyleAnalysis.self, from: Data(Prompts.extractJSON(raw).utf8))
    }

    struct Reply: Equatable {
        var text: String
        /// 途中で切れているか（長さの上限に達した、終わりの印が届かなかった）
        var isCut = false
    }

    private func chat(system: String, history: [[String: String]] = [], user: String, json: Bool) async throws -> String {
        let reply = try await wholeReply(system: system, history: history, user: user, json: json)
        // 長さの上限で切れた文を、整え終えた文として入力しない
        guard !reply.isCut else { throw LLMError.interrupted }
        return reply.text
    }

    private func wholeReply(system: String, history: [[String: String]], user: String, json: Bool) async throws -> Reply {
        let url = try endpoint()
        var body = body(system: system, history: history, user: user, json: json)
        var (status, data) = try await post(url, headers, body)
        if status == 400, json {
            // response_format に対応しないモデル向けに、指定なしで再試行する
            body.removeValue(forKey: "response_format")
            (status, data) = try await post(url, headers, body)
        }
        return try Self.reply(status, data)
    }

    func endpoint() throws -> URL {
        if service.requiresKey && apiKey.isEmpty { throw LLMError.missingKey(service.title) }
        guard let url = URL(string: baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/chat/completions") else {
            throw LLMError.unavailable(t("ベース URL が正しくありません", "Invalid base URL"))
        }
        return url
    }

    var headers: [String: String] {
        var headers: [String: String] = [:]
        if !apiKey.isEmpty { headers["Authorization"] = "Bearer \(apiKey)" }
        if service == .openrouter { headers["X-Title"] = "Koebumi" }
        return headers
    }

    private func body(system: String, history: [[String: String]], user: String, json: Bool) -> [String: Any] {
        var body: [String: Any] = [
            "model": model,
            "messages": [["role": "system", "content": system]] + history + [["role": "user", "content": user]],
        ]
        if json { body["response_format"] = ["type": "json_object"] }
        return body
    }

    /// まとめて届いた応答から本文を取り出す
    static func reply(_ status: Int, _ data: Data) throws -> Reply {
        guard status == 200 else { throw LLMError.http(status, HTTP.errorMessage(data)) }
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = obj["choices"] as? [[String: Any]],
              let message = choices.first?["message"] as? [String: Any]
        else { throw LLMError.badResponse }
        let reason = choices.first?["finish_reason"] as? String
        if reason == "content_filter" { throw LLMError.refused }
        return Reply(text: message["content"] as? String ?? "", isCut: reason == "length")
    }

    // MARK: - 届いた分から受け取る

    /// 届いた分から受け取り、本文の全体を返す。サーバーがストリーミングを断ったら、まとめて受け取る方法で 1 回やり直す
    private func streamReply(system: String, history: [[String: String]], user: String, onAnswer: AskProgress) async throws -> Reply {
        let url = try endpoint()
        var body = body(system: system, history: history, user: user, json: true)
        body["stream"] = true
        var response = try await stream(url, headers, body)
        if [400, 415, 422].contains(response.status) {
            // response_format に対応しないモデルなら、指定を外せばストリーミングできる
            let message = HTTP.errorMessage(try await response.data()).lowercased()
            if !message.contains("stream"), message.contains("response_format") || message.contains("json") {
                body.removeValue(forKey: "response_format")
                response = try await stream(url, headers, body)
            }
        }
        switch response.status {
        case 200: break
        // キーと利用上限の問題は、やり直しても変わらない
        case 401, 403, 429: return try Self.reply(response.status, try await response.data())
        default: return try await wholeReply(system: system, history: history, user: user, json: true)
        }

        var received = OpenAIStream()
        let reader = Locked(StreamedAskJSON())
        let whole = try await response.events { data in
            let piece = try received.receive(data)
            if !piece.isEmpty {
                reader.withLock { $0.append(piece) }
                onAnswer { reader.withLock { $0.answer } }
            }
            return !received.isDone
        }
        // stream を無視したサーバーの応答は、まとめて届く
        if let whole { return try Self.reply(response.status, whole) }
        return try received.finished()
    }
}

/// Chat Completions の SSE を組み立てる
struct OpenAIStream {
    private var text = ""
    private var refusal = ""
    private var finishReason: String?
    /// [DONE] まで届いたか
    private(set) var isDone = false
    /// 使ったトークン数。stream_options で頼んだときだけ、最後に届く
    private(set) var usage: [String: Any]?

    /// イベント 1 つを読み、増えた本文を返す
    mutating func receive(_ data: String) throws -> String {
        if data.trimmingCharacters(in: .whitespaces) == "[DONE]" {
            isDone = true
            return ""
        }
        guard let event = try? JSONSerialization.jsonObject(with: Data(data.utf8)) as? [String: Any] else { return "" }
        if let error = event["error"], !(error is NSNull) {
            // 200 で始まった後の失敗
            let code = (error as? [String: Any])?["code"] as? Int
            throw LLMError.http(code ?? 500, HTTP.errorMessage(Data(data.utf8)))
        }
        if let usage = event["usage"] as? [String: Any] { self.usage = usage }
        guard let choice = (event["choices"] as? [[String: Any]])?.first else { return "" }
        if let reason = choice["finish_reason"] as? String { finishReason = reason }
        let delta = choice["delta"] as? [String: Any]
        refusal += delta?["refusal"] as? String ?? ""
        let piece = delta?["content"] as? String ?? ""
        text += piece
        return piece
    }

    /// 応答が終わったときの本文。断られたときは失敗にする
    func finished() throws -> OpenAICompatibleEngine.Reply {
        if finishReason == "content_filter" || (text.isEmpty && !refusal.isEmpty) { throw LLMError.refused }
        // [DONE] を送らないサーバーもあるので、finish_reason があれば終わったとみなす
        return .init(text: text, isCut: finishReason == "length" || !isDone && finishReason == nil)
    }
}
