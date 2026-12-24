import Foundation
import Testing
@testable import Koebumi

@MainActor @Suite struct StyleTrialTests {
    private static let audio = RecordedAudio(samples: Array(repeating: 0.1, count: 16_000))
    private nonisolated static let spoken = "資料は明日の朝に送ります。"

    /// 話した文を整形させる。AI に渡した文の数を返す
    private func dictate(_ c: DictationController, _ engine: PolishEngine, category: AppCategory = .other, appName: String = "") async throws -> Int {
        let before = engine.spokenCalls
        var item = Self.item(category, appName)
        try await c.reprocess(&item, audio: Self.audio, engine: nil, history: [])
        #expect(item.output == Self.spoken)
        return engine.spokenCalls - before
    }

    private static func item(_ category: AppCategory, _ appName: String = "") -> HistoryItem {
        var item = HistoryItem(id: UUID(), mode: .dictate)
        item.category = category
        item.appName = appName
        return item
    }

    /// 本物の AI・マイク・設定・文体のファイルを使わない。文体を学習した種類のアプリは「その他」だけにする
    private func controller(_ engine: PolishEngine, delay: Duration = .zero) -> DictationController {
        var settings = AppSettings()
        settings.llmProvider = .appleOnDevice
        settings.dictationLanguages = ["ja-JP"]
        for c in AppCategory.allCases where c != .other { settings.categoryStyles[c.rawValue] = .formal }
        let c = DictationController()
        c.settingsStore = SettingsStore(preview: settings)
        c.personalization = PersonalizationStore(fileName: nil)
        c.personalization.apply(StyleAnalysis(general: "style-a", categories: []), sampleCount: 6)
        c.styleTrials = StyleTrialRunner(personalization: c.personalization, delay: delay)
        c.history = HistoryStore(preview: [Self.item(.other)])
        c.makeEngine = { engine }
        c.makeTranscriber = { _ in FixedTranscriber() }
        c.microphoneGranted = { true }
        c.currentContext = { _ in .unknown }
        c.startRecorder = { _ in }
        c.stopRecorder = { Self.audio }
        c.startEngines = { _ in }
        return c
    }

