import Foundation
import Testing
@testable import Koebumi

/// 録音中のバーに出す知らせ
@Suite struct RecordingNoticeTests {
    func at(_ elapsed: TimeInterval, missing: Bool = false) -> RecordingNotice {
        .at(elapsed: elapsed, limit: 600, voiceMissing: missing)
    }

    @Test func showsElapsedThenRemaining() {
        #expect(at(0) == .none && at(9.9) == .none)
        #expect(at(10) == .elapsed(10) && at(539.9) == .elapsed(539))
        #expect(at(540) == .remaining(60) && at(599.5) == .remaining(1) && at(601) == .remaining(0))
        #expect(at(4, missing: true) == .noVoice && at(550, missing: true) == .noVoice)
        #expect(RecordingNotice.elapsed(83).text == "1:23")
    }

    @Test func layoutDoesNotChangeWhileAiming() {
        // 数字は進めるが、幅が変わる切り替えは見送る
        #expect(RecordingNotice.elapsed(12).next(.elapsed(13), holding: true) == .elapsed(13))
        #expect(RecordingNotice.none.next(.elapsed(10), holding: true) == .none)
        #expect(RecordingNotice.elapsed(12).next(.noVoice, holding: true) == .elapsed(12))
        #expect(RecordingNotice.none.next(.elapsed(10), holding: false) == .elapsed(10))
    }

    @Test func missingVoiceIsReportedAfterThreeSeconds() {
        var voice = VoicePresence()
        // 静かな部屋の雑音
        for i in 0..<40 { voice.hear(0.04, at: Double(i) / 10) }
        #expect(!voice.isMissing(at: 2.9) && voice.isMissing(at: 3))
        voice.hear(0.5, at: 4)
        #expect(!voice.isMissing(at: 6.9) && voice.isMissing(at: 7))
        // 声の後の小さな雑音は、声とみなさない
        voice.hear(0.05, at: 6.5)
        #expect(voice.isMissing(at: 7))
    }

    @Test func quietSpeakerIsNotReported() {
        // ささやき声ほどの大きさ（約 -44 dB）でも、声とみなす
        var voice = VoicePresence()
        voice.hear(0.13, at: 1)
        #expect(!voice.isMissing(at: 3.5))
        // 小さく話す人では、さらに小さくなった語も声とみなす
        voice.hear(0.05, at: 3.5)
        #expect(!voice.isMissing(at: 6))
        // 無音に近い音は、声とみなさない
        voice.hear(0.01, at: 6)
        #expect(voice.isMissing(at: 6.5))
    }

    @Test func recognizedTextCountsAsVoice() {
        var voice = VoicePresence()
        voice.recognized(at: 2)
        #expect(!voice.isMissing(at: 4.9) && voice.isMissing(at: 5))
    }
}

/// バーのボタンで確定・取り消ししたときの、ショートカットの判定
@Suite struct VoiceBarButtonTests {
    static func engine() -> HotkeyEngine {
        let engine = HotkeyEngine()
        engine.bindings = [(.dictate, Shortcut(mods: [.fn]))]
        return engine
    }

    @Test(arguments: [EngineState.busy, .idle])
    func releasingTheKeyAfterClickingDoesNothing(_ afterClick: EngineState) {
        let engine = Self.engine()
        var now = Date(timeIntervalSinceReferenceDate: 0)
        engine.now = { now }
        #expect(engine.handle(.flags([.fn]), state: .idle).commands == [.begin(.dictate)])
        now += 2
        // 押したままボタンで確定（.busy）か取り消し（.idle）をした後にキーを離しても、もう一度確定しない
        #expect(engine.handle(.flags([]), state: afterClick).commands == [])
        // 次に押したら、ふつうに録音を始める
        #expect(engine.handle(.flags([.fn]), state: .idle).commands == [.begin(.dictate)])
    }

    @Test func handsFreeRecordingEndedByAButtonStartsFresh() {
        let engine = Self.engine()
        _ = engine.handle(.flags([.fn]), state: .idle)
        #expect(engine.handle(.flags([]), state: .recording(.dictate)).commands == [])
        // ボタンで終えた後の押下は、確定ではなく次の録音の開始になる
        #expect(engine.handle(.flags([.fn]), state: .idle).commands == [.begin(.dictate)])
    }

    @MainActor @Test func nextRecordingCanStartWhileTheCheckIsShown() {
        let controller = DictationController()
        controller.setPreviewState(.done, mode: .dictate)
        #expect(controller.engineState == .idle)
        controller.setPreviewState(.recording, mode: .dictate, notice: .elapsed(12))
        controller.setPreviewState(.processing, mode: .dictate)
        #expect(controller.notice == .none)
        #expect(DictationController.doneDuration + 0.2 <= 0.6 + 1e-9)
    }
}
