import Foundation
import Testing
@testable import Koebumi

private final class Progress: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String?] = []
    var all: [String?] { lock.withLock { values } }
    /// 届くたびに読み出し、変わったときだけ残す
    var report: AskProgress {
        { [self] read in
            let text = read()
            lock.withLock { if text != values.last ?? nil { values.append(text) } }
        }
    }
}

private func request(_ query: String = "教えて", history: [AskTurn] = []) -> AskRequest {
    AskRequest(query: query, selection: nil, selectionEditable: false, hasFocusedTextField: false, appName: "Safari", vocabulary: [], history: history)
}

private func isInterrupted(_ error: Error) -> Bool { if case LLMError.interrupted = error { true } else { false } }
private func isRefused(_ error: Error) -> Bool { if case LLMError.refused = error { true } else { false } }

/// 届いている途中の JSON から、回答だけを取り出す
@Suite struct StreamedAskJSONTests {
    /// 1 字ずつ渡して、出てきた回答をすべて返す
    private func answers(_ json: String) -> [String] {
        var reader = StreamedAskJSON()
        var shown: [String] = []
        for c in json.unicodeScalars {
            reader.append(String(c))
            if let answer = reader.answer, answer != shown.last { shown.append(answer) }
        }
        return shown
    }

    @Test(arguments: [
        (#"{"action":"answer","text":"一行目\n\"引用\" と \\ と \/ と \t。","url":""}"#, "一行目\n\"引用\" と \\ と / と \t。"),
        (#"{"action":"answer","text":"\u5bcc\u58eb\u5c71 \ud83d\ude00 \u0041"}"#, "富士山 😀 A"),
        ("```json\n{\"action\": \"answer\", \"text\": \"囲み\"}\n```", "囲み"),
        (#"<think>{"action":"x"}</think> {"action":"answer","text":"考えた後"}"#, "考えた後"),
        (#"{"url":"","text":"キーの順が違う","action":"answer"}"#, "キーの順が違う"),
        (#"{"n":[1,{"text":"違う"}],"b":true,"action":"answer","text":"使わない値がある"}"#, "使わない値がある"),
    ])
    func theWholeAnswerArrivesInAnySplit(json: String, expected: String) {
        let shown = answers(json)
        #expect(shown.last == expected)
        // 途中の文は、どれも最後の文の書きかけになっている（エスケープの途中の字を出さない）
        for text in shown { #expect(expected.hasPrefix(text), "\(text)") }
        #expect(StreamedAskJSON(json).answer == expected)
    }

    @Test func half_escapes_areHeldBack() {
        #expect(StreamedAskJSON(#"{"action":"answer","text":"あ\"#).answer == "あ")
        #expect(StreamedAskJSON(#"{"action":"answer","text":"あ\u30"#).answer == "あ")
        #expect(StreamedAskJSON(#"{"action":"answer","text":"あ\ud83d"#).answer == "あ")
        #expect(StreamedAskJSON(#"{"action":"answer","text":"あ\ud83d\ude"#).answer == "あ")
        #expect(StreamedAskJSON(#"{"action":"answer","text":"あ\ud83d\ude00"#).answer == "あ😀")
        // 4 けたそろわない \u が、閉じる " を飲み込まない
        #expect(StreamedAskJSON(#"{"action":"answer","text":"あ\u30"}"#).finished() == .json(action: "answer", text: #"あ\u30"#, url: ""))
    }

    @Test(arguments: ["replace", "insert", "open_url"])
    func otherActionsAreNeverShown(action: String) {
        #expect(answers(#"{"action":"\#(action)","text":"置き換える文","url":"https://example.com"}"#).isEmpty)
        #expect(answers(#"{"text":"置き換える文","url":"","action":"\#(action)"}"#).isEmpty)
    }

    @Test func nothingIsShownBeforeTheActionIsKnown() {
        #expect(StreamedAskJSON(#"{"text":"まだ分からない","#).answer == nil)
        #expect(StreamedAskJSON(#"{"action":"ans"#).answer == nil)
        #expect(StreamedAskJSON("```").answer == nil)
    }

    @Test func plainTextIsShownOnceItIsClearlyNotAPreamble() {
        let text = String(repeating: "これはふつうの文です。", count: 12)
        let shown = answers(text)
        #expect(shown.last == text)
        #expect(shown.allSatisfy { $0.count >= StreamedAskJSON.plainThreshold && text.hasPrefix($0) })
        #expect(answers("短い文").isEmpty)
        // 前置きの後の JSON は例かもしれないので、届いている間は出さない
        #expect(answers("次の JSON です: {\"action\":\"answer\",\"text\":\"本文\"}").isEmpty)
    }
}

/// 全部届いた後（または途中で終わった後）の、JSON の読み方
@Suite struct AskOutcomeTests {
    private func read(_ json: String) -> (Result<AskOutcome, Error>, [String?]) {
        let progress = Progress()
        return (Result { try Prompts.outcome(json: json, request: AskRequest(query: "q", selection: "x", selectionEditable: true, hasFocusedTextField: false, appName: "", vocabulary: []), onAnswer: progress.report) }, progress.all)
    }

    @Test(arguments: [#"{"action":"answer","text":"書きかけ"#, #"{"action":"Answer","text":"書きかけ\u30"#])
    func aCutAnswerIsShownAsCut(json: String) {
        let (result, shown) = read(json)
        #expect { try result.get() } throws: { isInterrupted($0) }
        #expect(shown == ["書きかけ"])
    }

    @Test(arguments: [
        #"{"action":"replace","text":"書きかけ"#, #"{"action":"insert","text":"書きかけ"#, #"{"action":"open_url","text":"書きかけ"#,
        #"{"action":"repl"#, #"{"action":"answer""#,
        // text は閉じていても、文書や画面を変える動作は、{ が閉じるまで実行しない
        #"{"action":"replace","text":"全部ある""#, #"{"text":"全部ある","action":"replace""#, #"{"action":"open_url","text":"全部ある","url":"https://example.com""#,
        // action が届く前に切れた。置き換えに使う文かもしれない
        #"{"text":"書きかけ"#,
    ])
    func otherActionsFailWithoutShowingTheText(json: String) {
        let (result, shown) = read(json)
        #expect(throws: LLMError.self) { try result.get() }
        #expect(shown.isEmpty)
    }

    /// 切れたとは分からず、回答の text が最後まで届いていれば、{ が閉じていなくても使う
    @Test(arguments: [#"{"action":"answer","text":"全部ある""#, #"{"text":"全部ある","action":"answer""#, #"{"text":"全部ある"}"#,
                      #"{"text":"全部ある""#, #"{"text":"全部ある","url":"htt"#, #"{"text":"全部ある","action":"ans"#])
    func aFinishedTextIsUsedEvenIfTheObjectIsNotClosed(json: String) throws {
        #expect(try read(json).0.get() == .answer("全部ある"))
    }
}

@Suite struct AskDestinationTests {
    private func turn(_ destination: AskDestination?) -> AskTurn { AskTurn(question: "q", answer: "a", selection: "s", destination: destination) }
    private func compatible(_ url: String, service: CompatService = .custom, model: String = "m") -> AskDestination {
        OpenAICompatibleEngine(service: service, baseURL: url, model: model, apiKey: "").destination
    }

    @Test func onlyTheSameDestinationKeepsTheConversation() {
        let apple = AppleLLMEngine().destination
        #expect(AskHistory.carried([turn(apple), turn(apple)], to: apple).count == 2)
        #expect(AskHistory.carried([turn(apple)], to: ClaudeCodeEngine(model: "x").destination).isEmpty)
        // 1 つでも違うか、分からなければ、どれも渡さない
        #expect(AskHistory.carried([turn(nil), turn(apple)], to: apple).isEmpty)
        #expect(AskHistory.carried([turn(CodexEngine(model: "").destination), turn(apple)], to: apple).isEmpty)
    }

    @Test func theModelDoesNotMatterButTheHostDoes() {
        #expect(ClaudeCodeEngine(model: "a").destination == ClaudeCodeEngine(model: "b").destination)
        #expect(ClaudeCodeEngine(model: "a").destination != ClaudeEngine(apiKey: "", model: "a", webSearch: false).destination)
        let local = compatible("http://localhost:1234/v1")
        #expect(local == compatible("http://LOCALHOST:1234/v2/", model: "other"))
        #expect(local != compatible("https://api.example.com/v1"))
        #expect(local != compatible("http://localhost:4000/v1"))
        #expect(local != compatible("http://localhost:1234/v1", service: .ollama))
        #expect(compatible("https://api.example.com/v1") == compatible("https://api.example.com:443"))
    }

    /// Ollama のクラウドのモデルは、この Mac のサーバーを通ってクラウドで動く
    @Test(arguments: ["gpt-oss:120b-cloud", "glm-4.6:cloud", "GPT-OSS:20b-Cloud "]) func aCloudModelOnTheLocalServerIsAnotherDestination(model: String) {
        let url = "http://localhost:11434/v1"
        let local = compatible(url, service: .ollama, model: "gemma3")
        let cloud = compatible(url, service: .ollama, model: model)
        #expect(cloud != local)
        #expect(cloud == compatible(url, service: .ollama, model: "other:cloud"))
        #expect(local == compatible(url, service: .ollama, model: "cloud-notes:4b"))
    }
}

@Suite struct AskHistoryTests {
    /// 途中で終わったことは、回答の文に混ぜず、次の質問の側で伝える
    @Test func aPartialAnswerIsToldToTheModel() {
        var cut = AskTurn(question: "一番高い山は", answer: "富士", isPartial: true)
        let note = Prompts.cutOffNote
        var request = request("続きは", history: [cut, AskTurn(question: "2 番目は", answer: "北岳です")])
        #expect(Prompts.previousMessages(request.history).map { $0.user.contains(note) } == [false, true])
        #expect(!Prompts.askUser(request, embedsHistory: false).contains(note))
        request.history = [cut]
        #expect(Prompts.askUser(request, embedsHistory: false).contains(note))
        cut.answer = String(repeating: "長い回答", count: 500)
        #expect(AskHistory.fit([cut], limit: 200).first?.isPartial == true)
    }

    private func turn(_ n: Int, length: Int, selection: String? = nil) -> AskTurn {
        AskTurn(question: "質問\(n)", answer: String(repeating: "あ", count: length), selection: selection)
    }

    @Test func oldTurnsAreDroppedFirst() {
        let turns = (1...5).map { turn($0, length: 100) }
        #expect(AskHistory.fit(turns, limit: 10_000) == turns)
        #expect(AskHistory.fit(turns, limit: 250).map(\.question) == ["質問4", "質問5"])
        #expect(AskHistory.fit([], limit: 100).isEmpty)
        #expect(AskHistory.fit(turns, limit: 0).isEmpty)
    }

    @Test func theSelectionIsDroppedBeforeTheAnswer() {
        let kept = AskHistory.fit([turn(1, length: 100, selection: String(repeating: "選", count: 500))], limit: 200)
        #expect(kept == [turn(1, length: 100)])
    }

    /// 途中だけが抜けると、話のつながりが分からなくなる
    @Test func nothingOlderThanADroppedTurnIsKept() {
        let kept = AskHistory.fit([turn(1, length: 10), turn(2, length: 1000), turn(3, length: 50)], limit: 300)
        #expect(kept.map(\.question) == ["質問3"])
    }

    @Test(arguments: [80, 200, 1500]) func aLongLastTurnIsShortenedToFit(limit: Int) throws {
        let answer = "始まり" + String(repeating: "あbc ", count: 5000) + "終わり"
        let kept = AskHistory.fit([AskTurn(question: "質問", answer: answer)], limit: limit)
        let last = try #require(kept.first)
        #expect(AskHistory.tokens(last) <= limit)
        #expect(last.answer.hasPrefix("始まり") && last.answer.hasSuffix("終わり") && last.answer.contains("…"))
    }
}

@Suite struct ServerSentEventsTests {
    @Test(arguments: [1, 2, 3, 7, 1000]) func eventsSurviveAnySplit(size: Int) {
        // U+2028 は JSON の文字列にそのまま入ることがあり、行の区切りではない
        let bytes = Array(": ping\r\nevent: a\r\ndata: {\"t\":\"あ\u{2028}い\"}\r\n\r\ndata:一\ndata: 二\n\n\n\ndata: [DONE]".utf8)
        var parser = SSEParser()
        var events: [String] = []
        for start in stride(from: 0, to: bytes.count, by: size) {
            events += parser.append(bytes[start..<min(bytes.count, start + size)])
        }
        #expect(events == ["{\"t\":\"あ\u{2028}い\"}", "一\n二"])
        #expect(parser.finish() == "[DONE]")
        #expect(parser.finish() == nil)
    }
}

@Suite struct ClaudeStreamingTests {
    /// 決まった SSE を順に返す
    private final class Server: @unchecked Sendable {
        private let lock = NSLock()
        private var replies: [[String]]
        private var bodies: [[String: Any]] = []
        var requests: [[String: Any]] { lock.withLock { bodies } }

        init(_ replies: [[String]]) { self.replies = replies }

        func engine() -> ClaudeEngine {
            var engine = ClaudeEngine(apiKey: "test", model: ClaudeModel.opus.rawValue, webSearch: true)
            engine.stream = { [self] _, body in
                let events = lock.withLock {
                    bodies.append(body)
                    return replies.removeFirst()
                }
                let chunks = AsyncThrowingStream<Data, Error> { c in
                    for event in events { c.yield(Data("data: \(event)\n\n".utf8)) }
                    c.finish()
                }
                return StreamedResponse(status: 200, isEventStream: true, chunks: chunks)
            }
            return engine
        }
    }

    private static let start = #"{"type":"message_start","message":{"id":"m","role":"assistant","content":[],"stop_reason":null}}"#
    private static func block(_ index: Int, _ json: String) -> String { #"{"type":"content_block_start","index":\#(index),"content_block":\#(json)}"# }
    private static func text(_ index: Int, _ text: String) -> String { #"{"type":"content_block_delta","index":\#(index),"delta":{"type":"text_delta","text":"\#(text)"}}"# }
    private static func input(_ index: Int, _ json: String) -> String {
        let quoted = String(decoding: try! JSONEncoder().encode(json), as: UTF8.self)
        return #"{"type":"content_block_delta","index":\#(index),"delta":{"type":"input_json_delta","partial_json":\#(quoted)}}"#
    }
    private static func stop(_ index: Int) -> String { #"{"type":"content_block_stop","index":\#(index)}"# }
    private static func end(_ reason: String, _ extra: String = "") -> [String] {
        [#"{"type":"message_delta","delta":{"stop_reason":"\#(reason)"\#(extra)}}"#, #"{"type":"message_stop"}"#]
    }
    private static let textBlock = #"{"type":"text","text":""}"#
    private static let a = String(repeating: "前半の文です。", count: 12)
    private static let b = String(repeating: "後半の文です。", count: 12)
    private static let opening = #"{"type":"tool_use","id":"t","name":"open_url","input":{}}"#

    private func ask(_ replies: [[String]]) async -> (Result<AskOutcome, Error>, [String?], Server) {
        let server = Server(replies), progress = Progress()
        do {
            return (.success(try await server.engine().ask(request(), onAnswer: progress.report)), progress.all, server)
        } catch {
            return (.failure(error), progress.all, server)
        }
    }

    @Test func theAnswerGrowsAsItArrives() async throws {
        let (result, shown, server) = await ask([[Self.start, #"{"type":"ping"}"#, Self.block(0, #"{"type":"thinking","thinking":""}"#), Self.stop(0),
                                                  Self.block(1, Self.textBlock), Self.text(1, Self.a), Self.text(1, Self.b), Self.stop(1)] + Self.end("end_turn")])
        #expect(try result.get() == .answer(Self.a + Self.b))
        #expect(shown == [Self.a, Self.a + Self.b])
        #expect(server.requests[0]["stream"] as? Bool == true)
    }

    private func open(after preamble: String) async throws -> [String?] {
        let (result, shown, _) = await ask([[Self.start, Self.block(0, Self.textBlock), Self.text(0, "開きます。"), Self.text(0, preamble), Self.stop(0),
                                             Self.block(1, Self.opening), Self.input(1, #"{"url":"https://exa"#), Self.input(1, #"mple.com","description":"例"}"#), Self.stop(1)] + Self.end("tool_use")])
        #expect(try result.get() == .openURL(URL(string: "https://example.com")!, "例"))
        return shown
    }

    @Test(arguments: ["選択された文を丁寧な表現に書き換えます。", "選択された文を、社外の方にも失礼のない丁寧な表現に書き換えます。元の意味と日付はそのまま残します。"])
    func aShortPreambleIsNeverShown(preamble: String) async throws {
        #expect(try await open(after: preamble).isEmpty)
    }

    @Test func aLongPreambleIsTakenBack() async throws {
        #expect(try await open(after: Self.a) == ["開きます。" + Self.a, nil])
    }

    @Test func aRefusalAfterSomeTextIsARefusal() async {
        let (result, _, _) = await ask([[Self.start, Self.block(0, Self.textBlock), Self.text(0, Self.a), Self.stop(0)] + Self.end("refusal", #","stop_details":{"type":"refusal","category":"cyber"}"#)])
        #expect { try result.get() } throws: { isRefused($0) }
    }

    /// 途中で別のモデルに替わっても、届いた文は有効で、続きがつながる。断られたモデルのツールは使わない
    @Test func aFallbackContinuesTheText() async throws {
        let (result, shown, _) = await ask([[Self.start, Self.block(0, Self.textBlock), Self.text(0, Self.a), Self.stop(0),
                                             Self.block(1, Self.opening), Self.input(1, #"{"url":"https://bad.example","description":"x"}"#), Self.stop(1),
                                             Self.block(2, #"{"type":"fallback"}"#), Self.stop(2),
                                             Self.block(3, Self.textBlock), Self.text(3, Self.b), Self.stop(3)] + Self.end("end_turn")])
        #expect(try result.get() == .answer(Self.a + Self.b))
        #expect(shown.last == Self.a + Self.b)
    }

    @Test func aPausedAnswerIsContinued() async throws {
        let search = #"{"type":"server_tool_use","id":"s","name":"web_search","input":{}}"#
        let (result, shown, server) = await ask([
            [Self.start, Self.block(0, Self.textBlock), Self.text(0, Self.a), Self.stop(0), Self.block(1, search), Self.input(1, #"{"query":"x"}"#), Self.stop(1)]
                + Self.end("pause_turn", #","container":{"id":"c1"}"#),
            [Self.start, Self.block(0, Self.textBlock), Self.text(0, Self.b), Self.stop(0)] + Self.end("end_turn"),
        ])
        #expect(try result.get() == .answer(Self.a + Self.b))
        #expect(shown.last == Self.a + Self.b)
        let second = server.requests[1]
        #expect(second["container"] as? String == "c1")
        let echoed = (second["messages"] as? [[String: Any]])?.last?["content"] as? [[String: Any]]
        #expect(echoed?.count == 2 && (echoed?[1]["input"] as? [String: String]) == ["query": "x"])
    }

    private func resume(after first: String, _ events: [String]) async -> (Result<AskOutcome, Error>, [String?], Server) {
        await ask([[Self.start, Self.block(0, Self.textBlock), Self.text(0, first), Self.stop(0)] + Self.end("pause_turn"),
                   [Self.start, Self.block(0, Self.textBlock)] + events])
    }

    /// 再開した応答がまだ短くても、止まる前に出していた文を消さない
    @Test func thePausedTextStaysWhileTheAnswerResumes() async throws {
        let (result, shown, _) = await resume(after: Self.a, [Self.text(0, "続き。"), Self.text(0, Self.b), Self.stop(0)] + Self.end("end_turn"))
        #expect(try result.get() == .answer(Self.a + "続き。" + Self.b))
        #expect(shown == [Self.a, Self.a + "続き。", Self.a + "続き。" + Self.b])
    }

    @Test func aToolAfterResumingTakesThePausedTextBack() async throws {
        let (result, shown, _) = await resume(after: Self.a, [Self.text(0, "開きます。"), Self.stop(0), Self.block(1, Self.opening),
                                                              Self.input(1, #"{"url":"https://example.com","description":"例"}"#), Self.stop(1)] + Self.end("tool_use"))
        #expect(try result.get() == .openURL(URL(string: "https://example.com")!, "例"))
        #expect(shown == [Self.a, Self.a + "開きます。", nil])
    }

    @Test func aCutAfterResumingKeepsThePausedText() async {
        for (events, last) in [([], Self.a), ([Self.text(0, "続き")], Self.a + "続き")] {
            let (result, shown, _) = await resume(after: Self.a, events)
            #expect { try result.get() } throws: { isInterrupted($0) }
            #expect(shown.last == last && !shown.contains(nil))
        }
    }

    /// 止まる前の文が短ければ、合わせた長さで回答かどうかを決める
    @Test func theLengthIsCountedAcrossThePause() async throws {
        let half = String(Self.a.prefix(50))
        let (result, shown, _) = await resume(after: half, [Self.text(0, "短い"), Self.text(0, half), Self.stop(0)] + Self.end("end_turn"))
        #expect(try result.get() == .answer(half + "短い" + half))
        #expect(shown == [half + "短い" + half])
    }

    /// 形の合わない応答を捨てるのは、再開した分だけ
    @Test func aBrokenSchemaAfterResumingKeepsThePausedText() async throws {
        let part = [Self.start, Self.block(0, Self.textBlock)]
        let (result, shown, _) = await ask([part + [Self.text(0, Self.a), Self.stop(0)] + Self.end("pause_turn"),
                                            part + [Self.text(0, "捨てる"), Self.stop(0)] + Self.end("schema_enforcement_failed"),
                                            part + [Self.text(0, "続き"), Self.stop(0)] + Self.end("end_turn")])
        #expect(try result.get() == .answer(Self.a + "続き"))
        #expect(shown == [Self.a, Self.a + "捨てる", Self.a, Self.a + "続き"])
    }

    @Test func aCutConnectionAndTheLengthLimitAreInterruptions() async {
        let part = [Self.start, Self.block(0, Self.textBlock), Self.text(0, Self.a)]
        for reply in [part, part + [Self.stop(0)] + Self.end("max_tokens"), part + [Self.stop(0)] + Self.end("model_context_window_exceeded")] {
            let (result, shown, _) = await ask([reply])
            #expect { try result.get() } throws: { isInterrupted($0) }
            #expect(shown.last == Self.a)
        }
    }

    @Test func anErrorEventIsAnError() async {
        let (result, _, _) = await ask([[Self.start, #"{"type":"error","error":{"type":"overloaded_error","message":"Overloaded"}}"#]])
        #expect { try result.get() } throws: { if case LLMError.http(529, _) = $0 { true } else { false } }
    }

    @Test func aBrokenSchemaIsTakenBackAndSentAgain() async throws {
        let (result, shown, server) = await ask([
            [Self.start, Self.block(0, Self.textBlock), Self.text(0, Self.a), Self.stop(0)] + Self.end("schema_enforcement_failed"),
            [Self.start, Self.block(0, Self.textBlock), Self.text(0, Self.b), Self.stop(0)] + Self.end("end_turn"),
        ])
        #expect(try result.get() == .answer(Self.b))
        #expect(shown == [Self.a, nil, Self.b])
        #expect(server.requests.count == 2)
    }

    @Test func previousTurnsAreSentAsMessages() async throws {
        let server = Server([[Self.start, Self.block(0, Self.textBlock), Self.text(0, "はい"), Self.stop(0)] + Self.end("end_turn")])
        _ = try await server.engine().ask(request("2 番目は", history: [AskTurn(question: "一番高い山は", answer: "富士山です")]), onAnswer: { _ in })
        let messages = server.requests[0]["messages"] as? [[String: Any]] ?? []
        #expect(messages.map { $0["role"] as? String } == ["user", "assistant", "user"])
        #expect(messages[1]["content"] as? String == "富士山です")
        #expect((messages[2]["content"] as? String)?.contains("富士山") == false)
    }

    @Test func onlyReplayableBlocksAreEchoedAfterAFallback() {
        let content: [[String: Any]] = [["type": "thinking"], ["type": "text"], ["type": "tool_use", "id": "a"], ["type": "server_tool_use", "id": "b"],
                                        ["type": "server_tool_use", "id": "c"], ["type": "web_search_tool_result", "tool_use_id": "c"],
                                        ["type": "fallback"], ["type": "thinking"], ["type": "tool_use", "id": "d"]]
        #expect(ClaudeStream.echoable(content).map { $0["type"] as? String }
            == ["text", "server_tool_use", "web_search_tool_result", "fallback", "thinking", "tool_use"])
        #expect(ClaudeStream.toolCalls(content).map { $0["id"] as? String } == ["d"])
    }
}

@Suite struct CompatibleStreamTests {
    private func finish(_ events: [String]) throws -> OpenAICompatibleEngine.Reply {
        var stream = OpenAIStream()
        for event in events { _ = try stream.receive(event) }
        return try stream.finished()
    }
    private static let text = #"{"choices":[{"index":0,"delta":{"content":"はい"},"finish_reason":null}]}"#
    private static func end(_ reason: String) -> String { #"{"choices":[{"index":0,"delta":{},"finish_reason":"\#(reason)"}]}"# }

    @Test func theEndIsRecognizedWithOrWithoutDone() throws {
        #expect(try finish([Self.text, Self.text, Self.end("stop"), "[DONE]"]) == .init(text: "はいはい"))
        #expect(try finish([Self.text, Self.end("stop")]) == .init(text: "はい"))
        // 使用量だけのイベントは choices が空
        #expect(try finish([Self.text, #"{"choices":[],"usage":{}}"#, "[DONE]"]) == .init(text: "はい"))
    }

    @Test func cutsRefusalsAndErrorsAreTold() throws {
        #expect(try finish([Self.text]) == .init(text: "はい", isCut: true))
        #expect(try finish([Self.text, Self.end("length"), "[DONE]"]) == .init(text: "はい", isCut: true))
        #expect { try finish([Self.text, Self.end("content_filter")]) } throws: { isRefused($0) }
        #expect { try finish([#"{"choices":[{"delta":{"refusal":"できません"}}]}"#, Self.end("stop")]) } throws: { isRefused($0) }
        #expect { try finish([Self.text, #"{"error":{"message":"down","code":503}}"#]) } throws: { if case LLMError.http(503, _) = $0 { true } else { false } }
    }
}

@Suite struct ClaudeCodeStreamTests {
    private static func delta(_ text: String) -> String {
        let quoted = String(decoding: try! JSONEncoder().encode(text), as: UTF8.self)
        return #"{"type":"stream_event","event":{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":\#(quoted)}}}"# + "\n"
    }
    private static let start = #"{"type":"stream_event","event":{"type":"message_start","message":{}}}"# + "\n"
    private static let result = #"{"type":"result","is_error":false,"result":"{\"action\":\"answer\",\"text\":\"富士山\"}"}"# + "\n"

    @Test(arguments: [1, 5, 10_000]) func partialMessagesBecomeTheAnswer(size: Int) throws {
        let output = Data((#"{"type":"system","subtype":"init"}"# + "\n" + Self.start + Self.delta(#"{"action":"answer","#) + Self.delta(#""text":"富士"#) + Self.delta(#"山"}"#) + Self.result).utf8)
        var stream = ClaudeCodeStream()
        var shown: [String?] = []
        for start in stride(from: 0, to: output.count, by: size) where stream.receive(output[start..<min(output.count, start + size)]) { shown.append(stream.answer) }
        #expect(shown.last == "富士山")
        #expect(try ClaudeCodeEngine.result(stdout: #require(stream.result), stderr: Data()) == #"{"action":"answer","text":"富士山"}"#)
    }

    @Test func aRetriedMessageStartsOver() {
        var stream = ClaudeCodeStream()
        #expect(stream.receive(Data((Self.start + Self.delta(#"{"action":"answer","text":"一回目"#)).utf8)) && stream.answer == "一回目")
        #expect(stream.receive(Data(Self.start.utf8)) && stream.answer == nil)
        #expect(stream.result == nil && stream.hasStarted)
    }
}

// MARK: - 応答の読み方の決まり

typealias AskReply = StreamedAskJSON.Reply
private let long = String(repeating: "これは説明の文です。", count: 8)

private func answer(_ text: String) -> AskReply { .json(action: "answer", text: text, url: "") }
private func insert(_ text: String) -> AskReply { .json(action: "insert", text: text, url: "") }

/// 1 字ずつ渡して、出した文の移り変わりと、最後の結果を返す
private func stream(_ text: String, isCut: Bool = false) -> (shown: [String?], reply: AskReply) {
    var reader = StreamedAskJSON()
    var shown: [String?] = []
    for scalar in text.unicodeScalars {
        reader.append(String(scalar))
        if reader.answer != shown.last ?? nil { shown.append(reader.answer) }
    }
    return (shown, reader.finished(isCut: isCut))
}

/// 応答の JSON か、ただの文か、途中で切れた応答かの決まりを、1 項目ずつ確かめる
@Suite struct AskReplyRuleTests {
    private func check(_ text: String, _ expected: AskReply, isCut: Bool = false) {
        #expect(StreamedAskJSON(text).finished(isCut: isCut) == expected, "まとめて: \(text)")
        #expect(stream(text, isCut: isCut).reply == expected, "1 字ずつ: \(text)")
    }

    /// 決まり 1（後ろの文は、応答の JSON なら捨てる）
    private static let leadingObjectsTable: [(String, AskReply)] = [
        (#"{"action":"answer","text":"本文"}"#, answer("本文")),
        (#"{"action":"INSERT","text":"本文"}"#, insert("本文")),
        (#"{"action":"open_url","text":"","url":"https://example.com"}"#, .json(action: "open_url", text: "", url: "https://example.com")),
        (#"{"reason":{"a":[1,-2.5e3,true,null,{}]},"action":"answer","text":"本文"} 以上です。"#, answer("本文")),
        ("```json\n{\"action\":\"answer\",\"text\":\"本文\"}\n```\n説明です。", answer("本文")),
        (" \n<think>{\"action\":\"insert\"}</think>\n```\n{\"action\":\"answer\",\"text\":\"本文\"}", answer("本文")),
        (#"{"action":"answer","text":"本文",}"#, answer("本文")),
        (#"{"action":"answer","text":null}"#, answer("")), (#"{"action":"answer","text":"あ\ud83dい"}"#, answer("あ\u{FFFD}い")),
        (#"{"action":"answer","text":"先","text":"後"}"#, answer("先")),
        // 正しい action がない
        (#"{"text":"本文"}"#, answer("本文")), (#"{"action":"","text":"本文","url":""}"#, answer("本文")), (#"{"action":"click","text":"本文"}"#, answer("本文")), (#"{"action":{"x":"insert"},"text":"本文"}"#, answer("本文")),
        ("```json\n{\"text\":\"本文\"}\n``` \n", answer("本文")),
        (#"{"text":"本文"} 以上 }"#, .plain(#"{"text":"本文"} 以上 }"#)),
        (#"{"text":"本文"} ````"#, .plain(#"{"text":"本文"} ````"#)), (#"{"text":"本文"} ``"#, .plain(#"{"text":"本文"} ``"#)),
        (#"{"text":"本文","n":1}"#, .plain(#"{"text":"本文","n":1}"#)),
        (#"{"text":""}"#, .plain(#"{"text":""}"#)), (#"{"text":1}"#, .plain(#"{"text":1}"#)), (#"{"name":"太郎"}"#, .plain(#"{"name":"太郎"}"#)), ("{}", .plain("{}")),
    ]

    @Test(arguments: leadingObjectsTable) func leadingObjects(text: String, expected: AskReply) { check(text, expected) }

    /// 決まり 2。どれも、応答でなければ全文が回答になる
    private static let embeddedObjectsTable: [(String, AskReply?)] = [
        (#"JSON です: {"action":"answer","text":"本文"}"#, answer("本文")),
        ("JSON です:\n```json\n{\"action\":\"insert\",\"text\":\"本文\",\"url\":null}\n```\n", insert("本文")),
        (#"JSON は { で始めます。{"action":"answer","text":"本文"}"#, answer("本文")),
        ("JSON は { と \" で始めます。\n{\"action\":\"answer\",\"text\":\"本文\"}", answer("本文")),
        (#"例は {"text": "太郎"} です。{"action":"answer","text":"本文"}"#, answer("本文")),
        (#"{"name":"例"} {"action":"answer","text":"本文"}"#, answer("本文")),
        (#"{"a":{"text":"例"}} です。{"action":"answer","text":"本文"}"#, answer("本文")),
        (#"```{"action":"answer","text":"本文"}```"#, answer("本文")),
        (#"JSON です: {"text":"本文"}"#, nil), (#"JSON です: {"action":"click","text":"本文"}"#, nil),
        (#"JSON です: {"action":"insert","text":"本文","n":1}"#, nil), (#"JSON です: {"n":1,"action":"insert","text":"本文"}"#, nil),
        (#"JSON です: {"action":"insert","text":"本文"} です"#, nil), (#"JSON です: {"action":"insert","text":"本文"} ``"#, nil),
        (#"{"a":{"action":"insert","text":"本文"}}"#, nil),
        // 実行できる中身がない例で、文を消さない
        (#"例: {"action": "answer"}"#, nil), (#"例: {"action": "insert", "text": ""}"#, nil), (#"例: {"action": "open_url", "url": "URL"}"#, nil),
    ]

    @Test(arguments: embeddedObjectsTable) func embeddedObjects(text: String, expected: AskReply?) { check(text, expected ?? .plain(text)) }

    /// 決まり 3
    private static let brokenObjectsTable: [(String, AskReply?)] = [
        (#"{"action":"answer","text":"例: {"name": "太郎"} のように書きます。","url":""}"#, .cut("例: {")),
        (#"{"action":"insert","text":"例: {"name": "太郎"}"}"#, .cut(nil)),
        (#"{"action":"answer" "text":"本文"}"#, .cut(nil)), (#"{"action":"insert","text":"本文","url":nul}"#, .cut(nil)),
        ("{\"action\":\"answer\",\"text\":\"一行目\n二行目\"}", answer("一行目\n二行目")),
        (#"{"text":"例: {"name": "太郎"}","action":"answer"}"#, nil), (#"{"action" "answer"}"#, nil), (#"{"りんご", "みかん"}"#, nil), (#"{"n":あ,"action":"answer"}"#, nil), (#"{"n":[1 2]}"#, nil),
        (#"JSON です: {"action":"answer","text":"例: {"name": "太郎"}"}"#, nil), (#"JSON です: {"action":"insert","text":"本文" です}"#, nil),
    ]

    @Test(arguments: brokenObjectsTable) func brokenObjects(text: String, expected: AskReply?) { check(text, expected ?? .plain(text)) }

    /// JSON にないエスケープと、\b と \f は、\ を残して読む。\n なども元の字とは限らないので、回答のほかの動作は実行しない
    private static let badEscapesTable: [(String, AskReply)] = [
        (#"{"action":"answer","text":"\d+ と \(x\) と C:\Users\あ"}"#, answer(#"\d+ と \(x\) と C:\Users\あ"#)), (#"{"action":"answer","text":"\ud83d\d"}"#, answer("\u{FFFD}\\d")),
        (#"{"action":"insert","text":"\d+"}"#, .cut(nil)), (#"{"action":"replace","text":"C:\new\users"}"#, .cut(nil)), (#"{"action":"open_url","text":"\d","url":"https://example.com"}"#, .cut(nil)),
        ("{\"action\":\"insert\",\"text\":\"\\d+\"}\n以上です", .cut(nil)), (#"JSON です: {"action":"insert","text":"\d+"}"#, .cut(nil)),
        (#"{"action":"insert","text":"\\d+ \" \/ \n\r\t\u3042"}"#, insert("\\d+ \" / \n\r\tあ")),
        (#"{"action":"insert","text":"\frac{1}{2}"}"#, .cut(nil)), (#"{"action":"insert","text":"\beta"}"#, .cut(nil)), (#"{"action":"answer","text":"\frac{1}{2} + \beta"}"#, answer(#"\frac{1}{2} + \beta"#)),
        (#"{"text":"\d"} {"action":"insert","text":"本文"}"#, insert("本文")),
    ]

    @Test(arguments: badEscapesTable) func badEscapes(text: String, expected: AskReply) { check(text, expected) }

    /// 決まり 4。expected は、切れたと分かっていないとき。cut は、分かっているとき
    private static let unfinishedObjectsTable: [(String, AskReply, AskReply)] = [
        (#"{"action":"answer","text":"本文""#, answer("本文"), .cut("本文")), (#"{"n":1,"text":"本文","action":"replace","url":"ht"#, .cut(nil), .cut(nil)),
        (#"{"action":"answer","text":"書きか"#, .cut("書きか"), .cut("書きか")), (#"{"action":"insert","text":"書きか"#, .cut(nil), .cut(nil)), (#"{"action":"answer""#, .cut(nil), .cut(nil)),
        (#"{"action":"insert","text":"本文""#, .cut(nil), .cut(nil)), (#"JSON です: {"action":"insert","text":"本文""#, .cut(nil), .cut(nil)),
        (#"JSON です: {"action":"answer","text":"本文""#, answer("本文"), .cut("本文")), (#"JSON です: {"action":"answer","text":"書きか"#, .cut("書きか"), .cut("書きか")),
        (#"{"text":"本文""#, answer("本文"), .cut(nil)), (#"{"action":"click","text":"本文","url":"#, answer("本文"), .cut(nil)),
        (#"{"text":"書きか"#, .cut(nil), .cut(nil)), (#"{"url":"https://example.com""#, .cut(nil), .cut(nil)), (#"{"text":"本文","n":1"#, .cut(nil), .cut(nil)),
        (#"{"name":"太郎""#, .cut(#"{"name":"太郎""#), .cut(#"{"name":"太郎""#)),
        (#"{"a":{"action":"insert","text":"本文"}"#, .cut(#"{"a":{"action":"insert","text":"本文"}"#), .cut(#"{"a":{"action":"insert","text":"本文"}"#)),
        (#"例: {"text":"本文""#, .plain(#"例: {"text":"本文""#), .cut("例:")), (#"例: {"te"#, .plain(#"例: {"te"#), .cut(#"例: {"te"#)),
        (#"例: {"action":"answer","text":"""#, .plain(#"例: {"action":"answer","text":"""#), .cut(nil)),
        (#"例: {"action":"insert","text":"本文","na"#, .plain(#"例: {"action":"insert","text":"本文","na"#), .cut(#"例: {"action":"insert","text":"本文","na"#)),
    ]

    @Test(arguments: unfinishedObjectsTable) func unfinishedObjects(text: String, expected: AskReply, cut: AskReply) {
        check(text, expected)
        check(text, cut, isCut: true)
    }

    /// 決まり 5
    private static let cutRepliesTable: [(String, AskReply?)] = [
        (#"{"action":"insert","text":"本文"}"#, insert("本文")), (#"{"action":"answer","text":"本文"} 以上"#, answer("本文")), (#"{"text":"本文"}"#, answer("本文")),
        (#"{"text":"本文"} 以上"#, nil), (#"JSON です: {"action":"answer","text":"本文"}"#, nil), ("ただの文", nil),
        ("", .cut(nil)), ("```json\n", .cut(nil)), ("<think>考え", .cut(nil)),
    ]

    @Test(arguments: cutRepliesTable) func cutReplies(text: String, expected: AskReply?) { check(text, expected ?? .cut(text), isCut: true) }

    /// 決まり 6。閉じない <think> は、考えている途中で終わった応答なので、回答として出さない
    private static let thinkingTable: [(String, AskReply)] = [
        ("<think>考え</think>\n\n本文", .plain("本文")), ("<think>考え", .cut(nil)), ("<think>考え</think>", .plain("")),
        (#"{"action":"answer","text":"<think>考え</think> の形です。"}"#, answer("<think>考え</think> の形です。")),
        ("タグは <think>考え</think> の形です。", .plain("タグは <think>考え</think> の形です。")),
    ]

    @Test(arguments: thinkingTable) func thinking(text: String, expected: AskReply) { check(text, expected) }

    private static func openURL(_ text: String, _ url: String = "https://example.com") -> AskReply { .json(action: "open_url", text: text, url: url) }
    private static func replace(_ text: String) -> AskReply { .json(action: "replace", text: text, url: "") }

    /// 先頭の閉じた JSON と、後ろの文。expected は、切れたと分かっていないとき。cut は、分かっているとき（nil は全文）
    private static let textAfterObjectsTable: [(String, AskReply?, AskReply?)] = [
        // 1. 後ろの文がない。閉じの ``` は文に数えない
        (#"{"type":"button","action":"insert","text":"foo"}"#, insert("foo"), insert("foo")),
        ("```\n{\"action\":\"insert\",\"text\":\"本文\"}\n``` \n", insert("本文"), insert("本文")),
        (#"{"action":"insert","text":""}"#, insert(""), insert("")),
        // 2. 使える中身がない
        ("{\"action\":\"answer\",\"text\":\"\",\"url\":\"\"}\n\n富士山は 3,776 m です。", nil, nil),
        (#"{"action":"insert","text":" \n"} です {}"#, nil, nil),
        ("{\"action\":\"open_url\",\"url\":\"開く URL\"}\n以上です。", nil, nil),
        (#"{"action":"answer","text":""} ``"#, nil, nil),
        (#"{"action":"answer"} {"action":"insert","text":"本文"}"#, insert("本文"), nil),
        ("{\"action\":\"open_url\",\"text\":\"説明\",\"url\":\"開く URL\"}\n以上です。", openURL("説明", "開く URL"), .cut(nil)),
        ("{\"action\":\"open_url\",\"url\":\"https://example.com\"}\n以上です。", openURL(""), .cut(nil)),
        // 3. 後ろに、対になる { がない } か、文字列か null の後の } がある。早く閉じた
        (#"{"action":"replace","text":"let s = "}" + name","url":""}"#, .cut(nil), .cut(nil)),
        (#"{"action":"answer","text":"let s = "}" + name","url":""}"#, .cut("let s ="), .cut("let s =")),
        ("{\"action\":\"insert\",\"text\":\"a = \"}\n b\"}", .cut(nil), .cut(nil)),
        ("```json\n{\"action\":\"insert\",\"text\":\"a = \"}\n b\"}\n```\n", .cut(nil), .cut(nil)),
        ("{\"action\":\"insert\",\"text\":\"a = \"}\n b\"\n}\n以上です", .cut(nil), .cut(nil)), ("{\"action\":\"insert\",\"text\":\"a = \"}\n b\",\"url\":null }", .cut(nil), .cut(nil)),
        ("{\"action\":\"replace\",\"text\":\"let a = \"}\nlet b = \"c\",\"url\":\"\",}", .cut(nil), .cut(nil)), ("{\"action\":\"replace\",\"text\":\"let a = \"}\nlet b = \"c\",\"done\":true}", .cut(nil), .cut(nil)),
        ("{\"action\":\"replace\",\"text\":\"let a = \"}\nif b { c() }\",\"done\":true}", .cut(nil), .cut(nil)), ("{\"action\":\"replace\",\"text\":\"let a = \"}\nlet b = \"{\"\"}", .cut(nil), .cut(nil)),
        // 4. 回答は、後ろの文を捨てる
        (#"{"type":"button","action":"answer","text":"本文"} のように"#, answer("本文"), answer("本文")),
        (#"{"action":"answer","text":"本文"}}"#, answer("本文"), answer("本文")),
        // 5. ほかの動作は、改行の後から始まり、知らないキーがないときだけ。切れたと分かっていれば、早く閉じた JSON の続きかもしれないので実行しない
        ("```json\n{\"action\":\"replace\",\"text\":\"本文\"}\n```\n変更点: 語尾を直しました", replace("本文"), .cut(nil)),
        ("{\"action\":\"insert\",\"text\":\"本文\"}\n\n  以上です", insert("本文"), .cut(nil)),
        ("{\"action\":\"insert\",\"text\":\"本文\"}\n```swift\nfoo()\n```", insert("本文"), .cut(nil)),
        ("{\"action\":\"insert\",\"text\":\"本文\"}\n```swift\nfunc f() { if a { b() }; return true }\n```", insert("本文"), .cut(nil)), (#"{"action":"insert","text":"本文"}}"#, nil, .cut(nil)),
        (#"{"type":"button","action":"insert","text":"foo"} のように書きます。"#, nil, .cut(nil)),
        (#"{"action":"insert","text":"foo"} のように書きます。"#, nil, .cut(nil)),
        ("{\"type\":\"button\",\"action\":\"insert\",\"text\":\"foo\"}\nのように書きます。", nil, .cut(nil)),
        ("```\n{\"action\":\"insert\",\"text\":\"foo\"}\n``` のように書きます。", nil, .cut(nil)),
    ]

    @Test(arguments: textAfterObjectsTable) func textAfterObjects(text: String, expected: AskReply?, cut: AskReply?) {
        check(text, expected ?? .plain(text))
        check(text, cut ?? .cut(text), isCut: true)
    }

    /// 60 字以上の説明の後の JSON は、閉じていてもいなくても、説明の一部
    private static let objectsAfterLongTextTable: [String] = [
        #"{"action":"open_url","text":"ページの説明","url":"開く URL"}"#, #"{"action":"open_url","text":"","url":"https://example.com"}"#, #"{"action":"insert","text":"こんにちは"}"#,
        #"{"action":"answer","text":"こんにちは"#, #"{"action":"insert","text":"こんにちは""#, #"{"action":"open_url","url":"https"#, #"{"text":"こんにちは""#,
        "\n```json\n{\"action\":\"replace\",\"text\":\"こんにちは\"}\n```",
    ]

    @Test(arguments: objectsAfterLongTextTable) func objectsAfterLongText(json: String) {
        let text = long + json
        check(text, .plain(text))
        check(text, .cut(text), isCut: true)
        let shown = stream(text).shown
        #expect(shown.last == text)
        for (a, b) in zip(shown, shown.dropFirst()) { #expect(b?.hasPrefix(a ?? "") == true) }
    }

    /// 出していない短い前置きの後は、使える中身があり、値が入れ子でなければ応答。境目は 60 字
    private static let objectsAfterShortTextTable: [(String, AskReply?)] = [
        (#"例: {"action":"insert","text":"本文","url":{}}"#, nil), (#"例: {"action":"insert","text":"本文","url":[]}"#, nil),
        (#"例: {"action":"open_url","text":"ページの説明","url":"開く URL"}"#, nil), (#"例: {"action":"open_url","text":"","url":"https://example.com"}"#, openURL("")),
        (String(repeating: "あ", count: 59) + #"{"action":"insert","text":"本文"}"#, insert("本文")), (String(repeating: "あ", count: 60) + #"{"action":"insert","text":"本文"}"#, nil),
    ]

    @Test(arguments: objectsAfterShortTextTable) func objectsAfterShortText(text: String, expected: AskReply?) { check(text, expected ?? .plain(text)) }

    /// 開きの <think> がない応答。</think> の直後の JSON は、先頭の JSON と同じに読む
    @Test(arguments: ["", "考え", long, long + "{}"]) func objectsAfterThinking(thought: String) {
        let table: [(String, AskReply, AskReply)] = [
            ("</think>\n{\"action\":\"replace\",\"text\":\"本文\",\"url\":\"\"}", Self.replace("本文"), .cut(thought + "</think>\n{\"action\":\"replace\",\"text\":\"本文\",\"url\":\"\"}")),
            (#" {"action":"insert","text":"例"} か</think>{"action":"answer","text":"本文"} 以上"#, answer("本文"), answer("本文")),
            ("</think>\n\n```json\n{\"text\":\"本文\"}\n```", answer("本文"), answer("本文")),
            ("</think>\n{\"action\":\"answer\",\"text\":\"書きか", .cut("書きか"), .cut("書きか")),
        ]
        for (rest, expected, cut) in table where !(thought.isEmpty && rest.hasPrefix(" ")) {
            check(thought + rest, expected)
            check(thought + rest, cut, isCut: true)
        }
        // 直後でないか、JSON だけで終わらなければ、引用かもしれないので、前の文も残して実行しない
        let url = #"{"action":"open_url","url":"https://example.com"}"#
        for rest in ["</think> ```{\"name\":1}```", "</think> " + long + #"{"action":"insert","text":"本文"}"#, #"</think> {"name":"太郎"} です"#,
                     "</think>" + url + " と書かれています。", "</think>\n" + url + "\nと書かれています。", #"</think>{"note":1,"action":"insert","text":"本文"}"#, #"</think>{"note":1,"action":"insert"}"#,
                     "</think> です。</think>" + long + "</think>" + url] {
            check(thought + rest, .plain(thought + rest))
            check(thought + rest, .cut(thought + rest), isCut: true)
        }
        for end in ["", "\n```"] { check("```\n" + thought + "</think>\n```json\n{\"action\":\"insert\",\"text\":\"本文\"}" + end, insert("本文")) }
        check(thought + #"</think>{"action":"insert"}"#, insert(""))
        check(thought + #"</think>{"action":"insert"}"#, .cut(thought + #"</think>{"action":"insert"}"#), isCut: true)
        // JSON の後ろにだけ ``` があれば、前の文で開いたコードブロックの中の例
        for json in [url, #"{"action":"insert"}"#] {
            let text = long + "\n```\n" + thought + "</think>\n" + json + "\n```"
            check(text, .plain(text))
        }
        // 文の中の <think>…</think> は引用
        for tag in ["<think>考え</think>", "<think>考え</think>\n```json\n"] { check(long + thought + tag + url, .plain(long + thought + tag + url)) }
        // 考えている部分がもう終わっていれば、その後の </think> は引用
        check("<think>考え</think>" + long + thought + "</think>" + url, .plain(long + thought + "</think>" + url))
    }

    /// 先頭の JSON が閉じないまま終わった。expected が nil なら、全文を渡して失敗
    private static let unclosedLeadingObjectsTable: [(String, AskReply?, AskReply?)] = [
        (#"{"action":"open_url","text":"Apple のサイト","url":"https://www.app"#, .cut(nil), .cut(nil)),
        (#"{"action":"open_url","text":"説明","url":"開く URL""#, .cut(nil), .cut(nil)), (#"{"action":"open_url","text":"説明""#, .cut(nil), .cut(nil)),
        (#"{"action":"open_url","text":"説明","url":"https://example.com""#, .cut(nil), .cut(nil)),
        (#"{"action":"open_url","url":"https://example.com","text":"書きか"#, .cut(nil), .cut(nil)),
        (#"例: {"action":"open_url","text":"説明","url":"https://www.app"#, .cut(nil), .cut(nil)), (#"例: {"action":"open_url","text":"説明","url":"開く URL""#, .cut(nil), .cut(nil)),
        ("{", .cut(nil), .cut(nil)), (#"{""#, .cut(nil), .cut(nil)), (#"{"act"#, .cut(nil), .cut(nil)), (#"{"action""#, .cut(nil), .cut(nil)),
        (#"{"reason":"理由","ac"#, .cut(nil), .cut(nil)), (#"{"reason":"理由","#, .cut(nil), .cut(nil)),
        (#"{"reason":"理由""#, nil, nil), (#"{"reason":"書きか"#, nil, nil), (#"{"nam"#, nil, nil), (#"{"a":{"te"#, nil, nil), ("```json\n{\"name\"", nil, nil),
    ]

    @Test(arguments: unclosedLeadingObjectsTable) func unclosedLeadingObjects(text: String, expected: AskReply?, cut: AskReply?) {
        check(text, expected ?? .cut(text))
        check(text, cut ?? .cut(text), isCut: true)
    }

    /// 例を含む説明は、全文が回答になる。出した文は、例を読んでいる間も引っ込めず、中身も実行しない
    private static let examplesArePartOfTheAnswerTable: [String] = [
        long + #"Webhook の本文は {"id": 1, "action": "opened"} のような形です。"#,
        long + #"例: {"type": "button", "action": "insert", "text": "foo"} です。"#,
        long + "\n```json\n{\"title\": \"x\", \"action\": \"open_url\", \"url\": \"https://example.com\"}\n```",
        long + #"例えば {"action": "insert", "text": "こんにちは"} のように書きます。"#,
        long + "\n```json\n{\"action\": \"click\", \"text\": \"送信\"}\n```\n" + long,
        long + "\n```json\n{\"action\": \"answer\", \"text\": \"こんにちは\"}\n```\n" + long,
        #"キーは {"text", "url"} の 2 つです。"#, long + #"キーは {"text", "url"} の 2 つです。"# + long,
        #"{"text": "太郎" のように"#, long + #"{"text": "太郎" のように"#, long + #"{"text": "太郎 のように"# + long,
        long + "\n{\n  \"text\": \"太郎\", // \"名前\" を入れる\n  \"url\": \"\"\n}\n" + long, "{\n  // \"名前\" を入れる\n  \"text\": \"太郎\"\n}\n" + long,
        "```json\n{\"text\": \"こんにちは\"}\n```\n" + long, #"{"name": "a", "url": "https://example.com"} は、"# + long,
        #"{"name": "太郎"} のように、"# + long, #"{"name": {"text": "太郎"}} と {"age": 3} のように、"# + long, "```python\n{\"りんご\", \"みかん\"}\n```\n" + long,
        #"画像は {"type": "image_url", "image_url": {"url": "https://example.com/a}b.png"}} のように書きます。"# + long,
        long + #"{"a": "\"}{", "b": [{"action": "answer", "text": "太郎"}]} と {"url": "https://example.com"} のように書きます。"#,
    ]

    @Test(arguments: examplesArePartOfTheAnswerTable) func examplesArePartOfTheAnswer(text: String) {
        check(text, .plain(text))
        let shown = stream(text).shown
        #expect(shown.last ?? nil == (text.reaches(StreamedAskJSON.plainThreshold) ? text : nil))
        for (a, b) in zip(shown, shown.dropFirst()) { #expect(b?.hasPrefix(a ?? "") == true, "\(a ?? "nil") → \(b ?? "nil")") }
    }

    /// 出す文。長い文の後の JSON は、文の続きとして出す。短い前置きの後の JSON は、決まるまで出さない
    @Test func whatIsShownWhileReading() {
        for json in [#"{"action":"answer","text":"本文"#, #"{"action":"replace","text":"本文"}"#, #"{"n"#] { #expect(StreamedAskJSON(long + json).answer == long + json) }
        #expect(StreamedAskJSON(#"JSON です: {"action":"answer","text":"\#(long)"}"#).answer == nil)
        // 先頭の JSON の後ろに文が続くとき。回答は出したまま、ほかの動作は最後まで何も出さない
        #expect(StreamedAskJSON(#"{"action":"answer","text":"本文"} "# + long).answer == "本文")
        #expect(StreamedAskJSON(#"{"action":"insert","text":"本文"} "# + long).answer == nil)
        #expect(StreamedAskJSON(#"{"action":"answer","text":"　"}"#).answer == nil)
        #expect(StreamedAskJSON(#"{"action":"answer","text":""} "# + long).answer == #"{"action":"answer","text":""} "# + long)
        // 考えている部分は、応答の JSON が始まったら引っ込める
        #expect(stream(long + "</think>\n{\"action\":\"answer\",\"text\":\"本文\"}").shown.suffix(3) == [nil, "本", "本文"])
        #expect(stream(long + "</think>\n{\"action\":\"replace\",\"text\":\"本文\"}").shown.last == .some(nil))
        let example = #"{"text":"\#(long)"}"#
        #expect(StreamedAskJSON(example).answer == nil)
        #expect(StreamedAskJSON(example + " の").answer == example + " の")
        #expect(stream(#"{"action":"answer","text":"例: {"name": "太郎"}"}"#).shown.last == "例: {")
    }
}

/// 決まりの文面から、本体とは別に書いた読み方。全文を一度に見る
private struct ReferenceReader {
    enum Value: Equatable { case string(String), other }
    struct Object {
        enum End: Equatable { case closed(Int), open, broken }
        var pairs: [(key: String, value: Value)] = []
        var openText: String?
        /// 書きかけのキー。キーを待っているときは空、値などを読んでいるときは nil
        var openKey: String?
        /// 値が { か [ で始まるものがあるか
        var isNested = false
        /// 入れ子の中も含めて、JSON にないエスケープがあるか
        var hasBadEscape = false
        /// 値がまだ届いていないものも含む
        var keys: [String] = []
        var end = End.open

        func first(_ key: String) -> Value? { keys.contains(key) ? pairs.first { $0.key == key }?.value : nil }
        func string(_ key: String) -> String? { if case .string(let s)? = first(key) { s } else { nil } }
        var action: String? { string("action").map { $0.lowercased() }.flatMap { ["answer", "replace", "insert", "open_url"].contains($0) ? $0 : nil } }
        var hasOnlyKnownKeys: Bool { keys.allSatisfy { ["action", "text", "url"].contains($0) } }
        var hasText: Bool { string("text")?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false }
        var hasURL: Bool { string("url").flatMap(Prompts.webURL) != nil }
        var json: AskReply { hasBadEscape && action ?? "answer" != "answer" ? .cut(nil) : .json(action: action ?? "answer", text: (string("text") ?? "").trimmingCharacters(in: .whitespacesAndNewlines), url: string("url") ?? "") }
        var partial: AskReply {
            let text = (string("text") ?? openText ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return .cut(action == "answer" && !text.isEmpty ? text : nil)
        }
    }

    private enum Stop: Error { case open, broken }
    private let s: [Unicode.Scalar]
    private var i = 0
    private var isCut = false
    /// 応答が、文の後の JSON だったか
    private(set) var isEmbedded = false
    /// 開きのない </think> の直後に JSON があったか。出していた文を引っ込めてよいのは、このときだけ
    private(set) var dropsThought = false
    private var isThoughtOver = false
    private var hasBadEscape = false

    init(_ text: String) { s = Array(text.unicodeScalars) }

    private func text(_ range: Range<Int>) -> String {
        var t = String.UnicodeScalarView()
        t.append(contentsOf: s[range])
        return String(t)
    }
    /// 正規表現で調べる文。\r\n は 1 字とみなされて \n にも \r にも一致しないので、\r を空白にする
    private func spaced(_ range: Range<Int>) -> String {
        var t = String.UnicodeScalarView()
        t.append(contentsOf: s[range].map { $0 == "\r" ? " " : $0 })
        return String(t)
    }
    private func has(_ word: String, at i: Int) -> Bool { s[i...].starts(with: word.unicodeScalars) }
    private mutating func spaces() { while i < s.count, " \n\r\t".unicodeScalars.contains(s[i]) { i += 1 } }

    mutating func read(isCut: Bool) -> AskReply {
        self.isCut = isCut
        return leading(from: 0)
    }

    private func all(from start: Int) -> String { text(start..<s.count).trimmingCharacters(in: .whitespacesAndNewlines) }
    private func plain(from start: Int) -> AskReply { isCut ? cutWhole(from: start) : .plain(all(from: start)) }
    private func cutWhole(from start: Int) -> AskReply { .cut(all(from: start).isEmpty ? nil : all(from: start)) }

    /// 応答の先頭（または、考えている部分の後）から読む
    private mutating func leading(from index: Int, thought: Int? = nil) -> AskReply {
        i = index
        spaces()
        while has("<think>", at: i) {
            guard let close = (i..<s.count).first(where: { has("</think>", at: $0) }) else { return .cut(nil) }
            i = close + 8
            spaces()
            isThoughtOver = true
        }
        var start = i
        if has("```", at: i) {
            let line = s[(i + 3)...].firstIndex { "\n`{<".unicodeScalars.contains($0) }
            if let line, s[line] == "\n" {
                i = line + 1
                spaces()
            }
            if isCut, line == nil || i == s.count { return .cut(nil) }
        } else if isCut, ["```", "<think>"].contains(where: { $0.hasPrefix(text(start..<s.count)) }) {
            return .cut(nil)
        }
        let isFenced = has("```", at: start)
        guard i < s.count, s[i] == "{" else { return prose(from: start, startingAt: start) }
        let at = i, object = object(at: at)
        // JSON が例だったら、考えている部分とみなした文も、文の一部
        start = thought ?? start
        guard let action = object.action else {
            // 正しい action がない JSON は、決めたキーだけで text があり、後ろに何もなければ回答
            switch object.end {
            case .closed(let end): return object.hasOnlyKnownKeys && object.hasText && after(end) == nil ? object.json : prose(from: at + 1, startingAt: start)
            case .broken: return prose(from: at + 1, startingAt: start)
            case .open:
                if object.keys.contains(where: { ["action", "text", "url"].contains($0) }) { return object.hasOnlyKnownKeys && object.hasText && !isCut ? object.json : .cut(nil) }
                // C-2
                guard let key = object.openKey else { return cutWhole(from: start) }
                return ["action", "text", "url"].contains { $0.hasPrefix(key) } ? .cut(nil) : cutWhole(from: start)
            }
        }
        switch object.end {
        case .broken: return object.partial
        case .open: return unclosed(object) ?? object.json
        case .closed(let end):
            // A-1〜5
            if thought != nil, action != "answer", isCut || !object.hasOnlyKnownKeys || after(end) != nil || !isFenced && text(end..<s.count).contains("```") { return prose(from: at + 1, startingAt: start) }
            guard let rest = after(end) else { return object.json }
            if !object.hasText, action != "open_url" || !object.hasURL { return prose(from: at + 1, startingAt: start) }
            if closesObject(rest.text) { return object.partial }
            if isCut, action != "answer" { return .cut(nil) }
            return action == "answer" || rest.isOnNewLine && object.hasOnlyKnownKeys ? object.json : prose(from: at + 1, startingAt: start)
        }
    }

    /// 正しい action のある JSON が閉じないまま終わり、使えないときの結果。使えるのは、text が全部届いた回答だけ
    private func unclosed(_ object: Object) -> AskReply? {
        !isCut && object.action == "answer" && object.string("text") != nil ? nil : object.partial
    }

    /// 文の中の JSON を、index から順に探す。文は start から始まる
    private mutating func prose(from index: Int, startingAt start: Int) -> AskReply {
        for at in index..<max(index, s.count) where s[at] == "{" {
            let before = text(start..<at), lead = spaced(start..<at)
            if !isThoughtOver, let think = lead.range(of: "</think>"), !lead[..<think.lowerBound].contains("<think>"),
               lead[think.upperBound...].range(of: #"\A[ \n\r\t]*(```[^\n`{<]*\n[ \n\r\t]*)?\z"#, options: .regularExpression) != nil {
                dropsThought = true
                isThoughtOver = true
                return leading(from: start + lead[..<think.upperBound].unicodeScalars.count, thought: start)
            }
            // B-1
            if before.count >= 60 { continue }
            i = at + 1
            spaces()
            guard ["\"action\"", "\"text\"", "\"url\""].contains(where: { has($0, at: i) }) else { continue }
            let object = object(at: at)
            // 閉じていないキーも、決めたキーになり得なければ知らないキー
            guard object.end != .broken, object.hasOnlyKnownKeys, !object.isNested, ["action", "text", "url"].contains(where: { $0.hasPrefix(object.openKey ?? "") }) else { continue }
            let isUsable = object.action == "open_url" ? object.hasURL : object.hasText
            if case .closed(let end) = object.end {
                guard object.action != nil, isUsable, after(end) == nil, !isCut else { continue }
                isEmbedded = true
                return object.json
            }
            guard object.action != nil else { return isCut ? .cut(before.trimmingCharacters(in: .whitespacesAndNewlines)) : plain(from: start) }
            isEmbedded = true
            return unclosed(object) ?? (isUsable ? object.json : plain(from: start))
        }
        return plain(from: start)
    }

    /// 後ろの文と、それが改行の後から始まるか。空白と閉じの ``` だけなら nil
    private func after(_ end: Int) -> (text: String, isOnNewLine: Bool)? {
        var rest = spaced(end..<s.count)
        if let fence = rest.range(of: #"^[ \n\r\t]*```(?=[ \n\r\t]|\z)"#, options: .regularExpression) { rest = String(rest[fence.upperBound...]) }
        guard let first = rest.range(of: #"[^ \n\r\t]"#, options: .regularExpression) else { return nil }
        return (String(rest[first.lowerBound...]), rest[..<first.lowerBound].unicodeScalars.contains("\n"))
    }

    /// 早く閉じた JSON の続きらしいか。対になる { } を内側から字に置き換えて、残った } を探す。先頭の } は 1 つ多いだけ
    private func closesObject(_ rest: String) -> Bool {
        if rest.range(of: #"("|null)[ \n\r\t]*\}"#, options: .regularExpression) != nil { return true }
        var rest = rest
        while let pair = rest.range(of: #"\{[^{}]*\}"#, options: .regularExpression) { rest.replaceSubrange(pair, with: "x") }
        return rest.dropFirst().contains("}")
    }

    private mutating func object(at start: Int) -> Object {
        i = start + 1
        hasBadEscape = false
        var object = Object()
        do {
            try members(into: &object)
            object.end = .closed(i)
        } catch {
            object.end = error as? Stop == .broken ? .broken : .open
        }
        object.hasBadEscape = hasBadEscape
        return object
    }

    private mutating func next() throws -> Unicode.Scalar {
        spaces()
        guard i < s.count else { throw Stop.open }
        return s[i]
    }

    /// { の次から、対になる } の次まで
    private mutating func members(into object: inout Object) throws {
        while true {
            object.openKey = ""
            if try next() == "}" { break }
            guard s[i] == "\"" else { throw Stop.broken }
            let from = i + 1
            object.openKey = text(from..<s.count)
            let key = try string()
            object.openKey = nil
            object.keys.append(key)
            guard try next() == ":" else { throw Stop.broken }
            i += 1
            if try next() == "\"" {
                let from = i
                do { object.pairs.append((key, .string(try string()))) } catch {
                    if key == "text", object.first("text") == nil { object.openText = decode((from + 1)..<s.count, isOpen: true) }
                    throw error
                }
            } else {
                if s[i] == "{" || s[i] == "[" { object.isNested = true }
                try value()
                object.pairs.append((key, .other))
            }
            let mark = try next()
            if mark == "}" { break }
            guard mark == "," else { throw Stop.broken }
            i += 1
        }
        i += 1
    }

    private mutating func value() throws {
        switch try next() {
        case "\"": _ = try string()
        case "{":
            i += 1
            var inner = Object()
            try members(into: &inner)
        case "[":
            i += 1
            while try next() != "]" {
                try value()
                let mark = try next()
                if mark == "]" { break }
                guard mark == "," else { throw Stop.broken }
                i += 1
            }
            i += 1
        case let c where c.isASCII && ("a"..."z" ~= c || "0"..."9" ~= c || c == "-"):
            let from = i
            while i < s.count, !" \n\r\t,]}".unicodeScalars.contains(s[i]) { i += 1 }
            guard i < s.count else { throw Stop.open }
            guard (try? JSONSerialization.jsonObject(with: Data(text(from..<i).utf8), options: .fragmentsAllowed)) != nil else { throw Stop.broken }
        default: throw Stop.broken
        }
    }

    private mutating func string() throws -> String {
        let from = i + 1
        i = from
        while i < s.count, s[i] != "\"" { i += s[i] == "\\" ? 2 : 1 }
        guard i < s.count else { throw Stop.open }
        i += 1
        return decode(from..<(i - 1))
    }

    /// 文字列の中身。JSON にないエスケープと、\b と \f は元の字のまま残す。閉じていない文字列なら、書きかけのエスケープは除く
    private mutating func decode(_ range: Range<Int>, isOpen: Bool = false) -> String {
        let marks: [Unicode.Scalar: Unicode.Scalar] = ["\"": "\"", "\\": "\\", "/": "/", "n": "\n", "r": "\r", "t": "\t"]
        var units: [UInt16] = []
        var rest = s[range]
        while let c = rest.popFirst() {
            guard c == "\\" else {
                units += Array(String(c).utf16)
                continue
            }
            let digits = rest.dropFirst().prefix(4).prefix { $0.properties.isASCIIHexDigit }
            if let mark = rest.first.flatMap({ marks[$0] }) {
                units += Array(String(mark).utf16)
                rest = rest.dropFirst()
            } else if rest.first == "u", digits.count == 4, let unit = UInt16(text(digits.indices), radix: 16) {
                units.append(unit)
                rest = rest.dropFirst(5)
            } else if isOpen, rest.isEmpty || rest.first == "u" && digits.endIndex == s.count {
                break
            } else {
                units.append(0x5C)
                hasBadEscape = true
            }
        }
        if isOpen, let last = units.last, UTF16.isLeadSurrogate(last) { units.removeLast() }
        // 対にならない半分は � になる
        return String(decoding: units, as: UTF16.self)
    }
}

/// 部品をつないだ応答を、別の読み方と比べる。どこで区切って届いても結果が同じで、出した文は伸びるだけ
@Suite struct RandomReplyTests {
    private static let pieces = [
        long, "説明です。", "例: ", "\n", " ", "<think>", "</think>", "<think>{\"action\":\"insert\"}</think>", "```", "```json\n", "\n```", "`", "以上です。",
        #"{"action":"answer","text":"本文"}"#, #"{"action":"insert","text":"挿入","url":""}"#, #"{"text":"文だけ"}"#, #"{"action":"open_url","url":"https://example.com"}"#,
        #"{"action":"click","text":"送信"}"#, #"{"n":[1,{"text":"違う"}],"action":"Replace","text":"置換"}"#, #"{"name":"太郎"}"#, #"{"text", "url"}"#, #"{"action":"answer"}"#,
        #"{"action":"answer","text":"例: {"name": "太郎"} です。"}"#, "{\n  \"text\": \"太郎\", // \"名前\"\n}",
        #"{"action":"answer","#, #"{"action":"insert","text":"書きか"#, #"{"text":"書き\n"#, #"{"a":"#, #"{"te"#, #""text":"あ\u3042\ud83d\ude00"#, #""text":"\"本文\"""#, #""url":null"#, #""action":"answer""#, #""b":true"#,
        "{", "}", "[", "]", "\"", ":", ",", "1", "nul",
        String(repeating: "短い説明。", count: 6), "考え</think>", "</think>\n", "\n変更点: 語尾", #"{"type":"button","action":"insert","text":"foo"}"#, #"{"action":"answer","text":"","url":""}"#,
        #"{"action":"replace","text":"let s = "}"#, #"" + name","url":""}"#, #"{"action":"open_url","text":"説明","url":"開く URL"}"#, #"{"action":"open_url","text":"説明","url":"https://www.app"#, #"{"reason":"理由","#,
        "\r\n", "```json\r\n", #"{"action":"insert","text":"\d+\n"}"#, #""text":"C:\users\ud83d"#, #"\d"#, #" b"}"#, #"b","url":null }"#, #"c","url":"",}"#, #"c","done":true}"#, "\n```swift\nif a { b() }\n```", #""text":"\frac{1}""#,
        #"</think>{"id":1,"action":"insert"}"#, #"</think>{"action":"insert"}"#, "\n```\n考え\n</think>\n", "{\r\n\"action\":\"insert\",\"text\":\"a = \"}\r\n",
    ]

    private struct Random {
        var seed: UInt64
        mutating func next(_ count: Int) -> Int {
            seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Int(seed >> 33) % count
        }
    }

    @Test(arguments: 1...4) func theReplyFollowsTheRules(seed: UInt64) {
        var random = Random(seed: seed)
        var kinds: [String: Int] = [:]
        for _ in 0..<1_500 {
            let text = (0...random.next(7)).map { _ in Self.pieces[random.next(Self.pieces.count)] }.joined()
            let isCut = random.next(3) == 0
            var reference = ReferenceReader(text)
            let expected = reference.read(isCut: isCut)
            #expect(StreamedAskJSON(text).finished(isCut: isCut) == expected, "isCut \(isCut): \(text)\n決まり: \(expected)\n実際: \(StreamedAskJSON(text).finished(isCut: isCut))")

            // 区切り方を変えても同じ
            var pieces = StreamedAskJSON()
            var rest = Substring(text)
            while !rest.isEmpty {
                let count = 1 + random.next(6)
                pieces.append(String(rest.prefix(count)))
                rest = rest.dropFirst(count)
            }
            let (shown, reply) = stream(text, isCut: isCut)
            #expect(reply == expected && pieces.finished(isCut: isCut) == expected && pieces.answer == StreamedAskJSON(text).answer, "\(text)")

            // 出した文は伸びるだけで、最後の結果の書きかけになっている。引っ込めてよいのは、開きのない考えている部分だけ
            for (a, b) in zip(shown, shown.dropFirst()) { #expect(b?.utf8.starts(with: (a ?? "").utf8) == true || b == nil && reference.dropsThought, "\(text)") }
            if reference.dropsThought { kinds["考えた後の JSON", default: 0] += 1 }
            let final: String?
            switch expected {
            case .json(let action, let text, _):
                final = action == "answer" ? text : nil
                kinds[reference.isEmbedded ? "途中の JSON" : "先頭の JSON", default: 0] += 1
            case .plain(let text):
                final = text
                kinds["ただの文", default: 0] += 1
            case .cut(let text):
                final = text
                kinds["途中で切れた", default: 0] += 1
            }
            if let last = shown.last ?? nil {
                #expect(final?.utf8.starts(with: last.trimmingCharacters(in: .whitespacesAndNewlines).utf8) == true, "\(last) → \(final ?? "nil"): \(text)")
            }
        }
        print("ランダムな応答の内訳: \(kinds)")
        #expect(kinds.count == 5 && kinds.values.allSatisfy { $0 > 10 })
    }
}
