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
