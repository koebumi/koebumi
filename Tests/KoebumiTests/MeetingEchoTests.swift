import Foundation
import Testing
@testable import Koebumi

/// 会議の録音から、相手の声の回り込みを除く処理。音声は計算で作る（本物の声での測定は docs/research/2026-12-meetings/experiments/echo）
@Suite struct MeetingEchoTests {
    private static let rate = 16000

    /// 決まった順に出る乱数（-1〜1）
    private struct Noise {
        var state: UInt64
        init(_ seed: UInt64) { state = seed &* 0x9E37_79B9_7F4A_7C15 | 1 }
        mutating func next() -> Float {
            state ^= state << 13
            state ^= state >> 7
            state ^= state << 17
            return Float(Int32(truncatingIfNeeded: state)) / Float(Int32.max)
        }
    }

    /// 声に似せた音。倍音と息の音を、1 秒に 4 回ほど強弱を付けて、0.2 秒ごとに音色を変えて出す。spans は声を出す範囲（秒）
    private static func voice(_ spans: [ClosedRange<Double>], seconds: Double, pitch: Float, seed: UInt64, level: Float = 0.1) -> [Float] {
        var noise = Noise(seed), out = [Float](repeating: 0, count: Int(seconds * Double(rate)))
        for span in spans {
            // 1 周期の波形を表にして引く。1 サンプルごとに倍音を足すと、debug ビルドでは除く処理より時間がかかる
            var phase: Float = 0, wave: [Float] = [], last: Float = 0
            for i in Int(span.lowerBound * Double(rate))..<min(out.count, Int(span.upperBound * Double(rate))) {
                if i % 3200 == 0 || wave.isEmpty {
                    let tones = (0..<24).map { (0.3 + abs(noise.next())) / Float($0 + 2) }
                    wave = (0..<512).map { p in tones.enumerated().reduce(0) { $0 + $1.element * sin(2 * .pi * Float(p * ($1.offset + 1)) / 512) } }
                }
                let time = Float(i) / Float(rate)
                phase += pitch * (1 + 0.1 * sin(time * 5)) / Float(rate)
                phase -= phase.rounded(.down)
                let breath = noise.next(), x = wave[min(511, Int(phase * 512))] + (breath - last) * 0.15
                last = breath
                out[i] = x * level * max(0.05, sin(time * 2 * .pi * 2) * sin(time * 2 * .pi * 2))
            }
        }
        return out
    }

    private static func noise(_ count: Int, level: Float, seed: UInt64) -> [Float] {
        var noise = Noise(seed)
        return (0..<count).map { _ in noise.next() * level }
    }

    /// 部屋に響いてマイクに届いた音。delay は遅れ（秒）
    private static func echo(_ x: [Float], delay: Double, gain: Float, from: Int = 0) -> [Float] {
        // 直接の音と、壁からの反射
        let paths = [(0.0, Float(1)), (0.0031, -0.5), (0.0074, 0.4), (0.0163, -0.3), (0.0291, 0.2), (0.0522, 0.1), (0.0871, -0.05)]
        var out = [Float](repeating: 0, count: x.count)
        for (time, size) in paths {
            let shift = Int((delay + time) * Double(rate))
            for i in max(from, shift, 0)..<min(x.count, x.count + shift) { out[i] += x[i - shift] * size * gain }
        }
        return out
    }

    private static func mix(_ parts: [Float]...) -> [Float] {
        parts.dropFirst().reduce(parts[0]) { zip($0, $1).map(+) }
    }

    /// 音の大きさ（dB）
    private static func level(_ x: [Float], _ span: ClosedRange<Double>) -> Float {
        let part = x[Int(span.lowerBound * Double(rate))..<Int(span.upperBound * Double(rate))]
        return 10 * log10(part.reduce(0) { $0 + $1 * $1 } / Float(part.count) + 1e-12)
    }

    /// 長さの違うかたまりで渡して、返ってきた音声をつなぐ
    private static func reduce(_ microphone: [Float], _ system: [Float], piece: Int = 5000) -> [Float] {
        let reducer = MeetingEchoReducer()
        var out: [Float] = [], i = 0, size = piece
        while i < microphone.count {
            let end = min(i + size, microphone.count)
            out += reducer.process(microphone: Array(microphone[i..<end]), system: Array(system[min(i, system.count)..<min(end, system.count)]))
            i = end
            size = size % 9000 + 777
        }
        return out + reducer.finish()
    }

    // MARK: 長さと位置

    @Test(arguments: [0, 1, 255, 256, 257, 48128, 97280, 97281, 200_003])
    func returnsTheSameLength(count: Int) {
        let mic = Self.noise(count, level: 0.01, seed: 1), system = Self.noise(count, level: 0.1, seed: 2)
        #expect(Self.reduce(mic, system).count == count)
    }

