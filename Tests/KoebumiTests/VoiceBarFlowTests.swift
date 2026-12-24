import ApplicationServices
import Foundation
import Testing
@testable import Koebumi

/// ボタンを押してから、録音・処理が終わって待機中に戻るまで
@MainActor @Suite(.serialized) struct VoiceBarFlowTests {
    typealias Phase = DictationController.Phase

    init() { Sounds.isMuted = true }

    func controller(_ phase: Phase, inserts: Bool = true) -> DictationController {
        let controller = DictationController()
        // 本物のアプリに貼り付けない
        controller.insertText = { _, _ in inserts }
        controller.replaceSelection = { _, _, _ in inserts }
        // begin() で、本物のマイク・前面のアプリ・認識エンジンを使わない
        controller.microphoneGranted = { true }
        controller.currentContext = { _ in .unknown }
        controller.startRecorder = { _ in }
        controller.startEngines = { _ in }
        controller.modifierFlags = { [] }
        controller.setPreviewState(phase, mode: .ask)
        return controller
    }

    /// phase が条件に合うまで待つ
    func wait(_ controller: DictationController, until matches: (Phase) -> Bool) async -> Bool {
        for _ in 0..<500 {
            if matches(controller.phase) { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return false
    }

    func message(_ phase: Phase) -> String? {
        if case .message(let text, _) = phase { return text }
        return nil
    }

    func apply(_ outcome: AskOutcome, to controller: DictationController, selection: SelectionInfo? = nil) async throws {
        var item = HistoryItem(id: UUID(), mode: .ask)
        try await controller.apply(outcome, selection: selection, card: { AnswerCardContent(question: "", answer: $0) }, item: &item, isCurrent: { true })
    }

    @Test func confirmingStopsAndReportsSilence() async {
        let c = controller(.recording)
        c.finish()
        #expect(c.phase == .processing && c.engineState == .busy)
        // もう一度押しても何も起きない
        c.finish()
        #expect(c.phase == .processing)
        #expect(await wait(c) { message($0) != nil })
        #expect(await wait(c) { $0 == .idle })
    }

    @Test(arguments: [true, false])
    func cancellingReturnsToIdleForGood(whileProcessing: Bool) async {
        let c = controller(.recording)
        if whileProcessing { c.finish() }
        c.cancel()
        #expect(c.phase == .idle && c.notice == .none)
        // 取り消した処理が、後から状態を変えない
        try? await Task.sleep(for: .milliseconds(300))
        #expect(c.phase == .idle)
    }

    @Test func checkIsShownThenDisappears() async throws {
        let c = controller(.processing)
        try await apply(.insert("文"), to: c)
        #expect(c.phase == .done && c.engineState == .idle)
        #expect(await wait(c) { $0 == .idle })
    }

    /// チェックや知らせの表示中に録音を始めても、前の表示を消す予約が、始めた録音を終わらせない
    @Test(arguments: [true, false])
    func thePreviousResultDoesNotEndTheNextRecording(afterCheck: Bool) async {
        let c = controller(.idle)
        if afterCheck { c.showDone() } else { c.notify("知らせ", isError: false) }
        #expect(c.phase != .idle)
        c.begin(.dictate)
        #expect(c.phase == .recording && c.engineState == .recording(.dictate))
        try? await Task.sleep(for: .seconds(afterCheck ? DictationController.doneDuration + 0.2 : 2.2))
        #expect(c.phase == .recording)
        c.cancel()
        #expect(c.phase == .idle)
    }

    @Test(arguments: [AskOutcome.insert("文"), .replace("文")])
    func cancellingWhileModifiersAreHeldInsertsNothing(_ outcome: AskOutcome) async {
        let c = controller(.processing)
        var inserted = 0
        c.insertText = { _, _ in inserted += 1; return true }
        c.replaceSelection = { _, _, _ in inserted += 1; return true }
        c.modifierFlags = { .maskShift }
        let task = Task { try? await apply(outcome, to: c, selection: SelectionInfo(text: "元", editable: true)) }
        c.processingTask = Task { await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() } }
        try? await Task.sleep(for: .milliseconds(100))
        #expect(c.phase == .processing && inserted == 0)
        c.cancel()
        await task.value
        #expect(c.phase == .idle && inserted == 0)
    }

    @Test func noCheckWhenNothingWasInserted() async throws {
        let inserting = controller(.processing, inserts: false)
        try await apply(.insert("文"), to: inserting)
        #expect(message(inserting.phase)?.isEmpty == false)
        let replacing = controller(.processing, inserts: false)
        try await apply(.replace("文"), to: replacing, selection: SelectionInfo(text: "元", editable: true))
        #expect(message(replacing.phase)?.isEmpty == false)
    }

    @Test func selectionIsReplacedOnlyWhereItWasMade() {
        let field = AXUIElementCreateApplication(1), other = AXUIElementCreateApplication(2)
        func info(_ text: String?, pid: pid_t? = 1, _ element: AXUIElement? = nil) -> SelectionInfo {
            SelectionInfo(text: text ?? "", editable: true, isReadable: text != nil, pid: pid, element: element ?? field)
        }
        let read = info("a\r\nb"), copied = SelectionInfo(text: "a", editable: true, pid: 1, element: field)
        #expect(TextInserter.isSelected(read, now: info("a\nb")))
        #expect(!TextInserter.isSelected(read, now: info("")) && !TextInserter.isSelected(read, now: info("別の文")))
        // 別のアプリに移ったら、選択を読めても読めなくても置き換えない
        #expect(!TextInserter.isSelected(read, now: info("a\nb", pid: 2)) && !TextInserter.isSelected(read, now: info(nil, pid: 2)))
        #expect(!TextInserter.isSelected(copied, now: info(nil, pid: 2)) && !TextInserter.isSelected(copied, now: info(nil, pid: nil)))
        // 元は読めたのに読めなくなったら、同じ入力欄のときだけ認める
        #expect(TextInserter.isSelected(read, now: info(nil)))
        #expect(!TextInserter.isSelected(read, now: info(nil, other)))
        // ⌘C で読んだ選択は、同じアプリなら認める
        #expect(TextInserter.isSelected(copied, now: info(nil, other)))
    }

    // MARK: - 録音と関係のない知らせ

    @Test(arguments: [Phase.recording, .processing])
    func unrelatedNoticeWaitsUntilIdle(_ phase: Phase) async {
        let c = controller(phase)
        c.notify("古い", isError: false) { nil }
        c.notify("再処理しました", isError: false) { "結果は履歴にあります" }
        c.notify("失敗", isError: true)
        #expect(c.phase == phase)
        c.cancel()
        // 出す意味がなくなったものは飛ばし、残りを順に出す
        #expect(await wait(c) { $0 == .message("結果は履歴にあります", isError: false) })
        #expect(await wait(c) { $0 == .message("失敗", isError: true) })
    }

    @Test func unrelatedNoticeIsShownAtOnceWhenIdle() {
        let c = controller(.idle)
        c.notify("再処理しました", isError: false) { nil }
        #expect(c.phase == .message("再処理しました", isError: false))
    }

    /// 今の録音のエラーを出している間に届いた知らせは、エラーが消えてから出す
    @Test func unrelatedNoticeDoesNotReplaceTheResult() async throws {
        let c = controller(.processing, inserts: false)
        try await apply(.insert("文"), to: c)
        let result = c.phase
        c.notify("再処理しました", isError: false)
        #expect(message(result) != nil && c.phase == result)
        #expect(await wait(c) { $0 == .message("再処理しました", isError: false) })
        // キー操作への返事は、すぐ出す
        c.notify("元に戻せる入力がありません", isError: false, isResponse: true)
        #expect(c.phase == .message("元に戻せる入力がありません", isError: false))
    }

    @Test func oldNoticesAreDropped() async {
        let c = controller(.recording)
        c.noticeLifetime = .milliseconds(100)
        c.notify("古い", isError: true)
        try? await Task.sleep(for: .milliseconds(150))
        c.notify("新しい", isError: false)
        c.cancel()
        #expect(await wait(c) { message($0) != nil })
        #expect(c.phase == .message("新しい", isError: false))
    }

    @Test func waitingNoticeDoesNotInterruptTheNextRecording() async {
        let c = controller(.recording)
        c.notify("再処理しました", isError: false)
        c.cancel()
        // 知らせを出す前に、次の録音が始まった
        c.setPreviewState(.recording, mode: .dictate)
        try? await Task.sleep(for: .milliseconds(100))
        #expect(c.phase == .recording)
        c.cancel()
        #expect(await wait(c) { message($0) != nil })
    }

    // MARK: - 修飾キー

    @Test func waitsOnlyForModifiersThatChangeCommandV() {
        #expect(!TextInserter.mustWait(for: [], waited: 0))
        #expect(!TextInserter.mustWait(for: [.maskCommand, .maskAlphaShift, .maskNonCoalesced], waited: 0))
        for flag: CGEventFlags in [.maskShift, .maskControl, .maskAlternate, .maskSecondaryFn] {
            #expect(TextInserter.mustWait(for: [flag, .maskCommand], waited: 0))
            #expect(!TextInserter.mustWait(for: flag, waited: TextInserter.modifierWaitLimit))
        }
    }

    @Test func releasedKeysAreReadOnceWithoutWaiting() async {
        var reads = 0
        await TextInserter.waitForModifierRelease {
            reads += 1
            return []
        }
        #expect(reads == 1)
        // 離れたら、すぐ戻る
        reads = 0
        await TextInserter.waitForModifierRelease {
            reads += 1
            return reads < 4 ? [.maskSecondaryFn, .maskShift] : []
        }
        #expect(reads == 4)
    }
}
