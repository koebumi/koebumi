import Foundation

/// 録音の 1 本を、会議の時計に合わせる。「ファイルの中の位置 = 会議の始まりからの秒数」が成り立つように、
/// 届いた音声の前に入れる無音の長さと、捨てる長さを決める。装置も時計も持たないので、テストで確かめられる
struct MeetingTimeline {
    static let rate = Double(AudioFileReader.sampleRate)

    /// これより小さいずれは直さない（秒）。
    /// 装置の時計とこの Mac の時計は 1 万分の 1 ほど違うことがあり、1 時間で 0.36 秒ずれる。直すたびに音が一瞬途切れるので、
    /// 1 回の直しを、いちばん短い音（子音や「っ」、50〜100 ミリ秒）より十分短い 20 ミリ秒にする。1 万分の 1 のずれなら 200 秒に 1 回になる。
    /// 2 本の間のずれは最大で 40 ミリ秒になる
    static let tolerance: TimeInterval = 0.02
    /// tolerance を超えたずれが、この長さだけ続いたら直す（秒）。Bluetooth などで届く時刻が細かく揺れたときに、無音を入れては捨てるのをくり返さない
    static let hold: TimeInterval = 0.5
    /// これより大きいずれは、すぐに直す（秒）。時刻の揺れではなく、装置の切り替えや途切れとみなせる大きさ
    static let jump: TimeInterval = 0.25
    /// 音声が届かないまま、書いた長さが時計からこれだけ遅れたら、無音を書いて進める（秒）。
    /// 進めないと、もう片方の音声（エコーを除くために同じ位置を待つ）の書き起こしも止まる
    static let stall: TimeInterval = 2
    /// 無音で進めるときに、今より手前で止めておく長さ（秒）。Mac が混んで遅れて届く音声の場所を残す
    static let stallMargin: TimeInterval = 1

    /// 書いた長さ（サンプル数）
    private(set) var written = 0
    /// tolerance を超えたずれが続いている長さと、その間でいちばん小さいずれ（サンプル数。正なら、書いた長さが足りない）
    private var late = (length: 0, drift: 0)

    private static func samples(_ seconds: TimeInterval) -> Int { Int((seconds * rate).rounded()) }

    /// time 秒の位置で録れた count サンプルを書く前に呼ぶ。先に書く無音の長さと、音声の頭から捨てる長さ（サンプル数）を返す
    mutating func place(_ count: Int, at time: TimeInterval) -> (silence: Int, skip: Int) {
        let drift = Self.samples(time) - written
        var fix = 0
        if written == 0 || abs(drift) >= Self.samples(Self.jump) {
            fix = drift
            late = (0, 0)
        } else if abs(drift) <= Self.samples(Self.tolerance) {
            late = (0, 0)
        } else {
            // 向きが変わったら、数え直す
            if late.length == 0 || (late.drift > 0) != (drift > 0) { late = (0, drift) }
            late.length += count
            if abs(drift) < abs(late.drift) { late.drift = drift }
            if late.length >= Self.samples(Self.hold) {
                fix = late.drift
                late = (0, 0)
            }
        }
        // 書きすぎた分が届いた音声より長ければ、残りは次に届いた音声から捨てる
        let silence = max(0, fix), skip = min(count, max(0, -fix))
        written += silence + count - skip
        return (silence, skip)
    }

    /// 音声が届いていなくても、ときどき呼ぶ。書く無音の長さを返す
    mutating func catchUp(to now: TimeInterval) -> Int {
        guard Self.samples(now) - written >= Self.samples(Self.stall) else { return 0 }
        let silence = Self.samples(now - Self.stallMargin) - written
        written += silence
        return silence
    }

    /// 録音の終わり。end 秒の位置まで埋める無音の長さを返す
    mutating func finish(at end: TimeInterval) -> Int {
        let silence = max(0, Self.samples(end) - written)
        written += silence
        return silence
    }
}

/// マイクの音を無音にする時間（音声入力をしている間）。
/// 音声は録れてから少し遅れて届くので、届いたときではなく、録れた時刻で決める。話し終わりの一言が会議に漏れない
struct MutedSpans {
    private var spans: [(start: TimeInterval, end: TimeInterval)] = []

    var isMuted: Bool { spans.last?.end == .infinity }

    mutating func set(_ muted: Bool, at time: TimeInterval) {
        guard muted != isMuted else { return }
        if muted {
            spans.append((time, .infinity))
        } else {
            spans[spans.count - 1].end = time
        }
        // 古いものは、もう届く音声に重ならない
        spans.removeAll { $0.end < time - 60 }
    }

    /// time 秒の位置から始まる音声のうち、重なるところを 0 にする
    func apply(to samples: inout [Float], at time: TimeInterval) {
        for span in spans {
            // .infinity は整数にできないので、音声の範囲に収めてから数える
            let length = Double(samples.count) / MeetingTimeline.rate
            let from = min(max(span.start - time, 0), length), to = min(max(span.end - time, 0), length)
            let range = Int(from * MeetingTimeline.rate)..<max(Int(from * MeetingTimeline.rate), Int((to * MeetingTimeline.rate).rounded(.up)))
            for i in range.clamped(to: 0..<samples.count) { samples[i] = 0 }
        }
    }
}
