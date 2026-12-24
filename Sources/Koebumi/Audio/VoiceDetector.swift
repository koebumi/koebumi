import Accelerate
import Foundation

/// 届いた音声の 10 ミリ秒ごとに、声があるかを見分ける。マイクの雑音があっても間を見つけられるように、
/// 決まった大きさではなく、近くの静かなところ（その場の雑音の大きさ）より大きいかで決める。
/// 迷うところは声とみなす。小さい声を落とすほうが、間を見逃すより悪い。
///
/// 少し先（lookahead）までの音を見てから決めるので、結果は渡した音声より遅れて届く。残りは finish で受け取る
///
/// 選んだ理由: 決まった大きさ（ピーク 0.008）、平均でならした大きさ、帯域ごとの大きさ、中央値でならした大きさを、JSUT の文を間を空けてつなぎ、雑音を足した音声で比べた。
/// 中央値でならす形は、キーを打つ音に強く、小さい声の切り落としが少なかった。macOS 26 の SpeechDetector は、macOS 27.2 では結果を 1 件も返さなかった。
/// 決まった大きさだったときと今の、Haas の字幕の始まりのずれ（中央値 / 最大、秒）:
///   白色雑音 -52 dBFS 2.05 / 6.14 → 0.02 / 0.27、ピンク雑音 -45 dBFS 1.84 / 6.74 → 0.03 / 0.67、キー音 0.73 / 5.33 → 0.05 / 0.25
/// 30 dB 小さい声の、読みの誤りは 49.5% → 0.88%。雑音だけの音声に付いていた「うん。」などの文は、出なくなった。
///
/// 雑音が止んだところ: 前 10 秒の見積もりをそこから始め直す。引きずっていたときは、-32 dBFS の雑音の直後の -40 dBFS の声で、4 か所のうち 3 か所の文の頭が消え、
/// Haas の読みの誤りが 16.13% だった（今は 0%。-30 dBFS の直後の -35 dBFS の声も 9.22% → 0%）。
/// 大きさがゆっくり揺れる雑音: 大きさの動き方と波形の繰り返しの、両方が声らしくないときだけ除く。約 -45 dBFS の雑音だけの 60 秒に Kanaria が付ける文は、
///   ±3 dB・4 秒周期 9 → 5 枚、±6 dB・4 秒周期 3 → 0 枚、±6 dB・15 秒周期 3 → 0 枚。約 -32 dBFS の ±6 dB・4 秒周期では 4 → 0 枚
/// 完全にはなくしていない。voicePitch を 0.33 に上げるとさらに減るが、雑音に埋もれた「はい、わかりました。」の字幕が消えた。
/// 揺れる雑音に Common Voice の声を混ぜた音声（声と雑音の差 0〜6 dB）で比べると、0.29 は、声のある 440 か所を 1 つも落とさず、雑音の 86% を除ける値だった（0.33 では 7 か所を落とす）
///
/// 鳴り続ける BGM は雑音と見分けられず、時刻はほとんど良くならない（-32 dBFS で 1.30 / 7.04 → 0.79 / 6.91）
struct VoiceDetector {
    enum Sound {
        /// 間（無音か、雑音だけ）
        case none
        /// 雑音より大きいが、キーを打つ音のように一瞬だけ
        case brief
        case voice
    }

    /// 1 枠のサンプル数（10 ミリ秒）
    static let frame = 160
    /// 雑音の大きさを見積もるのに使う、前後の枠の数（前 10 秒、先 3 秒）
    static let history = 1000
    static let lookahead = 300
    /// 静かなほうから、この割合に当たる枠の大きさを雑音とみなす
    private static let quietShare = 0.1
    /// 雑音よりこれだけ大きければ声とみなす（dB）。6 にすると BGM の上の時刻は合いやすくなるが、小さい声を落として Kanaria の誤りが 2.47% に増えた
    static let margin: Float = 4
    /// これより大きい音が続いても、雑音とはみなさない（切れ目なく話し続ける声を、雑音と取り違えない）
    private static let loudestNoise: Float = -30
    /// 雑音がまったくない音声でも、これより小さければ声とみなさない
    private static let quietestVoice: Float = -68
    /// これより短い音は数えない（枠の数）
    private static let minRun = 3
    /// これより短い音は、声ではなく一瞬の音とみなす（枠の数）
    private static let voiceRun = 6
    /// 声の前後に足す枠の数。小さくなりながら続く語の終わりを落とさない
    static let attack = 2, release = 3
    /// 雑音の大きさを見積もり直す間隔（枠の数）
    private static let block = 10
    /// 雑音の大きさを margin より大きく下回る枠が、続く 0.5 秒のうち 0.2 秒以上あれば、雑音はそこで止んだとみなす（枠の数）
    private static let stopSpan = 50, stopCount = 20
    /// 揺れる雑音かを調べる音のかたまり。間が splitGap 以上あけば別のかたまりとし、longestHeld ごとに決める。
    /// shortestNoise より短いものは、短い返事などを落とさないように調べない（枠の数）
    private static let splitGap = 30, longestHeld = 500, shortestNoise = 75
    /// 揺れ方を測る長さ、ずらす間隔、比べる枠の間隔（枠の数）と、これより大きければ声とみなす比
    private static let swaySpan = 75, swayStep = 10, swayLag = 10
    private static let voiceSway: Float = 1.4
    /// 平均がこれより大きいかたまりは、調べずに声とみなす（dBFS）
    private static let loudestSway: Float = -20
    /// 声の高さを調べる波形は、4 サンプルを 1 つにまとめて持つ（4 kHz）。1 枠の数、比べる長さ、ずらす幅（63〜400 Hz の周期）
    private static let coarseFrame = frame / 4, pitchSpan = 128, pitchLags = 10..<64
    /// 続く 6 枠で平均した繰り返しの強さ（0〜1）が、これより大きければ声とみなす
    private static let pitchRun = 6
    private static let voicePitch: Float = 0.29

