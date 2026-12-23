import Foundation
import Testing
@testable import Koebumi

private func isInterrupted(_ error: Error) -> Bool { if case LLMError.interrupted = error { true } else { false } }
private func isStatus(_ status: Int, _ error: Error) -> Bool { if case LLMError.http(status, _) = error { true } else { false } }

/// 変わったときだけ、出した文を残す
private final class Shown: Sendable {
    private let values = Locked<[String?]>([])
    var all: [String?] { values.value }
    var report: AskProgress {
        { [values] read in
            let text = read()
            values.withLock { if text != $0.last ?? nil { $0.append(text) } }
        }
    }
}

private func question(_ query: String = "一番高い山は") -> AskRequest {
    AskRequest(query: query, selection: nil, selectionEditable: false, hasFocusedTextField: false, appName: "", vocabulary: [])
}

/// ストリーミングを断ったり無視したりする、OpenAI 互換のサーバー
@Suite struct CompatibleFallbackTests {
    /// 送られた順に「stream」「whole」と、response_format の有無を残す
    private final class Server: Sendable {
        let requests = Locked<[String]>([])
        let streamed: @Sendable ([String: Any]) -> StreamedResponse
        let whole: (Int, String)

        init(whole: (Int, String) = (200, CompatibleFallbackTests.whole), streamed: @escaping @Sendable ([String: Any]) -> StreamedResponse) {
            self.streamed = streamed
            self.whole = whole
        }

        var engine: OpenAICompatibleEngine {
            var engine = OpenAICompatibleEngine(service: .custom, baseURL: "http://localhost:1/v1", model: "m", apiKey: "")
            engine.stream = { [self] _, _, body in
                #expect(body["stream"] as? Bool == true)
                requests.withLock { $0.append(body["response_format"] == nil ? "stream" : "stream+json") }
                return streamed(body)
            }
            engine.post = { [self] _, _, body in
                #expect(body["stream"] == nil)
                requests.withLock { $0.append("whole") }
                return (whole.0, Data(whole.1.utf8))
            }
            return engine
        }
    }

