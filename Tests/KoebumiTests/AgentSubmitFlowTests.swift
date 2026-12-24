import ApplicationServices
import Foundation
import Testing
@testable import Koebumi

private struct FixedTranscriber: Transcriber {
    var text: String
    func makeSession(_ request: TranscriptionRequest) async throws -> TranscriptionSession? { nil }
    func transcribe(_ audio: RecordedAudio, _ request: TranscriptionRequest) async throws -> String { text }
}

/// エージェントに話してから、文を入力して Enter を押すまで。本物のアプリには入力せず、設定・履歴・統計も書き換えない
@MainActor @Suite(.serialized) struct AgentSubmitFlowTests {
    private let t3Code = "com.t3tools.t3code"
    private let ghostty = "com.mitchellh.ghostty"
    private nonisolated static let composer = ["tiptap", "ProseMirror", "composer-tiptap"]

    init() { Sounds.isMuted = true }

    private struct Result: Equatable {
        /// 入力した文字列と「⏎」（Enter）を、起きた順に並べたもの
        var events: [String] = []
        var message: String?
        var reads = 0
        var history: [String] = []
        var appName: String?
    }

    /// spoken と話し、終わるまで待つ。classes は、フォーカス中の要素のクラスを読んだ結果を順に並べたもの（最後のものを繰り返す）
    private func dictate(_ spoken: String, app: String, classes: [[String]?] = [composer], inserts: Bool = true,
                         located: AgentTarget = AgentTarget(), configure: (inout AppSettings) -> Void = { _ in }) async -> Result {
        var settings = AppSettings()
        settings.llmProvider = .none
        settings.keepAudio = false
        settings.personalizationEnabled = false
        settings.autoAddDictionary = false
        settings.chatPunctuation = .keep
        configure(&settings)

        var result = Result()
        let c = DictationController()
        c.settingsStore = SettingsStore(preview: settings)
        c.history = HistoryStore(preview: [])
        c.stats = StatsStore(preview: UsageStats())
        c.personalization = PersonalizationStore(fileName: nil)
        c.dictionary = DictionaryStore(file: nil)
        c.microphoneGranted = { true }
        c.startRecorder = { _ in }
        c.stopRecorder = { RecordedAudio(samples: Array(repeating: 0.1, count: 16_000)) }
        c.startEngines = { _ in }
        c.selectedText = { nil }
        c.modifierFlags = { [] }
        c.makeTranscriber = { _ in FixedTranscriber(text: spoken) }
        // 自分のプロセスなら、画面の文字を読みに行かない
        c.currentContext = { overrides in
            AppContextInfo(bundleID: app, appName: "app", windowTitle: nil, category: overrides[app] ?? .ai,
                           pid: ProcessInfo.processInfo.processIdentifier)
        }
        c.locateAgents = { _, _ in located }
        c.insertText = { text, _ in
            result.events.append(text)
            return inserts
        }
        c.pressReturn = { _ in result.events.append("⏎") }
        // 本物の前面のアプリを調べない
        let field = AXUIElementCreateApplication(800_001)
        c.probe = TargetProbe(place: { FocusedPlace(pid: ProcessInfo.processInfo.processIdentifier, bundleID: app, element: field) }, text: { nil },
                              agent: { _, _ in AgentOnScreen(agents: located.agents) }, retry: .zero)
        c.focusedClasses = {
            defer { result.reads += 1 }
            return classes[min(result.reads, classes.count - 1)]
        }

        c.begin(.dictate)
        c.finish()
        await c.processingTask?.value
        if case .message(let text, _) = c.phase { result.message = text } else { #expect(c.phase == .done) }
        result.history = c.history.items.map(\.output)
        result.appName = c.history.items.first?.appName
        return result
    }

    // MARK: - T3 Code

    @Test func sendsFromTheComposer() async {
        let r = await dictate("テストを足して。送信", app: t3Code)
        #expect(r.events == ["テストを足して。", "⏎"])
        #expect(r.message == nil)
        #expect(r.appName == "T3 Code")
    }

    @Test func doesNotSendWithoutBeingAsked() async {
        let r = await dictate("テストを足して。", app: t3Code)
        #expect(r.events == ["テストを足して。"])
        #expect(r.message == nil && r.reads == 0)
    }

    /// 中の端末・ボタン・別のアプリでは、文は入力するが Enter は押さない
    @Test(arguments: [["t3-ghostty-input"], ["button"], []])
    func doesNotPressReturnElsewhere(classes: [String]) async {
        let r = await dictate("テストを足して。送信", app: t3Code, classes: [classes])
        #expect(r.events == ["テストを足して。"])
        #expect(r.message == ImagePasteProblem.notComposer.notSentMessage)
        #expect(r.history == ["テストを足して。"])
        #expect(r.reads == 1)
    }

    @Test func doesNotPressReturnWhenTheFocusIsUnreadable() async {
        let r = await dictate("テストを足して。送信", app: t3Code, classes: [nil])
        #expect(r.events == ["テストを足して。"])
        #expect(r.message == ImagePasteProblem.notComposer.notSentMessage)
        #expect(r.reads == 4)
    }

    @Test func readsAgainWhenTheAppIsSlow() async {
        let r = await dictate("テストを足して。送信", app: t3Code, classes: [nil, nil, Self.composer])
        #expect(r.events == ["テストを足して。", "⏎"])
        #expect(r.message == nil && r.reads == 3)
    }

    @Test func submitAloneSendsOnlyFromTheComposer() async {
        #expect(await dictate("送信", app: t3Code).events == ["⏎"])
        for classes in [["t3-ghostty-input"], nil] {
            let r = await dictate("送信", app: t3Code, classes: [classes])
            #expect(r.events.isEmpty)
            #expect(r.message == ImagePasteProblem.notComposer.notSentMessage)
        }
    }

    /// コマンドの後の空白で、候補の一覧を閉じてから送る
    @Test func typesCommands() async {
        #expect(await dictate("スラッシュ コンパクト。送信", app: t3Code).events == ["/compact ", "⏎"])
        #expect(await dictate("スラッシュ コンパクト", app: t3Code).events == ["/compact "])
        #expect(await dictate("スラッシュ モデル", app: t3Code).events == ["/model"])
        #expect(await dictate("スラッシュ コンパクト。送信", app: t3Code, classes: [["t3-ghostty-input"]]).events == ["/compact "])
    }

    @Test func closesTheMenuBeforeSending() async {
        let r = await dictate("直すのは @README.md。送信", app: t3Code)
        #expect(r.events.count == 2 && r.events.last == "⏎")
        #expect(r.events.first?.hasSuffix(" ") == true)
        // 履歴には、足した空白を残さない
        #expect(r.history.first?.hasSuffix(" ") == false)
    }

    /// 許可の確認には答えない
    @Test func yesIsOrdinaryText() async {
        let r = await dictate("はい", app: t3Code)
        #expect(r.events == ["はい"])
    }

    /// 入力欄がなくてクリップボードに入れたときは、Enter を押さない
    @Test func doesNotPressReturnWhenNothingWasInserted() async {
        let r = await dictate("テストを足して。送信", app: t3Code, inserts: false)
        #expect(r.events == ["テストを足して。"])
        #expect(r.message != nil && r.message != ImagePasteProblem.notComposer.notSentMessage)
    }

    /// 「アプリの種類」を指定したアプリと、エージェントの機能を切ったときは、「送信」もふつうの文にする
    @Test func respectsSettings() async {
        let id = t3Code
        let changes: [(inout AppSettings) -> Void] = [
            { $0.appCategoryOverrides = [id: .document] },
            { $0.detectCodingAgents = false },
            { $0.agentVoiceCommands = false },
        ]
        for change in changes {
            let r = await dictate("テストを足して。送信", app: t3Code, configure: change)
            #expect(r.events.count == 1 && r.events.first?.contains("送信") == true)
        }
    }

    // MARK: - 端末

    /// 端末のエージェントでは、フォーカス中の要素を調べずに押す
    @Test(arguments: [CodingAgent.claudeCode, .codex])
    func terminalAgentsAreUnchanged(agent: CodingAgent) async {
        let target = AgentTarget(agents: [agent], commands: ["compact"])
        let sentence = await dictate("テストを足して。送信", app: ghostty, classes: [nil], located: target)
        #expect(sentence.events == ["テストを足して。", "⏎"])
        #expect(sentence.reads == 0 && sentence.message == nil)
        #expect(await dictate("スラッシュ コンパクト。送信", app: ghostty, classes: [nil], located: target).events == ["/compact", "⏎"])
        #expect(await dictate("送信", app: ghostty, classes: [nil], located: target).events == ["⏎"])
        #expect(await dictate("直すのは @README.md。送信", app: ghostty, classes: [nil], located: target).events.first?.hasSuffix(" ") == false)
    }

    // MARK: - 判定

    @Test func recognizesTheComposer() {
        #expect(T3Code.isComposer(classes: Self.composer))
        #expect(!T3Code.isComposer(classes: ["t3-ghostty-input"]))
        #expect(!T3Code.isComposer(classes: ["composer-tiptap-toolbar"]))
        #expect(!T3Code.isComposer(classes: []))
        #expect(!T3Code.isComposer(classes: nil))
    }
}
