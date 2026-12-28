import Foundation
import Testing
@testable import Koebumi

/// 各社の AI に送る中身と、返事の受け取り方。本物には送らない
@Suite struct MinutesEngineTests {
    private static let json = #"{"title": "t", "topics": [], "decisions": [], "actions": [], "openQuestions": [], "summary": []}"#
    private let form = MinutesForm(hasNotes: false)

    private final class Server: @unchecked Sendable {
        private let lock = NSLock()
        private var replies: [(Int, String)]
        private var bodies: [[String: Any]] = []

        init(_ replies: [(Int, String)]) { self.replies = replies }

        var requests: [[String: Any]] { lock.withLock { bodies } }

        func respond(_ body: [String: Any]) -> StreamedResponse {
            let (status, text) = lock.withLock {
                bodies.append(body)
                return replies.removeFirst()
            }
            return StreamedResponse(status: status, isEventStream: text.hasPrefix("data:"), chunks: AsyncThrowingStream { c in
                // 文字の途中で切れて届いても読めること
                for byte in stride(from: 0, to: text.utf8.count, by: 7) { c.yield(Data(Array(text.utf8)[byte..<min(byte + 7, text.utf8.count)])) }
                c.finish()
            })
        }

        func openAI(_ service: CompatService = .openai, baseURL: String? = nil, model: String = "m") -> OpenAIMinutesModel {
            var engine = OpenAIMinutesModel(engine: OpenAICompatibleEngine(service: service, baseURL: baseURL ?? service.defaultBaseURL, model: model, apiKey: "test"))
            engine.stream = { [self] _, _, body in respond(body) }
            return engine
        }
    }

    private static func events(_ text: String, finish: String = "stop") -> String {
        func event(_ object: [String: Any]) -> String { "data: " + String(decoding: try! JSONSerialization.data(withJSONObject: object), as: UTF8.self) + "\n\n" }
        return event(["choices": [["delta": ["content": text]]]]) + event(["choices": [["delta": [String: Any](), "finish_reason": finish]]])
            + event(["choices": [[String: Any]](), "usage": ["prompt_tokens": 900, "completion_tokens": 80, "prompt_tokens_details": ["cached_tokens": 500], "completion_tokens_details": ["reasoning_tokens": 20]]])
            + "data: [DONE]\n\n"
    }

    @Test func openAIGetsTheSchemaAndDoesNotStoreTheMeeting() async throws {
        let server = Server([(200, Self.events(Self.json))])
        let reply = try await server.openAI().reply(system: "S", user: "U", form: form)
        #expect(reply.text == Self.json && !reply.isCut)
        #expect(reply.usage == MinutesUsage(calls: 1, input: 900, cached: 500, output: 80, reasoning: 20))
        let body = try #require(server.requests.first)
        #expect(body["store"] as? Bool == false && body["reasoning_effort"] as? String == "medium")
        #expect((body["response_format"] as? [String: Any])?["type"] as? String == "json_schema")
    }

    /// アプリは make を通して作る。モデルの既定だけを変えると、アプリでは前の値のまま送られる
    @Test func theAppAsksOpenAIToThinkAsMuchAsMeasured() throws {
        var settings = AppSettings()
        settings.minutesProvider = .openAICompatible
        #expect(try #require(MinutesModels.make(settings, key: { _ in "test" }) as? OpenAIMinutesModel).effort == "medium")
        #expect(try #require(MinutesModels.make(settings, effort: "low", key: { _ in "test" }) as? OpenAIMinutesModel).effort == "low")
    }

