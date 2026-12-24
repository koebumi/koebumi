import ApplicationServices
import Foundation
import Testing
@testable import Koebumi

private let ghostty = "com.mitchellh.ghostty"

/// 見本の入力先。element の番号が同じなら、同じ要素を指す
private func place(pid: pid_t = getpid(), app: String = ghostty, title: String? = nil) -> FocusedPlace {
    FocusedPlace(pid: pid, bundleID: app, element: AXUIElementCreateApplication(810_001), windowTitle: title)
}

private struct FixedTranscriber: Transcriber {
    var text: String
    /// 録音しながら書き起こすセッションに渡ったヒント
    var hints = Locked([String]())
    func makeSession(_ request: TranscriptionRequest) async throws -> TranscriptionSession? {
        hints.withLock { $0 = request.vocabulary }
        return nil
    }
    func transcribe(_ audio: RecordedAudio, _ request: TranscriptionRequest) async throws -> String { text }
}

/// エージェントに話してから、文を入力するまで。本物のアプリには入力せず、設定・履歴・統計も書き換えない
@MainActor @Suite(.serialized) struct AgentInputFlowTests {
    private final class Log {
        /// 入力した文字列と、クリップボードに残した文字列、画像を、起きた順に並べたもの
        var events: [String] = []
        var reverted: [String] = []
    }

    /// 読点を除くだけの偽の AI。学習を頼まれた回数を数える
    private final class CommaEngine: LLMEngine, @unchecked Sendable {
        let name = "test"
        let supportsWebSearch = false
        let destination = AskDestination(service: "test")
        let analyses = Locked(0)
        func polish(_ request: PolishRequest) async throws -> String { request.transcript.replacingOccurrences(of: "、", with: "") }
        func ask(_ request: AskRequest, onAnswer: AskProgress?) async throws -> AskOutcome { throw LLMError.badResponse }
        func analyzeStyle(samples: [StyleSample], current: StyleProfile) async throws -> StyleAnalysis {
            analyses.withLock { $0 += 1 }
            throw LLMError.badResponse
        }
    }

    private final class Reads: @unchecked Sendable {
        private let count = Locked(0)
        var total: Int { count.value }
        func next() -> Int { count.withLock { $0 += 1; return $0 } }
    }

    init() {
        TestHome.use()
        Sounds.isMuted = true
    }

    /// app で話し始める。agent は、端末か T3 Code で見つかるエージェント
    private func controller(_ text: String, _ log: Log, app: String = ghostty, title: String? = nil, startsEngines: Bool = false,
                            agent: AgentTarget = AgentTarget(agents: [.claudeCode], commands: ["compact"])) -> DictationController {
        var settings = AppSettings()
        settings.llmProvider = .none
        settings.keepAudio = false
        settings.personalizationEnabled = false
        settings.autoAddDictionary = false
        settings.chatPunctuation = .keep
        let c = DictationController()
        c.settingsStore = SettingsStore(preview: settings)
        c.stats = StatsStore(preview: UsageStats())
        c.personalization = PersonalizationStore(fileName: nil)
        c.dictionary = DictionaryStore(file: nil)
        c.history = HistoryStore(preview: [])
        c.microphoneGranted = { true }
        c.currentContext = { overrides in
            AppContextInfo(bundleID: app, appName: "app", windowTitle: title, category: overrides[app] ?? .ai, pid: getpid())
        }
        c.startRecorder = { _ in }
        if !startsEngines { c.startEngines = { _ in } }
        c.stopRecorder = { RecordedAudio(samples: Array(repeating: 0.1, count: 16_000)) }
        c.modifierFlags = { [] }
        c.makeTranscriber = { _ in FixedTranscriber(text: text) }
        c.locateAgents = { _, _ in agent }
        c.locateT3Thread = { _ in agent.agents == [.t3Code] ? agent : T3Code.anyThread }
        prepare(c.pen, FakeSurface())
        c.probe = TargetProbe(place: { place(app: app, title: title) }, text: { nil },
                              agent: { _, _ in AgentOnScreen(agents: agent.agents, pane: agent.herdrPane) }, retry: .zero)
        c.insertText = { text, _ in log.events.append(text); return true }
        c.pasteImages = { _ in log.events.append("images"); return nil }
        c.replaceInserted = { old, _, _ in log.reverted.append(old); return true }
        c.copyText = { log.events.append("copy \($0)") }
        return c
    }

