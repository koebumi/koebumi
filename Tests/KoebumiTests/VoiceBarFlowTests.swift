import CoreGraphics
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
        try await controller.apply(outcome, question: "", selection: selection, item: &item, isCurrent: { true })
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

    @Test func theCheckDoesNotEndTheNextRecording() async {
        let c = controller(.processing)
        c.showDone()
        c.setPreviewState(.recording, mode: .dictate)
        try? await Task.sleep(for: .seconds(DictationController.doneDuration + 0.2))
        #expect(c.phase == .recording)
    }

    @Test func noCheckWhenNothingWasInserted() async throws {
        let inserting = controller(.processing, inserts: false)
        try await apply(.insert("文"), to: inserting)
        #expect(message(inserting.phase)?.isEmpty == false)
        let replacing = controller(.processing, inserts: false)
        try await apply(.replace("文"), to: replacing, selection: SelectionInfo(text: "元", editable: true))
        #expect(message(replacing.phase)?.isEmpty == false)
    }

    @Test func selectionIsCheckedOnlyWhereItCanBeRead() {
        let read = SelectionInfo(text: "a\r\nb", editable: true, isReadable: true)
        #expect(TextInserter.isSelected(read, now: "a\nb") && TextInserter.isSelected(read, now: nil))
        #expect(!TextInserter.isSelected(read, now: "") && !TextInserter.isSelected(read, now: "別の文"))
        // ⌘C で読んだアプリでは、読み直した結果と比べない
        #expect(TextInserter.isSelected(SelectionInfo(text: "a", editable: true), now: ""))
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
