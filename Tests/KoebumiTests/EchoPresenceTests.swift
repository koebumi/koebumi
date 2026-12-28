import Foundation
import Testing
@testable import Koebumi

private let rate = AudioFileReader.sampleRate

/// 回り込みがあるかの見立てと、仮の文の側の音。2 人が話し続ける録音で、マイクが無音になるかを見る
@Suite struct EchoPresenceTests {
    private final class Bench {
        private let folder = FileManager.default.temporaryDirectory.appendingPathComponent("koebumi-presence-\(UUID().uuidString)", isDirectory: true)
        private let microphone: MeetingTrackWriter, system: MeetingTrackWriter
        private let reader: LiveAudioReader
        let presence = EchoPresence()
        private(set) var position = 0

        init(mayBeEarphones: Bool? = true) throws {
            presence.devicesChanged(at: 0, mayBeEarphones: mayBeEarphones)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            (microphone, system) = (try MeetingTrackWriter(folder.appendingPathComponent("mic")), try MeetingTrackWriter(folder.appendingPathComponent("system")))
            reader = try LiveAudioReader(microphone: microphone.track, system: system.track, presence: presence)
        }
        deinit { try? FileManager.default.removeItem(at: folder) }

        /// 2 人が 1 秒話す。自分の声が、消されずに届いたか
        func talk() async throws -> Bool {
            let samples = (0..<rate).map { 0.1 * sin(Float($0) * 0.2) }, time = Double(position) / Double(rate)
            try system.append(samples, at: time)
            try microphone.append(samples, at: time)
            position += rate
            let chunk = try await reader.read()
            #expect(!chunk.microphone.isEmpty && !chunk.hasMore)
            #expect(chunk.muted.isEmpty == chunk.microphone.contains { $0 != 0 })
            return chunk.muted.isEmpty
        }
        /// 確定の側が、今の位置までの 1 秒を調べた
        func judge(_ tell: (EchoPresence.Judgement) -> Void, _ isAbsent: Bool, weight: Float = 5000) {
            tell(.init(range: position - rate..<position, weight: weight, isAbsent: isAbsent))
        }
    }

    @Test func theMicrophoneIsHeardOnlyWhileTheEchoIsSurelyAbsent() async throws {
        let bench = try Bench(), tell = bench.presence.begin(from: 0)
        // まだ分からない。4 区切り聞くまでは、「ない」と出ても開けない
        for _ in 0..<4 {
            #expect(try await !bench.talk())
            bench.judge(tell, true)
        }
        #expect(try await bench.talk(), "ない")
        bench.judge(tell, false)
        #expect(try await !bench.talk(), "ある")
        bench.judge(tell, true)
        #expect(try await bench.talk(), "また、ない")
        // 確定の側が進まない。10 秒までは信じる
        for _ in 0..<9 { #expect(try await bench.talk()) }
        #expect(try await !bench.talk(), "古い")
        bench.judge(tell, true)
        #expect(try await bench.talk(), "追いついた")
        bench.judge(tell, true)
        bench.presence.devicesChanged(at: Double(bench.position) / Double(rate))
        // 替わる前から始まる分は数えない
        tell(.init(range: bench.position - 1..<bench.position + rate, weight: 5000, isAbsent: true))
        for _ in 0..<4 {
            #expect(try await !bench.talk(), "替わった")
            bench.judge(tell, true)
        }
        #expect(try await bench.talk(), "替わった後の音で、ないと分かった")
    }

    /// スピーカーでは、消音していて回り込みがないと測れても、開けない。出口がまだ分からないときも同じ
    @Test(arguments: [false, nil]) func speakersNeverOpenIt(mayBeEarphones: Bool?) async throws {
        let bench = try Bench(mayBeEarphones: mayBeEarphones), tell = bench.presence.begin(from: 0)
        for _ in 0..<8 {
            #expect(try await !bench.talk())
            bench.judge(tell, true)
        }
        bench.presence.devicesChanged(at: Double(bench.position) / Double(rate), mayBeEarphones: true)
        // マイクが替わっても、出口は覚えている
        bench.presence.devicesChanged(at: Double(bench.position) / Double(rate))
        for _ in 0..<4 {
            #expect(try await !bench.talk(), "前に測った分は使わない")
            bench.judge(tell, true)
        }
        #expect(try await bench.talk())
        // 読み直しを始めても、出口は覚えている
        let again = bench.presence.begin(from: 0)
        for _ in 0..<4 { bench.judge(again, true) }
        #expect(try await bench.talk())
        bench.presence.devicesChanged(at: Double(bench.position) / Double(rate), mayBeEarphones: false)
        for _ in 0..<8 {
            #expect(try await !bench.talk(), "スピーカーに替わった")
            bench.judge(again, true)
        }
    }

    @Test func soundsWithoutVoicesAreNotEnough() async throws {
        let bench = try Bench(), tell = bench.presence.begin(from: 0)
        for _ in 0..<10 {
            #expect(try await !bench.talk())
            bench.judge(tell, true, weight: 3000)
        }
    }

    /// 読み直しを始めたら、前の読み手の結果は使わない
    @Test func onlyTheCurrentReaderIsBelieved() async throws {
        let bench = try Bench(), old = bench.presence.begin(from: 0)
        for _ in 0..<4 {
            _ = try await bench.talk()
            bench.judge(old, true)
        }
        #expect(bench.presence.isAbsent(at: bench.position))
        let new = bench.presence.begin(from: 0)
        for _ in 0..<5 { bench.judge(old, true) }
        #expect(!bench.presence.isAbsent(at: bench.position))
        for _ in 0..<4 { bench.judge(new, true) }
        #expect(bench.presence.isAbsent(at: bench.position))
    }

    /// 途中から読み始めたら、慣らすために読む手前の 10 秒から数える。会議の本筋でない読み手は、見立てを変えない
    @Test func positionsStartFromTheWarmUp() throws {
        final class Reducer: EchoReducer {
            var onJudge: ((EchoPresence.Judgement) -> Void)?
            func process(microphone: [Float], system: [Float]) -> [Float] { microphone }
            func finish() -> [Float] { [] }
        }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("koebumi-presence-\(UUID().uuidString)")
        try Data(count: 60 * rate * 2).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let track = MeetingTrack(recorded: url), presence = EchoPresence(), main = Reducer(), probe = Reducer()
        presence.devicesChanged(at: 0, mayBeEarphones: true)
        _ = try MeetingAudioSource(track, from: 30, system: track, reducer: main, presence: presence)
        _ = try MeetingAudioSource(track, from: 0, system: track, reducer: probe)
        #expect(probe.onJudge == nil)
        let tell = try #require(main.onJudge)
        for i in 0..<4 { tell(.init(range: i * rate..<(i + 1) * rate, weight: 5000, isAbsent: true)) }
        #expect(presence.isAbsent(at: 34 * rate) && !presence.isAbsent(at: 34 * rate + 1), "20 + 4 秒まで調べたので、34 秒まで信じる")
    }
}
