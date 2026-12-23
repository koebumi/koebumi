import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Koebumi

/// 決めた順に文を届けるエンジン
private struct ScriptedEngine: LLMEngine {
    var name: String { "test" }
    var supportsWebSearch: Bool { false }
    var destination = AskDestination(service: "test")
    typealias Show = @Sendable (String?) -> Void
    var run: @Sendable (AskRequest, @escaping Show) async throws -> AskOutcome

    func polish(_ request: PolishRequest) async throws -> String { "" }
    func ask(_ request: AskRequest, onAnswer: AskProgress?) async throws -> AskOutcome {
        try await run(request) { text in onAnswer? { text } }
    }
    func analyzeStyle(samples: [StyleSample], current: StyleProfile) async throws -> StyleAnalysis { throw LLMError.badResponse }
}

private struct FixedTranscriber: Transcriber {
    var text: String
    func makeSession(_ request: TranscriptionRequest) async throws -> TranscriptionSession? { nil }
    func transcribe(_ audio: RecordedAudio, _ request: TranscriptionRequest) async throws -> String { text }
}

/// 続けて質問する・書いている途中で止める・途中で切れる
@MainActor @Suite(.serialized) struct AskConversationFlowTests {
    typealias Phase = DictationController.Phase

    init() { Sounds.isMuted = true }

    private func controller(_ phase: Phase = .idle, mode: Mode = .ask, run: (@Sendable (AskRequest, @escaping ScriptedEngine.Show) async throws -> AskOutcome)? = nil) -> DictationController {
        let c = DictationController()
        c.insertText = { _, _ in true }
        c.replaceSelection = { _, _, _ in true }
        c.microphoneGranted = { true }
        c.currentContext = { _ in .unknown }
        c.startRecorder = { _ in }
        c.startEngines = { _ in }
        c.stopRecorder = { RecordedAudio(samples: Array(repeating: 0.1, count: 16_000)) }
        c.selectedText = { nil }
        c.history = HistoryStore(preview: [])
        c.modifierFlags = { [] }
        if let run { c.makeEngine = { ScriptedEngine(run: run) } }
        c.setPreviewState(phase, mode: mode)
        return c
    }

    private func ask(_ c: DictationController, _ question: String, conversation: AnswerCardContent? = nil,
                     isCurrent: @escaping @MainActor () -> Bool = { true }) async -> (HistoryItem, Error?) {
        var item = HistoryItem(id: UUID(), mode: .ask)
        do {
            try await c.performAsk(question, selection: nil, appName: "", conversation: conversation, item: &item, isCurrent: isCurrent)
            return (item, nil)
        } catch {
            return (item, error)
        }
    }

