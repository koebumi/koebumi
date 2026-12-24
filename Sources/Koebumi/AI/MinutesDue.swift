import Foundation

/// 期限の中の、日や時刻のまとまり。「今週中に確認します。来週の金曜は休みです」から「来週中」「今週の金曜」を作らせないために、
/// 語が会議のどこかにあるかではなく、何と組になって出てきたかを見る
struct MinutesDue {
    /// 大きい順
    enum Slot: Int, Comparable {
        case year, month, week, day, weekday, relativeDay, part, dayPart, hour, minute
        static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }
    }

    typealias Phrase = [Slot: String]

    private(set) var phrases: [Phrase] = []
    /// 日や時刻として読めなかった残り（リリース前、1週間以内、年内）
    private(set) var rest: [String] = []
    /// 書き方をそろえた文
    let text: String
    /// 日付として読めなかった英単語
    let words: [String]

    /// raw は書かれたままの文。isDue は、期限の欄に書かれた文か
    init(_ raw: String, isDue: Bool = false) {
        let english = EnglishDates(raw, isDue: isDue)
        (text, words) = (Self.unify(MinutesText.normalize(english.text)), english.words)
        var left = "", current: Phrase = [:], tail = text[...]
        func close() {
            if !current.isEmpty { phrases.append(current) }
            current = [:]
        }
        while !tail.isEmpty {
            if let (atoms, length) = Self.atoms(tail, after: current) {
                // 「3月4月」のように同じ大きさの語が続いたら、別のまとまり
                if atoms.contains(where: { current[$0.key] != nil }) { close() }
                current.merge(atoms) { $1 }
                left += " "
                tail = tail.dropFirst(length)
                if tail.first == "の" || tail.first == ",", Self.atoms(tail.dropFirst(), after: current) != nil { tail = tail.dropFirst() }
            } else {
                close()
                left.append(tail.removeFirst())
            }
        }
        close()
        rest = left.matches(of: Pattern.rest).map { $0.output.trimmingCharacters(in: CharacterSet(charactersIn: ".~:/-")) }.filter { !$0.isEmpty }
    }

    /// 同じ意味の書き方をそろえる（3か月・3ヶ月・3カ月、今年中・年内、締め切り・締切、二三日・2〜3日）
    private static func unify(_ text: String) -> String {
        var text = text.replacing(Pattern.months, with: { "\($0.output.1)ヶ月" })
        for (from, to) in [("今年中", "年内"), ("本年中", "年内"), ("正午", "12時"), ("締め切り", "締切"), ("締切り", "締切"), ("〆切", "締切"), ("この後", "このあと")] { text = text.replacing(from, with: to) }
        // 「2、3日」を 3 日と読まないように、日付として読まない形（二三日）にする
        return text.replacing(Pattern.fewDays) { m in
            guard let a = Int(m.output.2), let b = Int(m.output.3), b == a + 1 else { return String(m.output.0) }
            return m.output.1 + ["一", "二", "三", "四", "五", "六", "七", "八", "九"][(a - 1)...(b - 1)].joined() + "日"
        }
    }

    /// 正規表現は、書いた場所で作ると、呼ぶたびに作り直される。1 時間の会議では、ここだけで何万回にもなる
    private enum Pattern {
        static let rest = #/[\p{Han}\p{Katakana}ーa-z0-9.~:\/%\-]+/#
        static let months = #/(\d)(?:か|カ|ヵ|ケ|ヶ|箇|個)月/#
        static let fewDays = #/(^|[^\d月\/.,~])([1-8])[,~]([2-9])日/#
        static let year = #/(\d{4})年/#
        static let month = #/(\d{1,2})月(?!間)/#
        static let slashed = #/(\d{1,2})\/(\d{1,2})(?![\d\/])日?/#
        static let day = #/(\d{1,2})日(?!間|後|以内|以上|前|目|ほど|くらい|ぐらい|程|分)/#
        static let time = #/(\d{1,2})(?:時(?!間)(?:(半)|(\d{1,2})分)?|:(\d{2}))/#
        static let shifted = #/(?:再来|今|来|先|翌)(週|月)/#
        static let relative = #/今日|本日|明日|あした|明後日|あさって|昨日|当日/#
        static let weekday = #/([月火水木金土日])曜日?/#
        static let part = #/(週|月|年)(末|初|明け|頭)め?/#
        static let dayPart = #/午前中?|午後|朝|昼|夕方|夜|深夜/#
        static let within = #/中旬|上旬|下旬|初旬|前半|後半|半ば|末|頭|初め|はじめ|明け|中|いっぱい/#
        static let scripts = #/\p{Han}+|[\p{Katakana}ー]+|[a-z]+/#
    }

    private static func atoms(_ text: Substring, after current: Phrase) -> (Phrase, Int)? {
        guard let first = text.first, first.isNumber || "今来再先翌本明昨当あ月火水木金土日週年午朝昼夕夜深末頭初は中上下前後半い".contains(first) else { return nil }
        if let m = text.prefixMatch(of: Pattern.year) { return ([.year: String(m.output.1)], m.output.0.count) }
        if let m = text.prefixMatch(of: Pattern.month) { return ([.month: String(m.output.1)], m.output.0.count) }
        if let m = text.prefixMatch(of: Pattern.slashed) { return ([.month: String(m.output.1), .day: String(m.output.2)], m.output.0.count) }
        if let m = text.prefixMatch(of: Pattern.day) { return ([.day: String(m.output.1)], m.output.0.count) }
        if let m = text.prefixMatch(of: Pattern.time), let hour = Int(m.output.1) {
            var out: Phrase = [.hour: String(hour % 12)]
            if let minute = m.output.2 != nil ? "30" : (m.output.3 ?? m.output.4).map(String.init), minute != "00" { out[.minute] = minute }
            // 13 時からは午後と決まる。書いてはいないので、食い違いを見るときだけに使う
            if hour > 12 { out[.dayPart] = "(午後)" }
            return (out, m.output.0.count)
        }
        if let m = text.prefixMatch(of: Pattern.shifted) { return ([m.output.1 == "週" ? .week : .month: String(m.output.0)], m.output.0.count) }
        if let m = text.prefixMatch(of: Pattern.relative) {
            let word = String(m.output)
            return ([.relativeDay: ["本日": "今日", "あした": "明日", "あさって": "明後日"][word] ?? word], word.count)
        }
        if let m = text.prefixMatch(of: Pattern.weekday) { return ([.weekday: String(m.output.1)], m.output.0.count) }
        if let m = text.prefixMatch(of: Pattern.part) { return ([.part: String(m.output.1 + m.output.2)], m.output.0.count) }
        if let m = text.prefixMatch(of: Pattern.dayPart) { return ([.dayPart: m.output.hasPrefix("午前") ? "午前" : String(m.output)], m.output.count) }
        // 「中」や「末」は、週か月のすぐ後にあるときだけ
        guard let unit = current[.week] != nil ? "週" : current[.month] != nil ? "月" : nil, current[.day] == nil, current[.weekday] == nil,
              let m = text.prefixMatch(of: Pattern.within) else { return nil }
        let word = String(m.output)
        let part = ["いっぱい": "中", "末": unit + "末", "頭": unit + "頭", "初め": unit + "頭", "はじめ": unit + "頭", "明け": unit + "明け"][word] ?? word
        return ([.part: part], word.count)
    }

    /// 会議に出てくる言い方だけでできているか。
    /// near は根拠の発言とその前後、all は会議の全体、said と words は会議のすべての文と英単語。
    /// 別々に出てきた語は、近くにあるときだけつなげてよい（「来週の水曜は？」「金曜で」→ 来週の金曜）
    func isSpoken(near: [Phrase], all: [Phrase], said: String, words spoken: Set<String>) -> Bool {
        // かなだけの期限（このあとすぐ、あとで）は、そのまま出てくるか
        if phrases.isEmpty, rest.isEmpty, words.isEmpty {
            let plain = text.hasSuffix("に") ? String(text.dropLast()) : text
            return plain.count > 1 && said.contains(plain)
        }
        return phrases.allSatisfy { due in
            let required = due.filter { !$0.value.hasPrefix("(") }
            if all.contains(where: { phrase in required.allSatisfy { phrase[$0.key] == $0.value } && Self.agrees(due, phrase, above: nil) }) { return true }
            return required.allSatisfy { slot, value in near.contains { $0[slot] == value && Self.agrees(due, $0, above: slot) } }
        } && rest.allSatisfy { word in
            if MinutesText.contains(said, word) { return true }
            // 数字の付いた言い方（1週間以内）は、そのまま出てくるものだけ
            return !word.contains(where: \.isNumber) && word.matches(of: Pattern.scripts).allSatisfy { Self.isRephrased($0.output, said) }
        } && Self.isSpoken(words, spoken)
    }

    /// 英単語は、数字の付いたもの（Q3、v1.2）が全部と、残りの半分が出てくればよい（before the launch と before the product launch）
    private static func isSpoken(_ words: [String], _ spoken: Set<String>) -> Bool {
        let exact = words.filter { $0.contains(where: \.isNumber) }, plain = words.filter { !$0.contains(where: \.isNumber) }
        return exact.allSatisfy(spoken.contains) && plain.count(where: { spoken.contains(MinutesText.stem($0)) }) * 2 >= plain.count
    }

    /// 日付ではない語は、言い換えてあってもよい（「定例の後」と「定例後」、「検索の話」と「検索相談」）。漢字の 2 文字の並びが 1 つでも出てくれば、残す。
    /// そのまま出てくる語だけにすると、gpt-6-luna で捨てた期限は 9 回のうち 1 つで、それは正しい期限だった
    private static func isRephrased(_ word: Substring, _ said: String) -> Bool {
        if said.contains(word) { return true }
        guard word.count > 2, word.first.map(MinutesText.isHan) == true else { return false }
        return zip(word, word.dropFirst()).contains { said.contains(String([$0, $1])) }
    }

    /// above より大きい語が食い違わないか。小さい語は言い直されることがあるので見ない
    private static func agrees(_ a: Phrase, _ b: Phrase, above: Slot?) -> Bool {
        func kind(_ slot: Slot, _ value: String) -> String {
            slot == .dayPart ? (["午前", "朝"].contains(value) ? "午前" : "午後") : value
        }
        return a.allSatisfy { slot, value in
            if let above, slot >= above { return true }
            return b[slot].map { kind(slot, $0) == kind(slot, value) } ?? true
        }
    }
}
