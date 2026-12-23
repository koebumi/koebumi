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

    private var rest: [Float] = []
    /// 低い音を弱めるフィルターの、前の入力と、1 段目と 2 段目の出力
    private var filter: (input: Float, once: Float, twice: Float) = (0, 0, 0)
    /// 枠ごとの大きさ（dB）と、その先頭の枠の番号
    private var levels: [Float] = []
    private var first = 0
    /// 大きさだけで決めた結果（まだ短い音を除いていない）と、その先頭の枠の番号
    private var past = LevelWindow(), ahead = LevelWindow()
    private var loud: [Bool] = []
    private var loudFirst = 0
    private var compared = 0
    private var decided = 0

    /// 音声を足して、決まった枠の結果を順に返す
    mutating func append(_ samples: [Float]) -> [Sound] {
        measure(samples)
        // 大きさは前後 2 枠と比べてならすので、その分も届いてから決める
        while compared + Self.block + Self.lookahead + 2 <= first + levels.count {
            compare(to: compared + Self.block, isEnd: false)
        }
        return settle(isEnd: false)
    }

    /// 音声の終わり。残りの枠の結果を返す。1 枠に満たない残りも 1 枠と数える
    mutating func finish() -> [Sound] {
        if !rest.isEmpty { measure([Float](repeating: 0, count: Self.frame - rest.count)) }
        let end = first + levels.count
        while compared < end { compare(to: min(compared + Self.block, end), isEnd: true) }
        return settle(isEnd: true)
    }

    /// 低いうなりを除いてから、枠ごとの大きさを測る
    private mutating func measure(_ samples: [Float]) {
        rest += samples
        // 100 Hz より低い音を弱める
        let keep: Float = 0.9615
        var start = 0
        while start + Self.frame <= rest.count {
            var sum: Float = 0
            var (input, once, twice) = filter
            for i in start..<start + Self.frame {
                let x = rest[i]
                let y = keep * (once + x - input)
                twice = keep * (twice + y - once)
                (input, once) = (x, y)
                sum += twice * twice
            }
            filter = (input, once, twice)
            levels.append(10 * log10(sum / Float(Self.frame) + 1e-8))
            start += Self.frame
        }
        rest.removeFirst(start)
    }

    /// end の手前までの枠が、雑音より大きいかを決める
    private mutating func compare(to end: Int, isEnd: Bool) {
        let count = first + levels.count
        // 雑音の大きさが途中で変わっても取り違えないよう、前と先を別々に見積もって、大きいほうを使う。
        // ファイルの始まりと終わりの近くでは、足りない分だけ範囲を広げる（声だけの範囲から見積もらない）
        past.move(to: max(0, compared - Self.history)..<min(count, max(end, Self.lookahead)), levels, first)
        ahead.move(to: max(0, isEnd ? min(compared, count - Self.lookahead) : compared)..<min(count, end + Self.lookahead), levels, first)
        let noise = min(max(past.level(at: Self.quietShare), ahead.level(at: Self.quietShare)), Self.loudestNoise)
        let threshold = max(noise + Self.margin, Self.quietestVoice)
        for i in compared..<end {
            // 前後 2 枠との中央値。キーを打つような一瞬の音を除く
            let near = (i - 2...i + 2).map { levels[min(max($0, first), count - 1) - first] }.sorted()
            loud.append(near[2] > threshold)
        }
        compared = end
        let unused = max(0, compared - Self.history - Self.block) - first
        // 毎回詰め直さず、まとめて手放す
        if unused >= 1000 {
            levels.removeFirst(unused)
            first += unused
        }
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
