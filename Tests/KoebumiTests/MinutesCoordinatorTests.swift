import Foundation
import Testing
@testable import Koebumi

@Suite @MainActor struct MinutesCoordinatorTests {
    private nonisolated static let good = #"{"title": "t", "topics": [], "decisions": [{"text": "10 月 10 日にする", "sources": [3]}], "actions": [], "openQuestions": [], "summary": []}"#

    /// 返事を、こちらが合図するまで待たせる
    private final class Gate: @unchecked Sendable {
        private let lock = NSLock()
        private var open = 0
        func pass() { lock.withLock { open += 1 } }
        func wait(_ call: Int) async throws {
            while lock.withLock({ open }) <= call { try await Task.sleep(for: .milliseconds(5)) }
        }
    }

    private let meeting = Meeting(kind: .online, stage: .finished)
    private let store: MeetingStore
    private let gate = Gate()
    private let model: FakeMinutesModel
    private let coordinator: MinutesCoordinator
    private let settings: AppSettings

    init() {
        let store = MeetingStore(preview: [(meeting, MeetingContent(utterances: sampleMeeting))]), gate = gate
        let model = FakeMinutesModel { call, _, _ in
            try await gate.wait(call)
            return MinutesReply(text: Self.good)
        }
        (self.store, self.model) = (store, model)
        coordinator = MinutesCoordinator(store: store, dictionary: { [] }, makeModel: { _ in model })
        var settings = AppSettings()
        settings.minutesProvider = .claude
        self.settings = settings
    }

