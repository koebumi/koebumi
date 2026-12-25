import Combine
import Foundation

/// 話している途中の文（仮の文）のうち、画面に出しているもの。1 秒に何度も変わるので、確定した発言（MeetingDocument）とは分けて持つ。
/// ファイル・ログ・議事録には入れない
@MainActor
final class MeetingDrafts: ObservableObject {
    /// 1 行の文。文だけが変わったときは、その行だけを描き直す
    @MainActor
    final class Line: ObservableObject {
        @Published fileprivate(set) var text: String
        init(_ text: String) { self.text = text }
    }

    struct Row: Identifiable, Equatable {
        let id: Int
        let speaker: Utterance.Speaker
        /// 声の始まり（会議の始まりからの秒数）
        let start: TimeInterval
        let line: Line

        static func == (a: Row, b: Row) -> Bool { a.id == b.id && a.start == b.start && a.speaker == b.speaker }
    }

    /// 仮の文を使う所（CLI や、質問に答える部品）への知らせ。画面は rows を使う
    enum Event: Equatable {
        /// ある話し手の、今の仮の文の全体。話した順。同じ行は、書き直されても id が変わらない。
        /// text は表記と辞書の語をそろえた文、words は認識したままの語と時刻（時刻を返さないエンジンでは空）
        case drafts(Utterance.Speaker, [DraftSpan])
        /// 確定の側が until 秒まで済ませた。final は確定の文とその範囲で、声がなかったところなら nil。
        /// 消える仮の文があれば、この後に drafts が届く
        case advanced(Utterance.Speaker, until: TimeInterval, final: TranscribedSection?)
        /// 録音を止めて、全部消えた。その会議の知らせは、もう届かない
        case cleared
    }

    /// 話した順。行が増えるか減るか、始まりの時刻が変わったときだけ変わる
    @Published private(set) var rows: [Row] = []
    /// 何か所でも受け取れる。rows を変えた後に送る
    let events = PassthroughSubject<Event, Never>()
    /// 話し手ごとの、今の仮の文。途中から受け取り始めた所は、ここから読む
    private(set) var spans: [Utterance.Speaker: [DraftSpan]] = [:]

    /// 仮の文を必要としている所。なければ認識しない（電池を使わない）
    private var places: Set<AnyHashable> = []
    var isNeeded: Bool { !places.isEmpty }

    /// place は、所ごとに決まった値。同じ所が 2 回伝えても、1 つと数える。会議が変わっても残る
    func setNeeded(_ isNeeded: Bool, by place: AnyHashable) {
        if isNeeded { places.insert(place) } else { places.remove(place) }
    }

    /// ある話し手の仮の文を、まるごと入れ替える
    func show(_ spans: [DraftSpan], for speaker: Utterance.Speaker) {
        let spans = spans.filter { !$0.text.isEmpty }
        let old = Dictionary(uniqueKeysWithValues: rows.filter { $0.speaker == speaker }.map { ($0.id, $0.line) })
        var new = rows.filter { $0.speaker != speaker }
        for span in spans {
            let line = old[span.id] ?? Line("")
            let row = Row(id: span.id, speaker: speaker, start: span.start, line: line)
            if line.text != span.text { line.text = span.text }
            // 同じ時刻なら、前からある行を先にする
            new.insert(row, at: new.lastIndex { $0.start <= span.start }.map { $0 + 1 } ?? 0)
        }
        if new != rows { rows = new }
        guard spans != self.spans[speaker] ?? [] else { return }
        self.spans[speaker] = spans
        events.send(.drafts(speaker, spans))
    }

    /// 確定の側が進んだ。仮の文を作れないときも届く
    func advance(_ speaker: Utterance.Speaker, until position: TimeInterval, _ final: TranscribedSection?) {
        events.send(.advanced(speaker, until: position, final: final))
    }

    /// 録音を止めた
    func clear() {
        spans = [:]
        if !rows.isEmpty { rows = [] }
        events.send(.cleared)
    }
}

/// 仮の文の 1 まとまり
struct DraftSpan: Identifiable, Equatable {
    let id: Int
    /// 声の範囲（会議の始まりからの秒数）
    var start: TimeInterval
    var end: TimeInterval
    var text: String
    /// 語ごとの時刻。空なら、時刻を返さないエンジンの結果
    var words: [TimedText] = []

    var middle: TimeInterval { (start + end) / 2 }
}

