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
        #expect(at(4, missing: true) == .noVoice && at(539, missing: true) == .noVoice)
        // 最後の 1 分は、黙っていても残り時間を出し続ける
        #expect(at(550, missing: true) == .remaining(50))
        #expect(RecordingNotice.elapsed(83).text == "1:23")
    }

    @Test func layoutDoesNotChangeWhileAiming() {
        // 数字は進めるが、幅が変わる切り替えは見送る
        #expect(RecordingNotice.elapsed(12).next(.elapsed(13), holding: true) == .elapsed(13))
        #expect(RecordingNotice.none.next(.elapsed(10), holding: true) == .none)
        #expect(RecordingNotice.elapsed(12).next(.noVoice, holding: true) == .elapsed(12))
        #expect(RecordingNotice.none.next(.elapsed(10), holding: false) == .elapsed(10))
    }

    /// from から to まで、10 ミリ秒ごとに大きさを渡す。「声が聞こえません」が出た最初の時刻を返す
    static func play(_ voice: inout VoicePresence, _ from: Double, _ to: Double, _ level: (Double) -> Float) -> Double? {
        var missing: Double?
        for i in 0..<Int(((to - from) * 100).rounded()) {
            let time = from + Double(i) / 100
            voice.hear(level(time), at: time)
            if missing == nil, voice.isMissing(at: time) { missing = time }
        }
        return missing
    }

    /// 部屋の雑音（0.04 のまわりで 1 dB ほど揺れる）
    static func noise(_ time: Double) -> Float { 0.04 + 0.02 * Float(sin(time * 311) * cos(time * 173)) }
    /// 話し声。0.25 秒ごとに山があり、語の間は雑音の大きさまで下がる
    static func speech(_ peak: Float, noise: @escaping (Double) -> Float = noise) -> (Double) -> Float {
        { max(noise($0), peak * Float(abs(sin($0 * .pi / 0.25)))) }
    }

    @Test func missingVoiceIsReportedAfterThreeSeconds() throws {
        var voice = VoicePresence()
        #expect(try #require(Self.play(&voice, 0, 4, Self.noise)) <= 3.02)
        #expect(Self.play(&voice, 4, 4.05) { _ in 0.5 } == nil)
        #expect(try #require(Self.play(&voice, 4.05, 10, Self.noise)) < 7.1)
    }

    /// 物音が 1 回入っても、その後の雑音を声とみなさない
    @Test(arguments: [0.01, 0.1, 0.2, 0.3])
    func aKnockDoesNotHideMissingVoice(_ length: Double) throws {
        var voice = VoicePresence()
        _ = Self.play(&voice, 0, 1, Self.noise)
        _ = Self.play(&voice, 1, 1 + length) { _ in 0.2 }
        #expect(voice.threshold == VoicePresence.quietLevel)
        #expect(try #require(Self.play(&voice, 1 + length, 31, Self.noise)) < 4.1 + length)
        #expect(voice.isMissing(at: 31))
    }

    /// 開始の音がマイクに回り込んでも、声とみなし続けない
    @Test func theStartSoundDoesNotHideMissingVoice() throws {
        var voice = VoicePresence()
        // 0.07 秒おきの 2 つの音が、だんだん小さくなる（大きさは対数なので、まっすぐ下がる）
        let end = try #require(Self.play(&voice, 0, 30) { max(Self.noise($0), Float(0.65 - $0 * 1.6)) })
        #expect(end < 3.6 && voice.isMissing(at: 30))
        #expect(voice.threshold == VoicePresence.quietLevel)
    }

    /// 小さめの声で話した後に黙ったら、雑音があっても知らせる
    @Test(arguments: [0.13, 0.2, 0.4, 0.8])
    func silenceAfterSpeechIsReported(_ peak: Float) throws {
        var voice = VoicePresence()
        #expect(Self.play(&voice, 0, 5, Self.speech(peak)) == nil)
        let missing = try #require(Self.play(&voice, 5, 35, Self.noise))
        #expect((7.8...8.6).contains(missing))
        #expect(voice.isMissing(at: 35))
    }

    @Test(arguments: [0.0, 0.02])
    func quietSpeakerIsNotReported(_ background: Float) {
        // ささやき声ほどの大きさ（約 -44 dB）から、さらに小さくなっても、声とみなす
        var voice = VoicePresence()
        #expect(Self.play(&voice, 0, 6, Self.speech(0.13) { _ in background }) == nil)
        #expect(Self.play(&voice, 6, 30, Self.speech(0.075) { _ in background }) == nil)
        // 途中の物音で、境目を戻さない
        #expect(Self.play(&voice, 30, 30.05) { _ in 0.9 } == nil)
        #expect(Self.play(&voice, 30.05, 50, Self.speech(0.075) { _ in background }) == nil)
        #expect(voice.threshold < VoicePresence.quietLevel)
        // 無音に近い音は、声とみなさない
        #expect(Self.play(&voice, 50, 55) { _ in background * 0.5 } != nil)
    }

    /// 小さな声で語を区切って話し、さらに小さくなっても、声とみなす
    @Test(arguments: [(0.2, 0.6, 0.5), (0.09, 1, 0.4)])
    func quietSpeakerWhoPausesIsNotReported(_ peak: Float, _ talk: Double, _ pause: Double) {
        var voice = VoicePresence()
        func paused(_ peak: Float) -> (Double) -> Float {
            { $0.truncatingRemainder(dividingBy: talk + pause) < talk ? peak * Float(abs(sin($0 * .pi / 0.25))) : 0 }
        }
        #expect(Self.play(&voice, 0, 10, paused(peak)) == nil)
        #expect(Self.play(&voice, 10, 40, paused(0.075)) == nil)
    }

    /// 離れた物音は、何度あってもためない
    @Test func repeatedKnocksDoNotHideMissingVoice() throws {
        var voice = VoicePresence()
        _ = Self.play(&voice, 0, 20) { $0.truncatingRemainder(dividingBy: 1) < 0.1 ? 0.3 : Self.noise($0) }
        #expect(voice.threshold == VoicePresence.quietLevel)
        #expect(try #require(Self.play(&voice, 20, 50, Self.noise)) < 23.2)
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