    private var rest: [Float] = []
    /// 低い音を弱めるフィルターの、前の入力と、1 段目と 2 段目の出力
    private var filter: (input: Float, once: Float, twice: Float) = (0, 0, 0)
    /// 枠ごとの大きさ（dB）と、その先頭の枠の番号
    private var levels: [Float] = []
    /// 低い音を弱めて粗くした波形。levels と同じ枠から始まる
    private var coarse: [Float] = []
    private var first = 0
    /// 大きさだけで決めた結果（まだ短い音を除いていない）と、その先頭の枠の番号
    private var past = LevelWindow(), ahead = LevelWindow()
    private var loud: [Bool] = []
    private var loudFirst = 0
    private var compared = 0
    private var decided = 0
    /// 雑音が最後に止んだ枠。これより前は、雑音の見積もりに使わない
    private var noiseStart = 0
    /// 揺れる雑音かがまだ決まらない枠の結果と、その次の枠の番号、いまのかたまりの始まりと、最後に音があった枠
    private var held: [Sound] = []
    private var heldEnd = 0
    private var burst: Int?
    private var lastSound = 0

    /// 音声を足して、決まった枠の結果を順に返す
    mutating func append(_ samples: [Float]) -> [Sound] {
        measure(samples)
        // 大きさは前後 2 枠と比べてならすので、その分も届いてから決める
        while compared + Self.block + Self.lookahead + 2 <= first + levels.count {
            compare(to: compared + Self.block, isEnd: false)
        }
        return sift(settle(isEnd: false), isEnd: false)
    }

    /// 音声の終わり。残りの枠の結果を返す。1 枠に満たない残りも 1 枠と数える
    mutating func finish() -> [Sound] {
        if !rest.isEmpty { measure([Float](repeating: 0, count: Self.frame - rest.count)) }
        let end = first + levels.count
        while compared < end { compare(to: min(compared + Self.block, end), isEnd: true) }
        return sift(settle(isEnd: true), isEnd: true)
    }

    /// 低いうなりを除いてから、枠ごとの大きさを測る
    private mutating func measure(_ samples: [Float]) {
        rest += samples
        // 100 Hz より低い音を弱める
        let keep: Float = 0.9615
        var start = 0
        while start + Self.frame <= rest.count {
            var sum: Float = 0, group: Float = 0
            var (input, once, twice) = filter
            for i in start..<start + Self.frame {
                let x = rest[i]
                let y = keep * (once + x - input)
                twice = keep * (twice + y - once)
                (input, once) = (x, y)
                sum += twice * twice
                group += twice
                if (i - start) % 4 == 3 {
                    coarse.append(group)
                    group = 0
                }
            }
            filter = (input, once, twice)
            levels.append(10 * log10(sum / Float(Self.frame) + 1e-8))
            start += Self.frame
        }
        rest.removeFirst(start)
    }

    /// 前後 2 枠との中央値。キーを打つような一瞬の音を除く
    private func smooth(_ i: Int) -> Float {
        (i - 2...i + 2).map { levels[min(max($0, first), first + levels.count - 1) - first] }.sorted()[2]
    }

