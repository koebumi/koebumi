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

    /// 仮の文の側に渡す見立て。スピーカーに替わったら、次に相手が話した区切りで取り消す
    @Test func tellsWhetherTheEchoIsAbsent() {
        let system = Self.voice([1...18, 24...39], seconds: 40, pitch: 210, seed: 6)
        let mic = Self.mix(Self.voice([5...12], seconds: 40, pitch: 120, seed: 7), Self.noise(system.count, level: 0.001, seed: 8),
                           Self.echo(system, delay: 0.08, gain: 0.3, from: 24 * Self.rate))
        let reducer = MeetingEchoReducer()
        var judged: [EchoPresence.Judgement] = []
        reducer.onJudge = { judged.append($0) }
        _ = reducer.process(microphone: mic, system: system)
        #expect(judged.count == 12 && judged.indices.allSatisfy { judged[$0].range == $0 * EchoCanceller.chunk..<($0 + 1) * EchoCanceller.chunk })
        let absent = judged.map(\.isAbsent)
        #expect(absent[2...6].allSatisfy { $0 }, "3 区切り目から、替わる手前まで: \(judged)")
        #expect(absent[9...].allSatisfy { !$0 }, "替わった後: \(judged)")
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

    /// 途中で遅れが変わる。装置の時計のずれを直すときの 20 ミリ秒の飛びには約 2 秒、出力先を変えたときの大きな変化には約 7 秒で追いつく
    /// （約 5 秒だったのが、相手より小さい自分の声を残すために延びた。-55 dB を超えた時間は 4.1 秒から 6.5 秒）
    /// 回り込みが約 -28 dB と大きいと、20 ミリ秒の飛びでも約 4 秒かかる（相手より小さい自分の声を残すようにする前は 1.4 秒）。
    /// 録音の始めに覚えるのにも約 6 秒かかる。どちらも今の実力で、目標ではない
    @Test(arguments: [(0.08, 0.3, 1, 2), (0.2, 0.3, 1, 8), (0.08, 1.13, 6.5, 4.5)] as [(Double, Float, Double, Double)])
    func followsAChangeInTheDelay(to: Double, gain: Float, learns: Double, settles: Double) {
        let system = Self.voice([1...12, 14...26], seconds: 32, pitch: 210, seed: 15), half = 13 * Self.rate
        let mine = Self.mix(Self.voice([27...31], seconds: 32, pitch: 120, seed: 16), Self.noise(system.count, level: 0.001, seed: 17))
        let a = Self.echo(system, delay: 0.06, gain: gain), b = Self.echo(system, delay: to, gain: gain)
        let out = Self.reduce(Self.mix(Array(a[..<half] + b[half...]), mine), system)
        #expect(Self.level(out, (1 + learns)...12) < -58)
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

    // MARK: マイクが録れていないとき

    /// 会議中に音声入力を使うと、その間のマイクは 0 で埋まる。相手は話し続ける。0 の間に鳴らず、終わった後にも、覚え直しで相手の声が漏れない
    @Test(arguments: [(-40, 5, 100), (-29, 2, 0)] as [(Float, Double, Int)])
    func theMicrophoneWithNothingRecordedDoesNotUndoWhatWasLearned(echo: Float, seconds: Double, shift: Int) {
        let system = Self.voice([1...31], seconds: 36, pitch: 210, seed: 21)
        let mine = Self.mix(Self.voice([32...35], seconds: 36, pitch: 120, seed: 22), Self.noise(system.count, level: 0.0008, seed: 23))
        let heard = Self.echo(system, delay: 0.06, gain: 0.3), gain = pow(10, (echo - Self.level(heard, 1...31)) / 20)
        var mic = Self.mix(heard.map { $0 * gain }, mine)
        let from = 14 * Self.rate + shift, to = from + Int(seconds) * Self.rate
        for i in from..<to { mic[i] = 0 }
        let out = Self.reduce(mic, system)
        #expect(out[from..<to].allSatisfy { $0 == 0 })
        let after = Double(to) / Double(Self.rate)
        // 相手が話し始めて 6 秒までは、響き方を覚えている途中。相手より小さい自分の声を残すようにしてから、5.2 秒後まで漏れる（前は 5 秒まで）
        for t in stride(from: 7, to: 30.9, by: 0.1) where t < 14 || t > after + 0.05 {
            #expect(Self.level(out, t...t + 0.1) < -55, "\(t) 秒")
        }
        #expect(Self.level(Self.difference(out, mine), 32...35) < Self.level(mine, 32...35) - 20)
    }

    /// 0 の間だけでなく、直後に話した自分の声も残る
    @Test func keepsMyVoiceRightAfterNothingWasRecorded() {
        let system = Self.voice([1...12], seconds: 24, pitch: 210, seed: 24)
        let mine = Self.mix(Self.voice([13...20], seconds: 24, pitch: 120, seed: 25), Self.noise(system.count, level: 0.0008, seed: 26))
        var mic = Self.mix(Self.echo(system, delay: 0.06, gain: 0.3), mine)
        for i in 8 * Self.rate..<13 * Self.rate { mic[i] = 0 }
        #expect(Self.level(Self.difference(Self.reduce(mic, system), mine), 13...20) < Self.level(mine, 13...20) - 20)
    }

    // MARK: 相手の声より小さい自分の声

    /// 自分の声が残った割合。40 ミリ秒ごとに、返ってきた音に自分の声が半分より大きく入っているかを見る。マイクが 0 のところは数えない
    private static func kept(_ out: [Float], _ mine: [Float], _ microphone: [Float], _ span: ClosedRange<Double>) -> Double {
        var own: [Float] = [], share: [Float] = []
        for at in stride(from: Int(span.lowerBound * Double(rate)), to: Int(span.upperBound * Double(rate)) - 640, by: 640) {
            var whole: Float = 0, found: Float = 0
            for i in at..<at + 640 where microphone[i] != 0 {
                whole += mine[i] * mine[i]
                found += mine[i] * out[i]
            }
            own.append(whole)
            share.append(whole > 0 ? found / whole : 0)
        }
        let loud = own.indices.filter { own[$0] > own.max()! * 0.01 }
        return Double(loud.filter { share[$0] > 0.5 }.count) / Double(max(1, loud.count))
    }

    /// 相手がずっと話している（回り込みは -28 dB）中で、spans だけ自分が level の大きさで話す。muted の時刻のマイクは 0。発言ごとに（each があれば、その秒数ごとに）、残った割合を返す
    private static func kept(_ spans: [ClosedRange<Double>], level own: Float, pitch: Float = 120, each: Double? = nil, muted: (Double) -> Bool = { _ in false }) -> [Double] {
        let seconds = spans.last!.upperBound + 4
        let system = voice([0.5...seconds], seconds: seconds, pitch: 210, seed: 31)
        let heard = echo(system, delay: 0.06, gain: 0.3), echoGain = pow(10, (-28 - level(heard, 0.5...seconds)) / 20)
        let raw = voice(spans, seconds: seconds, pitch: pitch, seed: 33), gain = pow(10, (own - level(raw, spans[0])) / 20)
        let mine = raw.map { $0 * gain }
        var mic = mix(heard.map { $0 * echoGain }, mine, noise(system.count, level: 0.0008, seed: 34))
        for i in mic.indices where muted(Double(i) / Double(rate)) { mic[i] = 0 }
        let out = reduce(mic, system)
        let parts = each.map { each in spans.flatMap { span in stride(from: span.lowerBound, to: span.upperBound - each / 2, by: each).map { $0...$0 + each } } }
        return (parts ?? spans).map { kept(out, mine, mic, $0) }
    }

    /// 1.8 秒おきの 7 つの発言
    private static let replies = (0..<7).map { 3 + Double($0) * 3.4...4.6 + Double($0) * 3.4 }

    /// 同時に話した時間が長いと、自分の声が引き残しの見積もりに入り、後の発言が丸ごと消えた（0%）
    @Test func keepsQuietRepliesThroughALongOverlap() {
        #expect(Self.kept(Self.replies, level: -34).allSatisfy { $0 > 0.8 })
    }

    /// 0 が 9 秒続いた直後の短い返事。処理の区切りの直前に話し始めると、返事だけから雑音を見積もって、丸ごと消えた（0%）
    @Test(arguments: [18.09, 18.18])
    func keepsAShortReplyRightAfterNothingWasRecorded(start: Double) {
        #expect(Self.kept([start...start + 0.6], level: -36) { $0 >= start - 9 && $0 < start }[0] > 0.8)
    }

    /// 自分が話している間だけ音を通す雑音除去。同時に話した音しか届かない（消えた発言は 0%）
    @Test func keepsMyVoiceWhenOnlyMyVoiceIsLetThrough() {
        let kept = Self.kept(Self.replies, level: -34) { t in !Self.replies.contains { $0.contains(t) } }
        #expect(kept.allSatisfy { $0 > 0.8 })
    }

    /// 同じ雑音除去で、長く黙った後（5 秒話して 15 秒黙る）と、長い発言の途中（8 秒話して 2 秒黙る）。
    /// 前後 10.5 秒だけを見ていたときは、続けて 2 秒と 4 秒が消えた（1 秒ごとに見て、残ったのは 36%・45% と、25%・0%・0%・0%）
    @Test(arguments: [(5, 15), (8, 2)] as [(Double, Double)])
    func keepsLongTurnsWhenOnlyMyVoiceIsLetThrough(talk: Double, rest: Double) {
        let turns = [2.4...2.4 + talk, 2.4 + talk + rest...2.4 + 2 * talk + rest]
        let kept = Self.kept(turns, level: -34, each: 1) { t in !turns.contains { $0.contains(t) } }
        #expect(kept.allSatisfy { $0 > 0.8 })
    }

    /// マイクが 100 ミリ秒ごとに 50 ミリ秒ずつ 0 になる（消えた発言は 0%）
    @Test func keepsMyVoiceWhenTheMicrophoneKeepsCuttingOut() {
        let kept = Self.kept([9...9.6, 12...14, 16...18], level: -30) { $0 > 4 && Int($0 * 1000) % 100 < 50 }
        #expect(kept.allSatisfy { $0 > 0.8 })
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
}