    private func start(_ c: DictationController, drawing: Bool) {
        c.begin(.dictate)
        if drawing {
            c.togglePen()
            draw(c.pen, 200, 200)
        }
        c.finish()
    }

    private func record(_ c: DictationController, drawing: Bool = false) async {
        start(c, drawing: drawing)
        await c.processingTask?.value
    }

    private func dictate(_ text: String, app: String = ghostty, agent: AgentTarget = AgentTarget(agents: [.claudeCode], commands: ["compact"]),
                         configure: (inout AppSettings) -> Void = { _ in }) async -> [String] {
        let log = Log()
        let c = controller(text, log, app: app, agent: agent)
        configure(&c.settingsStore.settings)
        await record(c)
        #expect(c.phase == .done, "\(text)")
        return log.events
    }

    private func eventually(_ matches: () -> Bool) async -> Bool {
        for _ in 0..<500 {
            if matches() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return false
    }

    // MARK: - 文とスラッシュコマンド

    /// 「送信」は、ほかの言葉と同じように入力する。Enter は押さない
    @Test(arguments: [(ghostty, [CodingAgent.claudeCode]), (ghostty, [.codex]), (T3Code.bundleID, [])])
    func submitIsAnOrdinaryWord(app: String, agents: [CodingAgent]) async {
        let agent = AgentTarget(agents: agents, commands: ["compact"])
        #expect(await dictate("テストを足して。送信", app: app, agent: agent) == ["テストを足して。送信"])
        #expect(await dictate("送信", app: app, agent: agent) == ["送信"])
        #expect(await dictate("Fix the tests. Submit", app: app, agent: agent) == ["Fix the tests. Submit"])
    }

    /// T3 Code では、コマンドの後の空白で候補の一覧を閉じる
    @Test func typesCommands() async {
        #expect(await dictate("スラッシュ コンパクト") == ["/compact"])
        #expect(await dictate("スラッシュ コンパクト", app: T3Code.bundleID) == ["/compact "])
        #expect(await dictate("スラッシュ モデル", app: T3Code.bundleID) == ["/model"])
        #expect(await dictate("直すのは @README.md", app: T3Code.bundleID).first?.hasSuffix(" ") == false)
    }

    /// T3 Code の許可の確認には答えない
    @Test func yesIsOrdinaryTextInT3Code() async {
        #expect(await dictate("はい", app: T3Code.bundleID) == ["はい"])
    }

    private nonisolated static let claudeThread: AgentTarget = {
        var target = AgentTarget(agents: [.t3Code], commands: T3Code.commands + ["yomiyasu"])
        target.files = ProjectFiles(paths: ["Sources/AgentInput.swift"], changed: ["Sources/AgentInput.swift"])
        return target
    }()

    /// 録音の間に調べ終わる長さだけ話してから、入力した文字列
    private func dictateInT3(_ text: String, _ agent: AgentTarget) async -> (c: DictationController, events: [String]) {
        let log = Log()
        let c = controller(text, log, app: T3Code.bundleID, agent: agent)
        let found = Locked(false)
        c.locateT3Thread = { _ in
            defer { found.withLock { $0 = true } }
            return agent
        }
        c.begin(.dictate)
        #expect(await eventually { found.value })
        c.finish()
        await c.processingTask?.value
        return (c, log.events)
    }

    /// 開いているスレッドのスキルと、作業フォルダのファイル名
    @Test func usesTheOpenT3Thread() async {
        #expect(await dictateInT3("スラッシュ よみやす", Self.claudeThread).events == ["/yomiyasu "])
        #expect(await dictateInT3("エージェントインプットを直して", Self.claudeThread).events == ["AgentInputを直して"])
        var codex = AgentTarget(agents: [.t3Code], commands: T3Code.commands + ["yomiyasu"])
        codex.dollarSkills = ["yomiyasu"]
        let r = await dictateInT3("スラッシュ よみやす", codex)
        #expect(r.events == ["$yomiyasu "] && r.c.history.items.first?.output == "$yomiyasu")
        #expect(await dictateInT3("スラッシュ コンパクト", codex).events == ["/compact "])
    }

    /// 話し終えたときに調べ終わっていなければ、待たずに、どのスレッドでも使えるコマンドだけで入力する
    @Test func doesNotWaitForTheT3Thread() async {
        for (spoken, typed) in [("エージェントインプットを直して", "エージェントインプットを直して"), ("スラッシュ コンパクト", "/compact ")] {
            let log = Log(), release = DispatchSemaphore(value: 0), finished = Locked(false)
            let c = controller(spoken, log, app: T3Code.bundleID)
            c.locateT3Thread = { _ in
                _ = release.wait(timeout: .now() + 20)
                finished.withLock { $0 = true }
                return Self.claudeThread
            }
            await record(c)
            #expect(log.events == [typed] && c.phase == .done && !finished.value)
            #expect(c.history.items.first?.appName == "T3 Code")
            release.signal()
        }
    }

    /// 変更中のファイル名を、この Mac の音声認識のヒントに渡す。端末と同じ
    @Test(arguments: [ghostty, T3Code.bundleID]) func hintsChangedFiles(app: String) async {
        let c = controller("テストを足して", Log(), app: app, startsEngines: true, agent: Self.claudeThread)
        c.settingsStore.settings.muteWhileDictating = false
        c.settingsStore.settings.sttProvider = .local
        c.settingsStore.settings.contextAwareness = .always
        let transcriber = FixedTranscriber(text: "テストを足して")
        c.makeTranscriber = { _ in transcriber }
        c.begin(.dictate)
        #expect(await eventually { transcriber.hints.value.contains("AgentInput") })
        c.cancel()
    }

    /// 「アプリの種類」を指定したアプリと、エージェントの機能を切ったときは、コマンドもふつうの文にする
    @Test func respectsSettings() async {
        let changes: [(inout AppSettings) -> Void] = [
            { $0.appCategoryOverrides = [T3Code.bundleID: .document] },
            { $0.detectCodingAgents = false },
            { $0.agentVoiceCommands = false },
        ]
        for change in changes {
            let events = await dictate("スラッシュ コンパクト", app: T3Code.bundleID, configure: change)
            #expect(events.count == 1 && events.first?.contains("コンパクト") == true)
        }
    }

    /// 画像がなければ、文を入れる前にも後にも画面を読まない
    @Test func theScreenIsReadOnlyForImages() async {
        for text in ["ここの余白を詰めて。", "ここの余白を詰めて。送信"] {
            let log = Log(), reads = Reads()
            let c = controller(text, log)
            c.probe.place = { _ = reads.next(); return place() }
            c.probe.agent = { _, _ in _ = reads.next(); return AgentOnScreen(agents: [.claudeCode]) }
            await record(c)
            #expect(reads.total == 0 && log.events == [text])
            await record(c, drawing: true)
            #expect(reads.total > 0 && log.events == [text, text, "images"])
        }
    }

    // MARK: - 許可の確認

    private static let asking = AgentTarget(agents: [.claudeCode], commands: ["compact"], asksPermission: true, herdrPane: "p1")

    /// 録音を始めたときに許可の確認が出ていて、入力の直前に調べると now だった。reads は、画面を読んだ回数
    private func dictate(_ text: String, whileAsking now: AgentOnScreen, at place: FocusedPlace = place(title: "mac: speak"),
                         drawing: Bool = false, configure: (DictationController) -> Void = { _ in }) async -> (c: DictationController, events: [String], reads: Int) {
        let log = Log(), reads = Reads()
        let c = controller(text, log, title: "mac: speak", agent: Self.asking)
        c.probe.place = { place }
        c.probe.agent = { _, _ in _ = reads.next(); return now }
        configure(c)
        await record(c, drawing: drawing)
        return (c, log.events, reads.total)
    }

    /// 確認が出たままなら、どの言葉も入力せず、矢印も Enter も送らずに、クリップボードに残す
    @Test(arguments: ["はい", "いいえ", "2番", "2番のテストを足して。送信", "スラッシュ コンパクト"])
    func nothingIsTypedIntoAPermissionPrompt(_ text: String) async {
        let output = text.hasPrefix("スラッシュ") ? "/compact" : text
        let r = await dictate(text, whileAsking: AgentOnScreen(agents: [.claudeCode], pane: "p1", asksPermission: true))
        #expect(r.events == ["copy \(output)"] && r.reads == 1)
        #expect(r.c.phase == .message(ImagePasteProblem.prompt.notTypedMessage, isError: false))
        #expect(r.c.history.items.map(\.output) == [output] && r.c.history.items.first?.status != .failed)
    }

    /// 声のコマンドを切っていても守る
    @Test func theProtectionDoesNotDependOnVoiceCommands() async {
        let r = await dictate("はい", whileAsking: AgentOnScreen(agents: [.claudeCode], pane: "p1", asksPermission: true)) {
            $0.settingsStore.settings.agentVoiceCommands = false
        }
        #expect(r.events == ["copy はい"])
    }

    /// 話している間に確認が閉じたか、別の区画やアプリに移っていれば、いつもどおり入力する
    @Test func typesOnceThePromptIsGone() async {
        #expect(await dictate("はい", whileAsking: AgentOnScreen(agents: [.claudeCode], pane: "p1", asksPermission: false)).events == ["はい"])
        #expect(await dictate("はい", whileAsking: AgentOnScreen(pane: "p2", asksPermission: false)).events == ["はい"])
        let slack = await dictate("はい", whileAsking: AgentOnScreen(asksPermission: true), at: place(pid: 900_002, app: "com.tinyspeck.slackmacgap"))
        #expect(slack.events == ["はい"] && slack.reads == 0)
    }

    /// 画面か herdr の区画を読めなければ、閉じたとはみなさない
    @Test func anUnreadableScreenIsNotAClosedPrompt() async {
        for now in [AgentOnScreen(), AgentOnScreen(agents: [.claudeCode], pane: "p1"), AgentOnScreen(asksPermission: false)] {
            let r = await dictate("はい", whileAsking: now)
            #expect(r.events == ["copy はい"] && r.c.phase == .message(ImagePasteProblem.unverified.notTypedMessage, isError: false))
        }
    }

    /// 描いた画像も、文と一緒にクリップボードに残す
    @Test func imagesStayWithTheTextThatWasNotTyped() async {
        var delivery: PenDelivery?
        let r = await dictate("ここの余白を詰めて", whileAsking: AgentOnScreen(agents: [.claudeCode], pane: "p1", asksPermission: true), drawing: true) {
            $0.pasteImages = { delivery = $0; return "残しました" }
        }
        #expect(delivery?.uninserted == "ここの余白を詰めて" && delivery?.text == nil && delivery?.problem == .prompt)
        #expect(r.c.phase == .message("残しました", isError: false))
    }

    // MARK: - 取り消し

    private func revert(_ c: DictationController, _ log: Log) async -> String? {
        log.reverted = []
        c.revertLast()
        for _ in 0..<50 where log.reverted.isEmpty { try? await Task.sleep(for: .milliseconds(10)) }
        return log.reverted.first
    }

    /// 画像を貼り付けている間に取り消して、次の録音で別の文を入力した。前の録音は、後から次の録音の状態を変えない
    @Test func aCancelledPasteDoesNotTouchTheNextRecording() async throws {
        let log = Log(), engine = CommaEngine()
        let c = controller("ここの余白を、もう少しだけ詰めてください。", log)
        c.makeEngine = { engine }
        c.settingsStore.settings.personalizationEnabled = true
        for i in 0..<5 { c.personalization.addSample(StyleSample(category: .other, text: "見本の文 \(i) です。"), engine: nil) }
        var release: CheckedContinuation<Void, Never>?
        c.pasteImages = { _ in
            await withCheckedContinuation { release = $0 }
            return "残しました"
        }
        start(c, drawing: true)
        let first = try #require(c.processingTask)
        #expect(await eventually { release != nil })
        #expect(c.personalization.pendingCount == 6)
        // 貼り付けている間の ⌘⌥Z は、何もしない
        c.revertLast()
        #expect(c.phase == .processing)
        c.cancel()
        // 取り消した後は、入力した文を戻せる
        #expect(await revert(c, log) == "ここの余白をもう少しだけ詰めてください。")

        c.makeTranscriber = { _ in FixedTranscriber(text: "見出しの色を、もう少しだけ濃くしてください。") }
        c.begin(.dictate)
        c.finish()
        await c.processingTask?.value
        c.begin(.dictate)
        let analyses = engine.analyses.value
        release?.resume()
        await first.value
        // 次の録音の途中で学習を始めない。サンプルも二重に足さない
        try? await Task.sleep(for: .milliseconds(50))
        #expect(engine.analyses.value == analyses && c.personalization.pendingCount == 7)
        #expect(c.phase == .recording)
        c.cancel()
        #expect(await revert(c, log) == "見出しの色をもう少しだけ濃くしてください。")
    }
}