    /// end の手前までの枠が、雑音より大きいかを決める
    private mutating func compare(to end: Int, isEnd: Bool) {
        let count = first + levels.count
        // 雑音の大きさが途中で変わっても取り違えないよう、前と先を別々に見積もって、大きいほうを使う。
        // ファイルの始まりと終わりの近くでは、足りない分だけ範囲を広げる（声だけの範囲から見積もらない）
        ahead.move(to: max(0, isEnd ? min(compared, count - Self.lookahead) : compared)..<min(count, end + Self.lookahead), levels, first)
        func past() -> Float {
            self.past.move(to: max(noiseStart, compared - Self.history)..<min(count, max(end, noiseStart + Self.lookahead)), levels, first)
            return self.past.level(at: Self.quietShare)
        }
        func judge(_ frames: Range<Int>, _ past: Float) {
            let noise = min(max(past, ahead.level(at: Self.quietShare)), Self.loudestNoise)
            let threshold = max(noise + Self.margin, Self.quietestVoice)
            for i in frames { loud.append(smooth(i) > threshold) }
        }
        let before = past()
        // 雑音が続いていれば、それを大きく下回る枠は続かない。止んだら、ファイルの始まりと同じように見積もり直す。
        // 前の大きい雑音を引きずると、直後の声の頭を落とす
        if let stop = (compared..<end).first(where: { stops(at: $0, before) }) {
            judge(compared..<stop, before)
            noiseStart = stop
            judge(stop..<end, past())
        } else {
            judge(compared..<end, before)
        }
        compared = end
        let unused = min(compared - Self.history - Self.block, heldEnd - held.count - Self.swaySpan) - first
        // 毎回詰め直さず、まとめて手放す
        if unused >= 1000 {
            levels.removeFirst(unused)
            coarse.removeFirst(unused * Self.coarseFrame)
            first += unused
        }
    }

    /// noise の大きさで続いていた雑音が、i で止んだか
    private func stops(at i: Int, _ noise: Float) -> Bool {
        let quiet = noise - Self.margin
        guard noise > Self.quietestVoice, smooth(i) < quiet else { return false }
        let next = i - first..<min(i - first + Self.stopSpan, levels.count)
        guard next.count(where: { smooth($0 + first) < quiet }) >= Self.stopCount else { return false }
        // 小さくなっていく途中なら、止むまで待つ
        func mean(_ frames: ArraySlice<Float>) -> Float { frames.reduce(0, +) / Float(frames.count) }
        let now = levels[next].prefix(Self.block), later = levels[next].dropFirst(Self.block).prefix(Self.block)
        return mean(now) - mean(later) < 1
    }

    /// 短い音を除き、声の前後を足して、もう変わらない枠の結果を返す
    private mutating func settle(isEnd: Bool) -> [Sound] {
        // 後ろの枠の結果で変わることがある分は、まだ返さない
        let ready = isEnd ? compared : compared - Self.attack - Self.voiceRun
        guard ready > decided else { return [] }
        var voiced = [Sound](repeating: .none, count: compared + Self.release - loudFirst)
        var i = 0
        while i < loud.count {
            guard loud[i] else {
                i += 1
                continue
            }
            var end = i
            while end < loud.count, loud[end] { end += 1 }
            if end - i >= Self.minRun {
                for j in max(0, i - Self.attack)..<end + Self.release {
                    if voiced[j] != .voice { voiced[j] = end - i >= Self.voiceRun ? .voice : .brief }
                }
            }
            i = end
        }
        let result = Array(voiced[decided - loudFirst..<ready - loudFirst])
        decided = ready
        let unused = max(0, decided - Self.release - Self.voiceRun) - loudFirst
        if unused > 0 {
            loud.removeFirst(unused)
            loudFirst += unused
        }
        return result
    }

    /// 大きさがゆっくり揺れる雑音を除く。音のかたまりが終わるか、longestHeld だけたまるまで、結果を返さずに待つ
    private mutating func sift(_ sounds: [Sound], isEnd: Bool) -> [Sound] {
        var result: [Sound] = []
        func release(isCut: Bool = false) {
            if let burst, isNoise(from: burst, isCut: isCut) { held = held.map { _ in .none } }
            result += held
            held = []
        }
        for sound in sounds {
            held.append(sound)
            if sound != .none {
                if burst == nil { burst = heldEnd }
                lastSound = heldEnd
            }
            heldEnd += 1
            if burst == nil {
                release()
            } else if heldEnd - lastSound > Self.splitGap {
                release()
                burst = nil
            } else if held.count == Self.longestHeld {
                release()
            }
        }
        if isEnd { release(isCut: heldEnd == lastSound + 1) }
        return result
    }