    @Test func neverReturnsMoreThanItWasGivenAndStaysWithinTenSeconds() {
        let reducer = MeetingEchoReducer(), piece = [Float](repeating: 0.001, count: 4000)
        var given = 0, returned = 0
        for _ in 0..<80 {
            given += piece.count
            returned += reducer.process(microphone: piece, system: piece).count
            #expect(returned <= given)
            #expect(given - returned <= 10 * Self.rate)
        }
        #expect(returned > 0)
        returned += reducer.finish().count
        #expect(returned == given)
        #expect(reducer.finish().isEmpty)
    }

    @Test func theResultDoesNotDependOnHowTheAudioIsDivided() {
        let system = Self.voice([1...8], seconds: 14, pitch: 210, seed: 3)
        let mic = Self.mix(Self.echo(system, delay: 0.08, gain: 0.3), Self.voice([9...12], seconds: 14, pitch: 120, seed: 4), Self.noise(system.count, level: 0.001, seed: 5))
        #expect(Self.reduce(mic, system, piece: 1000) == Self.reduce(mic, system, piece: mic.count))
    }

    // MARK: 回り込みがないとき

    @Test func returnsTheMicrophoneUntouchedWithHeadphones() {
        // 相手と同時にも、相手だけでも話す
        let system = Self.voice([1...9, 14...22], seconds: 30, pitch: 210, seed: 6)
        let mic = Self.mix(Self.voice([5...12, 24...28], seconds: 30, pitch: 120, seed: 7), Self.noise(system.count, level: 0.001, seed: 8))
        #expect(Self.reduce(mic, system) == mic)
    }

    @Test func returnsTheMicrophoneUntouchedWhenNothingPlays() {
        let mic = Self.mix(Self.voice([1...7], seconds: 12, pitch: 120, seed: 9), Self.noise(12 * Self.rate, level: 0.001, seed: 10))
        #expect(Self.reduce(mic, [Float](repeating: 0, count: mic.count)) == mic)
    }

    @Test func keepsSilenceSilent() {
        let silence = [Float](repeating: 0, count: 15 * Self.rate)
        #expect(Self.reduce(silence, silence) == silence)
        // マイクを切っていて、相手だけが話している
        #expect(Self.reduce(silence, Self.voice([1...14], seconds: 15, pitch: 210, seed: 11)).allSatisfy { abs($0) < 1e-3 })
    }

    // MARK: 回り込みがあるとき

    /// 相手だけが 1〜7 秒と 16〜22 秒、同時が 9〜14 秒、自分だけが 24〜28 秒
    private static func meeting(delay: Double, gain: Float = 0.3) -> (microphone: [Float], system: [Float], mine: [Float]) {
        let system = voice([1...7, 9...14, 16...22], seconds: 30, pitch: 210, seed: 12)
        let mine = mix(voice([9.5...13.5, 24...28], seconds: 30, pitch: 120, seed: 13), noise(system.count, level: 0.001, seed: 14))
        return (mix(echo(system, delay: delay, gain: gain), mine), system, mine)
    }

    private static func difference(_ a: [Float], _ b: [Float]) -> [Float] { zip(a, b).map(-) }

    /// 録音の作りでは、2 つの音の位置が最大 40 ミリ秒ずれるので、マイクのほうが早く届くこともある
    @Test(arguments: [-0.03, 0.02, 0.3])
    func removesTheOtherVoiceAndKeepsMine(delay: Double) {
        let (mic, system, mine) = Self.meeting(delay: delay)
        let out = Self.reduce(mic, system), rest = Self.difference(out, mine)
        // 相手だけのところは、マイクの雑音（約 -65 dB）と同じくらいになる
        #expect(Self.level(mic, 16...22) > -40)
        #expect(Self.level(out, 1...7) < -58)
        #expect(Self.level(out, 16...22) < -58)
        // 同時に話したところでは、自分の声が残り、回り込みは小さくなる
        #expect(Self.level(rest, 9.5...13.5) < Self.level(Self.difference(mic, mine), 9.5...13.5) - 10)
        #expect(Self.level(rest, 9.5...13.5) < Self.level(mine, 9.5...13.5) - 15)
        #expect(Self.level(rest, 24...28) < Self.level(mine, 24...28) - 30)
    }

    /// 途中で遅れが変わる。装置の時計のずれを直すときの 20 ミリ秒の飛びには約 2 秒、出力先を変えたときの大きな変化には約 5 秒で追いつく
    @Test(arguments: [(0.06, 0.08, 2.0), (0.06, 0.2, 6.0)])
    func followsAChangeInTheDelay(from: Double, to: Double, settles: Double) {
        let system = Self.voice([1...12, 14...26], seconds: 32, pitch: 210, seed: 15), half = 13 * Self.rate
        let mine = Self.mix(Self.voice([27...31], seconds: 32, pitch: 120, seed: 16), Self.noise(system.count, level: 0.001, seed: 17))
        let a = Self.echo(system, delay: from, gain: 0.3), b = Self.echo(system, delay: to, gain: 0.3)
        let out = Self.reduce(Self.mix(Array(a[..<half] + b[half...]), mine), system)
        #expect(Self.level(out, 2...12) < -58)
        #expect(Self.level(out, (14 + settles)...26) < -58)
        #expect(Self.level(Self.difference(out, mine), 27...31) < Self.level(mine, 27...31) - 30)
    }

