import Foundation

/// OpenAI 互換の Chat Completions API（BYOK）。OpenAI・Groq・OpenRouter・Gemini・Ollama・LM Studio などで動く。
struct OpenAICompatibleEngine: LLMEngine {
    let service: CompatService
    let baseURL: String
    let model: String
    let apiKey: String

    var name: String { service.title }
    var supportsWebSearch: Bool { false }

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
        let history = turns.flatMap { turn in
            // 回答も、返してほしい JSON の形で見せる
            [["role": "user", "content": Prompts.previousUser(turn)], ["role": "assistant", "content": Self.answerJSON(turn.answer)]]
        }
        let user = Prompts.askUser(request, embedsHistory: false)
        if let onAnswer, let raw = try await streamChat(system: Prompts.askSystemJSON, history: history, user: user, onAnswer: onAnswer) {
            return Prompts.outcome(json: raw, request: request)
        }
        return Prompts.outcome(json: try await chat(system: Prompts.askSystemJSON, history: history, user: user, json: true), request: request)
    }

    private static func answerJSON(_ text: String) -> String {
        let data = try? JSONSerialization.data(withJSONObject: ["action": "answer", "text": text, "url": ""], options: [.sortedKeys, .withoutEscapingSlashes])
        return data.map { String(decoding: $0, as: UTF8.self) } ?? text
    }

    func analyzeStyle(samples: [StyleSample], current: StyleProfile) async throws -> StyleAnalysis {
        let raw = try await chat(system: Prompts.styleSystem, user: Prompts.styleUser(samples: samples, current: current), json: true)
        return try JSONDecoder().decode(StyleAnalysis.self, from: Data(Prompts.extractJSON(raw).utf8))
    }

    private func chat(system: String, history: [[String: String]] = [], user: String, json: Bool) async throws -> String {
        let url = try endpoint()
        var body = body(system: system, history: history, user: user, json: json)
        var (status, data) = try await HTTP.postJSON(url: url, headers: headers, body: body)
        if status == 400, json {
            // response_format に対応しないモデル向けに、指定なしで再試行する
            body.removeValue(forKey: "response_format")
            (status, data) = try await HTTP.postJSON(url: url, headers: headers, body: body)
        }
        return try Self.content(status, data)
    }

    private func endpoint() throws -> URL {
        if service.requiresKey && apiKey.isEmpty { throw LLMError.missingKey(service.title) }
        guard let url = URL(string: baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/chat/completions") else {
            throw LLMError.unavailable(t("ベース URL が正しくありません", "Invalid base URL"))
        }
        return url
    }

    private var headers: [String: String] {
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
    private static func content(_ status: Int, _ data: Data) throws -> String {
        guard status == 200 else { throw LLMError.http(status, HTTP.errorMessage(data)) }
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = obj["choices"] as? [[String: Any]],
              let message = choices.first?["message"] as? [String: Any]
        else { throw LLMError.badResponse }
        if choices.first?["finish_reason"] as? String == "content_filter" { throw LLMError.refused }
        return message["content"] as? String ?? ""
    }

    // MARK: - 届いた分から受け取る

    /// 届いた分から受け取り、本文の全体を返す。サーバーが stream を受け付けなければ nil（まとめて受け取る方法でやり直す）
    private func streamChat(system: String, history: [[String: String]], user: String, onAnswer: AskProgress) async throws -> String? {
        let url = try endpoint()
        var body = body(system: system, history: history, user: user, json: true)
        body["stream"] = true
        var response = try await HTTP.streamJSON(url: url, headers: headers, body: body)
        if Self.rejectsRequest(response.status) {
            // response_format に対応しないモデルなら、指定を外せばストリーミングできる。stream が理由なら、外しても通らない
            if HTTP.errorMessage(try await response.data()).lowercased().contains("stream") { return nil }
            body.removeValue(forKey: "response_format")
            response = try await HTTP.streamJSON(url: url, headers: headers, body: body)
            if Self.rejectsRequest(response.status) { return nil }
        }
        // エラーと、stream を無視したサーバーの応答は、まとめて届く
        guard response.status == 200, response.isEventStream else { return try Self.content(response.status, try await response.data()) }

        var reply = OpenAIStream()
        var reader = StreamedAskJSON()
        var shown: String?
        try await response.events { data in
            let piece = try reply.receive(data)
            if !piece.isEmpty {
                reader.append(piece)
                if reader.answer != shown {
                    shown = reader.answer
                    onAnswer(shown)
                }
            }
            return !reply.isDone
        }
        return try reply.finished()
    }

    private static func rejectsRequest(_ status: Int) -> Bool { [400, 415, 422, 501].contains(status) }
}

/// Chat Completions の SSE を組み立てる
struct OpenAIStream {
    private var text = ""
    private var refusal = ""
    private var finishReason: String?
    /// [DONE] まで届いたか
    private(set) var isDone = false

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
        guard let choice = (event["choices"] as? [[String: Any]])?.first else { return "" }
        if let reason = choice["finish_reason"] as? String { finishReason = reason }
        let delta = choice["delta"] as? [String: Any]
        refusal += delta?["refusal"] as? String ?? ""
        let piece = delta?["content"] as? String ?? ""
        text += piece
        return piece
    }

    /// 応答が終わったときの本文。断られたとき・途中で切れたときは失敗にする
    func finished() throws -> String {
        if finishReason == "content_filter" || (text.isEmpty && !refusal.isEmpty) { throw LLMError.refused }
        // [DONE] を送らないサーバーもあるので、finish_reason があれば終わったとみなす
        guard isDone || finishReason != nil, finishReason != "length" else { throw LLMError.interrupted }
        return text
    }
}