    /// 待っている枠の音が、burst から続く雑音か。
    /// 雑音は、隣の枠との差と、10 枠離れた枠との差がほぼ同じ大きさになる。声は音節ごとに大きさが動くので、離れた枠との差のほうが大きい。
    /// 一部でも声らしければ、全体を声とみなす。
    /// ファイルの終わりで途切れたかたまり（isCut）は、短くても、その前の静かなところを含めて調べる
    private func isNoise(from burst: Int, isCut: Bool) -> Bool {
        // 前後に足した枠を除く。雑音が急に始まったり止んだりしたところを、声の動きと取り違えない
        let burst = burst + Self.attack, start = heldEnd - held.count, end = lastSound + 1 - Self.release
        guard end > start, end - burst >= Self.shortestNoise || (isCut && end - first >= Self.swaySpan) else { return false }
        // 前に決めた分と続いているなら、つなぎ目も調べる
        let from = min(max(burst, start - Self.swaySpan + Self.swayStep), end - Self.swaySpan)
        let sound = levels[from - first..<end - first]
        guard sound.reduce(0, +) / Float(sound.count) < Self.loudestSway else { return false }
        var starts = Array(stride(from: sound.startIndex, through: sound.endIndex - Self.swaySpan, by: Self.swayStep))
        starts.append(sound.endIndex - Self.swaySpan)
        return starts.allSatisfy { Self.sway(sound[$0..<$0 + Self.swaySpan]) < Self.voiceSway } && !hasPitch(from..<end)
    }

    /// 声のように、波形が一定の周期で繰り返すところがあるか。雑音に埋もれて大きさの動きが見えない声を、雑音と取り違えない
    private func hasPitch(_ frames: Range<Int>) -> Bool {
        let lags = Self.pitchLags.count, span = Self.pitchSpan
        var recent: [[Float]] = []
        return coarse.withUnsafeBufferPointer { wave in
            let last = min((frames.upperBound - first) * Self.coarseFrame, wave.count) - span - Self.pitchLags.upperBound
            for at in stride(from: (frames.lowerBound - first) * Self.coarseFrame, through: last, by: Self.coarseFrame) {
                let base = wave.baseAddress! + at, moved = base + Self.pitchLags.lowerBound
                var match = [Float](repeating: 0, count: lags), power: Float = 0, movedPower: Float = 0
                vDSP_conv(moved, 1, base, 1, &match, 1, vDSP_Length(lags), vDSP_Length(span))
                vDSP_svesq(base, 1, &power, vDSP_Length(span))
                vDSP_svesq(moved, 1, &movedPower, vDSP_Length(span))
                for lag in 0..<lags {
                    match[lag] /= (power * max(movedPower, 0) + 1e-12).squareRoot()
                    movedPower += moved[lag + span] * moved[lag + span] - moved[lag] * moved[lag]
                }
                recent.append(match)
                if recent.count > Self.pitchRun { recent.removeFirst() }
                guard recent.count == Self.pitchRun else { continue }
                if (0..<lags).contains(where: { lag in recent.reduce(0) { $0 + $1[lag] } > Self.voicePitch * Float(Self.pitchRun) }) { return true }
            }
            return false
        }
    }

    /// swayLag だけ離れた枠との差のばらつきが、隣の枠との差のばらつきの何倍か
    private static func sway(_ levels: ArraySlice<Float>) -> Float {
        func spread(_ lag: Int) -> Float {
            let steps = zip(levels.dropFirst(lag), levels).map { $0 - $1 }
            let mean = steps.reduce(0, +) / Float(steps.count)
            return (steps.map { ($0 - mean) * ($0 - mean) }.reduce(0, +) / Float(steps.count)).squareRoot()
        }
        let near = spread(1)
        // 大きさがほとんど変わらない音は、雑音とは言い切れない
        return near > 0.1 ? spread(swayLag) / near : .infinity
    }
}

/// 動いていく範囲の中の、枠の大きさの分布
private struct LevelWindow {
    /// 0.25 dB ごとの数。-80 dB から
    private var counts = [Int](repeating: 0, count: 400)
    private var range = 0..<0

    private static func bin(_ level: Float) -> Int { min(max(Int((level + 80) * 4), 0), 399) }

    /// 範囲を後ろへ動かす。first は levels の先頭の枠の番号
    mutating func move(to new: Range<Int>, _ levels: [Float], _ first: Int) {
        for i in range.upperBound..<max(range.upperBound, new.upperBound) { counts[Self.bin(levels[i - first])] += 1 }
        for i in range.lowerBound..<max(range.lowerBound, new.lowerBound) { counts[Self.bin(levels[i - first])] -= 1 }
        range = new
    }

    /// 小さいほうから share の割合に当たる大きさ
    func level(at share: Double) -> Float {
        var rest = Int(Double(range.count - 1) * share)
        for (bin, count) in counts.enumerated() {
            if rest < count { return Float(bin) / 4 - 80 }
            rest -= count
        }
        return 0
    }
}