/// 1 人分の仮の文。確定の文が届いたら、重なった分を消す。装置も認識も持たないので、テストで確かめられる
struct DraftList: Equatable {
    /// 確定した位置と、仮の文の端の時刻が、これだけずれていても同じところとみなす（秒）。声の見分け方が、確定の側と少し違う
    static let slack: TimeInterval = 0.3
    /// 持っておく字の数の上限。確定の文が届かないまま話し続けたら、古い分から捨てる。1 分に約 300 字なので、約 10 分に当たる
    static let maxLetters = 3000

    /// 話した順
    private(set) var spans: [DraftSpan] = []

    enum Confirmed: Equatable {
        case whole
        /// 確定した位置の後ろに、まだ確定していない続きがある仮の文。text は、残した文。
        /// どこで切ればよいか分からなければ nil で、文は変えていない（次の認識で書き直すまで、少し長く残す）
        case split(id: Int, text: String?)
    }

    mutating func set(_ span: DraftSpan) {
        if let i = spans.firstIndex(where: { $0.id == span.id }) { spans[i] = span } else { spans.append(span) }
        trim()
    }

    mutating func set(_ all: [DraftSpan]) {
        spans = all
        trim()
    }

    mutating func remove(_ id: Int) { spans.removeAll { $0.id == id } }

    private mutating func trim() { spans.removeFirst(Self.excess(spans.map(\.text.count))) }

    /// 上限に収めるために、古いほうから捨てる行の数。最後の 1 行は残す
    static func excess(_ letters: [Int]) -> Int {
        var total = letters.reduce(0, +), count = 0
        while total > maxLetters, count < letters.count - 1 {
            total -= letters[count]
            count += 1
        }
        return count
    }

    /// position 秒までの書き起こしが済んだ。text は確定の文で、声ではなかったと分かったときは nil。
    /// 重なった仮の文を消し、まだ確定していない続きだけを残す
    @discardableResult
    mutating func confirm(until position: TimeInterval, text: String?) -> Confirmed {
        var covered = "", kept: [DraftSpan] = [], result = Confirmed.whole
        for var span in spans {
            if span.end <= position + Self.slack, span.start < position - Self.slack || span.middle < position {
                covered += span.text
            } else if span.start >= position - Self.slack {
                kept.append(span)
            } else if !span.words.isEmpty {
                // 語の途中では切らない
                span.words.removeAll { ($0.start + $0.end) / 2 < position }
                guard let first = span.words.first else { continue }
                span.start = max(first.start, position)
                span.text = span.words.map(\.text).joined().trimmingCharacters(in: .whitespaces)
                kept.append(span)
                result = .split(id: span.id, text: span.text)
            } else {
                var rest: String?
                if let text {
                    rest = DraftText.remainder(of: covered + span.text, after: text).map { String($0.suffix(span.text.count)) }
                }
                span.start = position
                if let rest { span.text = rest }
                // 残りが空なら、続きはまだ認識していない
                if rest != "" { kept.append(span) }
                result = .split(id: span.id, text: rest)
            }
        }
        spans = kept
        return result
    }
}

/// 同じ音声を 2 回認識した文どうしを、字で合わせる
enum DraftText {
    private struct Letters {
        var values: [Character] = []
        /// 元の文での位置
        var places: [String.Index] = []

        init(_ text: String) {
            for i in text.indices where text[i].isLetter || text[i].isNumber {
                values.append(contentsOf: text[i].lowercased().prefix(1))
                places.append(i)
            }
        }
    }

    /// 文の違いが、字の数のこの割合までなら、同じ音声の文とみなす
    private static let tolerance = 0.45

    /// text の先頭のうち、head と同じところを話した部分を除いた続き。head と合わなければ nil。
    /// 字の違い（漢字とかな、聞き間違い）があっても、違いがいちばん少なくなるところで切る。
    /// keepsMarks が false なら、続きの前の句読点も除く
    static func remainder(of text: String, after head: String, keepsMarks: Bool = false) -> String? {
        let a = Letters(head), b = Letters(text)
        guard !a.values.isEmpty else { return text }
        guard let count = match(a.values, startOf: b.values) else { return nil }
        let rest = text[text.index(after: b.places[count - 1])...]
        if keepsMarks { return String(rest) }
        // 続きの始まりのかっこは残す
        guard let next = rest.firstIndex(where: { $0.isLetter || $0.isNumber || "「『（(\"“".contains($0) }), count < b.places.count else { return "" }
        return String(rest[next...])
    }