    private func wait(until condition: () -> Bool) async -> Bool {
        for _ in 0..<300 {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return false
    }

    private let first = AnswerCardContent(question: "一番高い山は", answer: "富士山です", destination: AskDestination(service: "test"), itemID: UUID())

    // MARK: - 送信先が変わった会話

    @Test func aConversationIsNotCarriedToAnotherService() async {
        let c = controller(.processing) { request, _ in
            #expect(request.history.isEmpty)
            return .answer("北岳です")
        }
        let onDevice = AnswerCardContent(question: "これを要約して", answer: "要約", selection: "社外秘の文", destination: AskDestination(service: "appleOnDevice"), itemID: UUID())
        let (item, _) = await ask(c, "2 番目は", conversation: onDevice)
        #expect(c.answer?.answer == "北岳です" && c.answer?.previous.isEmpty == true)
        #expect(item.previousID == nil)
        #expect(c.answer?.destination == AskDestination(service: "test") && c.answer?.itemID == item.id)
    }

    @Test func theCardShowsNoEarlierTurnsWhileAnsweringFromAnotherService() async {
        let c = controller(.processing) { _, show in
            show("書きかけ")
            try await Task.sleep(for: .milliseconds(200))
            throw LLMError.interrupted
        }
        let old = AnswerCardContent(question: "一番高い山は", answer: "富士山です", destination: AskDestination(service: "claude"), itemID: UUID())
        async let done = ask(c, "2 番目は", conversation: old)
        #expect(await wait { c.answer?.isStreaming == true })
        #expect(c.answer?.previous.isEmpty == true)
        _ = await done
        #expect(c.answer?.answer == "書きかけ" && c.answer?.previous.isEmpty == true)
    }

    // MARK: - 履歴からの再処理

    @Test func retryingAFollowUpCarriesTheConversation() async throws {
        let c = controller { request, _ in
            #expect(request.history.map(\.question) == ["一番高い山は", "2 番目は"])
            #expect(request.history.map(\.isPartial) == [false, true])
            return .answer("間ノ岳です")
        }
        c.makeTranscriber = { _ in FixedTranscriber(text: "3 番目は") }
        let one = HistoryItem(mode: .ask, rawTranscript: "一番高い山は", output: "富士山です", askAction: "answer")
        let two = HistoryItem(mode: .ask, rawTranscript: "2 番目は", output: "北岳", askAction: "answer", cutoff: .cut, previousID: one.id)
        var three = HistoryItem(mode: .ask, status: .failed, rawTranscript: "三番目は", output: "書きかけ", errorMessage: "x", askAction: "answer", cutoff: .stopped, previousID: two.id)
        c.history = HistoryStore(preview: [three, two, one])
        let turns = try #require(c.history.conversation(before: three))
        try await c.reprocess(&three, audio: RecordedAudio(samples: []), engine: c.makeEngine(), history: turns)
        #expect(three.output == "間ノ岳です" && three.status == .success && three.errorMessage == nil && three.cutoff == nil && three.destination == AskDestination(service: "test"))
        #expect(c.history.conversation(before: one) == [])
    }

    @Test func retryingWithoutTheEarlierTurnsKeepsTheAnswer() async {
        let c = controller { _, _ in .answer("見当違いの答え") }
        let two = HistoryItem(mode: .ask, rawTranscript: "2 番目は", output: "北岳です", askAction: "answer", previousID: UUID())
        c.history = HistoryStore(preview: [two])
        c.retry(two)
        #expect(await wait { if case .message(let text, true) = c.phase { text.contains("前のやり取りが履歴に残っていない") } else { false } })
        #expect(c.history.items == [two] && c.retrying.isEmpty)
    }

    /// 保存した音声のある、続けて質問した履歴。前のやり取りは destination の AI が答えた
    private func followUp(_ c: DictationController, destination: AskDestination? = nil) -> HistoryItem {
        let one = HistoryItem(mode: .ask, rawTranscript: "これを要約して", output: "要約", selectedText: "社外秘の文", askAction: "answer", destination: destination)
        var two = HistoryItem(mode: .ask, rawTranscript: "2 番目は", output: "書きかけの回答", askAction: "answer", cutoff: .cut, previousID: one.id)
        two.audioFile = HistoryStore.saveAudio(RecordedAudio(samples: Array(repeating: 0.1, count: 1600)), id: two.id)
        c.history = HistoryStore(preview: [two, one])
        return two
    }

    /// 前のやり取りを別の AI（または記録がなくて分からない AI）が答えていたら、送る前に確かめる
    @Test(arguments: [nil, AskDestination(service: "appleOnDevice")]) func retryingDoesNotSendTheConversationToAnotherServiceUnasked(destination: AskDestination?) async throws {
        let sent = Locked<[String]>([])
        let c = controller { request, _ in
            sent.withLock { $0 += request.history.map(\.answer) + [request.query] }
            throw LLMError.interrupted
        }
        c.makeTranscriber = { _ in FixedTranscriber(text: "2 番目は") }
        let item = followUp(c, destination: destination)
        defer { try? FileManager.default.removeItem(at: item.audioURL!) }
        let before = c.history.items
        c.retry(item)
        try await Task.sleep(for: .milliseconds(300))
        #expect(sent.value.isEmpty && c.history.items == before && c.retrying.isEmpty)
        let consent = try #require(c.retryConsent)
        #expect(consent == .init(item: item, engine: "test", destination: AskDestination(service: "test")))

        // キャンセル
        c.retryConsent = nil
        try await Task.sleep(for: .milliseconds(100))
        #expect(sent.value.isEmpty && c.history.items == before)

        // 答えた後で設定が変わっていたら、何も送らずに知らせる
        c.retry(item, allowing: AskDestination(service: "claude"))
        #expect(c.retryConsent == nil && c.retrying.isEmpty && sent.value.isEmpty)
        guard case .message(let text, _) = c.phase else {
            Issue.record("\(c.phase)")
            return
        }
        #expect(text.contains(t("もう一度「再処理」を選んでください", "Choose Retry again")))

        c.retry(item, allowing: consent.destination)
        #expect(await wait { c.retrying.isEmpty })
        #expect(sent.value == ["要約", "2番目は"] && c.retryConsent == nil)
        // 切れて失敗しても、元の回答と途中の印は残る
        let after = try #require(c.history.items.first)
        #expect(after.status == .failed && after.output == "書きかけの回答" && after.cutoff == .cut && after.destination == nil)
    }

    /// claude に送ってよいかを確かめている間に、設定を、前のやり取りに答えた AI に戻したとき
    @Test func goingBackToTheFirstServiceWhileAskingSendsNothing() async throws {
        let sent = Locked<[String]>([])
        let c = controller { request, _ in
            sent.withLock { $0.append(request.query) }
            throw LLMError.interrupted
        }
        c.makeTranscriber = { _ in FixedTranscriber(text: "2 番目は") }
        let item = followUp(c, destination: AskDestination(service: "test"))
        defer { try? FileManager.default.removeItem(at: item.audioURL!) }
        c.retry(item, allowing: AskDestination(service: "claude"))
        #expect(c.retrying.isEmpty && c.retryConsent == nil)
        guard case .message(let text, _) = c.phase else {
            Issue.record("\(c.phase)")
            return
        }
        #expect(text.contains(t("もう一度「再処理」を選んでください", "Choose Retry again")))
        try await Task.sleep(for: .milliseconds(100))
        #expect(sent.value.isEmpty)
    }

    @Test func retryingWithTheSameServiceDoesNotAsk() async throws {
        let sent = Locked<[Int]>([])
        let c = controller { request, _ in
            sent.withLock { $0.append(request.history.count) }
            throw LLMError.interrupted
        }
        c.makeTranscriber = { _ in FixedTranscriber(text: "2 番目は") }
        let item = followUp(c, destination: AskDestination(service: "test"))
        defer { try? FileManager.default.removeItem(at: item.audioURL!) }
        c.retry(item)
        #expect(c.retryConsent == nil && c.retrying == [item.id])
        #expect(await wait { c.retrying.isEmpty })
        // 前のやり取りがなければ、別の AI が答えた項目でも確かめない
        var alone = item
        alone.previousID = nil
        alone.destination = AskDestination(service: "appleOnDevice")
        c.retry(alone)
        #expect(c.retryConsent == nil && c.retrying == [item.id])
        #expect(await wait { c.retrying.isEmpty })
        #expect(sent.value == [1, 0])
    }

    /// 確認の文と、キーボードと VoiceOver で選べること
    @Test func theQuestionCanBeAnsweredFromTheKeyboard() async throws {
        let c = controller { _, _ in throw LLMError.interrupted }
        let item = followUp(c)
        defer { try? FileManager.default.removeItem(at: item.audioURL!) }
        let view = HistoryView().environmentObject(c.history).environmentObject(c).environmentObject(SettingsStore.shared)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 500), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: view)
        window.orderBack(nil)
        defer { window.orderOut(nil) }
        c.retry(item)
        #expect(await wait { window.attachedSheet != nil })
        let sheet = try #require(window.attachedSheet)
        func all(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(all) }
        let views = all(try #require(sheet.contentView))
        let texts = views.compactMap { ($0 as? NSTextField)?.stringValue }.joined()
        #expect(texts.contains("test") && texts.contains(t("そのとき選択していた文", "text you had selected")))
        let buttons = views.compactMap { $0 as? NSButton }.filter { !$0.title.isEmpty && !$0.isHidden }
        print("再処理の確認:", buttons.map { [$0.title, $0.keyEquivalent.debugDescription, $0.accessibilityLabel() ?? "-", "\($0.isAccessibilityElement() || $0.cell?.isAccessibilityElement() == true)"] })
        let cancel = try #require(buttons.first { $0.title == t("キャンセル", "Cancel") })
        let send = try #require(buttons.first { $0.title == t("送って再処理", "Send and reprocess") })
        #expect(cancel.keyEquivalent == "\u{1b}" && send.keyEquivalent == "\r")
        cancel.performClick(nil)
        #expect(await wait { window.attachedSheet == nil && c.retryConsent == nil })
        #expect(c.history.items.first == item && c.retrying.isEmpty)
    }

