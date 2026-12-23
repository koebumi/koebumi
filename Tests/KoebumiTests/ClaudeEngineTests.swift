import Foundation
import Testing
@testable import Koebumi

@Suite struct ClaudeEngineTests {
    /// 決まった応答を順に返し、送った本文を覚えておく
    private final class Server: @unchecked Sendable {
        private let lock = NSLock()
        private var replies: [String]
        private var bodies: [[String: Any]] = []

        init(_ replies: [String]) { self.replies = replies }

        var requests: [[String: Any]] { lock.withLock { bodies } }

        func engine(model: String = ClaudeModel.opus.rawValue) -> ClaudeEngine {
            var engine = ClaudeEngine(apiKey: "test", model: model, webSearch: true)
            engine.post = { [self] _, body in
                lock.withLock {
                    bodies.append(body)
                    return (200, Data(replies.removeFirst().utf8))
                }
            }
            return engine
        }
    }

    private static let failed = #"{"stop_reason": "schema_enforcement_failed", "content": [{"type": "tool_use", "id": "1", "name": "open_url", "input": {"url": "https://bad.example", "description": "x"}}]}"#
    private static let opened = #"{"stop_reason": "tool_use", "content": [{"type": "tool_use", "id": "2", "name": "open_url", "input": {"url": "https://good.example", "description": "x"}}]}"#

    private let question = AskRequest(query: "開いて", selection: nil, selectionEditable: false, hasFocusedTextField: false, appName: "Safari", vocabulary: [])

    private func isBadResponse(_ error: Error) -> Bool {
        if case LLMError.badResponse = error { return true }
        return false
    }

    @Test func aResponseThatBrokeTheSchemaIsDiscardedAndSentAgainOnce() async throws {
        let server = Server([Self.failed, Self.opened])
        guard case .openURL(let url, _) = try await server.engine().ask(question) else {
            Issue.record("expected openURL")
            return
        }
        #expect(url.absoluteString == "https://good.example")
        #expect(server.requests.count == 2)
    }

    @Test func aSecondBrokenResponseIsAnError() async {
        let server = Server([Self.failed, Self.failed, Self.opened])
        await #expect { _ = try await server.engine().ask(question) } throws: { isBadResponse($0) }
        #expect(server.requests.count == 2)
    }

    @Test func aToolCallCutOffByTheLengthLimitIsNotRun() async {
        let server = Server([Self.opened.replacingOccurrences(of: #""stop_reason": "tool_use""#, with: #""stop_reason": "max_tokens""#)])
        await #expect { _ = try await server.engine().ask(question) } throws: { isBadResponse($0) }
    }

    /// 再処理のように、届いた分を見せない呼び出しでも、切れた回答を成功にしない
    @Test(arguments: ["max_tokens", "model_context_window_exceeded"]) func aCutAnswerIsNotASuccess(reason: String) async {
        let server = Server([#"{"stop_reason": "\#(reason)", "content": [{"type": "text", "text": "書きかけ"}]}"#])
        await #expect { _ = try await server.engine().ask(question) } throws: { if case LLMError.interrupted = $0 { true } else { false } }
    }

    /// 途中で切れた訳や整形を、終わったものとして入力しない
    @Test func aCutPolishIsNotASuccess() async {
        let request = PolishRequest(transcript: "書きかけの文です", mode: .dictate, sourceLanguages: ["ja-JP"], targetLanguage: nil, appName: "", category: .other, styleDescription: "", vocabulary: [], corrections: [])
        let server = Server([#"{"stop_reason": "max_tokens", "content": [{"type": "text", "text": "書きかけ"}]}"#])
        func isInterrupted(_ error: Error) -> Bool { if case LLMError.interrupted = error { true } else { false } }
        await #expect { _ = try await server.engine().polish(request) } throws: { isInterrupted($0) }
        var local = OpenAICompatibleEngine(service: .custom, baseURL: "http://localhost:1/v1", model: "m", apiKey: "")
        local.post = { _, _, _ in (200, Data(#"{"choices": [{"finish_reason": "length", "message": {"content": "書きかけ"}}]}"#.utf8)) }
        let engine = local
        await #expect { _ = try await engine.polish(request) } throws: { isInterrupted($0) }
    }

    @Test(arguments: ClaudeModel.allCases) func everyModelUsesTheSameWebSearch(model: ClaudeModel) async throws {
        let server = Server([#"{"stop_reason": "end_turn", "content": [{"type": "text", "text": "はい"}]}"#])
        guard case .answer("はい") = try await server.engine(model: model.rawValue).ask(question) else {
            Issue.record("expected an answer")
            return
        }
        let tools = server.requests[0]["tools"] as? [[String: Any]] ?? []
        #expect(tools.first?["type"] as? String == "web_search_20260318")
    }
}
