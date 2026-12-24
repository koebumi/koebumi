import Foundation

/// AI が書いた議事録を、書き起こしとメモに照らして確かめる。
/// 正しい行や担当・期限が黙って消えるのが、いちばん悪い。迷ったら残し、メモは足す
struct MinutesCheck {
    /// 根拠の番号もメモの番号もない行の扱い
    enum Unsupported: String, CaseIterable, Sendable {
        case drop, keep

        /// 普段の扱い。残した行は sources が空で fromNotes も false なので、画面で根拠がないと分かる。ここだけを変えれば、アプリと評価の両方が変わる
        static let standard = keep
    }

    /// 確かめて直したこと。評価で数える
    struct Report: Codable, Equatable, Sendable {
        /// 書いた根拠の番号の数と、そのうち、ない番号だった数
        var sources = 0
        var invalidSources = 0
        /// 根拠がなかった行（扱いにかかわらず、ここに残す）
        var unsupported: [String] = []
        /// AI が書き落としたので、そのまま足したメモ
        var addedNotes: [String] = []
    }

    let prompt: MinutesPrompt
    let policy: Unsupported

    private let ids: Set<Int>
    private let order: [Int: Int]
    /// 発言ごとに比べる形にしたもの（話した順）と、メモ
    private let remarks: [String]
    private let spoken: String
    /// 書かれたままの文と、英単語の列。normalize した文では空白と句読点が消え、語の切れ目が分からない（time の中の Tim）
    private let raw: String
    private let latin: String
    private let phrases: [[MinutesDue.Phrase]]
    private let notePhrases: [MinutesDue.Phrase]
    private let allPhrases: [MinutesDue.Phrase]
    /// 期限を比べる形にした、会議とメモのすべての文と、英単語
    private let dates: String
    private let words: Set<String>
    private let notes: [MinutesText]
    private let speakers: Set<String>
    /// 辞書の語（normalize した形）と、聞き取られた形
    private let heard: [String: [String]]

    /// 期限は、何回かのやり取りで決まる（「来週の水曜は？」「金曜で」）。根拠の発言の前後をここまで見る
    private static let nearby = 5

    init(_ prompt: MinutesPrompt, policy: Unsupported = .standard) {
        self.prompt = prompt
        self.policy = policy
        let utterances = prompt.input.utterances
        ids = Set(utterances.map(\.id))
        order = Dictionary(utterances.enumerated().map { ($0.element.id, $0.offset) }, uniquingKeysWith: { a, _ in a })
        // 全部をつなげてから数字をそろえると、前の発言の終わりと次の発言の頭の数字がくっつく
        remarks = utterances.map { MinutesText.normalize($0.text) }
        let written = prompt.input.notes.split(whereSeparator: \.isNewline).map(String.init)
        spoken = (remarks + written.map(MinutesText.normalize)).joined(separator: "\n")
        raw = (utterances.map(\.text) + written).joined(separator: "\n").precomposedStringWithCompatibilityMapping.lowercased()
        latin = MinutesText.latinWords(raw)
        let remarkDates = utterances.map { MinutesDue($0.text) }, noteDates = written.map { MinutesDue($0) }
        phrases = remarkDates.map(\.phrases)
        notePhrases = noteDates.flatMap(\.phrases)
        allPhrases = phrases.flatMap { $0 } + notePhrases
        dates = (remarkDates + noteDates).map(\.text).joined(separator: "\n")
        words = Set((remarkDates + noteDates).flatMap(\.words).flatMap { [$0, MinutesText.stem($0)] })
        heard = Dictionary(prompt.input.dictionary.map { (MinutesText.normalize($0.term), $0.heard) }, uniquingKeysWith: +)
        notes = prompt.noteLines.map(MinutesText.init)
        speakers = Set(utterances.compactMap { prompt.label($0.speaker) })
    }

    /// 途中のまとめ。渡していない番号だけを捨てる（次の段階が番号を引き継ぐので、ここで間違いを増やさない）
    func partial(_ draft: MinutesDraft, given: Set<Int>? = nil, report: inout Report) -> MinutesDraft {
        var draft = draft
        func clean(_ lines: [MinutesDraft.Line]) -> [MinutesDraft.Line] {
            lines.map { line in
                var line = line
                line.sources = sources(line.sources, given: given ?? ids, report: &report)
                return line
            }
        }
        draft.summary = clean(draft.summary)
        draft.decisions = clean(draft.decisions)
        draft.actions = clean(draft.actions)
        draft.openQuestions = clean(draft.openQuestions)
        draft.topics = draft.topics.map { .init(heading: $0.heading, points: clean($0.points)) }
        return draft
    }

