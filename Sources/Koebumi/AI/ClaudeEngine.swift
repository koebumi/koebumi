import Foundation

/// Claude（Anthropic Messages API）。Swift には公式 SDK がないため HTTP で直接呼ぶ。
struct ClaudeEngine: LLMEngine {
    let apiKey: String
    let model: String
    let webSearch: Bool
    /// 送信。テストでは決まった応答を返すものに差し替える
    var post: @Sendable (_ headers: [String: String], _ body: [String: Any]) async throws -> (Int, Data) = {
        try await HTTP.postJSON(url: Self.endpoint, headers: $0, body: $1, timeout: 120)
    }

    /// 届いた分から受け取る送信。テストでは決まった応答を返すものに差し替える
    var stream: @Sendable (_ headers: [String: String], _ body: [String: Any]) async throws -> StreamedResponse = {
        try await HTTP.streamJSON(url: Self.endpoint, headers: $0, body: $1, timeout: 120)
    }
    /// 前のやり取りに使うトークン数の上限。もっと入るが、続けるたびに料金と待ち時間が増えるので抑える
    static let historyLimit = 40_000

    var name: String { "Claude" }
    var supportsWebSearch: Bool { webSearch }
    var destination: AskDestination { AskDestination(service: "claude", url: Self.endpoint.absoluteString) }

