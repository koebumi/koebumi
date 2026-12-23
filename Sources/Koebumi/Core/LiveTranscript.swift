import Foundation

/// 録音中に書き起こした内容と、音声バーの札で字を光らせるための時刻
struct LiveTranscript: Equatable {
    /// ここまでに話した内容の書き起こし
    var text = ""
    /// 1 つ前に届いた書き起こし。変わった部分を見分けるのに使う
    var previous = ""
    /// text のうち、まだ確定していない部分の始まり（字の数）。すべて確定しているか、確定と未確定を分けないエンジンなら nil
    var tentativeFrom: Int?
    /// text が届いた時刻
    var arrivedAt: Date?
    /// 次の書き起こしを始めた時刻。届いたら nil に戻す
    var transcribingSince: Date?
    /// 話し終えた後、残りまで書き起こした最後の文が届いた時刻
    var finalAt: Date?

    mutating func receive(_ event: LiveTranscriptEvent, at now: Date) {
        switch event {
        case .transcribing:
            transcribingSince = now
        case .partial(let text):
            update(text, at: now)
        case .progress(let confirmed, let tentative):
            // 最後の文より後に遅れて届いたもの
            guard finalAt == nil else { return }
            // 1 秒に何度も届くので、届くたびに虹を通さない（光らせる時刻を残さない）
            transcribingSince = nil
            arrivedAt = nil
            previous = text
            text = confirmed + tentative
            tentativeFrom = tentative.isEmpty ? nil : confirmed.count
        case .final(let text):
            update(text, at: now)
            finalAt = now
        }
    }

    /// 書き起こし直しても同じ文なら、届いた時刻は変えない（光らせる部分がない）
    private mutating func update(_ newText: String, at now: Date) {
        transcribingSince = nil
        tentativeFrom = nil
        guard newText != text else { return }
        previous = text
        text = newText
        arrivedAt = now
    }
}

/// 確定した結果と確定前の結果を分けて持ち、ここまでの文につなぐ（Apple の音声認識）。
/// 認識器は、同じ区間の結果を確定するまで何度も書き直して送ってくる
struct ProgressiveTranscript {
    let unspaced: Bool
    /// 確定した結果をつないだ文
    private(set) var confirmed = ""
    /// まだ確定していない区間の、いちばん新しい結果（時刻の順）
    private var pending: [TimedText] = []

    init(unspaced: Bool) {
        self.unspaced = unspaced
    }

    mutating func receive(_ text: String, start: Double, end: Double, isFinal: Bool) {
        // 同じ区間の前の結果は、確定でも書き直しでも、新しい結果で置き換える。書き直しは、それより後ろの前の結果も置き換える
        pending.removeAll { $0.end > start && (!isFinal || $0.start < end) }
        if isFinal {
            confirmed = AppleSpeechSession.join(confirmed, text, unspaced: unspaced)
            // 確定した区間より前の、確定しないまま残った結果は出さない
            pending.removeAll { $0.end <= end }
        } else {
            pending.append(TimedText(text: text, start: start, end: end))
        }
    }

    /// 確定した文に続けて出す、まだ確定していない部分。英語などでは、間の空白を先頭に含める
    var tentative: String {
        let text = pending.reduce(confirmed) { AppleSpeechSession.join($0, $1.text, unspaced: unspaced) }
        return String(text.dropFirst(confirmed.count))
    }
}

/// 録音中のバーに出す、短い知らせ
enum RecordingNotice: Equatable {
    case none
    /// 録音を始めてからの秒数
    case elapsed(Int)
    /// 録音できる残りの秒数
    case remaining(Int)
    /// 声が入っていない
    case noVoice

    /// 短い発話では何も出さない
    static let elapsedAfter: TimeInterval = 10
    static let remainingWithin: TimeInterval = 60

    static func at(elapsed: TimeInterval, limit: TimeInterval, voiceMissing: Bool) -> RecordingNotice {
        // もうすぐ録音が止まることを、声が聞こえないことより先に知らせる
        let left = limit - elapsed
        if left <= remainingWithin { return .remaining(max(0, Int(left.rounded(.up)))) }
        if voiceMissing { return .noVoice }
        return elapsed >= elapsedAfter ? .elapsed(Int(elapsed)) : .none
    }

    var text: String? {
        func clock(_ seconds: Int) -> String { String(format: "%d:%02d", seconds / 60, seconds % 60) }
        switch self {
        case .none: return nil
        case .elapsed(let s): return clock(s)
        case .remaining(let s): return t("残り \(clock(s))", "\(clock(s)) left")
        case .noVoice: return t("声が聞こえません", "Can't hear you")
        }
    }

