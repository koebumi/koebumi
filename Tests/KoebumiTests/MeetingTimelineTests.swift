import Foundation
import Testing
@testable import Koebumi

private let rate = 16000

/// 録音の位置を、会議の時計に合わせる計算
@Suite struct MeetingTimelineTests {
    /// 0.1 秒ずつ、時刻 time(i) で届いたことにして、書いた長さを返す
    private func feed(_ timeline: inout MeetingTimeline, _ range: Range<Int>, at time: (Int) -> TimeInterval) -> (silence: Int, skip: Int) {
        range.reduce(into: (0, 0)) { total, i in
            let place = timeline.place(1600, at: time(i))
            total.0 += place.silence
            total.1 += place.skip
        }
    }

    @Test func steadySoundIsWrittenAsIs() {
        var timeline = MeetingTimeline()
        #expect(feed(&timeline, 0..<600) { Double($0) * 0.1 } == (0, 0))
        #expect(timeline.written == 60 * rate)
    }

    @Test func theFirstSoundStartsAtItsTime() {
        var timeline = MeetingTimeline()
        // 小さなずれでも、始まりは正しい位置に合わせる
        #expect(timeline.place(1600, at: 0.01) == (160, 0))
        #expect(timeline.written == 1760)
    }

    @Test func soundFromBeforeTheMeetingIsDropped() {
        var timeline = MeetingTimeline()
        #expect(timeline.place(1600, at: -0.15) == (0, 1600))
        #expect(timeline.place(1600, at: -0.05) == (0, 800))
        #expect(timeline.place(1600, at: 0.05) == (0, 0))
        #expect(timeline.written == 2400)
    }

    @Test func aGapBecomesSilence() {
        var timeline = MeetingTimeline()
        _ = feed(&timeline, 0..<100) { Double($0) * 0.1 }
        // 装置の切り替えで 3 秒届かなかった
        #expect(timeline.place(1600, at: 13) == (3 * rate, 0))
        #expect(timeline.written == 13 * rate + 1600)
    }

    @Test func smallJitterIsLeftAlone() {
        var timeline = MeetingTimeline()
        // 前後に 60 ミリ秒まで揺れても、平均が合っていれば直さない
        let jitter = [0.0, 0.06, -0.03, 0.05, -0.06, 0.01]
        #expect(feed(&timeline, 0..<600) { Double($0) * 0.1 + ($0 == 0 ? 0 : jitter[$0 % 6]) } == (0, 0))
    }

    @Test(arguments: [1.0001, 0.9999]) func aSlightlyWrongDeviceClockIsCorrected(_ speed: Double) {
        var timeline = MeetingTimeline()
        // 1 時間。装置の時計が 1 万分の 1 だけ違う
        var worst = 0.0
        var fixes = 0
        for i in 0..<36000 {
            let time = Double(i) * 0.1 * speed
            let place = timeline.place(1600, at: time)
            if place != (0, 0) { fixes += 1 }
            worst = max(worst, abs(Double(timeline.written - 1600) / Double(rate) - time))
        }
        #expect(worst < 0.021, "ずれをためない: \(worst)")
        #expect((10...25).contains(fixes), "直すのは数分に 1 回だけ: \(fixes)")
    }

    @Test func soundThatOverlapsWhatIsWrittenIsDropped() {
        var timeline = MeetingTimeline()
        _ = feed(&timeline, 0..<50) { Double($0) * 0.1 }
        // 5 秒書いた後に、4 秒の位置の音声が届いた（1 秒分だけ書きすぎている）
        let dropped = feed(&timeline, 0..<20) { 4 + Double($0) * 0.1 }
        #expect(dropped == (0, rate))
        #expect(timeline.written == 6 * rate)
    }

    @Test func aTrackWithNoSoundKeepsUpWithTheClock() {
        var timeline = MeetingTimeline()
        #expect(timeline.catchUp(to: 1.9) == 0)
        #expect(timeline.catchUp(to: 2.5) == Int(1.5 * Double(rate)))
        // 遅れて届いた音声は、残しておいた場所に入る
        #expect(timeline.place(1600, at: 2) == (rate / 2, 0))
        #expect(timeline.finish(at: 4) == 4 * rate - (2 * rate + 1600))
        #expect(timeline.written == 4 * rate)
        #expect(timeline.finish(at: 3) == 0)
    }

    @Test func dictationIsSilencedByCaptureTime() {
        var muted = MutedSpans()
        muted.set(true, at: 1)
        muted.set(true, at: 1.5)
        var samples = [Float](repeating: 1, count: rate)
        muted.apply(to: &samples, at: 0.5)
        #expect(samples.firstIndex(of: 0) == rate / 2 && samples.last == 0)
        muted.set(false, at: 2)
        // 終わった後に届いても、終わる前に録れた分は消す
        samples = [Float](repeating: 1, count: rate)
        muted.apply(to: &samples, at: 1.75)
        #expect(samples.first == 0 && samples.lastIndex(of: 0) == rate / 4 - 1)
        samples = [1, 1]
        muted.apply(to: &samples, at: 3)
        muted.apply(to: &samples, at: 0)
        #expect(samples == [1, 1])
    }

