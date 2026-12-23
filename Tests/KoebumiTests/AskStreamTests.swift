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

    /// JSON・例・閉じていない括弧などを並べた文を、1 字ずつ渡しても、まとめて渡しても同じに読む
    @Test func theSplitNeverChangesTheResult() {
        let pieces = [#"{"action":"answer","text":"本文"}"#, #"{"action":"#, #"{"text":"太郎"}"#, #"{"a":"#, #"{"りんご", "#, "{", "}", "[", "]", "\"", "\\", ":", ",", " ", "\n",
                      "```", "<think>", "</think>", #""text":"あ\u30"#, #""url":"#, "説明の文です。", String(repeating: "長い説明です。", count: 9)]
        var seed: UInt64 = 1
        func next(_ count: Int) -> Int {
            seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Int(seed >> 33) % count
        }
        for _ in 0..<4_000 {
            let text = (0...next(10)).map { _ in pieces[next(pieces.count)] }.joined()
            let whole = StreamedAskJSON(text)
            var reader = StreamedAskJSON()
            for scalar in text.unicodeScalars { reader.append(String(scalar)) }
            #expect(reader.answer == whole.answer && reader.isObject == whole.isObject && reader.unfinished?.text == whole.unfinished?.text, "\(text)")
        }
    }

    @Test func half_escapes_areHeldBack() {
        #expect(StreamedAskJSON(#"{"action":"answer","text":"あ\"#).answer == "あ")
        #expect(StreamedAskJSON(#"{"action":"answer","text":"あ\u30"#).answer == "あ")
        #expect(StreamedAskJSON(#"{"action":"answer","text":"あ\ud83d"#).answer == "あ")
        #expect(StreamedAskJSON(#"{"action":"answer","text":"あ\ud83d\ude"#).answer == "あ")
        #expect(StreamedAskJSON(#"{"action":"answer","text":"あ\ud83d\ude00"#).answer == "あ😀")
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
        #expect(answers("次の JSON です: {\"action\":\"answer\",\"text\":\"本文\"}").last == "本文")
        #expect(!answers("次の JSON です: {\"action\":\"answer\",\"text\":\"本文\"}").contains { $0.contains("JSON") })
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
        // text が閉じていても、置き換えに使う文を回答として出さない
        #"{"action":"replace","text":"全部ある""#, #"{"text":"全部ある","action":"replace""#, #"{"text":"全部ある","action":"repl"#,
        #"{"action":"repl"#, #"{"action":"answer""#,
        // action が届く前に切れた。置き換えに使う文かもしれない
        #"{"text":"書きかけ"#, #"{"text":"全部ある""#, #"{"text":"全部ある","url":"htt"#, #"{"text":"全部ある","action":"ans"#,
    ])
    func otherActionsFailWithoutShowingTheText(json: String) {
        let (result, shown) = read(json)
        #expect(throws: LLMError.self) { try result.get() }
        #expect(shown.isEmpty)
    }

    @Test(arguments: [#"{"action":"answer","text":"全部ある""#, #"{"text":"全部ある","action":"answer""#, #"{"text":"全部ある"}"#, #"{"text":"全部ある"} 以上 }"#])
    func aFinishedTextIsUsedEvenIfTheObjectIsNotClosed(json: String) throws {
        #expect(try read(json).0.get() == .answer("全部ある"))
    }

    /// 動作を表すキーのない JSON は、回答の文の一部として読む。まとめて届いても、少しずつ届いても同じ
    @Test(arguments: [
        #"例えば {"name": "太郎"} のように書きます。"#, #"{"name": "太郎"}"#, #"{"name": "太郎"} のように、"# + String(repeating: "文字列を囲みます。", count: 12),
        #"{"name": {"text": "太郎"}} と {"age": 3} のように、"# + String(repeating: "文字列を囲みます。", count: 12),
        "```json\n{\"name\": \"太郎\"}\n```\n" + String(repeating: "このように書きます。", count: 12),
        // 文の途中の例。入れ子の中や、action のない所に、応答と同じ名前のキーがある
        #"例: {"user": {"text": "太郎"}} のように書きます。"#, #"例: {"text": "太郎"} のように書きます。"#,
        #"画像は {"type": "image_url", "image_url": {"url": "https://example.com/a}b.png"}} のように書きます。"# + String(repeating: "文字列を囲みます。", count: 12),
        String(repeating: "説明です。", count: 15) + #"{"a": "\"}{", "b": [{"action": "answer", "text": "太郎"}]} と {"url": "https://example.com"} のように書きます。"#,
        // 先頭のコードが JSON ではない
        "```python\n{\"りんご\", \"みかん\"}\n```\n" + String(repeating: "集合はこのように書きます。", count: 12),
    ])
    func anExampleIsPartOfTheAnswer(text: String) throws {
        let (result, shown) = read(text)
        #expect(try result.get() == .answer(text))
        #expect(shown.isEmpty)
        #expect(StreamedAskJSON(text).answer == (text.count >= StreamedAskJSON.plainThreshold ? text : nil))
        var reader = StreamedAskJSON()
        // 出した文は、例を読んでいる間も引っ込めない
        var shownLength = 0
        for character in text {
            reader.append(String(character))
            let length = reader.answer?.count ?? 0
            #expect(length >= shownLength, "\(length) < \(shownLength)")
            shownLength = length
        }
        #expect(reader.answer == StreamedAskJSON(text).answer)
        #expect { try Prompts.outcome(json: text, isCut: true, request: request()) } throws: { isInterrupted($0) }
    }

    /// 前置きの後が書き換えの応答だと分かったら、出していた文を引っ込める。例の途中で切れたら、例の前までを残す
    @Test func whatFollowsALongPreambleDecidesTheAnswer() {
        let preamble = String(repeating: "説明の文です。", count: 12)
        #expect(StreamedAskJSON(preamble + #"{"text":"置き換える文""#).answer == preamble)
        #expect(StreamedAskJSON(preamble + #"{"text":"置き換える文","action":"replace""#).answer == nil)
        let (result, shown) = read(preamble + #"{"text":"書きか"#)
        #expect { try result.get() } throws: { isInterrupted($0) }
        #expect(shown == [preamble])
    }

    @Test(arguments: [#"JSON です: {"action":"answer","text":"本文"}"#, "```json\n{\"text\": \"本文\"}\n```", #"<think>{"a":1}</think>{"n":1,"action":"answer","text":"本文"}"#,
                      #"{"name":"例"} {"action":"answer","text":"本文"}"#, #"{"a":{"text":"例"}} です。{"action":"answer","text":"本文"}"#,
                      // 前置きの { や " が閉じていなくても、行の先頭から始まる応答は読む
                      "JSON は { と \" で始めます。\n{\"action\":\"answer\",\"text\":\"本文\"}", "例は {\"text\": \"太郎\"} です。\n{\"action\":\"answer\",\"text\":\"本文\"}"])
    func theAnswerAfterAPreambleIsStillRead(json: String) throws {
        #expect(try read(json).0.get() == .answer("本文"))
        var reader = StreamedAskJSON()
        for character in json { reader.append(String(character)) }
        #expect(reader.answer == (json.contains("action") ? "本文" : nil))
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