    /// 確かめている行と、比べるための形
    private struct Checked {
        var line: MinutesDraft.Line
        /// 担当と期限も入れて比べる。メモの「資料は田中さんが来週まで」は、3 つの欄に分かれる
        var text: MinutesText
        let key: String
        var fromNotes: Bool
        var isOwnerUnconfirmed = false
        var isDueUnconfirmed = false
    }

    func minutes(_ draft: MinutesDraft, engine: String) -> (minutes: Minutes, report: Report) {
        var report = Report()
        /// 残す行だけを返す。同じ文の行は 1 つにし、根拠を合わせる
        func check(_ lines: [MinutesDraft.Line]) -> [Checked] {
            var out: [Checked] = []
            for var line in lines {
                line.sources = sources(line.sources, given: ids, report: &report)
                line.notes = line.notes.filter { notes.indices.contains($0 - 1) }
                line = tidy(line)
                guard !line.text.isEmpty, !Self.saysNothing(line.text) else { continue }
                let owner = line.owner.flatMap(owner), due = line.due.flatMap { due($0, sources: line.sources) }
                (line.owner, line.due) = (owner?.text, due?.text)
                let text = MinutesText([line.text, line.owner, line.due].compactMap { $0 }.joined(separator: "、"))
                let fromNotes = comesFromNotes(text, claimed: line.notes)
                if line.sources.isEmpty, !fromNotes {
                    report.unsupported.append(line.text)
                    if policy == .drop { continue }
                }
                let key = MinutesText.key(line.text)
                if let i = out.firstIndex(where: { $0.key == key && Self.agree($0.line, line) }) {
                    out[i].line.sources = sorted(out[i].line.sources + line.sources)
                    out[i].line.notes += line.notes
                    // どちらかの行で確かめられていれば、確かめたとみなす
                    if let owner {
                        out[i].isOwnerUnconfirmed = !owner.isConfirmed && (out[i].line.owner == nil || out[i].isOwnerUnconfirmed)
                        out[i].line.owner = out[i].line.owner ?? owner.text
                    }
                    if let due {
                        out[i].isDueUnconfirmed = !due.isConfirmed && (out[i].line.due == nil || out[i].isDueUnconfirmed)
                        out[i].line.due = out[i].line.due ?? due.text
                    }
                    out[i].fromNotes = out[i].fromNotes || fromNotes
                    out[i].text = MinutesText([out[i].line.text, out[i].line.owner, out[i].line.due].compactMap { $0 }.joined(separator: "、"))
                } else {
                    out.append(Checked(line: line, text: text, key: key, fromNotes: fromNotes, isOwnerUnconfirmed: owner?.isConfirmed == false, isDueUnconfirmed: due?.isConfirmed == false))
                }
            }
            return out
        }
        let summary = check(draft.summary), decisions = check(draft.decisions), actions = check(draft.actions), open = check(draft.openQuestions)
        let checked = draft.topics.map { (heading: Self.tidy($0.heading), points: check($0.points)) }.filter { !$0.points.isEmpty }

        func plain(_ lines: [Checked]) -> [Minutes.Line] { lines.map { .init(text: $0.line.text, sources: $0.line.sources, fromNotes: $0.fromNotes) } }
        var topics = checked.map { Minutes.Topic(heading: $0.heading, points: plain($0.points)) }

        // メモは必ず議事録に入れる。番号が書いてあっても、内容が入っていなければ、そのまま足す
        let all = summary + decisions + actions + open + checked.flatMap(\.points)
        let missing = notes.indices.filter { i in !all.contains { $0.text.covers(notes[i], claimed: $0.line.notes.contains(i + 1)) } }.map { prompt.noteLines[$0] }
        if !missing.isEmpty {
            report.addedNotes = missing
            topics.append(.init(heading: prompt.foreignLanguage == nil ? "自分のメモ" : "My notes", points: missing.map { .init(text: $0, fromNotes: true) }))
        }
        let minutes = Minutes(
            title: Self.tidy(draft.title), summary: plain(summary), decisions: plain(decisions),
            actions: actions.map {
                .init(task: $0.line.text, owner: $0.line.owner, due: $0.line.due, sources: $0.line.sources, fromNotes: $0.fromNotes, isOwnerUnconfirmed: $0.isOwnerUnconfirmed, isDueUnconfirmed: $0.isDueUnconfirmed)
            },
            openQuestions: plain(open), topics: topics, engine: engine)
        return (minutes, report)
    }

