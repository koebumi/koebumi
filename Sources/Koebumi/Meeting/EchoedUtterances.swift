import Foundation

/// 「自分」の発言のうち、スピーカーから出た相手の声を書き起こしただけのものを、文を比べて見つける。
/// 音から除く処理（MeetingEchoReducer）が追いつかなかったとき（録音の始め、響き方が急に変わったところなど）の備え。
enum EchoedUtterances {
    /// 比べる文の、読み（ローマ字）の長さの下限。「はい」「そうですね」のような短い返事は、相手と同時に言うことがあるので捨てない
    static let shortest = 12
    /// 読みがこの割合より多く一致したら、相手の声とみなす
    static let similar = 0.7
    /// 書き起こしの時刻のずれを見込む幅（秒）
    static let slack: TimeInterval = 1

    /// mine のうち、捨てる発言の番号（Utterance.id）。
    /// 相手が同じ時刻に話していて、読みがその一部とほぼ同じ発言だけを捨てる。相手の言葉を後から繰り返した発言は、時刻が重ならないので残る。
    /// 自分の言葉が混ざった発言も残す
    static func find(mine: [Utterance], others: [Utterance]) -> Set<Int> {
        var echoed: Set<Int> = []
        let others = others.sorted { $0.start < $1.start }
        for utterance in mine {
            let near = others.filter { $0.start < utterance.end + slack && $0.end > utterance.start - slack }
            guard !near.isEmpty else { continue }
            let spoken = near.reduce(0) { $0 + max(0, min($1.end + slack / 2, utterance.end) - max($1.start - slack / 2, utterance.start)) }
            guard spoken >= (utterance.end - utterance.start) * 0.8 else { continue }
            let text = reading(utterance.text)
            guard text.count >= shortest else { continue }
            if similarity(text, in: reading(near.map(\.text).joined(separator: "。"))) >= similar { echoed.insert(utterance.id) }
        }
        return echoed
    }

    /// text が、whole のどこかとどれだけ同じか（0〜1）。誤りの数が最も少なくなる範囲と比べる
    static func similarity(_ text: [Character], in whole: [Character]) -> Double {
        guard !text.isEmpty else { return 0 }
        var row = [Int](repeating: 0, count: whole.count + 1)
        for (i, a) in text.enumerated() {
            var diagonal = row[0]
            row[0] = i + 1
            for (j, b) in whole.enumerated() {
                let above = row[j + 1]
                row[j + 1] = min(above + 1, row[j] + 1, diagonal + (a == b ? 0 : 1))
                diagonal = above
            }
        }
        return 1 - Double(row.min()!) / Double(text.count)
    }

    /// 読み（ローマ字）。同じ音でも、書き起こすたびに漢字とかなの使い方が変わるため
    static func reading(_ s: String) -> [Character] {
        Array(ScreenNameFixer.tokens(s.precomposedStringWithCompatibilityMapping).map { $0.reading.isEmpty ? $0.surface : $0.reading }
            .joined().lowercased().filter { $0.isLetter || $0.isNumber })
    }
}