    @Test func badTimestampsFallBackToArrival() {
        #expect(LiveMeetingCapture.position(of: 4.95, count: 1600, now: 5) == 4.95)
        for time in [nil, 1000, -20] as [TimeInterval?] {
            #expect(abs(LiveMeetingCapture.position(of: time, count: 1600, now: 5) - 4.9) < 1e-9)
        }
    }

    @Test func theTapIsReopenedOnlyWhenTheSoundFormatChanges() {
        var plan = TapPlan()
        let source = TapPlan.Source(processes: [1], output: 10, sampleRate: 48000)
        #expect(plan.action(for: source) == .reopen)
        plan.succeeded(source)
        #expect(plan.action(for: source) == .none)
        #expect(plan.action(for: .init(processes: [], output: 10, sampleRate: 48000)) == .retarget)
        #expect(plan.action(for: .init(processes: [1], output: 11, sampleRate: 48000)) == .reopen)
        #expect(plan.action(for: .init(processes: [1], output: 10, sampleRate: 24000)) == .reopen)
        plan.closed()
        #expect(plan.action(for: source) == .reopen, "開くのに失敗したら、次の見直しでやり直す")
    }

    @Test func theTapIsReopenedWhenNothingArrivesWhileAnotherAppPlays() {
        var plan = TapPlan()
        plan.succeeded(.init(processes: [], output: 1, sampleRate: 48000))
        func isStalled(arrived: TimeInterval, isPlaying: Bool, now: TimeInterval) -> Bool { plan.isStalled(arrived: arrived, isPlaying: isPlaying, now: now) }
        // 誰も鳴らしていないので届かない
        for now in 0..<100 { #expect(!isStalled(arrived: 0, isPlaying: false, now: Double(now))) }
        // 相手が黙っていて、無音が届いている
        for now in 100..<200 { #expect(!isStalled(arrived: Double(now), isPlaying: true, now: Double(now))) }
        #expect(!isStalled(arrived: 199, isPlaying: true, now: 203))
        #expect(isStalled(arrived: 199, isPlaying: true, now: 204))
        // 開き直したら、また 5 秒待つ
        plan.closed()
        plan.succeeded(.init(processes: [], output: 1, sampleRate: 48000))
        #expect(!isStalled(arrived: 199, isPlaying: true, now: 205))
        #expect(isStalled(arrived: 199, isPlaying: true, now: 210))
    }

    @Test func closingADeviceThatHangsDoesNotBlockTheEnd() {
        let queue = DispatchQueue(label: "test"), hang = DispatchSemaphore(value: 0), isClosed = Locked(false)
        let start = ContinuousClock.now
        #expect(!queue.finish(within: 0.1) {
            hang.wait()
            isClosed.value = true
        })
        #expect(.now - start < .seconds(2))
        // 遅れて戻ってきたら、閉じ終える
        hang.signal()
        #expect(queue.finish(within: 5) {})
        #expect(isClosed.value)
    }

    @Test func warningsWaitUntilTheyAreCertain() {
        typealias Status = MeetingRecorder.Status
        var health = MeetingHealth()
        func warnings(_ status: Status, _ now: TimeInterval, playing: Bool = false, free: Int64? = nil, kind: Meeting.Kind = .online) -> [MeetingController.Warning] {
            health.warnings(status, kind: kind, now: now, isOtherAppPlaying: playing, free: free)
        }
        #expect(warnings(Status(), 3) == [])
        #expect(warnings(Status(), 6) == [.noMicrophone])
        let heard = Status(microphoneHeard: 100)
        // 何も鳴っていなければ、無音は当たり前
        #expect(warnings(heard, 100) == [])
        #expect(warnings(heard, 101, playing: true) == [])
        #expect(warnings(Status(microphoneHeard: 116), 116, playing: true) == [.noSystemAudio])
        #expect(warnings(Status(microphoneHeard: 116, systemHeard: 3, systemArrived: 116), 116, playing: true) == [], "相手が黙っているだけ")
        // 前に聞こえていても、鳴っているはずの音が届かなくなったら知らせる
        #expect(warnings(Status(microphoneHeard: 200, systemHeard: 3, systemArrived: 50), 200) == [], "鳴らしているアプリがなければ、無音も届かないことがある")
        #expect(warnings(Status(microphoneHeard: 200, systemHeard: 3, systemArrived: 50), 200, playing: true) == [])
        #expect(warnings(Status(microphoneHeard: 216, systemHeard: 3, systemArrived: 50), 216, playing: true) == [.noSystemAudio])
        #expect(warnings(Status(microphoneHeard: 116), 116, free: 500_000_000, kind: .inPerson) == [.lowDisk])
    }
}