    /// ヘッドホンをつないで、回り込みが途中でなくなる
    @Test func keepsMyVoiceAfterHeadphonesArePluggedIn() {
        let system = Self.voice([1...12, 14...30], seconds: 32, pitch: 210, seed: 18)
        let mine = Self.mix(Self.voice([18...30], seconds: 32, pitch: 120, seed: 19), Self.noise(system.count, level: 0.001, seed: 20))
        let echo = Self.echo(system, delay: 0.06, gain: 0.3)
        let out = Self.reduce(Self.mix(Array(echo[..<(13 * Self.rate)]) + [Float](repeating: 0, count: 19 * Self.rate), mine), system)
        #expect(Self.level(Self.difference(out, mine), 18...30) < Self.level(mine, 18...30) - 15)
    }

    /// 途中から読み直すときは、手前の 10 秒を先に渡して慣らす
    @Test func tenSecondsOfRunUpIsEnough() {
        let (mic, system, _) = Self.meeting(delay: 0.06)
        let from = 6 * Self.rate
        let out = [Float](repeating: 0, count: from) + Self.reduce(Array(mic[from...]), Array(system[from...]))
        #expect(Self.level(out, 16...22) < -58)
    }

    // MARK: おかしな入力

    @Test func treatsMissingSystemAudioAsSilence() {
        let (mic, system, _) = Self.meeting(delay: 0.06)
        let out = Self.reduce(mic, Array(system[..<(15 * Self.rate)]))
        #expect(out.count == mic.count)
        #expect(Self.level(out, 1...7) < -58)
        // Mac の音がないところは、除きようがない。マイクの音がそのまま残る
        #expect(abs(Self.level(out, 24...28) - Self.level(mic, 24...28)) < 0.5)

        let reducer = MeetingEchoReducer()
        // 長すぎる分は使わない。次に渡した音声と位置がずれないようにする
        let long = reducer.process(microphone: Array(mic[..<1000]), system: Array(system[..<3000])) + reducer.finish()
        #expect(long.count == 1000)
    }

    @Test func survivesBrokenSamples() {
        var (mic, system, _) = Self.meeting(delay: 0.06)
        mic[20_000] = .nan
        mic[90_000] = .infinity
        system[30_000] = .nan
        for i in 100_000..<100_400 { mic[i] = 30 }
        let out = Self.reduce(mic, system)
        #expect(out.allSatisfy { $0.isFinite })
        #expect(Self.level(out, 16...22) < -58)
    }

    // MARK: 文を比べて捨てる

    private static func said(_ id: Int, _ start: TimeInterval, _ end: TimeInterval, _ text: String, _ speaker: Utterance.Speaker = .me) -> Utterance {
        Utterance(id: id, speaker: speaker, start: start, end: end, text: text)
    }

    @Test func findsUtterancesThatOnlyRepeatTheOtherVoice() {
        let others = [Self.said(100, 10, 16, "来週の会議までに、見積もりの資料を送ります。", .others), Self.said(101, 20, 22, "はい。", .others)]
        let mine = [
            // 漢字とかなの使い方が違っても、読みが同じなら同じ文とみなす
            Self.said(0, 10.2, 16.1, "来週の会議までに、みつもりの資料をおくります"),
            // 一部だけ聞こえた
            Self.said(1, 12, 14.5, "見積もりの資料を"),
            // 短い返事は、同時に言うことがある
            Self.said(2, 20, 21, "はい。"),
            // 相手が言い終わってから、繰り返した
            Self.said(3, 17.5, 21, "見積もりの資料を送るんですね。"),
            // 同時に話した、別の文
            Self.said(4, 11, 15, "すみません、少し音が途切れています。"),
            // 相手の声に、自分の言葉が続いた
            Self.said(5, 11, 16.4, "見積もりの資料を、ありがとうございます、助かります。"),
        ]
        #expect(EchoedUtterances.find(mine: mine, others: others) == [0, 1])
        #expect(EchoedUtterances.find(mine: mine, others: []).isEmpty)
        #expect(EchoedUtterances.find(mine: [], others: others).isEmpty)
    }

    @Test func joinsTheOtherUtterancesThatOverlap() {
        let others = [Self.said(100, 0, 4, "明日の打ち合わせですが、", .others), Self.said(101, 4.2, 8, "午後三時からに変更させてください。", .others)]
        #expect(EchoedUtterances.find(mine: [Self.said(0, 0.1, 8.1, "明日の打ち合わせですが午後3時からに変更させてください。")], others: others) == [0])
    }
}