    private func eventually(_ matches: () -> Bool) async -> Bool {
        for _ in 0..<500 {
            if matches() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return false
    }

    /// 裏で動くものが落ち着くまで待っても、AI が呼ばれない
    private func staysQuiet(_ engine: PolishEngine) async -> Bool {
        let before = engine.calls
        try? await Task.sleep(for: .milliseconds(200))
        return engine.calls == before
    }

    @Test func withoutARecordTheAIIsUsed() async throws {
        let engine = PolishEngine()
        let c = controller(engine)
        #expect(try await dictate(c, engine) == 1)
        // 文体の学習をオフにすれば、文体を渡さないので飛ばす
        c.settingsStore.settings.personalizationEnabled = false
        #expect(try await dictate(c, engine) == 0)
    }

    @Test func aStyleThatKeepsShortTextSkipsTheAI() async throws {
        let engine = PolishEngine()
        let c = controller(engine)
        c.startStyleTrials()
        #expect(await eventually { engine.calls == StyleTrial.samples.count })
        #expect(await staysQuiet(engine))
        #expect(try await dictate(c, engine) == 0)
        // 記録があれば、録音の後にも試さない
        c.begin(.dictate)
        c.cancel()
        #expect(await staysQuiet(engine))
    }

    /// 使えない出力は捨てて、AI を待たないときと同じ文を入力するので、文を変えたことにはならない
    @Test func rejectedOutputDoesNotChangeTheText() async throws {
        let engine = PolishEngine({ $0 == "わかった。" ? "わかりました。" : $0 })
        let c = controller(engine)
        c.startStyleTrials()
        // 捨てた文は、本番と同じく 1 回やり直す
        #expect(await eventually { engine.calls == StyleTrial.samples.count + 1 })
        #expect(await staysQuiet(engine))
        #expect(try await dictate(c, engine) == 0)
    }

    /// 文を変えた・失敗した。どちらも 1 回で決めて、同じ組では繰り返さない
    @Test(arguments: ["楽しみです！", nil])
    func aStyleThatChangesShortTextUsesTheAI(_ output: String?) async throws {
        let engine = PolishEngine({ sample in
            guard sample == "楽しみです。" else { return sample }
            guard let output else { throw LLMError.badResponse }
            return output
        })
        let c = controller(engine)
        c.startStyleTrials()
        let tried = StyleTrial.samples.firstIndex(of: "楽しみです。")! + 1
        #expect(await eventually { engine.calls == tried })
        #expect(await staysQuiet(engine))
        #expect(try await dictate(c, engine) == 1)
        let calls = engine.calls
        c.begin(.dictate)
        c.cancel()
        #expect(await staysQuiet(engine) && engine.calls == calls)
    }

    @Test func aNewStyleIsTriedAgain() async throws {
        let engine = PolishEngine()
        let c = controller(engine)
        c.startStyleTrials()
        let count = StyleTrial.samples.count
        #expect(await eventually { engine.calls == count })
        #expect(await staysQuiet(engine))
        #expect(try await dictate(c, engine) == 0)
        // 変わった直後は、まだ記録がないので AI に渡す。録音の流れを見るので、裏で試すのはその後まで止めておく
        c.styleTrials = StyleTrialRunner(personalization: c.personalization, delay: .milliseconds(300))
        c.personalization.apply(StyleAnalysis(general: "style-b", categories: []), sampleCount: 6)
        #expect(try await dictate(c, engine) == 1)
        #expect(await eventually { engine.calls == count * 2 + 1 })
        #expect(await staysQuiet(engine))
        #expect(try await dictate(c, engine) == 0)
    }

    /// クラウドの AI には見本を送らず、学習した文体があれば毎回 AI に渡す
    @Test(arguments: LLMProvider.allCases.filter { $0 != .appleOnDevice && $0 != .none })
    func samplesAreNeverSentToCloudAI(_ provider: LLMProvider) async throws {
        let engine = PolishEngine()
        let c = controller(engine)
        c.settingsStore.settings.llmProvider = provider
        c.startStyleTrials()
        c.begin(.dictate)
        c.cancel()
        #expect(await staysQuiet(engine))
        #expect(engine.calls == 0)
        #expect(try await dictate(c, engine) == 1)
        #expect(engine.calls == 1)
    }

    /// オンデバイスで確かめた記録を、ほかの AI には使わない。戻したら、前の記録を使う
    @Test func theRecordIsOnlyForTheAIThatWasTried() async throws {
        let engine = PolishEngine()
        let c = controller(engine)
        c.startStyleTrials()
        #expect(await eventually { engine.calls == StyleTrial.samples.count })
        #expect(await staysQuiet(engine))
        c.settingsStore.settings.llmProvider = .claude
        #expect(try await dictate(c, engine) == 1)
        #expect(await staysQuiet(engine))
        c.settingsStore.settings.llmProvider = .appleOnDevice
        #expect(try await dictate(c, engine) == 0)
        #expect(await staysQuiet(engine))
    }

    @Test func aRecordingStopsTheTrialAndItContinuesAfterwards() async throws {
        let engine = PolishEngine()
        let hold = StyleTrial.samples[3]
        engine.hold(hold)
        let c = controller(engine)
        c.startStyleTrials()
        #expect(await eventually { engine.calls == 4 })
        c.begin(.dictate)
        #expect(c.phase == .recording)
        // 録音を始めたら、すぐ取り消す。録音している間は動かさない
        #expect(await eventually { engine.cancelled == 1 })
        engine.hold(nil)
        #expect(await staysQuiet(engine))
        c.cancel()
        // 止められたのは失敗ではないので、止めた見本から続ける
        #expect(await eventually { engine.calls == StyleTrial.samples.count + 1 })
        #expect(await staysQuiet(engine))
        #expect(try await dictate(c, engine) == 0)
    }

    /// エージェントへの指示でだけ文を変えるなら、「AI チャット」の記録では飛ばさない
    @Test func agentsHaveTheirOwnRecord() async throws {
        let engine = PolishEngine(agentReply: { $0 == "楽しみです。" ? "楽しみです！" : $0 })
        let c = controller(engine)
        c.settingsStore.settings.categoryStyles[AppCategory.ai.rawValue] = .auto
        c.history = HistoryStore(preview: [Self.item(.ai, "ChatGPT")])
        c.startStyleTrials()
        #expect(await eventually { engine.calls == StyleTrial.samples.count })
        #expect(await staysQuiet(engine))
        #expect(try await dictate(c, engine, category: .ai, appName: "ChatGPT") == 0)
        #expect(try await dictate(c, engine, category: .ai, appName: "Claude Code") == 1)
        #expect(try await dictate(c, engine, category: .ai, appName: "T3 Code") == 1)

        // エージェントに話したことがあれば、エージェント用の指示でも試す
        let before = engine.calls
        c.history = HistoryStore(preview: [Self.item(.ai, "Claude Code"), Self.item(.ai, "ChatGPT")])
        c.begin(.dictate)
        c.cancel()
        let tried = StyleTrial.samples.firstIndex(of: "楽しみです。")! + 1
        #expect(await eventually { engine.calls == before + tried })
        #expect(await staysQuiet(engine))
        #expect(try await dictate(c, engine, category: .ai, appName: "Claude Code") == 1)
        #expect(try await dictate(c, engine, category: .ai, appName: "ChatGPT") == 0)
    }

    /// 最近の 30 件で使っていない種類のアプリでは、AI を呼ばない
    @Test func onlyRecentlyUsedPlacesAreTried() async throws {
        let old = Self.item(.document, "Notes"), chat = Self.item(.chat, "Slack")
        var ask = Self.item(.code, "Xcode")
        ask.mode = .ask
        for (items, places) in [([], 0), ([ask], 0), (Array(repeating: chat, count: 30) + [old], 1), (Array(repeating: chat, count: 29) + [old], 2)] {
            let engine = PolishEngine()
            let c = controller(engine)
            c.settingsStore.settings.categoryStyles = [:]
            c.history = HistoryStore(preview: items)
            c.startStyleTrials()
            #expect(await eventually { engine.calls == places * StyleTrial.samples.count })
            #expect(await staysQuiet(engine))
        }
    }

    /// 履歴を残さない設定でも、起動してから話した種類のアプリは試す
    @Test func placesSpokenToSinceLaunchAreTriedWithoutHistory() async throws {
        let engine = PolishEngine()
        let c = controller(engine)
        c.settingsStore.settings.categoryStyles = [:]
        c.settingsStore.settings.historyRetention = .never
        c.settingsStore.settings.chatPunctuation = .keep
        c.settingsStore.settings.keepAudio = false
        c.settingsStore.settings.autoAddDictionary = false
        c.history = HistoryStore(preview: [])
        c.stats = StatsStore(preview: UsageStats())
        c.dictionary = DictionaryStore(file: nil)
        c.modifierFlags = { [] }
        c.insertText = { _, _ in true }
        c.currentContext = { _ in AppContextInfo(bundleID: "test", appName: "Slack", windowTitle: nil, category: .chat, pid: nil) }
        c.startStyleTrials()
        #expect(await staysQuiet(engine) && engine.calls == 0)
        c.begin(.dictate)
        c.finish()
        #expect(await eventually { engine.calls == 1 + StyleTrial.samples.count })
        #expect(await staysQuiet(engine))
        #expect(c.history.items.isEmpty)
        #expect(try await dictate(c, engine, category: .chat, appName: "Slack") == 0)
        #expect(try await dictate(c, engine, category: .document, appName: "Notes") == 1)
    }

    @Test func nothingIsTriedWithoutAStyle() async {
        let engine = PolishEngine()
        let c = controller(engine)
        c.settingsStore.settings.personalizationEnabled = false
        c.startStyleTrials()
        #expect(await staysQuiet(engine))
        c.personalization.reset()
        c.settingsStore.settings.personalizationEnabled = true
        #expect(await staysQuiet(engine))
        #expect(engine.calls == 0)
    }

    /// 見本は、文体がなければ飛ばせる文にする。辞書などの利用者の語は送らない
    @Test func samplesAreShortTextsThatCouldBeSkipped() {
        let notes = StyleTrial.Place(category: .other, appName: "Notes")
        let trial = StyleTrial(style: "style", place: notes, languages: ["ja-JP"], engine: "a")
        #expect((8...12).contains(StyleTrial.samples.count))
        for sample in StyleTrial.samples {
            var r = trial.request(sample)
            #expect(r.vocabulary.isEmpty && r.corrections.isEmpty && r.personalStyle == "style")
            r.personalStyle = nil
            #expect(PolishSkip.canSkip(r, cleaned: BasicCleaner.clean(sample)))
        }
        #expect(trial.key == trial.key)
        for other in [StyleTrial(style: "style2", place: notes, languages: ["ja-JP"], engine: "a"),
                      StyleTrial(style: "style", place: StyleTrial.Place(category: .code, appName: "Xcode"), languages: ["ja-JP"], engine: "a"),
                      StyleTrial(style: "style", place: notes, languages: ["ja-JP"], engine: "b")] {
            #expect(trial.key != other.key)
        }
        // エージェントには、本番と同じ指示を渡す。アプリの名前だけが違うときは、同じ記録を使う
        let ai = ["ChatGPT", "Claude", "Claude Code", "T3 Code"].map {
            StyleTrial(style: "style", place: StyleTrial.Place(category: .ai, appName: $0), languages: ["ja-JP"], engine: "a")
        }
        #expect(ai[0].key == ai[1].key && Set(ai.map(\.key)).count == 3)
        let request = ai[2].request("わかった。")
        #expect(request.codingAgent && request.appName == "Claude Code" && !ai[0].request("わかった。").codingAgent)
    }

    @Test func recordsAreReadableAcrossVersions() throws {
        struct Previous: Codable {
            var profile = StyleProfile()
            var pending: [StyleSample] = []
            var corrections: [Correction] = []
        }
        let old = try Storage.encoder.encode(Previous(profile: StyleProfile(general: "g")))
        #expect(try Storage.decoder.decode(PersonalizationData.self, from: old).styleTrials == nil)
        let new = try Storage.encoder.encode(PersonalizationData(profile: StyleProfile(general: "g"), styleTrials: ["k": true]))
        #expect(try Storage.decoder.decode(PersonalizationData.self, from: new).styleTrials == ["k": true])
        #expect(try Storage.decoder.decode(Previous.self, from: new).profile.general == "g")
    }

    private struct FixedTranscriber: Transcriber {
        func makeSession(_ request: TranscriptionRequest) async throws -> TranscriptionSession? { nil }
        func transcribe(_ audio: RecordedAudio, _ request: TranscriptionRequest) async throws -> String { spoken }
    }

    /// 整形だけをする偽の AI。何も指定しなければ、文を変えずに返す
    private final class PolishEngine: LLMEngine, @unchecked Sendable {
        private struct State { var calls = 0, spoken = 0, cancelled = 0, held: String? }
        let name = "test"
        let supportsWebSearch = false
        let destination = AskDestination(service: "test")
        private let state = Locked(State())
        private let reply: @Sendable (String) throws -> String
        /// エージェントへの指示として渡されたときの答え
        private let agentReply: @Sendable (String) throws -> String

        var calls: Int { state.withLock { $0.calls } }
        var spokenCalls: Int { state.withLock { $0.spoken } }
        var cancelled: Int { state.withLock { $0.cancelled } }

        init(_ reply: @escaping @Sendable (String) throws -> String = { $0 }, agentReply: (@Sendable (String) throws -> String)? = nil) {
            self.reply = reply
            self.agentReply = agentReply ?? reply
        }

        /// この文を渡されたら、取り消されるまで返さない
        func hold(_ text: String?) { state.withLock { $0.held = text } }

        func polish(_ request: PolishRequest) async throws -> String {
            let isHeld = state.withLock { s in
                s.calls += 1
                if request.transcript == spoken { s.spoken += 1 }
                return s.held == request.transcript
            }
            if isHeld {
                do { try await Task.sleep(for: .seconds(3600)) } catch {
                    state.withLock { $0.cancelled += 1 }
                    throw error
                }
            }
            return try request.codingAgent ? agentReply(request.transcript) : reply(request.transcript)
        }
        func ask(_ request: AskRequest, onAnswer: AskProgress?) async throws -> AskOutcome { throw LLMError.badResponse }
        func analyzeStyle(samples: [StyleSample], current: StyleProfile) async throws -> StyleAnalysis { throw LLMError.badResponse }
    }
}