    /// 片方の担当と期限が、もう片方にすべて書いてあるか。同じ作業を 2 人が受け持つことがあるので、違えば別の行のまま残す。
    /// 担当だけの行と期限だけの行もつながない。誰も言っていない約束になる
    private static func agree(_ a: MinutesDraft.Line, _ b: MinutesDraft.Line) -> Bool {
        func isSame(_ a: String?, _ b: String?) -> Bool {
            guard let a, let b else { return a == nil }
            let roles = [a, b].compactMap { $0.firstMatch(of: roles)?.output }
            return MinutesText.normalize(withoutTitle(a)) == MinutesText.normalize(withoutTitle(b)) && Set(roles).count < 2
        }
        func isInside(_ a: MinutesDraft.Line, _ b: MinutesDraft.Line) -> Bool { isSame(a.owner, b.owner) && isSame(a.due, b.due) }
        return isInside(a, b) || isInside(b, a)
    }

    // MARK: - 根拠

    private func sources(_ numbers: [Int], given: Set<Int>, report: inout Report) -> [Int] {
        report.sources += numbers.count
        report.invalidSources += numbers.count { !given.contains($0) }
        return sorted(numbers.filter { given.contains($0) && ids.contains($0) })
    }

    /// 重なりを除き、話した順に並べる
    private func sorted(_ numbers: [Int]) -> [Int] { Set(numbers).sorted { order[$0, default: 0] < order[$1, default: 0] } }

    /// メモをもとにした行か。番号が書いてあれば言い換えも認め、書き忘れた行は、メモか、その一部を写したものだけを認める
    private func comesFromNotes(_ text: MinutesText, claimed: [Int]) -> Bool {
        notes.enumerated().contains { i, note in
            claimed.contains(i + 1) ? text.covers(note, claimed: true) || note.covers(text, claimed: true) || text.isTaken(from: note)
                : text.covers(note) || text.isTaken(from: note)
        }
    }

    // MARK: - 担当と期限

    /// 担当か期限の文と、会議かメモの文で確かめられたか
    typealias Found = (text: String, isConfirmed: Bool)

    private static let honorifics = #/(?:さん|さま|様|くん|君|ちゃん|氏)$/#
    private static let roles = #/(?:先生|部長|課長|係長|室長|社長|専務|常務|主任|店長|リーダー|マネージャー)$/#

    private static func withoutTitle(_ name: String) -> String { name.replacing(honorifics, with: "").replacing(roles, with: "") }