    /// ANTHROPIC_BASE_URL で接続先を変えられる（公式 SDK と同じ環境変数。テストやプロキシ用）
    static var endpoint: URL {
        let base = ProcessInfo.processInfo.environment["ANTHROPIC_BASE_URL"] ?? "https://api.anthropic.com"
        return URL(string: base.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/v1/messages")!
    }
    private static let fallbackBeta = "server-side-fallback-2026-07-01"

    private var isHaiku: Bool { model.contains("haiku") }

    func polish(_ request: PolishRequest) async throws -> String {
        let system = request.mode == .translate ? Prompts.translateSystem : Prompts.polishSystem
        let response = try await send(
            system: system,
            messages: [["role": "user", "content": Prompts.polishUser(request)]],
            outputConfig: ["effort": "low"]
        )
        // 長さの上限で切れた文を、整え終えた文として入力しない
        guard !Self.isCut(response) else { throw LLMError.interrupted }
        return Prompts.cleanOutput(Self.text(of: response))
    }

    func ask(_ request: AskRequest, onAnswer: AskProgress?) async throws -> AskOutcome {
        var request = request
        request.history = AskHistory.fit(request.history, limit: Self.historyLimit)
        var tools: [[String: Any]] = []
        if webSearch {
            tools.append(["type": "web_search_20260318", "name": "web_search", "max_uses": 3])
        }
        let hasSelection = request.selection?.isEmpty == false
        if hasSelection && request.selectionEditable {
            tools.append(Self.clientTool("replace_selection", "Replace the user's selected text with new text.", ["text": "The full replacement text for the selection."]))
        }
        if !hasSelection && request.hasFocusedTextField {
            tools.append(Self.clientTool("insert_text", "Insert newly written text at the user's cursor.", ["text": "The text to insert."]))
        }
        tools.append(Self.clientTool("open_url", "Open a web page in the user's browser.", [
            "url": "Direct http(s) URL to open, such as a search URL.",
            "description": "Short description of what is being opened, in the user's language.",
        ]))

        var messages: [[String: Any]] = Prompts.previousMessages(request.history).flatMap { turn in
            [["role": "user", "content": turn.user], ["role": "assistant", "content": turn.assistant]]
        }
        messages.append(["role": "user", "content": Prompts.askUser(request, embedsHistory: false)])
        // サーバー側のツールが止まるまでに書いた文。再開した応答には続きだけが入る
        var written = ""
        var container: String?
        for _ in 0..<4 {
            let response = try await send(system: Prompts.askSystemTools, messages: messages, outputConfig: ["effort": "medium"], tools: tools,
                                          container: container, written: written, onAnswer: onAnswer)
            let content = response["content"] as? [[String: Any]] ?? []
            if response["stop_reason"] as? String == "pause_turn" {
                // サーバー側のツール実行が途中で止まった。応答をそのまま返すと続きから再開する。
                messages.append(["role": "assistant", "content": ClaudeStream.echoable(content)])
                written += Self.text(of: response, trimmed: false)
                container = (response["container"] as? [String: Any])?["id"] as? String ?? container
                continue
            }
            let calls = ClaudeStream.toolCalls(content)
            // 長さの上限などで止まった応答では、ツールの引数が途中で切れていることがあるので実行しない
            guard calls.isEmpty || response["stop_reason"] as? String == "tool_use" else { throw LLMError.badResponse }
            for block in calls {
                let input = block["input"] as? [String: Any] ?? [:]
                switch block["name"] as? String {
                case "replace_selection":
                    if let text = input["text"] as? String { return .replace(text) }
                case "insert_text":
                    if let text = input["text"] as? String { return .insert(text) }
                case "open_url":
                    if let s = input["url"] as? String, let url = URL(string: s) {
                        return .openURL(url, input["description"] as? String ?? s)
                    }
                default:
                    break
                }
            }
            let answer = (written + Self.text(of: response, trimmed: false)).trimmingCharacters(in: .whitespacesAndNewlines)
            // 長さの上限で切れた回答を、最後まで書けた回答として扱わない
            if Self.isCut(response) {
                guard !answer.isEmpty else { throw LLMError.badResponse }
                onAnswer? { answer }
                throw LLMError.interrupted
            }
            return .answer(answer)
        }
        throw LLMError.badResponse
    }

    /// 長さの上限で切れた応答か
    static func isCut(_ response: [String: Any]) -> Bool {
        ["max_tokens", "model_context_window_exceeded"].contains(response["stop_reason"] as? String)
    }

    func analyzeStyle(samples: [StyleSample], current: StyleProfile) async throws -> StyleAnalysis {
        let schema: [String: Any] = [
            "type": "object",
            "properties": [
                "general": ["type": "string"],
                "categories": [
                    "type": "array",
                    "items": [
                        "type": "object",
                        "properties": [
                            "category": ["type": "string", "enum": AppCategory.allCases.map(\.rawValue)],
                            "formality": ["type": "integer"],
                            "verbosity": ["type": "integer"],
                            "notes": ["type": "string"],
                        ],
                        "required": ["category", "formality", "verbosity", "notes"],
                        "additionalProperties": false,
                    ],
                ],
            ],
            "required": ["general", "categories"],
            "additionalProperties": false,
        ]
        let response = try await send(
            system: Prompts.styleSystem,
            messages: [["role": "user", "content": Prompts.styleUser(samples: samples, current: current)]],
            outputConfig: ["effort": "low", "format": ["type": "json_schema", "schema": schema]]
        )
        let json = Self.text(of: response)
        return try JSONDecoder().decode(StyleAnalysis.self, from: Data(json.utf8))
    }

    // MARK: - HTTP

    /// eager_input_streaming は付けない。ツールの引数は届いた分から見せないので早く受け取る意味がなく、
    /// 付けると strict の検証をこちらで行うことになる
    private static func clientTool(_ name: String, _ description: String, _ props: [String: String]) -> [String: Any] {
        [
            "name": name,
            "description": description,
            "strict": true,
            "input_schema": [
                "type": "object",
                "properties": props.mapValues { ["type": "string", "description": $0] },
                "required": Array(props.keys).sorted(),
                "additionalProperties": false,
            ],
        ]
    }

    /// 決めた形（strict のツール・JSON スキーマ）に合わない応答は、stop_reason が schema_enforcement_failed になる（HTTP は 200）。
    /// 中身は使えないので捨てて、1 回だけ送り直す。retriesBadSchema を false にすると、送り直さずにその応答を返す（送り直しを自分で数える議事録のため）。
    /// written は、続きを頼むときの、止まる前に書いてあった文（onAnswer には、これとつないで渡す）
    func send(system: String, messages: [[String: Any]], outputConfig: [String: Any], tools: [[String: Any]] = [], maxTokens: Int = 16000,
              container: String? = nil, written: String = "", retriesBadSchema: Bool = true, onAnswer: AskProgress? = nil) async throws -> [String: Any] {
        for _ in 0..<2 {
            let response = try await sendOnce(system: system, messages: messages, outputConfig: outputConfig, tools: tools, maxTokens: maxTokens,
                                              container: container, written: written, onAnswer: onAnswer)
            if response["stop_reason"] as? String != "schema_enforcement_failed" || !retriesBadSchema { return response }
            onAnswer? { ClaudeStream.shown(written) }
        }
        throw LLMError.badResponse
    }

    private func sendOnce(system: String, messages: [[String: Any]], outputConfig: [String: Any], tools: [[String: Any]], maxTokens: Int,
                          container: String?, written: String, onAnswer: AskProgress?) async throws -> [String: Any] {
        guard !apiKey.isEmpty else { throw LLMError.missingKey("Anthropic") }
        var body: [String: Any] = [
            "model": model,
            "max_tokens": maxTokens,
            "system": [["type": "text", "text": system, "cache_control": ["type": "ephemeral"]]],
            "messages": messages,
            "output_config": outputConfig,
        ]
        if !tools.isEmpty { body["tools"] = tools }
        // Web 検索が裏で使う実行環境。止まった応答の続きは、同じ環境で動かす
        if let container { body["container"] = container }
        var headers = ["x-api-key": apiKey, "anthropic-version": "2023-06-01"]
        // 安全性フィルタで断られたとき、サーバー側で推奨モデルに自動で切り替える（Haiku には代替モデルがない）
        if !isHaiku {
            body["fallbacks"] = "default"
            headers["anthropic-beta"] = Self.fallbackBeta
        }

        let json: [String: Any]
        if let onAnswer {
            body["stream"] = true
            json = try await receive(try await stream(headers, body), written: written, onAnswer: onAnswer)
        } else {
            let (status, data) = try await post(headers, body)
            json = try Self.decode(status, data)
        }
        if json["stop_reason"] as? String == "refusal" { throw LLMError.refused }
        return json
    }

    private static func decode(_ status: Int, _ data: Data) throws -> [String: Any] {
        guard status == 200 else { throw LLMError.http(status, HTTP.errorMessage(data)) }
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw LLMError.badResponse }
        return json
    }

    private func receive(_ response: StreamedResponse, written: String, onAnswer: AskProgress) async throws -> [String: Any] {
        guard response.status == 200 else { return try Self.decode(response.status, try await response.data()) }
        let message = Locked(ClaudeStream())
        let whole = try await response.events { data in
            guard let event = try? JSONSerialization.jsonObject(with: Data(data.utf8)) as? [String: Any] else { return true }
            let isFinished = try message.withLock {
                try $0.receive(event)
                return $0.isFinished
            }
            onAnswer { message.withLock { $0.answer(after: written) } }
            return !isFinished
        }
        // ストリーミングに対応しない中継サーバーの応答は、まとめて届く
        if let whole { return try Self.decode(response.status, whole) }
        guard message.withLock({ $0.isFinished }) else { throw LLMError.interrupted }
        return message.withLock { $0.response }
    }

    static func text(of response: [String: Any], trimmed: Bool = true) -> String {
        let content = response["content"] as? [[String: Any]] ?? []
        let text = content.compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }.joined()
        return trimmed ? text.trimmingCharacters(in: .whitespacesAndNewlines) : text
    }
}