    private func wait(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<1_000 {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return false
    }

    private var minutes: Minutes? { store.content(meeting.id).minutes }
    private var isOutdated: Bool { store.content(meeting.id).isMinutesOutdated }

    @Test func nothingIsSentUntilAnAIIsChosen() async {
        var none = settings
        for provider in [nil, LLMProvider.none, .appleOnDevice] {
            none.minutesProvider = provider
            coordinator.writeAfterMeeting(meeting.id, settings: none)
            #expect(coordinator.states.isEmpty)
        }
        coordinator.write(meeting.id, settings: none)
        // Apple を選んだ設定が残っていたら、選んでいないことにせず、使えない理由を出す
        #expect(coordinator.states[meeting.id] == .failed(MinutesCoordinator.appleUnusable))
        none.minutesProvider = nil
        coordinator.write(meeting.id, settings: none)
        #expect(coordinator.states[meeting.id] != .failed(MinutesCoordinator.appleUnusable) && coordinator.states[meeting.id] != nil)
        #expect(model.calls.isEmpty)
    }

    @Test func aSecondRequestDoesNotStartASecondJob() async {
        coordinator.write(meeting.id, settings: settings)
        coordinator.write(meeting.id, settings: settings)
        #expect(coordinator.states[meeting.id] == .writing)
        gate.pass()
        #expect(await wait { coordinator.states.isEmpty })
        #expect(minutes?.decisions.count == 1 && model.calls.count == 1)
    }

    /// 取り消してすぐ作り直したとき、前の仕事の結果が、後の仕事の状態を消さない
    @Test func cancellingThenStartingAgainKeepsThemApart() async {
        coordinator.write(meeting.id, settings: settings)
        #expect(await wait { model.calls.count == 1 })
        coordinator.cancel(meeting.id)
        #expect(coordinator.states.isEmpty)
        coordinator.write(meeting.id, settings: settings)
        gate.pass()
        #expect(await wait { model.calls.count == 2 })
        try? await Task.sleep(for: .milliseconds(50))
        #expect(coordinator.states[meeting.id] == .writing && minutes == nil)
        gate.pass()
        #expect(await wait { coordinator.states.isEmpty })
        #expect(minutes != nil)
    }

    @Test func aMeetingDeletedMeanwhileDoesNotComeBack() async {
        coordinator.write(meeting.id, settings: settings)
        #expect(await wait { model.calls.count == 1 })
        store.delete(meeting.id)
        gate.pass()
        #expect(await wait { coordinator.states.isEmpty })
        #expect(minutes == nil && store.meeting(meeting.id) == nil)
    }

    /// メモが変わったら、できた分を見せたうえで 1 回だけ作り直す。その間にまた変わったら、古いことを残す
    @Test func notesChangedMeanwhileAreWrittenAgainOnce() async {
        coordinator.write(meeting.id, settings: settings)
        #expect(await wait { model.calls.count == 1 })
        store.saveNotes("会場の鍵を返す", for: meeting.id)
        gate.pass()
        #expect(await wait { model.calls.count == 2 })
        #expect(minutes != nil && isOutdated && coordinator.states[meeting.id] == .writing)
        #expect(model.calls[1].user.contains("会場の鍵を返す"))
        store.saveNotes("会場の鍵を返す\n名札も", for: meeting.id)
        gate.pass()
        #expect(await wait { coordinator.states.isEmpty })
        #expect(model.calls.count == 2 && isOutdated)
        // 手で作り直せば、古い印は消える
        gate.pass()
        coordinator.write(meeting.id, settings: settings)
        #expect(await wait { coordinator.states.isEmpty })
        #expect(!isOutdated && minutes?.topics.last?.points.contains { $0.text == "名札も" } == true)
    }

    @Test func aFailureSaysWhatToDoNextAndKeepsTheOldMinutes() async {
        store.saveMinutes(Minutes(title: "前の議事録"), for: meeting.id)
        let failing = MinutesCoordinator(store: store, dictionary: { [] }, makeModel: { _ in FakeMinutesModel { _, _, _ in throw LLMError.http(401, "bad key") } })
        failing.write(meeting.id, settings: settings)
        #expect(await wait { failing.states[meeting.id] != .writing })
        guard case .failed(let reason) = failing.states[meeting.id] else {
            Issue.record("expected failure")
            return
        }
        #expect(reason.contains(t("キー", "key")) && minutes?.title == "前の議事録")
    }

    @Test(arguments: [
        (LLMError.http(429, "Rate limit reached"), "数分"), (LLMError.http(429, "You exceeded your current quota"), "支払い"), (LLMError.http(402, ""), "支払い"), (LLMError.http(400, "Your credit balance is too low"), "支払い"),
        (LLMError.http(403, "Key limit exceeded (monthly limit)"), "支払い"), (LLMError.http(403, "Forbidden"), "API キーを断られ"), (LLMError.http(400, "max_tokens is above the limit"), "設定を確かめる"), (LLMError.http(404, "no model"), "モデルの名前"),
        (LLMError.http(400, "You have reached your specified API usage limits. You will regain access on 2026-09-01 at 00:00 UTC."), "支払い"),
        (LLMError.http(403, "Your API key has limited permissions"), "API キーを断られ"), (LLMError.http(400, "Invalid JSON: unbalanced braces"), "設定を確かめる"),
        (LLMError.contextTooLong, "長すぎ"), (URLError(.notConnectedToInternet), "インターネット"), (MinutesError.stalled, "もう一度"), (LLMError.missingKey("OpenAI"), "キーを入れて"),
        (CodexAppServer.timedOut(hasWritten: false), "少し待って"), (CodexAppServer.timedOut(hasWritten: true), "少し待って"), (ClaudeCodeEngine.timedOut(hasWritten: false), "別の AI"),
    ] as [(Error, String)]) func everyFailureHasANextStep(error: Error, expected: String) {
        guard L10n.current == .ja else { return }
        #expect(MinutesCoordinator.explain(error, model: "M").contains(expected))
    }

    // MARK: - 設定を変えたとき

    private func watching(_ store: SettingsStore, model: FakeMinutesModel? = nil, made: @escaping (AppSettings) -> Void = { _ in }) -> MinutesCoordinator {
        let model = model ?? self.model
        return MinutesCoordinator(store: self.store, settings: store, dictionary: { [] }, makeModel: { made($0); return model })
    }

    /// 送り先を変えたら、前の送り先にはもう送らない
    @Test func changingTheDestinationStopsTheJob() async {
        let settings = SettingsStore(preview: settings), coordinator = watching(settings)
        coordinator.write(meeting.id, settings: settings.settings)
        #expect(await wait { model.calls.count == 1 })
        settings.settings.minutesProvider = .codex
        guard case .failed(let reason) = coordinator.states[meeting.id] else {
            Issue.record("expected a reason")
            return
        }
        #expect(reason.contains(t("もう一度", "again")))
        gate.pass()
        try? await Task.sleep(for: .milliseconds(50))
        #expect(minutes == nil && model.calls.count == 1)
    }

    @Test func changingTheBaseURLStopsTheJobButTheModelAndCleanupDoNot() async {
        var start = AppSettings()
        start.minutesProvider = .openAICompatible
        let settings = SettingsStore(preview: start), coordinator = watching(settings)
        coordinator.write(meeting.id, settings: settings.settings)
        #expect(await wait { model.calls.count == 1 })
        settings.settings.minutesModels["openai"] = "another-model"
        settings.settings.compatService = .groq
        settings.settings.compatBaseURLs["openai"] = "https://cleanup.example.com/v1"
        settings.settings.llmProvider = .claude
        #expect(coordinator.states[meeting.id] == .writing)
        settings.settings.minutesCompatBaseURLs["openai"] = "https://minutes.example.com/v1"
        #expect(coordinator.states[meeting.id] != .writing)
    }

    /// キーを消したか変えたら、残りの部分を前のキーで送らない。関係のないキーなら止めない
    @Test(arguments: ["", "new"]) func changingTheKeyStopsTheJob(value: String) async {
        let keys = Locked(["anthropic": "k", "groq": "g"])
        let settings = SettingsStore(preview: settings, readKey: { a in keys.withLock { $0[a] ?? "" } }, writeKey: { v, a in keys.withLock { $0[a] = v } }), coordinator = watching(settings)
        coordinator.write(meeting.id, settings: settings.settings)
        #expect(await wait { model.calls.count == 1 })
        settings.setAPIKey("other", for: "groq")
        settings.setAPIKey("k", for: "anthropic")
        #expect(coordinator.states[meeting.id] == .writing)
        settings.setAPIKey(value, for: "anthropic")
        guard case .failed(let reason) = coordinator.states[meeting.id] else {
            Issue.record("expected a reason")
            return
        }
        #expect(reason.contains(t("キー", "key")))
        gate.pass()
        try? await Task.sleep(for: .milliseconds(50))
        #expect(minutes == nil && model.calls.count == 1)
    }

    /// 議事録を作らない設定にしたら、黙って止める
    @Test func turningMinutesOffStopsQuietly() async {
        let settings = SettingsStore(preview: settings), coordinator = watching(settings)
        coordinator.write(meeting.id, settings: settings.settings)
        settings.settings.minutesProvider = LLMProvider.none
        #expect(coordinator.states.isEmpty)
    }

    /// 自動の作り直しは、そのときの設定で行う
    @Test func theAutomaticRewriteReadsTheSettingsAgain() async {
        let settings = SettingsStore(preview: settings)
        var models: [String?] = []
        let coordinator = watching(settings) { models.append($0.minutesModels["claude"]) }
        coordinator.write(meeting.id, settings: settings.settings)
        #expect(await wait { model.calls.count == 1 })
        settings.settings.minutesModels["claude"] = "claude-sonnet-5-6"
        store.saveNotes("名札を作る", for: meeting.id)
        gate.pass()
        #expect(await wait { model.calls.count == 2 })
        #expect(models == [nil, "claude-sonnet-5-6"])
        // 1 回目の議事録があるので、途中で送り先を変えても失敗とは出さない
        settings.settings.minutesProvider = .codex
        #expect(coordinator.states.isEmpty && minutes != nil && isOutdated)
    }

    // MARK: - 続きから

    /// 長い会議の途中で失敗したら、もう一度作るときは書けた部分を送り直さない
    @Test func anotherTrySendsOnlyWhatIsMissing() async {
        let store = MeetingStore(preview: [(meeting, MeetingContent(utterances: (0..<120).map {
            Utterance(id: $0, speaker: .others, start: Double($0) * 5, end: Double($0) * 5 + 4, text: "\($0) 番目の話です。会場の準備について話しています。")
        }))])
        let failing = Locked(true)
        let model = FakeMinutesModel(partLimit: 1_500) { call, _, _ in
            if call == 1, failing.withLock({ $0 }) { throw LLMError.http(401, "bad key") }
            return MinutesReply(text: Self.good)
        }
        let coordinator = MinutesCoordinator(store: store, dictionary: { [] }, makeModel: { _ in model })
        coordinator.write(meeting.id, settings: settings)
        #expect(await wait { coordinator.states[meeting.id] != .writing })
        #expect(model.calls.count == 2)
        failing.withLock { $0 = false }
        coordinator.write(meeting.id, settings: settings)
        #expect(await wait { coordinator.states.isEmpty })
        let users = model.calls.map(\.user)
        #expect(users.filter { $0 == users[0] }.count == 1 && users.filter { $0 == users[1] }.count == 2)
        // できた後にもう一度作るときは、前の部分を使わない
        coordinator.write(meeting.id, settings: settings)
        #expect(await wait { coordinator.states.isEmpty })
        #expect(model.calls.map(\.user).filter { $0 == users[0] }.count == 2)
    }

    // MARK: - 古い議事録

    /// 作った後のメモと、後から書き起こせた区間は、開いている画面に「古い」と出る
    @Test func laterNotesAndRecoveredPartsMakeTheMinutesOutdated() async throws {
        gate.pass()
        coordinator.write(meeting.id, settings: settings)
        #expect(await wait { coordinator.states.isEmpty })
        let document = MeetingDocument(meeting.id, store: store)
        #expect(minutes?.material != nil && !document.isOutdated)
        document.notes.text = "名札を作る"
        document.notes.flush()
        #expect(document.isOutdated)
        document.notes.text = ""
        document.notes.flush()
        #expect(!document.isOutdated)
        let missed = Meeting.Missed(speaker: .others, start: 9_000, end: 9_030)
        store.update(meeting.id) { $0.missed = [missed] }
        #expect(!document.isOutdated)
        try store.recover(missed, with: [TranscribedSection(start: 9_001, end: 9_004, text: "来週は休みです")], in: meeting.id)
        #expect(document.isOutdated)
    }

    /// 指紋のない、前の版の議事録は、古いとは言えない
    @Test func minutesWithoutAFingerprintAreNotCalledOutdated() throws {
        let old = try JSONDecoder().decode(Minutes.self, from: Data(#"{"title": "前の版", "decisions": [{"text": "a", "sources": [1]}]}"#.utf8))
        #expect(!old.isJoinedOnly && !MeetingContent(utterances: sampleMeeting, notes: "x", minutes: old).isMinutesOutdated)
        let content = MeetingContent(utterances: sampleMeeting, notes: "x")
        #expect(content.material == MeetingContent(utterances: sampleMeeting, notes: "x\n").material)
        var changed = sampleMeeting
        changed[0].text += "。"
        #expect(content.material != MeetingContent(utterances: changed, notes: "x").material && content.material != MeetingContent(utterances: sampleMeeting).material)
    }
}