    @Test func aFollowUpRemembersTheEarlierItem() async {
        let c = controller(.processing) { _, _ in .answer("北岳です") }
        let (item, _) = await ask(c, "2 番目は", conversation: first)
        #expect(item.previousID == first.itemID && item.destination == AskDestination(service: "test") && c.answer?.itemID == item.id)
    }

    /// 前の版の履歴も、後の版で増えた項目がないだけで読める
    @Test func olderHistoryCanBeRead() throws {
        let data = Data(#"[{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","date":0,"mode":"ask","status":"success","rawTranscript":"q","output":"a","appName":"","category":"other","duration":1,"wordCount":0,"askAction":"answer"}]"#.utf8)
        let item = try #require(JSONDecoder().decode([HistoryItem].self, from: data).first)
        #expect(item.previousID == nil && item.cutoff == nil && item.destination == nil && item.output == "a")
        // 送信先は保存して読み戻せる。この版が知らない項目は読み飛ばすので、項目が増えても前の版で読める
        let saved = HistoryItem(mode: .ask, rawTranscript: "q", output: "a", destination: AskDestination(service: "ollama", url: "http://localhost:1234/v1"))
        var json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(saved)) as? [String: Any])
        json["later"] = ["service": "x"]
        #expect(try JSONDecoder().decode(HistoryItem.self, from: JSONSerialization.data(withJSONObject: json)) == saved)
    }

    // MARK: - 録音から取り消しまで

    /// 話し始めてから、書いている途中で Esc を押すまでを通す。wrote は、もう書き始めているか
    @Test(arguments: [true, false]) func cancellingAFollowUpFromTheRecording(wrote: Bool) async {
        let asked = Locked(false)
        var changed = 0
        let c = controller { _, show in
            if wrote { show("書きかけ") }
            asked.value = true
            try await Task.sleep(for: .seconds(20))
            return .replace("置き換える文")
        }
        c.makeTranscriber = { _ in FixedTranscriber(text: "2 番目は") }
        c.replaceSelection = { _, _, _ in changed += 1; return true }
        c.insertText = { _, _ in changed += 1; return true }
        c.answer = first
        c.begin(.ask)
        #expect(c.phase == .recording)
        c.finish()
        #expect(await wait { asked.value && (!wrote || c.answer?.isStreaming == true) })
        #expect(c.phase == .processing)
        let processing = c.processingTask
        c.cancel()
        // 書いている途中ならカードごと閉じ、まだ書き始めていなければ前の回答を残す
        #expect(c.phase == .idle && c.answer == (wrote ? nil : first))
        await processing?.value
        #expect(c.answer == (wrote ? nil : first) && c.phase == .idle && changed == 0)
        #expect(c.history.items.map(\.output) == (wrote ? ["書きかけ"] : []))
        #expect(c.history.items.allSatisfy { $0.cutoff == .stopped && $0.previousID == first.itemID })
        c.begin(.ask)
        #expect(c.phase == .recording)
        c.cancel()
    }

    @Test func aFinishedQuestionIsSavedOnceFromTheRecording() async {
        let c = controller { _, show in
            show("富士")
            return .answer("富士山です")
        }
        c.makeTranscriber = { _ in FixedTranscriber(text: "一番高い山は") }
        c.begin(.ask)
        c.finish()
        #expect(await wait { c.phase == .idle })
        await c.processingTask?.value
        #expect(c.answer?.answer == "富士山です" && c.answer?.itemID == c.history.items.first?.id)
        #expect(c.history.items.map(\.output) == ["富士山です"] && c.history.items.first?.cutoff == nil)
    }

    // MARK: - 届いた分から出す

    @Test func theAnswerIsShownAsItArrivesAndSavedOnce() async {
        let c = controller(.processing) { _, show in
            show("富士")
            try await Task.sleep(for: .milliseconds(200))
            return .answer("富士山です")
        }
        async let done = ask(c, "一番高い山は")
        #expect(await wait { c.answer?.answer == "富士" && c.answer?.isStreaming == true })
        #expect(c.phase == .processing)
        let (item, error) = await done
        #expect(error == nil && item.output == "富士山です" && item.askAction == "answer" && item.status == .success)
        let shown = c.answer
        #expect(shown?.answer == "富士山です" && shown?.isStreaming == false && c.phase == .idle)
        // 遅れて届いた更新で、書いている途中に戻らない
        try? await Task.sleep(for: .milliseconds(150))
        #expect(c.answer == shown)
    }

    @Test func aFollowUpCarriesTheConversation() async {
        let c = controller(.processing) { request, _ in
            #expect(request.history == [AskTurn(question: "一番高い山は", answer: "富士山です", destination: AskDestination(service: "test"))])
            return .answer("北岳です")
        }
        _ = await ask(c, "2 番目は", conversation: first)
        #expect(c.answer?.turns.map(\.answer) == ["富士山です", "北岳です"])
        #expect(c.answer?.question == "2 番目は")
    }

    @Test func aCutAnswerStaysWithANotice() async {
        let c = controller(.processing) { _, show in
            show("途中までの回答")
            throw LLMError.interrupted
        }
        let (item, error) = await ask(c, "質問", conversation: first)
        #expect(error == nil && c.phase == .idle)
        #expect(c.answer?.answer == "途中までの回答" && c.answer?.interruption != nil && c.answer?.isStreaming == false)
        #expect(item.output == "途中までの回答" && item.status == .failed && item.errorMessage != nil && item.cutoff == .cut)
        // 続けて質問しても、途中で終わった回答だと分かる
        #expect(c.answer?.turns.map(\.isPartial) == [false, true])
    }

    @Test func aRefusalLeavesNoText() async {
        let c = controller(.processing) { _, show in
            show("途中までの回答")
            try await Task.sleep(for: .milliseconds(100))
            throw LLMError.refused
        }
        c.answer = first
        let (item, error) = await ask(c, "質問", conversation: first)
        #expect(error != nil && item.output.isEmpty && item.askAction == nil)
        #expect(c.answer == first)
        try? await Task.sleep(for: .milliseconds(150))
        #expect(c.answer == first)
    }

    @Test func anotherActionTakesTheTextBack() async {
        let c = controller(.processing) { _, show in
            show("前置きの文")
            try await Task.sleep(for: .milliseconds(100))
            show(nil)
            return .insert("入力する文")
        }
        let (item, _) = await ask(c, "書いて", conversation: first)
        #expect(c.answer == first && c.phase == .done && item.askAction == "insert")
    }

    /// 取り消した質問の回答が、後から始めた質問のカードに混ざらない
    @Test func aStoppedAnswerDoesNotReachTheCard() async {
        var current = true
        let c = controller(.processing) { _, show in
            show("古い回答")
            try? await Task.sleep(for: .milliseconds(120))
            show("古い回答の続き")
            try? await Task.sleep(for: .milliseconds(120))
            return .answer("古い回答の全文")
        }
        async let done = ask(c, "古い質問", isCurrent: { current })
        #expect(await wait { c.answer != nil })
        current = false
        c.answer = first
        _ = await done
        #expect(c.answer == first)
    }

    @Test func stoppingKeepsWhatArrivedForHistory() async {
        let c = controller(.processing) { _, show in
            show("ここまで")
            try await Task.sleep(for: .seconds(20))
            return .answer("最後まで")
        }
        let task = Task { await ask(c, "質問") }
        #expect(await wait { c.answer?.isStreaming == true })
        c.closeAnswer()
        task.cancel()
        let (item, error) = await task.value
        #expect(error is CancellationError && c.answer == nil && c.phase == .idle)
        #expect(item.output == "ここまで" && item.askAction == "answer" && item.errorMessage != nil)
    }

    @Test func theCardStaysWhileSpeakingAFollowUp() {
        let c = controller()
        c.answer = first
        c.followUp()
        #expect(c.phase == .recording && c.mode == .ask && c.answer == first)
        // 話すのをやめても、読んでいた回答は残る
        c.cancel()
        #expect(c.phase == .idle && c.answer == first)
        c.closeAnswer()
        #expect(c.answer == nil)
    }

    @Test func escapeWhileWritingClosesTheCardButWhileThinkingKeepsIt() {
        let writing = controller(.processing)
        writing.answer = AnswerCardContent(question: "質問", answer: "途中", isStreaming: true)
        writing.cancel()
        #expect(writing.answer == nil && writing.phase == .idle)
        let thinking = controller(.processing)
        thinking.answer = first
        thinking.cancel()
        #expect(thinking.answer == first && thinking.phase == .idle)
    }

    /// Fn + Space は、整形の録音から始まって Ask anything に切り替わる
    @Test(arguments: [50, 600]) func switchingToAskKeepsTheConversation(after delay: Int) async {
        let c = controller()
        c.answer = first
        c.begin(.dictate)
        try? await Task.sleep(for: .milliseconds(delay))
        c.switchMode(.ask)
        #expect(c.answer == first)
        try? await Task.sleep(for: .milliseconds(500))
        #expect(c.answer == first)
        c.cancel()
    }

    @Test func dictationHidesTheCardAndEndsTheConversation() async {
        let c = controller()
        c.answer = first
        c.begin(.dictate)
        #expect(await wait { c.answer == nil })
        c.finish()
        c.cancel()
        #expect(c.answer == nil)
        // すぐ話し終えたときも残らない
        c.answer = first
        c.begin(.dictate)
        c.finish()
        #expect(c.answer == nil)
        c.cancel()
    }

    @Test func aKeyComboBringsTheHiddenCardBack() async {
        let c = controller()
        c.answer = first
        c.begin(.dictate)
        #expect(await wait { c.answer == nil })
        c.abort()
        #expect(c.answer == first)
    }

    @Test func updatesAreLimitedToTwentyPerSecond() async {
        var shown: [String?] = []
        let feed = AnswerFeed { shown.append($0) }
        let start = ContinuousClock.now
        var i = 0
        while ContinuousClock.now - start < .milliseconds(500) {
            i += 1
            feed.receive { [i] in "\(i)" }
            try? await Task.sleep(for: .milliseconds(2))
        }
        let elapsed = ContinuousClock.now - start
        #expect(shown.count >= 2 && Double(shown.count) <= elapsed / .milliseconds(50) + 2)
        feed.receive { "最後" }
        #expect(feed.close() == "最後")
        let count = shown.count
        try? await Task.sleep(for: .milliseconds(120))
        #expect(shown.count == count)
    }

    /// 出した直後に高さが変わっても、少し後の置き直しで古い高さに戻さない
    @Test func placingAgainUsesTheLatestHeight() async {
        guard NSScreen.main != nil else { return }
        let panel = FloatingPanel()
        let hosting = NSHostingView(rootView: Color.clear.frame(width: 8, height: 8))
        panel.contentView = hosting
        var offset: CGFloat = 84
        ScreenPlacement.show(panel, hosting: hosting, bottomOffset: { offset }, while: { true })
        #expect(await wait { panel.isVisible })
        let resting = panel.frame.minY
        offset = 150
        #expect(await wait { panel.frame.minY == resting + 66 })
        panel.orderOut(nil)
    }

    @Test func theCardMovesAboveTheTranscriptAndLongMessages() {
        let offset = AnswerCardController.offset
        #expect(offset(.idle, false) == AnswerCardController.restingOffset)
        #expect(offset(.recording, true) > offset(.recording, false))
        #expect(offset(.message("短い知らせ", isError: false), false) == AnswerCardController.restingOffset)
        #expect(offset(.message(String(repeating: "長い知らせ", count: 40), isError: true), false) > 100)
    }

    /// 1 万字の回答が伸びている間の、1 回の描き直しにかかる時間。ほかのテストの負荷で揺れないよう CPU 時間で測る
    @Test func growingALongAnswerIsCheap() {
        let c = controller(.processing)
        let paragraph = "## 見出し\n\n" + String(repeating: "長い回答の**本文**です。", count: 12) + "\n\n- 項目 `code`\n- 項目\n\n"
        let long = String(repeating: paragraph, count: 10_000 / paragraph.count + 1)
        let past = AskTurn(question: "前の質問", answer: long)
        func show(_ text: String) { c.answer = AnswerCardContent(question: "質問", answer: text, isStreaming: true, previous: [past]) }
        show(long)
        let host = NSHostingView(rootView: AnswerCardView(controller: c))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 460, height: 560), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        let updates = 20
        let start = clock()
        for i in 1...updates {
            show(long + String(repeating: "続き", count: i))
            RunLoop.main.run(until: Date().addingTimeInterval(0.001))
            host.layoutSubtreeIfNeeded()
        }
        let perUpdate = Double(clock() - start) / Double(CLOCKS_PER_SEC) / Double(updates)
        print("1 万字の回答の描き直し: \(Int(perUpdate * 1000)) ms")
        #expect(perUpdate < 0.05)
    }
}
