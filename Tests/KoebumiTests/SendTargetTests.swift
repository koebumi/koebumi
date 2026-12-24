import ApplicationServices
import Foundation
import Testing
@testable import Koebumi

private let ghostty = "com.mitchellh.ghostty"

/// 見本の入力先。element の番号が同じなら、同じ要素を指す
private func place(pid: pid_t = getpid(), app: String = ghostty, element: Int32? = 1) -> FocusedPlace {
    FocusedPlace(pid: pid, bundleID: app, element: element.map { AXUIElementCreateApplication(810_000 + $0) })
}

/// 話している間に移ったとき・画像を渡している間に取り消したときの、「送信」の Enter と ⌘⌥Z。本物のアプリには入力しない
@MainActor @Suite(.serialized) struct SendTargetTests {
    private final class Log {
        var events: [String] = []
        var reverted: [String] = []
    }

    private struct FixedTranscriber: Transcriber {
        var text: String
        func makeSession(_ request: TranscriptionRequest) async throws -> TranscriptionSession? { nil }
        func transcribe(_ audio: RecordedAudio, _ request: TranscriptionRequest) async throws -> String { text }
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
        func next() -> Int { count.withLock { $0 += 1; return $0 } }
    }

    init() {
        TestHome.use()
        Sounds.isMuted = true
    }