    /// head の終わりが、text の何字目まで来ているか。head の始まりは、text より前の話でもよい。合うところがなければ nil
    static func reach(of head: String, in text: String) -> Int? {
        let a = Letters(head).values, b = Letters(text).values
        guard !a.isEmpty, !b.isEmpty else { return nil }
        let column = differences(a, b, skipsHead: true)
        // 違い 1 字は、合った 2.2 字で埋め合わせる（tolerance と同じ割合）。残りが 2 字に満たなければ、「〜きます」などが偶然合っただけかもしれない。
        // 別々の文 12,037 組で取り違えたのは 2 組（下限がなければ 58 組）。下限を 4 字にすると、本物の続きも見逃した
        func score(_ j: Int) -> Double { Double(j) - Double(column[j]) / tolerance }
        let best = (1...b.count).max { score($0) < score($1) }!
        return score(best) >= 2 ? best : nil
    }

    /// head と、text の先頭の 0 字から全部までとの、違う字の数。skipsHead なら、head の始まりの余りは数えない
    private static func differences(_ head: [Character], _ text: [Character], skipsHead: Bool = false) -> [Int] {
        var column = Array(0...text.count)
        for (i, c) in head.enumerated() {
            var diagonal = column[0]
            column[0] = skipsHead ? 0 : i + 1
            for j in 1...text.count {
                let cost = min(diagonal + (text[j - 1] == c ? 0 : 1), column[j] + 1, column[j - 1] + 1)
                diagonal = column[j]
                column[j] = cost
            }
        }
        return column
    }

    /// head 全体と最もよく合う、text の先頭の長さ
    private static func match(_ head: [Character], startOf text: [Character]) -> Int? {
        if text.starts(with: head) { return head.count }
        guard !text.isEmpty else { return nil }
        let column = differences(head, text)
        // 違いが 1 字多いところまでなら、最後の字が合うほうを選び、同じなら長いほうを選ぶ。
        // 「私が」と「わたしが」を合わせると違いは 3 字で、「私が」がなかったことにする（2 字）より多い。後者を選ぶと、同じ言葉が 2 回出る
        var best = 0, least = Int.max
        for j in 0...text.count {
            let cost = column[j] * 2 + (j > 0 && text[j - 1] == head[head.count - 1] ? 0 : 2)
            if cost <= least { (best, least) = (j, cost) }
        }
        return best > 0 && Double(column[best]) <= tolerance * Double(head.count) ? best : nil
    }

    /// a と b の始まりで、同じ字が続く数（句読点は数えない）
    static func common(_ a: String, _ b: String) -> Int {
        zip(Letters(a).values, Letters(b).values).prefix { $0 == $1 }.count
    }

    static func letterCount(_ text: String) -> Int { Letters(text).values.count }

    /// 先頭の count 字まで（その後の句読点は含めない）と、残り
    static func split(_ text: String, after count: Int) -> (head: String, rest: String) {
        guard count > 0 else { return ("", text) }
        let places = Letters(text).places
        guard count <= places.count else { return (text, "") }
        let end = text.index(after: places[count - 1])
        return (String(text[..<end]), String(text[end...]))
    }
}

/// 認識し直すたびに届く文を、読んでいる字がちらつかないようにして出す。
/// - 続けて 2 回同じだった先頭の部分は、その後の認識で変わっても変えない（確定の文が届いたときに直る）
/// - 句読点だけの違いでは、出している文を変えない
struct DraftStabilizer: Equatable {
    /// 出している文
    private(set) var text = ""
    /// もう変えない字の数
    private(set) var fixed = 0

    init(_ text: String = "") { self.text = text }

    mutating func receive(_ new: String) {
        let (head, shown) = DraftText.split(text, after: fixed)
        guard let rest = DraftText.remainder(of: new, after: head, keepsMarks: true) else {
            // まったく違う文になった。前の文が聞き間違いだった
            self = DraftStabilizer(new)
            return
        }
        let same = DraftText.common(shown, rest)
        if same == DraftText.letterCount(rest), same == DraftText.letterCount(shown) {
            fixed += same
            return
        }
        // 同じ字のところは、出している句読点のままにする
        text = head + DraftText.split(shown, after: same).head + DraftText.split(rest, after: same).rest
        fixed += same
    }
}