    private static let whole = #"{"choices":[{"message":{"content":"{\"action\":\"answer\",\"text\":\"富士山です\"}"},"finish_reason":"stop"}]}"#
    private static let events = [#"{"choices":[{"delta":{"content":"{\"action\":\"answer\",\"text\":\"富士"}}]}"#, #"{"choices":[{"delta":{"content":"山です\"}"},"finish_reason":"stop"}]}"#, "[DONE]"]

    private static func response(_ status: Int, _ chunks: [String], events: Bool = false) -> StreamedResponse {
        StreamedResponse(status: status, isEventStream: events, chunks: AsyncThrowingStream { c in
            for chunk in chunks { c.yield(Data(chunk.utf8)) }
            c.finish()
        })
    }

    private func ask(_ server: Server) async -> (Result<AskOutcome, Error>, [String?]) {
        let shown = Shown()
        do { return (.success(try await server.engine.ask(question(), onAnswer: shown.report)), shown.all) } catch { return (.failure(error), shown.all) }
    }

    @Test(arguments: [400, 404, 405, 422, 500, 501, 503]) func aServerThatRejectsStreamingIsAskedForTheWholeAnswer(status: Int) async throws {
        let server = Server { _ in Self.response(status, [#"{"error":{"message":"stream is not supported"}}"#]) }
        #expect(try await ask(server).0.get() == .answer("富士山です"))
        #expect(server.requests.value == ["stream+json", "whole"])
    }

    @Test(arguments: [401, 403, 429]) func keysAndLimitsAreToldRightAway(status: Int) async {
        let server = Server { _ in Self.response(status, ["{}"]) }
        let (result, _) = await ask(server)
        #expect { try result.get() } throws: { isStatus(status, $0) }
        #expect(server.requests.value == ["stream+json"])
    }

    /// やり直しでも失敗したら、やり直しのエラーを見せる
    @Test func theErrorOfTheSecondTryIsTold() async {
        let server = Server(whole: (404, #"{"error":{"message":"no such model"}}"#)) { _ in Self.response(500, ["{}"]) }
        let (result, _) = await ask(server)
        #expect { try result.get() } throws: { if case LLMError.http(404, "no such model") = $0 { true } else { false } }
    }

    /// response_format が理由なら、指定を外してストリーミングを続ける
    @Test func aModelWithoutJSONModeStillStreams() async throws {
        let server = Server { body in
            body["response_format"] == nil ? Self.response(200, Self.events.map { "data: \($0)\n\n" }, events: true)
                : Self.response(400, [#"{"error":{"message":"response_format is not supported"}}"#])
        }
        let (result, shown) = await ask(server)
        #expect(try result.get() == .answer("富士山です"))
        #expect(shown == ["富士", "富士山です"] && server.requests.value == ["stream+json", "stream"])
    }

    @Test(arguments: ["", "\n", ": ok\n\n", "event: message\n", "id: 1\n", "retry: 3000\n\n", "\u{FEFF}", "\u{FEFF}id: 1\n"]) func eventsAreReadWithoutTheContentType(lead: String) async throws {
        let server = Server { _ in Self.response(200, [lead + "da", "ta: \(Self.events[0])\n\n", "data: \(Self.events[1])\n\n"]) }
        let (result, shown) = await ask(server)
        #expect(try result.get() == .answer("富士山です"))
        #expect(shown == ["富士", "富士山です"] && server.requests.value == ["stream+json"])
    }

    @Test(arguments: [1, 2, 3, 4, 5]) func theFirstLineCanArriveInPieces(split: Int) async throws {
        let bytes = Array("\u{FEFF}id: 1\ndata: \(Self.events[0])\n\ndata: \(Self.events[1])\n\n".utf8)
        for isEvents in [true, false] {
            let server = Server { _ in
                StreamedResponse(status: 200, isEventStream: isEvents, chunks: AsyncThrowingStream { c in
                    c.yield(Data(bytes[..<split]))
                    c.yield(Data(bytes[split...]))
                    c.finish()
                })
            }
            #expect(try await ask(server).0.get() == .answer("富士山です"))
        }
    }

    /// JSON の指示に従わず、JSON の例を含む文で答えるモデル。途中で出した文が、最後に消えない
    @Test(arguments: [true, false]) func anExampleInThePlainAnswerDoesNotEraseIt(streams: Bool) async throws {
        let text = #"JSON は、キーと値を波かっこで囲んで書く形式です。設定ファイルや通信でよく使われていて、人にも読みやすいのが特徴です。例えば {"name": "太郎"} のように書きます。"#
        let quoted = String(decoding: try JSONEncoder().encode(text), as: UTF8.self)
        for reason in ["stop", "length"] {
            let server = Server { _ in
                streams ? Self.response(200, [#"data: {"choices":[{"delta":{"content":\#(quoted)},"finish_reason":"\#(reason)"}]}"# + "\n\n"], events: true)
                    : Self.response(200, [#"{"choices":[{"message":{"content":\#(quoted)},"finish_reason":"\#(reason)"}]}"#])
            }
            let (result, shown) = await ask(server)
            #expect(shown == (streams || reason == "length" ? [text] : []))
            if reason == "stop" { #expect(try result.get() == .answer(text)) } else { #expect { try result.get() } throws: { isInterrupted($0) } }
        }
    }

    @Test func aServerThatIgnoresStreamingIsUnderstood() async throws {
        let server = Server { _ in Self.response(200, ["{\"choices\"", String(Self.whole.dropFirst(10))]) }
        #expect(try await ask(server).0.get() == .answer("富士山です"))
        #expect(server.requests.value == ["stream+json"])
    }

    /// 長さの上限で切れた回答は、まとめて届いても、届いた分を出して「途中で切れた」扱いにする
    @Test(arguments: [#"{\"action\":\"answer\",\"text\":\"書きかけ"#, "書きかけ"]) func aCutWholeAnswerKeepsWhatArrived(content: String) async {
        let server = Server { _ in Self.response(200, [#"{"choices":[{"message":{"content":"\#(content)"},"finish_reason":"length"}]}"#]) }
        let (result, shown) = await ask(server)
        #expect { try result.get() } throws: { isInterrupted($0) }
        #expect(shown == ["書きかけ"])
    }

    @Test func aCutReplacementIsNotShownAsAnAnswer() async {
        let server = Server { _ in
            Self.response(200, [#"data: {"choices":[{"delta":{"content":"{\"action\":\"replace\",\"text\":\"書きかけ"},"finish_reason":"stop"}]}"# + "\n\ndata: [DONE]\n\n"], events: true)
        }
        let (result, shown) = await ask(server)
        #expect(throws: LLMError.self) { try result.get() }
        #expect(shown.isEmpty)
    }

    @Test func serverErrorsAreNotSentAgainWhenStreaming() async throws {
        let url = URL(string: "http://localhost")!
        for (serverErrors, expected) in [(false, 1), (true, 2)] {
            var count = 0
            let (_, http) = try await HTTP.retrying(serverErrors: serverErrors) {
                count += 1
                return ("", HTTPURLResponse(url: url, statusCode: count == 1 ? 503 : 200, httpVersion: nil, headerFields: ["retry-after": "0.01"]))
            }
            #expect(count == expected && http?.statusCode == (serverErrors ? 200 : 503))
        }
    }
}

/// 10 万字の回答を、2 万回に分けて受け取る時間。ほかのテストの負荷で揺れないよう CPU 時間で測る
@Suite(.serialized) struct LongAnswerTests {
    private static let count = 20_000

    fileprivate func seconds(_ body: () async throws -> Void) async rethrows -> Double {
        let start = clock()
        try await body()
        return Double(clock() - start) / Double(CLOCKS_PER_SEC)
    }

    /// 1 秒に 20 回だけ読み出す（画面に出すときと同じ）
    private final class Reader: Sendable {
        private struct State {
            var next = ContinuousClock.now
            var reads = 0
            var last: @Sendable () -> String? = { nil }
        }

        private let state = Locked(State())
        var reads: Int { state.value.reads }
        var last: String? { state.value.last() }
        var report: AskProgress {
            { [state] read in
                let due = state.withLock { s in
                    s.last = read
                    guard .now >= s.next else { return false }
                    s.next = .now + .milliseconds(50)
                    s.reads += 1
                    return true
                }
                if due { _ = read() }
            }
        }
    }

    private static func response(_ events: [String]) -> StreamedResponse {
        StreamedResponse(status: 200, isEventStream: true, chunks: AsyncThrowingStream { c in
            for event in events { c.yield(Data("data: \(event)\n\n".utf8)) }
            c.finish()
        })
    }

    @Test func aLongAnswerStaysCheapToReceive() async throws {
        let answer = String(repeating: "長い回答。", count: Self.count)
        let deltas = (0..<Self.count).map { _ in #"{"choices":[{"delta":{"content":"長い回答。"}}]}"# }
        let compatible = [#"{"choices":[{"delta":{"content":"{\"action\":\"answer\",\"text\":\""}}]}"#] + deltas + [#"{"choices":[{"delta":{"content":"\"}"},"finish_reason":"stop"}]}"#]
        var engine = OpenAICompatibleEngine(service: .custom, baseURL: "http://localhost:1/v1", model: "m", apiKey: "")
        engine.stream = { _, _, _ in Self.response(compatible) }
        let claudeEvents = [#"{"type":"message_start","message":{}}"#, #"{"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}"#]
            + (0..<Self.count).map { _ in #"{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"長い回答。"}}"# }
            + [#"{"type":"message_delta","delta":{"stop_reason":"end_turn"}}"#, #"{"type":"message_stop"}"#]
        var claude = ClaudeEngine(apiKey: "test", model: ClaudeModel.opus.rawValue, webSearch: false)
        claude.stream = { _, _ in Self.response(claudeEvents) }
        for (name, engine) in [("OpenAI 互換", engine as LLMEngine), ("Claude", claude)] {
            let reader = Reader()
            var outcome: AskOutcome?
            let time = try await seconds { outcome = try await engine.ask(question(), onAnswer: reader.report) }
            #expect(outcome == .answer(answer))
            print("10 万字を 2 万回に分けて受け取る（\(name)）: \(Int(time * 1000)) ms、文を作った回数 \(reader.reads)")
            #expect(reader.last == answer)
            #expect(time < 5)
        }
    }
}

extension LongAnswerTests {
    /// 長く考えるローカルの推論モデル。閉じるタグを、届くたびに最初から探し直さない
    @Test func aLongThoughtStaysCheapToRead() async {
        var reader = StreamedAskJSON("<think>")
        let time = await seconds {
            for _ in 0..<20_000 { reader.append("考えて ") }
            for piece in ["</thi", "nk", #">{"action":"answer","text":"x"}"#] { reader.append(piece) }
        }
        print("考えている部分を 2 万回に分けて読む: \(Int(time * 1000)) ms")
        #expect(reader.answer == "x")
        #expect(time < 3)
    }

    /// 長い回答と、例をたくさん含む文。例と決まるたびに読み直しても、全体を読み直すことはない
    @Test func longRepliesAreReadInLinearTime() async {
        let example = #"例えば {"action": "insert", "text": "こんにちは"} のように書きます。"#
        for (name, text) in [("回答 8 万字", #"{"action":"answer","text":""# + String(repeating: "長い回答。", count: 16_000) + #""}"#), ("例を 1,000 個含む文", String(repeating: example, count: 1_000)),
                             ("閉じない例を 1 万個含む文", String(repeating: #"{"text": "#, count: 10_000)), ("空白が 8 万字続く", "```json\n" + String(repeating: " ", count: 80_000)),
                             ("</think> の後の例を 5,000 個含む文", String(repeating: #"</think>{"n":1,"action":"insert","text":"a"} "#, count: 5_000) + "です"), ("{ を 8 万個含む文", "文" + String(repeating: "{", count: 80_000))] {
            var pieces: [String] = [], rest = Substring(text)
            while !rest.isEmpty {
                pieces.append(String(rest.prefix(5)))
                rest = rest.dropFirst(5)
            }
            var reader = StreamedAskJSON()
            let time = await seconds {
                for piece in pieces { reader.append(piece) }
                _ = reader.finished()
            }
            print("\(name)を \(pieces.count) 回に分けて読む: \(Int(time * 1000)) ms")
            #expect(reader.finished() == StreamedAskJSON(text).finished())
            #expect(time < 3)
        }
    }
}

/// 偽の codex を動かして、差分の組み立てと取り消しを確かめる
@Suite(.serialized) struct CodexStreamTests {
    /// 受け取った要求の名前を log に残し、返答を 4 つに分けて書く。slow なら、2 つ目の後で止まる
    private static let script = #"""
    #!/bin/bash
    case "$*" in *"mcp list"*) echo '[]'; exit;; esac
    log="$(dirname "$0")/log"
    send() { printf '%s\n' "$1"; }
    delta() { send "{\"method\":\"item/agentMessage/delta\",\"params\":{\"threadId\":\"th\",\"itemId\":\"$1\",\"delta\":\"$2\"}}"; }
    while IFS= read -r line; do
      [[ $line =~ \"id\":([0-9]+) ]] || continue
      id=${BASH_REMATCH[1]}
      # JSON のキーの順番は起動のたびに変わるので、method の値だけを見る
      [[ $line =~ \"method\":\"([^\"]+)\" ]] || continue
      case "${BASH_REMATCH[1]}" in
        account*read) send "{\"id\":$id,\"result\":{\"account\":{\"type\":\"chatgpt\",\"planType\":\"plus\"}}}";;
        model*list) send "{\"id\":$id,\"result\":{\"data\":[]}}";;
        thread*start) send "{\"id\":$id,\"result\":{\"thread\":{\"id\":\"th\"}}}";;
        turn*interrupt) echo "interrupt ${line//[^a-zA-Z0-9]/ }" >> "$log"; send "{\"id\":$id,\"result\":{}}";;
        turn*start)
          send "{\"id\":$id,\"result\":{\"turn\":{\"id\":\"turn1\"}}}"
          send '{"method":"turn/started","params":{"threadId":"th","turn":{"id":"turn1"}}}'
          delta note '調べています'
          delta reply '{\"action\":\"answer\",\"te'
          delta reply 'xt\":\"富士'
          [ -e "$(dirname "$0")/slow" ] && continue
          sleep 0.2
          delta reply '山です\"}'
          send '{"method":"turn/completed","params":{"threadId":"th","turn":{"id":"turn1","status":"completed"}}}';;
        *) send "{\"id\":$id,\"result\":{}}";;
      esac
    done
    """#

    private let dir = FileManager.default.temporaryDirectory.appendingPathComponent("koebumi-codex-\(UUID().uuidString)")

    private func server(slow: Bool) throws -> CodexAppServer {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let codex = dir.appendingPathComponent("codex")
        try Data(Self.script.utf8).write(to: codex)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: codex.path)
        if slow { try Data().write(to: dir.appendingPathComponent("slow")) }
        return CodexAppServer(executable: codex)
    }

    @Test func piecesOfTheLastMessageBecomeTheAnswer() async throws {
        let server = try server(slow: false), shown = Shown()
        let raw = try await server.complete(system: "s", user: "u", model: "", onAnswer: shown.report)
        await server.stop()
        #expect(shown.all == ["富士", "富士山です"])
        #expect(try Prompts.outcome(json: raw, request: question()) == .answer("富士山です"))
        try? FileManager.default.removeItem(at: dir)
    }

    @Test func cancellingStopsTheTurn() async throws {
        let server = try server(slow: true), shown = Shown()
        let task = Task { try await server.complete(system: "s", user: "u", model: "", onAnswer: shown.report) }
        for _ in 0..<500 where shown.all.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        #expect(shown.all == ["富士"])
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        let log = dir.appendingPathComponent("log")
        for _ in 0..<300 where !FileManager.default.fileExists(atPath: log.path) { try await Task.sleep(for: .milliseconds(10)) }
        let interrupted = (try? String(contentsOf: log, encoding: .utf8)) ?? ""
        #expect(interrupted.contains("turn1") && interrupted.contains("th"))
        await server.stop()
        try? FileManager.default.removeItem(at: dir)
    }
}

/// 出力が止まったコマンドだけを打ち切る
@Suite struct SilenceTests {
    private func run(_ script: String, silence: @escaping @Sendable () -> TimeInterval, timeout: TimeInterval = 20) async throws -> (CommandLineTool.Output, TimeInterval) {
        let start = Date()
        let out = try await CommandLineTool.run(URL(fileURLWithPath: "/bin/bash"), arguments: ["-c", script], timeout: timeout, silence: silence, onOutput: { _ in })
        return (out, Date().timeIntervalSince(start))
    }

    @Test func outputKeepsItRunning() async throws {
        // 全体では silence より長い
        let (out, time) = try await run("for i in 1 2 3 4 5 6 7 8; do echo $i; sleep 0.25; done", silence: { 1.5 })
        #expect(!out.timedOut && out.status == 0 && time > 1.6)
    }

    @Test func silenceStopsIt() async throws {
        let (out, time) = try await run("echo 1; exec sleep 15", silence: { 0.6 })
        #expect(out.timedOut && time < 8 && out.stdout == Data("1\n".utf8))
    }

    /// 書き始めると待つ時間が短くなる。長いほうの時間が過ぎるまで待ち続けない
    @Test func aShorterLimitAppliesFromThatOutput() async throws {
        let wrote = Locked(false), start = Date()
        let out = try await CommandLineTool.run(URL(fileURLWithPath: "/bin/bash"), arguments: ["-c", "sleep 0.5; echo a; exec sleep 15"], timeout: 20,
                                                silence: { wrote.value ? 0.6 : 5 }, onOutput: { _ in wrote.value = true })
        let time = Date().timeIntervalSince(start)
        #expect(out.timedOut && time > 1 && time < 4, "\(time)")
    }

    @Test func theWholeTimeIsLimitedToo() async throws {
        let (out, time) = try await run("while true; do echo 1; sleep 0.1; done", silence: { 10 }, timeout: 0.8)
        #expect(out.timedOut && time < 8)
    }

    @Test func aStalledClaudeCodeIsToldApartFromNoReply() {
        #expect(ClaudeCodeEngine.timedOut(hasWritten: true).localizedDescription != ClaudeCodeEngine.timedOut(hasWritten: false).localizedDescription)
        var stream = ClaudeCodeStream()
        _ = stream.receive(Data((#"{"type":"system","subtype":"init"}"# + "\n" + #"{"type":"stream_event","event":{"type":"message_start"}}"# + "\n").utf8))
        #expect(!stream.hasWritten)
        _ = stream.receive(Data((#"{"type":"stream_event","event":{"type":"content_block_delta","delta":{"type":"text_delta","text":"a"}}}"# + "\n").utf8))
        #expect(stream.hasWritten)
    }
}
