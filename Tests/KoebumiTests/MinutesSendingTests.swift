import Foundation
import Testing
@testable import Koebumi

private let blank = #"{"title": "", "topics": [], "decisions": [], "actions": [], "openQuestions": [], "summary": []}"#

private func decisions(_ rows: [(String, Int)]) -> String {
    #"{"title": "t", "topics": [], "actions": [], "openQuestions": [], "summary": [], "decisions": ["# + rows.map { #"{"text": "\#($0.0)", "sources": [\#($0.1)]}"# }.joined(separator: ",") + "]}"
}

private func talk(_ count: Int) -> MinutesInput {
    MinutesInput(kind: .online, utterances: (0..<count).map { Utterance(id: $0, speaker: .others, start: Double($0) * 5, end: Double($0) * 5 + 4, text: "これは \($0) 番目の発言で、少し長めに話しています。") })
}

/// OpenAI 互換のサービスに送る中身。本物には送らない
@Suite struct MinutesRequestTests {
    private let form = MinutesForm(hasNotes: false)

    /// 送られた中身を見て返事を決めるサーバー
    private final class Server: @unchecked Sendable {
        private let lock = NSLock()
        private var bodies: [[String: Any]] = []
        private let answer: @Sendable (_ body: [String: Any]) -> (Int, String)

        init(_ answer: @escaping @Sendable ([String: Any]) -> (Int, String)) { self.answer = answer }

        var requests: [[String: Any]] { lock.withLock { bodies } }

        func model(_ service: CompatService = .custom, baseURL: String? = nil, retryAfter: Double? = nil) -> OpenAIMinutesModel {
            var model = OpenAIMinutesModel(engine: OpenAICompatibleEngine(service: service, baseURL: baseURL ?? service.defaultBaseURL, model: "m", apiKey: "test"))
            model.stream = { [self] _, _, body in
                lock.withLock { bodies.append(body) }
                let (status, text) = answer(body)
                var response = StreamedResponse(status: status, isEventStream: false, chunks: AsyncThrowingStream { $0.yield(Data(text.utf8)); $0.finish() })
                response.retryAfter = retryAfter
                return response
            }
            return model
        }
    }