    /// 形の指定を受け付けないサービスでは、受け付けるところまで下げる
    @Test func anUnsupportedFormatIsLoweredStepByStep() async throws {
        let refused = #"{"error": {"message": "response_format is not supported"}}"#
        let server = Server([(400, refused), (400, refused), (400, #"{"error": {"message": "unknown field stream_options"}}"#), (200, Self.events(Self.json))])
        #expect(try await server.openAI(.custom).reply(system: "S", user: "U", form: form).text == Self.json)
        #expect(server.requests.map { ($0["response_format"] as? [String: Any])?["type"] as? String } == ["json_schema", "json_object", nil, nil])
        #expect(server.requests.last?["stream_options"] == nil)
        // OpenAI 以外には、知らない指定を送らない
        #expect(server.requests.allSatisfy { $0["store"] == nil && $0["reasoning_effort"] == nil })
    }

    @Test func aRejectedKeyDoesNotLowerTheFormat() async {
        let server = Server([(401, "{}")])
        await #expect { _ = try await server.openAI().reply(system: "", user: "", form: form) } throws: { if case LLMError.http(401, _) = $0 { true } else { false } }
    }

    @Test(arguments: [(413, "Request too large"), (400, "This model's maximum context length is 8192 tokens")])
    func aTooLongRequestIsRecognised(status: Int, message: String) async {
        let server = Server([(status, #"{"error": {"message": "\#(message)"}}"#)])
        await #expect { _ = try await server.openAI(.groq).reply(system: "", user: "", form: form) } throws: { if case LLMError.contextTooLong = $0 { true } else { false } }
    }

    @Test func aReplyCutByTheLimitOrTheNetworkIsMarked() async throws {
        let full = Self.events(Self.json)
        #expect(try await Server([(200, Self.events(Self.json, finish: "length"))]).openAI().reply(system: "", user: "", form: form).isCut)
        // 終わりの印が届く前に通信が切れた
        let dropped = String(full[..<full.range(of: "\n\n")!.upperBound])
        let result = try? await Server([(200, dropped)]).openAI().reply(system: "", user: "", form: form)
        #expect(result == nil || result!.isCut)
    }

    @Test func aServerThatIgnoresStreamingIsRead() async throws {
        let whole = #"{"choices": [{"finish_reason": "stop", "message": {"content": "{\"title\": \"x\"}"}}], "usage": {"prompt_tokens": 5, "completion_tokens": 2}}"#
        let reply = try await Server([(200, whole)]).openAI(.custom).reply(system: "", user: "", form: form)
        #expect(reply.text == #"{"title": "x"}"# && reply.usage.input == 5 && !reply.isCut)
    }

    @Test func claudeGetsTheSchemaAndReportsUsage() async throws {
        let server = Server([(200, #"{"stop_reason": "end_turn", "content": [{"type": "text", "text": "{}"}], "usage": {"input_tokens": 10, "cache_read_input_tokens": 100, "cache_creation_input_tokens": 1000, "output_tokens": 7}}"#)])
        var engine = ClaudeEngine(apiKey: "test", model: ClaudeModel.opus.rawValue, webSearch: false)
        engine.stream = { _, body in server.respond(body) }
        let reply = try await ClaudeMinutesModel(engine: engine).reply(system: "S", user: "U", form: form)
        #expect(reply.usage == MinutesUsage(calls: 1, input: 1_110, cached: 100, cacheWritten: 1_000, output: 7) && !reply.isCut)
        let config = try #require(server.requests.first?["output_config"] as? [String: Any])
        #expect(config["effort"] as? String == "medium" && (config["format"] as? [String: Any])?["type"] as? String == "json_schema")
        #expect(server.requests.first?["tools"] == nil)
    }

    /// 偽の claude。渡された引数と材料を残し、本物と同じ形の出来事を返す
    @Test func claudeCodeIsAskedForJSONInWords() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("koebumi-minutes-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let claude = dir.appendingPathComponent("claude")
        try Data(#"""
        #!/bin/bash
        printf '%s\n' "$@" > "$(dirname "$0")/args"
        cat > "$(dirname "$0")/input"
        echo '{"type":"result","subtype":"success","is_error":false,"num_turns":1,"stop_reason":"end_turn","result":"{\"title\":\"x\"}","usage":{"input_tokens":3,"output_tokens":4}}'
        """#.utf8).write(to: claude)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: claude.path)
        let reply = try await ClaudeCodeMinutesModel(engine: ClaudeCodeEngine(model: ClaudeModel.opus.rawValue, executable: claude)).reply(system: "SYSTEM", user: "会議の文", form: form)
        #expect(reply.text == #"{"title":"x"}"# && reply.usage.input == 3 && reply.usage.output == 4)
        let arguments = try String(contentsOf: dir.appendingPathComponent("args"), encoding: .utf8)
        #expect(arguments.contains("SYSTEM") && arguments.contains("# 出力の形") && arguments.contains("medium"))
        // 会議の文は、ほかの人からも見えるコマンドの引数には入れない
        #expect(!arguments.contains("会議の文"))
        #expect(try String(contentsOf: dir.appendingPathComponent("input"), encoding: .utf8).contains("会議の文"))
    }

    /// 偽の codex。turn/start の中身を残す
    @Test func codexGetsTheSchema() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("koebumi-minutes-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let codex = dir.appendingPathComponent("codex")
        try Data(#"""
        #!/bin/bash
        case "$*" in *"mcp list"*) echo '[]'; exit;; esac
        send() { printf '%s\n' "$1"; }
        while IFS= read -r line; do
          [[ $line =~ \"id\":([0-9]+) ]] || continue
          id=${BASH_REMATCH[1]}
          # JSON のキーの順番は起動のたびに変わるので、method の値だけを見る
          [[ $line =~ \"method\":\"([^\"]+)\" ]] || continue
          case "${BASH_REMATCH[1]}" in
            account*read) send "{\"id\":$id,\"result\":{\"account\":{\"type\":\"chatgpt\",\"planType\":\"plus\"}}}";;
            model*list) send "{\"id\":$id,\"result\":{\"data\":[]}}";;
            thread*start) send "{\"id\":$id,\"result\":{\"thread\":{\"id\":\"th\"}}}";;
            turn*start)
              printf '%s' "$line" > "$(dirname "$0")/turn"
              send "{\"id\":$id,\"result\":{\"turn\":{\"id\":\"turn1\"}}}"
              send '{"method":"item/agentMessage/delta","params":{"threadId":"th","itemId":"reply","delta":"{\"title\":\"x\"}"}}'
              send '{"method":"turn/completed","params":{"threadId":"th","turn":{"id":"turn1","status":"completed"}}}';;
            *) send "{\"id\":$id,\"result\":{}}";;
          esac
        done
        """#.utf8).write(to: codex)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: codex.path)
        let server = CodexAppServer(executable: codex)
        let reply = try await CodexMinutesModel(model: "", server: server).reply(system: "S", user: "会議の文", form: form)
        await server.stop()
        #expect(reply.text == #"{"title":"x"}"#)
        let turn = try JSONSerialization.jsonObject(with: Data(contentsOf: dir.appendingPathComponent("turn"))) as? [String: Any]
        #expect(((turn?["params"] as? [String: Any])?["outputSchema"] as? [String: Any])?["type"] as? String == "object")
    }

    // MARK: - 選ぶ

    @Test func theModelForMinutesIsSeparateFromCleanup() {
        var settings = AppSettings()
        #expect(MinutesModels.make(settings) == nil)
        settings.minutesProvider = LLMProvider.none
        #expect(MinutesModels.make(settings) == nil)
        settings.minutesProvider = .openAICompatible
        settings.compatModels["openai"] = "cleanup-model"
        #expect(MinutesModels.model(.openAICompatible, settings) == "gpt-6-luna")
        settings.minutesModels["openai"] = "minutes-model"
        #expect(MinutesModels.model(.openAICompatible, settings) == "minutes-model")
        // 手元のサービスを初めて選んだときは、整形で動いているモデルを写す
        settings.compatModels["ollama"] = "local"
        settings.minutesCompatService = .ollama
        #expect(MinutesModels.model(.openAICompatible, settings) == "local")
    }

    /// 会議の文が外に出るのに「Mac の中」と書かない
    @Test func theDestinationIsStatedTruthfully() {
        var settings = AppSettings()
        func info(_ provider: LLMProvider) -> MinutesEngineInfo { MinutesEngineInfo(provider, settings) }
        #expect(info(.openAICompatible).leavesMac == true && info(.openAICompatible).destination.contains("OpenAI"))
        #expect(info(.claudeCode).leavesMac == true && info(.codex).leavesMac == true && info(.claude).leavesMac == true)
        // 「議事録を作らない」に「Mac の中だけ」と付けると、Mac の中で作るように読める
        #expect(!info(.none).showsBadge && MinutesEngineInfo.order.filter { info($0).showsBadge }.count == MinutesEngineInfo.order.count - 1)
        settings.minutesCompatService = .openai
        settings.minutesCompatBaseURLs["openai"] = "https://proxy.example.com/v1"
        #expect(info(.openAICompatible).destination.contains("proxy.example.com"))
        settings.minutesCompatService = .ollama
        #expect(info(.openAICompatible).leavesMac == false)
        settings.minutesModels["ollama"] = "gpt-oss:120b-cloud"
        #expect(info(.openAICompatible).leavesMac == true)
        settings.minutesCompatService = .custom
        settings.minutesCompatBaseURLs["custom"] = "http://127.0.0.1.example.com/v1"
        #expect(info(.openAICompatible).leavesMac == true)
        // 手元のサーバーは、外のサービスへ中継していることがある
        settings.minutesCompatBaseURLs["custom"] = "http://localhost:4000/v1"
        #expect(info(.openAICompatible).leavesMac == nil && info(.openAICompatible).destination.contains("localhost"))
    }

    /// Codex は、自分のプロバイダーを設定していると OpenAI には送らない
    @Test func codexNamesTheProviderOnceItIsKnown() {
        let settings = AppSettings()
        #expect(MinutesEngineInfo(.codex, settings).destination.contains("OpenAI") && MinutesEngineInfo(.codex, settings).destination.contains(t("プロバイダー", "provider")))
        #expect(!MinutesEngineInfo(.codex, settings, codexUsesOwnProvider: false).destination.contains(t("プロバイダー", "provider")))
        #expect(!MinutesEngineInfo(.codex, settings, codexUsesOwnProvider: true).destination.contains("OpenAI"))
        #expect(CodexAppServer.usesOwnProvider(["requiresOpenaiAuth": false]) && !CodexAppServer.usesOwnProvider(["requiresOpenaiAuth": true]))
        #expect(!CodexAppServer.usesOwnProvider(["requiresOpenaiAuth": false, "account": ["type": "chatgpt"]]))
    }
}