    /// 数字だけが違うなら同じ種類（バーの幅が変わらない）
    func isSameKind(as other: RecordingNotice) -> Bool {
        switch (self, other) {
        case (.none, .none), (.elapsed, .elapsed), (.remaining, .remaining), (.noVoice, .noVoice): return true
        default: return false
        }
    }

    /// バーに次に出す知らせ。holding の間は、幅が変わる切り替えを見送る（押そうとしたボタンを動かさない）
    func next(_ new: RecordingNotice, holding: Bool) -> RecordingNotice {
        holding && !isSameKind(as: new) ? self : new
    }
}

/// 声の大きさ（AudioRecorder.onLevel の 0〜1。約 -50 dB が 0、1 増えると 45 dB 大きい）から、声が入っているかを決める。
/// 小さな声の人に「声が聞こえません」を出さないよう、話し始めたら境目を下げる。ただし、まわりの雑音より大きい所までにする
struct VoicePresence {
    /// これだけ声がなければ知らせる
    static let missingAfter: TimeInterval = 3
    /// これより大きければ声とみなす（約 -46 dB）。静かな部屋の雑音より大きく、ささやき声より小さい
    static let quietLevel: Float = 0.08
    /// 声より 16.5 dB 小さい音（LocalModelSession.isQuiet の 15% と同じ）
    static let quietDrop: Float = 0.366
    /// マイクが無音に近い音しか拾っていない
    static let floor: Float = 0.02
    /// 境目を下げるのに必要な、大きい音の長さ。物音や、開始の音の回り込み（0.4 秒弱）より長い
    static let speechLength: TimeInterval = 0.5
    /// 小さい音の間に、大きい音の長さが 37% まで減る秒数。語を区切って話しても長さがたまり、離れた物音はたまらない
    static let speechDecay: TimeInterval = 2
    /// まわりの雑音とみなす、いちばん小さい音を探す長さ。話していても、語の間でこの大きさまで下がる
    static let noiseWindow: TimeInterval = 3
    /// 雑音の揺れより大きい差（約 1.8 dB）
    static let noiseMargin: Float = 0.04

    /// 大きい音がたまったときの、その間の平均の大きさ。まだ話していなければ nil
    private var loudness: Float?
    private var lastVoice: TimeInterval = 0
    private var lastHeard: TimeInterval?
    /// ここまでの大きい音の、長さと、大きさと長さの積の和。小さい音の間は、どちらも同じ割合で減らす
    private var loud: (length: TimeInterval, sum: Float) = (0, 0)
    /// 0.03 秒でならした大きさ。10 ミリ秒ごとの大きさは、同じ雑音でも 1 dB 以上揺れる。長くならすと、語の間の切れ目が埋もれる
    private var smoothed: Float = 0
    /// 0.5 秒ごとの、smoothed のいちばん小さい値
    private var lows: [(slot: Int, level: Float)] = []

    var threshold: Float {
        guard let loudness else { return Self.quietLevel }
        let noise = lows.map(\.level).min() ?? 0
        return min(Self.quietLevel, max(Self.floor, loudness - Self.quietDrop, noise + Self.noiseMargin))
    }

    mutating func hear(_ level: Float, at time: TimeInterval) {
        let step = min(0.1, max(0, time - (lastHeard ?? time)))
        smoothed = lastHeard == nil ? level : smoothed + (level - smoothed) * Float(1 - exp(-step / 0.03))
        lastHeard = time

        let slot = Int(time / 0.5)
        lows.removeAll { Double(slot - $0.slot) * 0.5 >= Self.noiseWindow }
        if lows.last?.slot == slot {
            lows[lows.count - 1].level = min(lows[lows.count - 1].level, smoothed)
        } else {
            lows.append((slot, smoothed))
        }

        if level >= Self.quietLevel {
            loud = (loud.length + step, loud.sum + level * Float(step))
            if loud.length >= Self.speechLength { loudness = max(loudness ?? 0, loud.sum / Float(loud.length)) }
        } else {
            let kept = exp(-step / Self.speechDecay)
            loud = (loud.length * kept, loud.sum * Float(kept))
        }
        if level >= Self.quietLevel || (loudness != nil && smoothed >= threshold) { lastVoice = max(lastVoice, time) }
    }

    /// 書き起こしに字が増えた。大きさでは分からないほど小さな声でも、聞き取れている
    mutating func recognized(at time: TimeInterval) {
        lastVoice = max(lastVoice, time)
    }

    func isMissing(at time: TimeInterval) -> Bool { time - lastVoice >= Self.missingAfter }
}

/// 今の声の大きさ（0〜1）。1 秒に何十回も変わるので画面には変化を知らせず、線を描くときに読む
@MainActor
final class VoiceLevel {
    var value: Float = 0
}
