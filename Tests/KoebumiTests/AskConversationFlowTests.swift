import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Koebumi

/// 決めた順に文を届けるエンジン
private struct ScriptedEngine: LLMEngine {
    var name: String { "test" }
    var supportsWebSearch: Bool { false }
    var run: @Sendable (AskRequest, @escaping AskProgress) async throws -> AskOutcome

    func polish(_ request: PolishRequest) async throws -> String { "" }
    func ask(_ request: AskRequest, onAnswer: AskProgress?) async throws -> AskOutcome { try await run(request, onAnswer ?? { _ in }) }
    func analyzeStyle(samples: [StyleSample], current: StyleProfile) async throws -> StyleAnalysis { throw LLMError.badResponse }
}

/// 続けて質問する・書いている途中で止める・途中で切れる
@MainActor @Suite(.serialized) struct AskConversationFlowTests {
    typealias Phase = DictationController.Phase

    init() { Sounds.isMuted = true }

    private func controller(_ phase: Phase = .idle, mode: Mode = .ask, run: (@Sendable (AskRequest, @escaping AskProgress) async throws -> AskOutcome)? = nil) -> DictationController {
        let c = DictationController()
        c.insertText = { _, _ in true }
        c.replaceSelection = { _, _, _ in true }
        c.microphoneGranted = { true }
        c.currentContext = { _ in .unknown }
        c.startRecorder = { _ in }
        c.startEngines = { _ in }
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

    private let first = AnswerCardContent(question: "一番高い山は", answer: "富士山です")

    @Test func theAnswerIsShownAsItArrivesAndSavedOnce() async {
        let c = controller(.processing) { _, show in
            show("富士")
            try await Task.sleep(for: .milliseconds(200))
            return .answer("富士山です")
        }
        async let done = ask(c, "一番高い山は")
        #expect(await wait { c.answer == AnswerCardContent(question: "一番高い山は", answer: "富士", isStreaming: true) })
        #expect(c.phase == .processing)
        let (item, error) = await done
        #expect(error == nil && item.output == "富士山です" && item.askAction == "answer" && item.status == .success)
        #expect(c.answer == first && c.phase == .idle)
        // 遅れて届いた更新で、書いている途中に戻らない
        try? await Task.sleep(for: .milliseconds(150))
        #expect(c.answer == first)
    }

    @Test func aFollowUpCarriesTheConversation() async {
        let c = controller(.processing) { request, _ in
            #expect(request.history == [AskTurn(question: "一番高い山は", answer: "富士山です")])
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
        #expect(item.output == "途中までの回答" && item.status == .failed && item.errorMessage != nil)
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
            feed.receive("\(i)")
            try? await Task.sleep(for: .milliseconds(2))
        }
        let elapsed = ContinuousClock.now - start
        #expect(shown.count >= 2 && Double(shown.count) <= elapsed / .milliseconds(50) + 2)
        feed.receive("最後")
        #expect(feed.close() == "最後")
        let count = shown.count
        try? await Task.sleep(for: .milliseconds(120))
        #expect(shown.count == count)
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