/// 録音のファイルに書き、書きながら読む
@Suite struct MeetingTrackTests {
    private func folder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("koebumi-track-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// 位置が分かる音声
    private func ramp(_ range: Range<Int>) -> [Float] { range.map { Float($0 % 1000) / 2000 } }

    private func readAll(_ source: MeetingAudioSource) throws -> [Float] {
        var all: [Float] = []
        while let more = try source.next() { all += more }
        return all
    }

    private func same(_ a: [Float], _ b: [Float]) -> Bool { a.count == b.count && zip(a, b).allSatisfy { abs($0 - $1) < 1e-4 } }

    @Test func readsWhatWasWritten() throws {
        let folder = try folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let writer = try MeetingTrackWriter(folder.appendingPathComponent("a.pcm"))
        try writer.append(ramp(0..<20000), at: 0)
        try writer.append(ramp(0..<20000), at: 3)
        try writer.finish(at: 5)
        writer.close()
        let source = try MeetingAudioSource(writer.track, from: 0)
        #expect(source.duration == 5)
        let expected = ramp(0..<20000) + [Float](repeating: 0, count: 28000) + ramp(0..<20000) + [Float](repeating: 0, count: 12000)
        #expect(same(try readAll(source), expected))
        #expect(source.position == 5 * rate)
        // 途中から。書いている途中で落ちて 1 バイト余っていても読める
        let handle = try FileHandle(forWritingTo: writer.track.url)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data([1]))
        try handle.close()
        let rest = try MeetingAudioSource(MeetingTrack(recorded: writer.track.url), from: 3)
        #expect(rest.position == 3 * rate)
        #expect(same(try readAll(rest), Array(expected[(3 * rate)...])))
    }

    @Test func waitsForSoundThatIsStillBeingRecorded() async throws {
        let folder = try folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let writer = try MeetingTrackWriter(folder.appendingPathComponent("a.pcm"))
        let source = UncheckedBox(try MeetingAudioSource(writer.track, from: 0)), queue = DispatchQueue(label: "test")
        let reading = Task { () -> [Float] in
            var all: [Float] = []
            while let more = try await FileTranscriber.read(source.value, on: queue) { all += more }
            return all
        }
        for i in 0..<30 {
            try writer.append(ramp(i * 1600..<(i + 1) * 1600), at: Double(i) * 0.1)
            try await Task.sleep(for: .milliseconds(2))
        }
        writer.close()
        #expect(same(try await reading.value, ramp(0..<48000)))
    }

    @Test func cancellingStopsWaitingAtOnce() async throws {
        let folder = try folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let microphone = try MeetingTrackWriter(folder.appendingPathComponent("a.pcm")), system = try MeetingTrackWriter(folder.appendingPathComponent("b.pcm"))
        // もう片方の音声を待っているときも抜ける
        try microphone.append(ramp(0..<16000), at: 0)
        let source = UncheckedBox(try MeetingAudioSource(microphone.track, from: 0, system: system.track, reducer: NoEchoReducer()))
        let reading = Task { try await FileTranscriber.read(source.value, on: DispatchQueue(label: "test")) }
        try await Task.sleep(for: .milliseconds(50))
        let start = ContinuousClock.now
        reading.cancel()
        await #expect(throws: CancellationError.self) { try await reading.value }
        #expect(.now - start < .seconds(1))
    }

    /// 相手の音を引き、0.1 秒遅れて返す
    private final class Subtracting: EchoReducer {
        private var waiting: [Float] = []
        var lengths: [(Int, Int)] = []
        func process(microphone: [Float], system: [Float]) -> [Float] {
            lengths.append((microphone.count, system.count))
            waiting += zip(microphone, system).map { $0 - $1 }
            defer { waiting = Array(waiting.suffix(1600)) }
            return Array(waiting.dropLast(1600))
        }
        func finish() -> [Float] {
            defer { waiting = [] }
            return waiting
        }
    }

    @Test(arguments: [0.0, 0.5, 14.0]) func theEchoIsReducedWithSoundFromTheSamePosition(_ start: TimeInterval) throws {
        let folder = try folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let count = 15 * rate
        let voice = (0..<count).map { Float($0 / 100 % 50) / 200 }, others = ramp(0..<count)
        let microphone = try MeetingTrackWriter(folder.appendingPathComponent("a.pcm")), system = try MeetingTrackWriter(folder.appendingPathComponent("b.pcm"))
        // Mac の音のほうが 1 秒短い（途中で落ちたとき）
        try system.append(Array(others[..<(count - rate)]), at: 0)
        try microphone.append(zip(voice, others[..<(count - rate)] + [Float](repeating: 0, count: rate)).map(+), at: 0)
        microphone.close()
        system.close()
        let reducer = Subtracting()
        let source = try MeetingAudioSource(microphone.track, from: start, system: system.track, reducer: reducer)
        #expect(source.position == Int(start * Double(rate)))
        #expect(same(try readAll(source), Array(voice[Int(start * Double(rate))...])))
        #expect(reducer.lengths.allSatisfy { $0.0 == $0.1 })
    }
}

/// 何も除かない
final class NoEchoReducer: EchoReducer {
    func process(microphone: [Float], system: [Float]) -> [Float] { microphone }
    func finish() -> [Float] { [] }
}