    /// 端末の Claude Code で録音を始める
    private func controller(_ text: String, _ log: Log, app: String = ghostty, agent: AgentTarget = AgentTarget(agents: [.claudeCode], commands: ["compact"])) -> DictationController {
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
        c.currentContext = { _ in AppContextInfo(bundleID: app, appName: "app", windowTitle: nil, category: .code, pid: getpid()) }
        c.startRecorder = { _ in }
        c.startEngines = { _ in }
        c.stopRecorder = { RecordedAudio(samples: Array(repeating: 0.1, count: 16_000)) }
        c.modifierFlags = { [] }
        c.makeTranscriber = { _ in FixedTranscriber(text: text) }
        c.locateAgents = { _, _ in agent }
        c.focusedClasses = { ["composer-tiptap"] }
        prepare(c.pen, FakeSurface())
        c.probe = TargetProbe(place: { place(app: app) }, text: { nil }, agent: { _, _ in AgentOnScreen(agents: agent.agents, pane: agent.herdrPane) }, retry: .zero)
        c.insertText = { text, _ in log.events.append("text"); return true }
        c.pressReturn = { _ in log.events.append("return") }
        c.pasteImages = { _ in log.events.append("images"); return (true, nil) }
        c.replaceInserted = { old, _, _ in log.reverted.append(old); return true }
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

    private func eventually(_ matches: () -> Bool) async -> Bool {
        for _ in 0..<500 {
            if matches() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return false
    }

    /// 話した文と、画像の有無の組。それぞれで起きるはずのこと（Enter を除く）
    private static let cases: [(text: String, drawing: Bool, events: [String])] = [
        ("ここの余白を詰めて。送信", false, ["text"]), ("ここの余白を詰めて。送信", true, ["text", "images"]),
        ("送信", false, []), ("送信", true, ["images"]),
    ]

    // MARK: - 話している間に移った

    struct Destination: Sendable, CustomTestStringConvertible {
        var testDescription: String
        var app = ghostty
        var pid: pid_t = getpid()
        var agents: [CodingAgent] = []
        var problem = ImagePasteProblem.moved
    }

    /// 文は移った先に入れるが、Enter は押さない
    @Test(arguments: [
        Destination(testDescription: "T3 Code の中の端末", app: T3Code.bundleID, pid: 900_001),
        Destination(testDescription: "Slack", app: "com.tinyspeck.slackmacgap", pid: 900_002),
        Destination(testDescription: "別の端末の Claude Code", app: "com.apple.Terminal", pid: 900_003, agents: [.claudeCode]),
        Destination(testDescription: "シェルのタブ", problem: .shell),
        Destination(testDescription: "Codex のタブ", agents: [.codex]),
    ])
    func returnIsHeldAfterMovingWhileSpeaking(_ to: Destination) async {
        for (text, drawing, events) in Self.cases {
            let log = Log()
            let c = controller(text, log)
            c.probe.place = { place(pid: to.pid, app: to.app, element: 2) }
            c.probe.agent = { _, _ in AgentOnScreen(agents: to.agents) }
            await record(c, drawing: drawing)
            #expect(log.events == events, "\(text) \(drawing)")
            #expect(c.phase == .message(to.problem.notSentMessage, isError: false), "\(text) \(drawing)")
        }
    }

    /// 文を入力してから押すまでの間に許可の確認が出たら、画像がなくても押さない
    @Test func returnIsHeldWhenAPermissionPromptAppears() async {
        for (text, drawing, events) in Self.cases {
            let log = Log(), reads = Reads()
            let c = controller(text, log)
            c.probe.agent = { _, _ in
                AgentOnScreen(agents: [.claudeCode], prompt: reads.next() == 1 ? nil : PermissionPrompt(options: ["Yes", "No"], selected: 0))
            }
            await record(c, drawing: drawing)
            #expect(log.events == events, "\(text) \(drawing)")
            #expect(c.phase == .message(ImagePasteProblem.prompt.notSentMessage, isError: false))
        }
    }

    /// 許可の確認に答える矢印と Enter も、移った先には送らない。moves は、入力先を何回目に調べたときから別のアプリにいるか
    @Test(arguments: [
        (moves: 1, events: [String](), error: AgentInput.PromptError.moved),
        (moves: 2, events: ["choose 1", "copy ビルドしてください"], error: .restCopied),
        (moves: 3, events: ["choose 1", "paste ビルドしてください"], error: .restNotSent),
        (moves: 4, events: ["choose 1", "paste ビルドしてください", "return"], error: nil),
    ])
    func permissionAnswersStayInTheTerminal(moves: Int, events: [String], error: AgentInput.PromptError?) async {
        let log = Log(), reads = Reads(), prompt = PermissionPrompt(options: ["Yes", "No"], selected: 0)
        let c = controller("いいえ、ビルドしてください。", log, agent: AgentTarget(agents: [.claudeCode], prompt: prompt))
        c.probe.place = { reads.next() < moves ? place() : place(pid: 900_002, app: "com.tinyspeck.slackmacgap") }
        c.readPrompt = { _, _, _ in prompt }
        c.chooseOption = { log.events.append("choose \($0)") }
        c.pasteText = { text, _ in log.events.append("paste \(text)") }
        c.copyText = { log.events.append("copy \($0)") }
        await record(c)
        #expect(log.events == events)
        #expect(c.phase == (error.map { .message($0.localizedDescription, isError: true) } ?? .done))
    }

    // MARK: - 移っていない

    @Test func returnIsPressedInTheSamePlace() async {
        let ssh = AgentTarget(agents: [.claudeCode], runsHere: false), herdr = AgentTarget(agents: [.claudeCode], herdrPane: "p1")
        let both = AgentTarget(agents: [.claudeCode, .codex])
        for (app, agent) in [(ghostty, AgentTarget(agents: [.claudeCode])), (ghostty, AgentTarget(agents: [.codex])), (ghostty, ssh), (ghostty, herdr),
                             (ghostty, both), (T3Code.bundleID, AgentTarget())] {
            for (text, drawing, events) in Self.cases {
                let log = Log()
                let c = controller(text, log, app: app, agent: agent)
                // herdr の区画が分かれば、要素を読めなくてもよい
                if agent == herdr { c.probe.place = { place(element: nil) } }
                await record(c, drawing: drawing)
                #expect(log.events == events + ["return"], "\(app) \(agent.agents) \(text) \(drawing)")
                #expect(c.phase == .done)
            }
        }
    }

    /// 画面・要素・herdr の区画を一時的に読めなくても、読み直して押す
    @Test func aMomentaryFailureDoesNotHoldReturn() async {
        for failing in [[1, 2], [2], [3, 4], [1, 3]] {
            for (text, drawing, events) in Self.cases {
                let log = Log(), reads = Reads()
                let c = controller(text, log, agent: AgentTarget(agents: [.claudeCode], herdrPane: "p1"))
                c.probe.agent = { _, _ in failing.contains(reads.next()) ? AgentOnScreen() : AgentOnScreen(agents: [.claudeCode], pane: "p1") }
                await record(c, drawing: drawing)
                #expect(log.events == events + ["return"], "\(failing) \(text) \(drawing)")
            }
        }
    }

    /// 入力した文でエージェントの印が隠れても押す
    @Test func returnIsPressedWhenTheTextHidesTheAgent() async {
        let long = "一覧の画面で行を選んだときの色を設定の画面と同じ青にそろえてください。"
        for (text, screen) in [(long + "送信", "  " + long), ("スラッシュ コンパクト。送信", "› /compact\n\n  /compact  summarize conversation")] {
            let log = Log(), reads = Reads()
            let c = controller(text, log, agent: AgentTarget(agents: [.codex], commands: ["compact"]))
            c.probe.agent = { _, _ in reads.next() == 1 ? AgentOnScreen(agents: [.codex]) : AgentOnScreen(screen: screen) }
            await record(c)
            #expect(log.events == ["text", "return"], "\(text)")
        }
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
            return (false, "残しました")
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

    /// 押す前に取り消したら、送っていないので元に戻せる。押したら戻さない
    @Test func onlySentTextCannotBeReverted() async throws {
        for cancels in [true, false] {
            let log = Log(), engine = CommaEngine()
            let c = controller("ここの余白を、もう少しだけ詰めてください。送信", log)
            c.makeEngine = { engine }
            start(c, drawing: false)
            let task = try #require(c.processingTask)
            #expect(await eventually { log.events == ["text"] })
            if cancels { c.cancel() }
            await task.value
            #expect(log.events == (cancels ? ["text"] : ["text", "return"]))
            #expect(await revert(c, log) == (cancels ? "ここの余白をもう少しだけ詰めてください。" : nil))
        }
    }

    /// 移ったので押さなかった文は、元に戻せる
    @Test func heldTextCanBeReverted() async {
        let log = Log(), engine = CommaEngine()
        let c = controller("ここの余白を、もう少しだけ詰めてください。送信", log)
        c.makeEngine = { engine }
        c.probe.place = { place(pid: 900_001) }
        await record(c)
        #expect(await revert(c, log) == "ここの余白をもう少しだけ詰めてください。")
    }
}