    private static func whole(_ content: String) -> String {
        String(decoding: try! JSONSerialization.data(withJSONObject: ["choices": [["finish_reason": "stop", "message": ["content": content]]]]), as: UTF8.self)
    }
    private static func refused(_ message: String) -> String { #"{"error": {"message": "\#(message)"}}"# }
    private static func shape(_ body: [String: Any]) -> String? { (body["response_format"] as? [String: Any])?["type"] as? String }
    private static func system(_ body: [String: Any]) -> String { (body["messages"] as? [[String: Any]])?.first?["content"] as? String ?? "" }
    /// 形が文で書いてあるか
    private static func tellsTheShape(_ body: [String: Any]) -> Bool { system(body).contains("openQuestions") && system(body).contains("sources") }

    /// json_schema を断り、形を書かないと別の形で返すサービス
    @Test func aLoweredRequestTellsTheShapeInWords() async throws {
        let server = Server { body in
            if Self.shape(body) == "json_schema" { return (400, Self.refused("Invalid parameter: 'response_format' of type 'json_schema' is not supported with this model")) }
            return (200, Self.whole(Self.tellsTheShape(body) ? decisions([("進める", 3)]) : #"{"meeting_minutes": "進める"}"#))
        }
        for service in [CompatService.openai, .groq, .custom] {
            let reply = try await server.model(service).reply(system: "S", user: "U", form: form)
            #expect(MinutesDraft(json: reply.text)?.decisions.count == 1)
        }
        #expect(server.requests.filter { Self.shape($0) != "json_schema" }.allSatisfy { Self.tellsTheShape($0) })
    }

    /// 形の指定を黙って無視するサービス。OpenAI の名前でも、接続先を変えていれば本物ではない
    @Test func servicesThatMayIgnoreTheFormatAreToldTheShapeFromTheStart() async throws {
        let server = Server { body in (200, Self.whole(Self.tellsTheShape(body) ? decisions([("進める", 3)]) : "決まったのは、進めることです。")) }
        for (service, url) in [(CompatService.custom, nil), (.ollama, nil), (.groq, nil), (.openrouter, nil), (.gemini, nil), (.openai, "https://proxy.example.com/v1")] as [(CompatService, String?)] {
            let reply = try await server.model(service, baseURL: url).reply(system: "S", user: "U", form: form)
            #expect(MinutesDraft(json: reply.text)?.decisions.count == 1, "\(service)")
        }
        #expect(server.requests.count == 6)
        // 本物の OpenAI はスキーマを守るので、同じことを 2 度書かない
        _ = try await server.model(.openai).reply(system: "S", user: "U", form: form)
        #expect(Self.system(server.requests.last!) == "S")
    }

    /// 長い会議の次の部分では、断られると分かっている送り方を繰り返さない
    @Test func whatWasAcceptedIsRemembered() async throws {
        let server = Server { body in Self.shape(body) == nil ? (200, Self.whole(blank)) : (400, Self.refused("response_format is not supported")) }
        let model = server.model()
        for _ in 0..<3 { _ = try await model.reply(system: "S", user: "U", form: form) }
        #expect(server.requests.count == 5)
    }

    /// どの指定が悪いのかを言わない断り方では、まとめて外して 1 回だけ送り直す
    @Test func aVagueRefusalIsRetriedOnceWithoutOptions() async throws {
        let picky = Server { body in body["stream_options"] == nil && Self.shape(body) == nil ? (200, Self.whole(blank)) : (400, Self.refused("Bad request")) }
        _ = try await picky.model().reply(system: "S", user: "U", form: form)
        #expect(picky.requests.count == 2)
        let always = Server { _ in (400, Self.refused("Bad request")) }
        await #expect(throws: LLMError.self) { _ = try await always.model(.openai).reply(system: "S", user: "U", form: form) }
        // 会議の文を残さない指定は、外さない
        #expect(always.requests.count == 2 && always.requests.allSatisfy { $0["store"] as? Bool == false })
    }

    /// 指定を外しても直らない誤りでは、会議の文を何度も送らない
    @Test(arguments: ["The model 'x' does not exist", "model not found", "Your credit balance is too low", "Invalid API key", "You have reached your specified API usage limits."])
    func aMistakeInTheSettingsIsSentOnlyOnce(message: String) async {
        let server = Server { _ in (400, Self.refused(message)) }
        await #expect(throws: LLMError.self) { _ = try await server.model().reply(system: "S", user: "U", form: form) }
        #expect(server.requests.count == 1)
    }

    @Test func aRateLimitCarriesTheWait() async {
        let server = Server { _ in (429, Self.refused("Rate limit reached")) }
        await #expect(throws: MinutesRateLimited(message: "Rate limit reached", retryAfter: 12)) { _ = try await server.model(retryAfter: 12).reply(system: "S", user: "U", form: form) }
    }

    private static let gemini = #"[{"error": {"code": 429, "message": "You exceeded your current quota, please check your plan and billing details.\nPlease retry in 17.4s.", "status": "RESOURCE_EXHAUSTED", "details": [{"@type": "type.googleapis.com/google.rpc.RetryInfo", "retryDelay": "17s"}]}}]"#
    private static let groq = #"{"error": {"message": "Rate limit reached for model `m` on tokens per minute (TPM): Limit 12000, Used 11000, Requested 3000. Please try again in 1m2.5s. Need more tokens? Upgrade at https://console.groq.com/settings/billing", "type": "tokens", "code": "rate_limit_exceeded"}}"#
    private static let short = MinutesInput(kind: .online, utterances: sampleMeeting)

    /// 一時的な上限の文にも quota や billing と書くサービスがある。待つ秒数があれば、先に待つ
    @Test(arguments: [(gemini, nil, 17.0), (groq, nil, 62.5), (groq, 22.5, 22.5), (refused("Slow down. Please try again in 850ms."), nil, 0.85), (refused("Try again in 2 minutes"), nil, 120)] as [(String, Double?, Double)])
    func aTemporaryLimitIsWaitedOut(body: String, header: Double?, expected: Double) async throws {
        let calls = Locked(0), waited = Locked<[Double]>([])
        let server = Server { _ in
            let call = calls.withLock { $0 += 1; return $0 }
            return call == 1 ? (429, body) : (200, Self.whole(decisions([("進める", 3)])))
        }
        _ = try await MinutesWriter(model: server.model(retryAfter: header), pause: { s in waited.withLock { $0.append(s) } }).write(Self.short)
        #expect(waited.value.count == 1 && abs((waited.value.first ?? 0) - expected) < 0.01, "\(waited.value)")
    }

    /// 契約の 1 か月の上限。Retry-After は付かない（platform.claude.com の Reaching your spend cap）
    private static let spendCap = #"{"type": "error", "error": {"type": "rate_limit_error", "message": "You have reached your API usage limits: your organization has crossed its monthly API usage threshold. You will regain access on 2026-09-01 at 00:00 UTC.", "details": {"error_code": "enforced_spend_limit_reached"}}}"#

    /// 待っても直らないものは、1 回で止めて、残高のことか、いつ使えるかを伝える
    @Test(arguments: [
        (#"{"error": {"message": "You exceeded your current quota, please check your plan and billing details.", "type": "insufficient_quota", "code": "insufficient_quota"}}"#, 5.0, "支払い"),
        (#"{"error": {"message": "Your credit balance is too low"}}"#, nil, "支払い"), (#"{"error": {"message": "Rate limit reached for tokens per day. Please try again in 1h5m."}}"#, nil, "約 65 分"), (gemini, 7_200, "約 2 時間"), (spendCap, nil, "支払い"),
    ] as [(String, Double?, String)]) func aLimitThatWaitingCannotFixStopsAtOnce(body: String, header: Double?, expected: String) async {
        let waited = Locked<[Double]>([]), server = Server { _ in (429, body) }
        do {
            _ = try await MinutesWriter(model: server.model(retryAfter: header), pause: { s in waited.withLock { $0.append(s) } }).write(Self.short)
            Issue.record("expected a failure")
        } catch {
            let reason = await MinutesCoordinator.explain(error, model: "M")
            if L10n.current == .ja { #expect(reason.contains(expected), "\(reason)") }
        }
        #expect(waited.value.isEmpty && server.requests.count == 1)
    }

    /// 1 回の量が、1 分に送れる量より多い。待っても直らないので、分けて送る
    @Test func aRequestAboveTheMinuteLimitIsSplit() async throws {
        let waited = Locked<[Double]>([])
        let server = Server { body in
            let user = (body["messages"] as? [[String: Any]])?.last?["content"] as? String ?? ""
            return AskHistory.tokens(user) > 3_000 ? (429, Self.refused("Request too large for m on tokens per min (TPM): Limit 3000, Requested 9000. The input or output tokens must be reduced in order to run successfully."))
                : (200, Self.whole(decisions([("進める", 3)])))
        }
        let result = try await MinutesWriter(model: server.model(.openai), pause: { s in waited.withLock { $0.append(s) } }).write(talk(300))
        #expect(result.parts > 1 && waited.value.isEmpty)
    }

    /// 選んだサーバーが別の接続先に転送しても、会議の文を渡さない。同じ接続先の中の転送には従う
    @Test func aRedirectElsewhereIsRefused() async throws {
        let other = try await LoopbackServer { _ in (200, [:], Self.whole(blank)) }
        for status in [301, 307, 308] {
            let first = try await LoopbackServer { _ in (status, ["Location": "http://127.0.0.1:\(other.port)/v1/chat/completions"], "") }
            let model = OpenAIMinutesModel(engine: OpenAICompatibleEngine(service: .custom, baseURL: "http://127.0.0.1:\(first.port)/v1", model: "m", apiKey: "test"))
            await #expect { _ = try await MinutesWriter(model: model).write(Self.short) } throws: { "\($0.localizedDescription)".contains(":\(other.port)") }
            #expect(first.requests.count == 1 && other.requests.isEmpty, "\(status)")
        }
        let moved = try await LoopbackServer { head in head.contains("/new/") ? (200, [:], Self.whole(decisions([("進める", 3)]))) : (307, ["Location": "/new/v1/chat/completions"], "") }
        let model = OpenAIMinutesModel(engine: OpenAICompatibleEngine(service: .custom, baseURL: "http://127.0.0.1:\(moved.port)/v1", model: "m", apiKey: "test"))
        #expect(try await MinutesWriter(model: model).write(Self.short).minutes.decisions.count == 1)
    }

    /// 形に合わなかった返事のやり直しは、全体で 1 回だけ。エンジンの中でも送り直すと 4 回になる
    @Test func aSchemaFailureIsRetriedOnceInTotal() async {
        let calls = Locked(0)
        var engine = ClaudeEngine(apiKey: "test", model: ClaudeModel.opus.rawValue, webSearch: false)
        engine.stream = { _, _ in
            calls.withLock { $0 += 1 }
            return StreamedResponse(status: 200, isEventStream: false, chunks: AsyncThrowingStream {
                $0.yield(Data(#"{"stop_reason": "schema_enforcement_failed", "content": [{"type": "text", "text": "{}"}], "usage": {"input_tokens": 1, "output_tokens": 1}}"#.utf8))
                $0.finish()
            })
        }
        let model = ClaudeMinutesModel(engine: engine)
        await #expect(throws: MinutesError.unreadable) { _ = try await MinutesWriter(model: model).write(MinutesInput(kind: .online, utterances: sampleMeeting)) }
        #expect(calls.value == 2)
    }
}

/// 待つ、やり直す、つなぐ
@Suite struct MinutesRecoveryTests {
    private func writer(_ model: FakeMinutesModel, _ waited: Locked<[Double]> = Locked([]), progress: MinutesProgress? = nil) -> MinutesWriter {
        MinutesWriter(model: model, progress: progress, pause: { seconds in waited.withLock { $0.append(seconds) } })
    }
    private let short = MinutesInput(kind: .online, utterances: sampleMeeting)
    private static let good = decisions([("10 月 10 日にする", 3)])

    @Test func itWaitsAsLongAsTheServiceAsks() async throws {
        let waited = Locked<[Double]>([])
        let model = FakeMinutesModel { call, _, _ in
            if call == 0 { throw MinutesRateLimited(message: "slow down", retryAfter: 37) }
            return MinutesReply(text: Self.good)
        }
        let result = try await writer(model, waited).write(short)
        #expect(waited.value == [37] && model.calls.count == 2 && result.retries == 0)
    }

    /// 待ち時間が長すぎるときは、待たずに理由を出す。待つのは 2 回まで
    @Test(arguments: [("slow down", 600.0, 1, 0), ("You exceeded your current quota", 5, 3, 2), ("slow down", 5, 3, 2)] as [(String, Double, Int, Int)])
    func itDoesNotWaitForever(message: String, seconds: Double, calls: Int, waits: Int) async {
        let waited = Locked<[Double]>([])
        let model = FakeMinutesModel { _, _, _ in throw MinutesRateLimited(message: message, retryAfter: seconds) }
        await #expect { _ = try await writer(model, waited).write(short) } throws: { ($0 as? MinutesRateLimited)?.message == message }
        #expect(model.calls.count == calls && waited.value.count == waits)
    }

    @Test func aServiceProblemIsRetriedOnceAfterAPause() async {
        let waited = Locked<[Double]>([])
        let model = FakeMinutesModel { _, _, _ in throw LLMError.http(503, "busy") }
        await #expect { _ = try await writer(model, waited).write(short) } throws: { if case LLMError.http(503, _) = $0 { true } else { false } }
        #expect(model.calls.count == 2 && waited.value.count == 1)
    }

    @Test func aReplyWithNothingInItIsAnErrorNotEmptyMinutes() async {
        let model = FakeMinutesModel(replies: [blank])
        await #expect(throws: MinutesError.empty) { _ = try await writer(model).write(short) }
        // 形は正しいので、送り直さない
        #expect(model.calls.count == 1)
    }

    /// 書けた部分は、次に作るときに送らない
    @Test func writtenPartsAreReused() async throws {
        let progress = MinutesProgress(), broken = Locked(true)
        let model = FakeMinutesModel(partLimit: 2_000) { call, _, _ in
            if call == 2, broken.value { throw LLMError.http(401, "no") }
            return MinutesReply(text: Self.good)
        }
        await #expect(throws: LLMError.self) { _ = try await writer(model, progress: progress).write(talk(200)) }
        #expect(progress.count == 2)
        broken.withLock { $0 = false }
        let before = model.calls.count
        let result = try await writer(model, progress: progress).write(talk(200))
        let sent = model.calls.dropFirst(before).filter { $0.user.contains("<書き起こし>") }.count
        #expect(result.parts > 3 && sent == result.parts - 2)
    }

    // MARK: - まとめられないとき

    private func isMerge(_ user: String) -> Bool { user.contains("<まとめ") }

    /// 部分は書けているので、まとめだけの失敗で全部を失わない
    @Test(arguments: ["cut", "unreadable", "empty", "long"]) func aFailedMergeJoinsTheParts(how: String) async throws {
        let model = FakeMinutesModel(partLimit: 2_000) { call, _, user in
            guard user.contains("<まとめ") else { return MinutesReply(text: decisions([("\(call) 番目の部分で決めた", Int(user.matches(of: #/\n\[(\d+)\]/#).last!.output.1)!)])) }
            switch how {
            case "cut": return MinutesReply(text: Self.good, isCut: true)
            case "unreadable": return MinutesReply(text: "できません")
            case "empty": return MinutesReply(text: blank)
            default: throw LLMError.contextTooLong
            }
        }
        let result = try await writer(model).write(talk(200))
        #expect(result.minutes.isJoinedOnly && result.minutes.decisions.count == result.parts && result.parts > 2)
    }

    /// 2 つ合わせると入り切らない途中のまとめは、送らずにつなぐ
    @Test func draftsTooLargeToMergeAreNotSent() async throws {
        let model = FakeMinutesModel(partLimit: 2_000) { call, _, user in
            let id = Int(user.matches(of: #/\n\[(\d+)\]/#).last!.output.1)!
            return MinutesReply(text: decisions((0..<30).map { ("\(call) 番目の部分の \($0) 個目に決めた、とても長い説明のついたこと。会場と受付と印刷の話", id) }))
        }
        let result = try await writer(model).write(talk(150))
        #expect(model.calls.allSatisfy { !isMerge($0.user) } && model.calls.count == result.parts)
        #expect(result.minutes.isJoinedOnly && result.minutes.decisions.count == result.parts * 30)
    }

    /// 1 段目のまとめに失敗しても、次の段で全体をまとめられたら、つないだだけではない
    @Test func aMergeThatSucceedsLaterClearsTheMark() async throws {
        func write(failing: Int) async throws -> MinutesResult {
            let merges = Locked(0)
            let model = FakeMinutesModel(partLimit: 2_000) { call, _, user in
                let id = Int(user.matches(of: #/\[(\d+)\]/#).last!.output.1)!
                guard user.contains("<まとめ") else { return MinutesReply(text: decisions((0..<8).map { ("\(call) 番目の部分の \($0) 個目に決めた、とても長い説明のついたこと", id) })) }
                let merge = merges.withLock { $0 += 1; return $0 }
                if failing == 0 || merge == failing || merge == failing + 1 { return MinutesReply(text: "できません") }
                return MinutesReply(text: decisions([("進める", id)]))
            }
            let result = try await writer(model).write(talk(600))
            #expect(merges.value > 2, "段が 1 つしかない")
            return result
        }
        #expect(try await write(failing: 1).minutes.isJoinedOnly == false)
        #expect(try await write(failing: 0).minutes.isJoinedOnly)
    }

    @Test func aNormalMergeIsNotCalledJoined() async throws {
        let model = FakeMinutesModel(partLimit: 2_000) { _, _, user in
            MinutesReply(text: decisions([("進める", Int(user.matches(of: #/\[(\d+)\]/#).last!.output.1)!)]))
        }
        #expect(try await writer(model).write(talk(150)).minutes.isJoinedOnly == false)
    }

    /// ほかの部分の番号は、会議にある番号でも、その部分の根拠ではない
    @Test func aPartCannotCiteWhatItWasNotGiven() async throws {
        let model = FakeMinutesModel(partLimit: 2_000) { call, _, user in
            if user.contains("<まとめ") { throw LLMError.contextTooLong }
            return MinutesReply(text: decisions([("\(call) 番目に決めた", 199)]))
        }
        let result = try await writer(model).write(talk(200))
        let cited = result.minutes.decisions.filter { $0.sources == [199] }
        #expect(cited.count == 1 && result.minutes.decisions.count == result.parts && result.report.invalidSources == result.parts - 1)
    }

    /// 長い 1 発言は文の切れ目で分け、どの部分にも番号と話した人を付ける
    @Test func aLongRemarkIsCutAtSentences() {
        let body = (0..<200).map { "\($0) 番目の文です。" }.joined()
        let parts = MinutesWriter.split(["[4] 0:01 自分: " + body], limit: 600).joined()
        #expect(parts.count > 3 && parts.allSatisfy { $0.hasPrefix("[4] 0:01 自分: ") && $0.hasSuffix("。") })
        #expect(parts.map { $0.dropFirst("[4] 0:01 自分: ".count) }.joined() == body)
    }

    @Test(arguments: [("12", 12.0), ("0", 0), ("Wed, 21 Oct 2015 07:28:30 GMT", 30), ("Wed, 21 Oct 2015 07:27:00 GMT", 0), ("soon", nil), ("-5", nil)] as [(String, Double?)])
    func retryAfterIsReadInBothForms(header: String, expected: Double?) {
        #expect(HTTP.seconds(retryAfter: header, now: Date(timeIntervalSince1970: 1_445_412_480)) == expected)
    }
}

/// 議事録の送り先とキー。キーチェーンの代わりに、メモリの中の置き場所を使う
@Suite @MainActor struct MinutesDestinationTests {
    private final class Keys {
        var stored: [String: String] = [:]
    }
    private let keys = Keys()

    private func store(_ change: (inout AppSettings) -> Void = { _ in }) -> SettingsStore {
        var settings = AppSettings()
        settings.minutesProvider = .openAICompatible
        change(&settings)
        return SettingsStore(preview: settings, readKey: { [keys] in keys.stored[$0] ?? "" }, writeKey: { [keys] in keys.stored[$1] = $0.isEmpty ? nil : $0 })
    }
    private func key(_ store: SettingsStore) -> String { store.apiKey(AppSettings.minutesAccount(store.settings.minutesService)) }

    /// 整形の側で何を変えても、会議の文の送り先は変わらない
    @Test func cleanupNeverMovesTheMinutes() {
        var settings = AppSettings()
        settings.compatService = .custom
        settings.compatBaseURLs["custom"] = "https://a.example.com/v1"
        settings.minutesProvider = .openAICompatible
        let before = MinutesModels.destination(settings)
        #expect(before?.contains("a.example.com") == true)
        settings.compatBaseURLs["custom"] = "https://b.example.com/v1"
        settings.compatService = .groq
        settings.compatModels["custom"] = "other"
        settings.llmProvider = .claude
        #expect(MinutesModels.destination(settings) == before && settings.minutesService == .custom)
        // 議事録の側の変更は、整形に響かない
        settings.minutesCompatService = .openai
        settings.minutesCompatBaseURLs["openai"] = "https://c.example.com/v1"
        #expect(settings.compatService == .groq && settings.compatBaseURLs["openai"] == nil && MinutesModels.destination(settings) != before)
    }

    @Test func theSeparateSettingsSurviveSaving() throws {
        let store = store { $0.minutesCompatService = .custom; $0.minutesCompatBaseURLs["custom"] = "https://a.example.com/v1" }
        let read = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(store.settings))
        #expect(MinutesModels.destination(read) == MinutesModels.destination(store.settings))
    }

    @Test func theSameAddressSharesOneKey() {
        let store = store()
        store.setAPIKey("k", for: "openai")
        #expect(key(store) == "k")
        store.setAPIKey("k2", for: AppSettings.minutesAccount(.openai))
        #expect(keys.stored == ["openai": "k2"])
    }

    /// 整形で入れたキーを、議事録だけが使う別の接続先に送らない。逆も同じ
    @Test func aKeyIsNotSentToAnotherAddress() {
        let store = store()
        store.setAPIKey("cleanup", for: "openai")
        store.settings.minutesCompatBaseURLs["openai"] = "https://proxy.example.com/v1"
        #expect(key(store) == "")
        store.setAPIKey("proxy", for: AppSettings.minutesAccount(.openai))
        #expect(key(store) == "proxy" && store.apiKey("openai") == "cleanup")
        store.settings.minutesCompatBaseURLs["openai"] = ""
        #expect(key(store) == "cleanup")
        // 同じホストでも、ポートか http かが違えば別
        for url in ["https://api.openai.com:8443/v1", "http://api.openai.com/v1", "https://api.openai.com.example.com/v1", "https://api.openai.com@example.com/v1", "読めない"] {
            store.settings.minutesCompatBaseURLs["openai"] = url
            #expect(key(store) == "", "\(url)")
        }
        store.settings.minutesCompatBaseURLs["openai"] = "https://API.openai.com:443/v1/"
        #expect(key(store) == "cleanup")
    }

    /// カスタムの接続先を後から変えたら、前の接続先のために入れたキーは使わない
    @Test func aCustomKeyStaysWithTheAddressItWasEnteredFor() {
        let store = store { $0.compatBaseURLs["custom"] = "https://a.example.com/v1"; $0.minutesCompatService = .custom }
        store.setAPIKey("a", for: "custom-llm")
        #expect(key(store) == "a")
        store.settings.compatBaseURLs["custom"] = "https://b.example.com/v1"
        #expect(key(store) == "a")
        store.settings.minutesCompatBaseURLs["custom"] = "https://b.example.com/v1"
        #expect(key(store) == "")
    }

    /// 議事録の画面で消したら、議事録では使わない。整形と音声認識のキーは、その画面で消すまで残す
    @Test func deletingTheKeyStopsUsingItOnlyForMinutes() throws {
        let store = store()
        store.setAPIKey("k", for: "openai")
        store.setAPIKey("", for: AppSettings.minutesAccount(.openai))
        #expect(key(store) == "" && store.apiKey("openai") == "k")
        // アプリを開き直しても同じ
        store.settings = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(store.settings))
        #expect(key(store) == "")
        store.setAPIKey("k2", for: AppSettings.minutesAccount(.openai))
        #expect(key(store) == "k2" && store.apiKey("openai") == "k", "整形のキーは変わらない")
        // 専用のキーを消しても、共通のキーには戻らない。戻すには、共通と同じキーを入れる
        store.setAPIKey("", for: AppSettings.minutesAccount(.openai))
        #expect(key(store) == "" && store.apiKey("openai") == "k")
        store.setAPIKey("k", for: AppSettings.minutesAccount(.openai))
        store.setAPIKey("k3", for: "openai")
        #expect(key(store) == "k3")
    }

    /// 整形が別の接続先に移った後で、議事録のキーを消す
    @Test func deletingTheKeyLeavesTheOneCleanupUsesElsewhere() {
        let store = store { $0.compatBaseURLs["custom"] = "https://a.example.com/v1"; $0.minutesCompatService = .custom }
        store.setAPIKey("a", for: "custom-llm")
        store.settings.compatBaseURLs["custom"] = "https://b.example.com/v1"
        store.setAPIKey("minutes", for: AppSettings.minutesAccount(.custom))
        #expect(key(store) == "minutes")
        store.setAPIKey("", for: AppSettings.minutesAccount(.custom))
        #expect(key(store) == "" && store.apiKey("custom-llm") == "a")
    }

    /// 選ぶ前に読んだ送り先と、選んだ後の送り先が違うと、「外に出ません」を読んで選んだ人の会議が外に出る
    @Test(arguments: CompatService.allCases) func theDestinationReadBeforeChoosingIsTheRealOne(service: CompatService) {
        for url in ["", service.defaultBaseURL, "https://server.example.com/v1", "http://localhost:4000/v1", "http://127.0.0.1:11434/v1"] {
            for model in ["", "local", "gpt-oss:120b-cloud"] {
                for hasChosen in [false, true] {
                    var settings = AppSettings()
                    if hasChosen { settings.minutesProvider = .openAICompatible; settings.minutesProvider = .claude }
                    settings.compatService = service
                    settings.compatBaseURLs[service.rawValue] = url
                    settings.compatModels[service.rawValue] = model
                    let before = MinutesEngineInfo(.openAICompatible, settings)
                    settings.minutesProvider = .openAICompatible
                    let after = MinutesEngineInfo(.openAICompatible, settings)
                    #expect(before.destination == after.destination && before.leavesMac == after.leavesMac, "\(service) \(url) \(model)")
                    #expect((after.leavesMac == false) == (MinutesModels.destination(settings)!.hasSuffix("(this Mac)") && service == .ollama))
                }
            }
        }
    }
}

@Suite struct MinutesGradingTests {
    private func gold(_ actions: String, decisions: String = "[]") throws -> MinutesEval.Case {
        try JSONDecoder().decode(MinutesEval.Case.self, from: Data(#"""
        {"id": "x", "kind": "online", "utterances": [{"id": 0, "speaker": "me", "start": 0, "end": 1, "text": "あ"}],
         "gold": {"decisions": \#(decisions), "actions": \#(actions), "openQuestions": [], "summary": [], "forbidden": []}}
        """#.utf8))
    }

    @Test func repeatedLinesAreCounted() throws {
        let c = try gold("[]", decisions: #"[{"id": "fee", "match": [["手数料"]]}]"#)
        var minutes = Minutes(title: "t")
        minutes.decisions = [.init(text: "手数料は 5% にする"), .init(text: "手数料を 5% と決めた")]
        let grade = MinutesEval.grade(minutes, c)
        #expect(grade.decisions == .init(hit: 1, of: 1) && grade.duplicates == 1 && grade.extraDecisions == 0)
    }

    /// 「15日」は「5日」ではなく、「1.5%」は「5%」でも「15%」でもない
    @Test(arguments: [("15日に送る", "5日", false), ("5日に送る", "5日", true), ("1.5%にする", "5%", false), ("1.5%にする", "15%", false), ("1.5%にする", "1.5%", true), ("10:30に集まる", "0:30", false)])
    func numbersMatchWhole(text: String, word: String, expected: Bool) { #expect(MinutesEval.matches(text, [[word]]) == expected) }

    /// 同じやることに違う担当を 2 行書いたら、片方が合っていても誤り
    @Test func everyMatchingLineMustHaveTheRightOwner() throws {
        let c = try gold(#"[{"id": "a", "match": [["案内"]], "owner": ["原田"]}]"#)
        var minutes = Minutes(title: "t")
        minutes.actions = [.init(task: "案内を書く", owner: "原田"), .init(task: "案内を書く", owner: "田中")]
        #expect(MinutesEval.grade(minutes, c).owners == .init(hit: 0, of: 1))
    }

    /// 作れなかった会議も、0 点として数える
    @Test func aFailureCountsAsMissingEverything() throws {
        let c = try gold(#"[{"id": "a", "match": [["案内"]], "owner": ["原田"]}]"#, decisions: #"[{"id": "fee", "match": [["手数料"]]}]"#)
        let grade = MinutesEval.grade(Minutes(title: ""), c)
        #expect(grade.actions == .init(hit: 0, of: 1) && grade.decisions == .init(hit: 0, of: 1))
    }

    /// 「要確認」の印の数と、そのうち正解だった数
    @Test func marksOnRightOwnersAreCounted() throws {
        let c = try gold(#"[{"id": "a", "match": [["案内"]], "owner": ["原田"], "due": ["金曜"]}]"#)
        var minutes = Minutes(title: "t")
        minutes.actions = [.init(task: "案内を書く", owner: "原田", due: "水曜", isOwnerUnconfirmed: true, isDueUnconfirmed: true), .init(task: "案内を書く", owner: "原田", due: "金曜")]
        #expect(MinutesEval.grade(minutes, c).unconfirmed == .init(hit: 1, of: 2))
    }
}