    /// 確かめられない担当も残す。gpt-6-luna の 12 回分で、捨てた担当と期限は 2 つで、2 つとも正しかった。
    /// 外すのは、会議にない部署や役職だけ（田中部長 → 田中）
    func owner(_ written: String) -> Found? {
        let name = Self.tidy(written)
        guard !Self.isUndecided(name) else { return nil }
        if isKnown(name) { return (name, true) }
        let inside = name.matches(of: #/[（(]([^（）()]*)[）)]/#).map { String($0.output.1) }
        let outside = name.replacing(#/[（(][^（）()]*[）)]/#, with: "").trimmingCharacters(in: .whitespaces)
        let unknown = inside.filter { !isKnown($0) }
        if !inside.isEmpty, unknown.isEmpty, isKnown(outside) { return (name, true) }
        // 一部の人だけを残すと、ほかの人の名前が黙って消える
        guard unknown.allSatisfy({ Self.withoutTitle($0) == $0 }) else { return (name, false) }
        let parts = outside.split(separator: #/[、,，・\/／&＆]|\s+and\s+/#.ignoresCase()).map { part -> [String] in
            var seen: [String: [String]] = [:]
            return known(part.trimmingCharacters(in: .whitespaces), seen: &seen)
        }
        return parts.isEmpty || parts.contains([]) ? (name, false) : (parts.joined().joined(separator: "、"), true)
    }

    /// 会議に出てくる名前にする。「と」は名前にも入る（いとう、はしもと）ので、分けた両側が知っている名前のときだけ区切りとみなす。
    /// 調べた結果を seen に残す。残さないと、「と」が続く文で、分け方の数だけ（2 の「と」の数乗）調べることになる
    private func known(_ name: String, seen: inout [String: [String]]) -> [String] {
        if let found = seen[name] { return found }
        let found = search(name, seen: &seen)
        seen[name] = found
        return found
    }

    /// これより「と」が多ければ、名前の並びではないので分けない
    private static let mostJoiners = 20

    private func search(_ name: String, seen: inout [String: [String]]) -> [String] {
        guard !name.isEmpty else { return [] }
        if isKnown(name) { return [name] }
        let joiners = name.indices.filter { name[$0] == "と" }
        for i in joiners where joiners.count <= Self.mostJoiners {
            let left = String(name[..<i]).trimmingCharacters(in: .whitespaces), right = String(name[name.index(after: i)...]).trimmingCharacters(in: .whitespaces)
            guard isLongEnough(left), isLongEnough(right) else { continue }
            let a = known(left, seen: &seen)
            guard !a.isEmpty else { continue }
            let b = known(right, seen: &seen)
            if !b.isEmpty { return a + b }
        }
        // 営業の田中さん → 田中さん、田中部長 → 田中。「相手側の担当者」の担当者は、名前ではない
        if let i = name.lastIndex(of: "の"), case let rest = String(name[name.index(after: i)...]), isLongEnough(rest), !["担当者", "担当", "方", "人", "皆さん", "みなさん"].contains(rest), isKnown(rest) { return [rest] }
        let bare = Self.withoutTitle(name)
        return bare != name && isKnown(bare) ? [bare] : []
    }

    /// 1 文字の名前は漢字だけ（林、森）。かな 1 文字は、どの会議の文にも出てくる
    private func isLongEnough(_ name: String) -> Bool {
        let bare = Self.withoutTitle(name)
        return bare.count > 1 || bare.first.map(MinutesText.isHan) == true
    }

    private func isKnown(_ name: String) -> Bool {
        // 「自分」「相手」は、話者として書き起こしに付いているときだけ使える
        if ["自分", "相手", "Me", "Them"].contains(name) { return speakers.contains(name) }
        // 役職まで会議に出てくるときは、そのまま使う
        if isSaid(name) { return true }
        // 辞書で直した名前は、聞き取られた形で出てくる
        return heard[MinutesText.normalize(name.replacing(Self.honorifics, with: ""))]?.contains { MinutesText.normalize($0).count > 1 && isSaid($0) } == true
    }

    private func isSaid(_ name: String) -> Bool {
        let bare = name.replacing(Self.honorifics, with: "").trimmingCharacters(in: .whitespaces)
        if !bare.contains(where: { $0.isLetter && $0.unicodeScalars.first!.value >= 0x2E80 }), bare.contains(where: \.isLetter) {
            let words = MinutesText.latinWords(bare).split(whereSeparator: \.isWhitespace).drop { ["the", "mr", "ms", "mrs", "dr"].contains($0) }
            return !words.isEmpty && latin.contains(" \(words.joined(separator: " ")) ")
        }
        let person = Self.withoutTitle(name)
        if person.count == 1, let first = person.first {
            // 林さんは、小林さんではない。句読点の残っている文で、すぐ前の字を見る
            guard MinutesText.isHan(first) else { return false }
            let endings = bare == person ? ["さん", "さま", "様", "くん", "君", "ちゃん", "氏", "部長", "課長", "社長", "です"].map { person + $0 } : [bare]
            return endings.contains { ending in raw.ranges(of: ending).contains { $0.lowerBound == raw.startIndex || !MinutesText.isHan(raw[raw.index(before: $0.lowerBound)]) } }
        }
        let normal = MinutesText.normalize(bare)
        return normal.count > 1 && MinutesText.contains(spoken, normal)
    }

    /// 会議で言っていない期限にも印を付けて残す。言い方の違い（来週金曜・来週の金曜、17時・午後5時）は、同じとみなす
    func due(_ written: String, sources: [Int] = []) -> Found? {
        let text = Self.tidy(written)
        guard !Self.isUndecided(text) else { return nil }
        let places = sources.compactMap { order[$0] }
        let near = places.isEmpty ? allPhrases
            : Set(places.flatMap { max(0, $0 - Self.nearby)...min(phrases.count - 1, $0 + Self.nearby) }).flatMap { phrases[$0] } + notePhrases
        func isSpoken(_ text: String) -> Bool {
            if MinutesDue(text, isDue: true).isSpoken(near: near, all: allPhrases, said: dates, words: words) { return true }
            // 英語の決まった言い方（the third）が、そのまま出てくる。1 語だけでは、may や march のように別の意味のことがある
            let latin = MinutesText.latinWords(text)
            return latin.contains(where: \.isLetter) && !latin.contains("\n") && latin.split(separator: " ").count > 1 && !text.contains { $0.isLetter && !$0.isASCII } && self.latin.contains(latin)
        }
        if isSpoken(text) { return (text, true) }
        // AI が足した日付（今週の金曜（1/12））だけを外す
        let bare = text.replacing(#/\s*[（(][^（）()]*[）)]/#, with: "").trimmingCharacters(in: .whitespaces)
        return bare != text && isSpoken(bare) ? (bare, true) : (text, false)
    }

    // MARK: - 文

    private static func isUndecided(_ text: String) -> Bool {
        text.isEmpty || text.wholeMatch(of: #/[（(]?(?:未定|未確定|不明|なし|無し|特になし|担当なし|期限なし|担当者|担当者不明|話者不明|決まっていない|未記入|none|null|n\/a|unknown|tb[dac]|undecided|unassigned|unspecified|not (?:yet )?(?:specified|decided|stated|set|mentioned|assigned)|no (?:due date|deadline|owner)|-+|ー|—)[)）]?/#.ignoresCase()) != nil
    }

    /// 空の配列の代わりに書かれた「特になし」「決まったことはありません」。「追加の費用はなし」のように、何がないかを決めた行は残す
    static func saysNothing(_ text: String) -> Bool {
        let text = text.trimmingCharacters(in: CharacterSet(charactersIn: "。. "))
        guard text.count <= 40 else { return false }
        return isUndecided(text)
            || text.wholeMatch(of: #/(?:特に)?(?:(?:決まった|決定した|合意した|決まらなかった|持ち帰った|やる|該当する)?(?:こと|もの|項目)|決定事項|決定|合意事項|未決事項|未決定事項|やること|アクション(?:アイテム)?|持ち帰り(?:事項)?|該当(?:事項)?|記載事項)?(?:は|が|も)?(?:特に)?(?:なし|無し|ない|なかった|ありません(?:でした)?|ございません(?:でした)?)(?:です|でした)?/#) != nil
            || text.wholeMatch(of: #/(?:no (?:decisions?|actions?|action items?|open questions?|tasks?)(?: (?:was|were|have been))?(?: (?:made|recorded|identified|assigned|discussed|reached))?|nothing(?: (?:was|to))?(?: (?:decided|report|discussed))?|not applicable)/#.ignoresCase()) != nil
    }

    /// 行の頭の箇条書きの記号と、改行を外す。記号のすぐ後が文なら、記号ではなく中身（-5%、*必須*）
    static func tidy(_ text: String) -> String {
        text.split(whereSeparator: \.isNewline).joined(separator: " ")
            .replacing(#/^\s*(?:[-*+]\s+|[・•]\s*)/#, with: "")
            .trimmingCharacters(in: .whitespaces)
    }

    /// 行の終わりに書いてしまった根拠の番号も外し、根拠に入れる。会議にない番号（予算は [300]）は中身なので残す
    private func tidy(_ line: MinutesDraft.Line) -> MinutesDraft.Line {
        var line = line
        line.text = Self.tidy(line.text)
        var rest = line.text[...], end = "", found: (sources: [Int], notes: [Int]) = ([], [])
        if let last = rest.last, "。.".contains(last) {
            end = String(last)
            rest = rest.dropLast()
        }
        // 後ろから 1 つずつ読む。1 つの正規表現にすると、長い番号の列で分け方を総当たりして終わらなくなる
        while true {
            let trimmed = rest.trimmingSuffix(while: \.isWhitespace)
            guard let close = trimmed.last, let pair = ["]": "[", "］": "［", "】": "【"][close] as Character?, let open = trimmed.lastIndex(of: pair) else { break }
            let numbers = trimmed[trimmed.index(after: open)...].dropLast().split(whereSeparator: { ",、 ".contains($0) })
            let sources = numbers.compactMap { Int($0) }, notes = numbers.filter { $0.hasPrefix("N") }.compactMap { Int($0.dropFirst()) }
            guard !numbers.isEmpty, sources.count + notes.count == numbers.count, sources.allSatisfy(ids.contains), notes.allSatisfy({ self.notes.indices.contains($0 - 1) }) else { break }
            let before = trimmed[..<open].trimmingSuffix(while: \.isWhitespace)
            guard let last = before.last, !"はがを=:＝：".contains(last), !(last.isASCII && last.isLetter && before.endIndex == open),
                  sources.allSatisfy(line.sources.contains) || !"にでともの".contains(last) else { break }
            found.sources += sources
            found.notes += notes
            rest = before
        }
        guard !found.sources.isEmpty || !found.notes.isEmpty else { return line }
        line.text = String(rest) + end
        line.sources = sorted(line.sources + found.sources)
        line.notes += found.notes
        return line
    }
}

private extension Substring {
    func trimmingSuffix(while predicate: (Character) -> Bool) -> Substring {
        var end = endIndex
        while end > startIndex, predicate(self[index(before: end)]) { end = index(before: end) }
        return self[..<end]
    }
}
