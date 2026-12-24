import Foundation

/// 議事録の行とメモを比べるための形。書き方の違いはなくし、内容を変えるもの（数字・小数点・マイナス・否定・名前・曜日）は残す
struct MinutesText {
    let text: String
    /// 数字を出てきた順に（「3〜5」は 3 と 5、「1.2.0」は 1 つ）
    let numbers: [String]
    /// text からは消えるが、違えば別の話になる記号（$、C++、>5）。円とドルは文字でも書くので、記号にそろえる
    let marks: Set<String>
    /// 1 つでも違えば別の話になる語: 人と会社の名前、曜日、「来週」など
    let names: Set<String>
    let days: Set<String>
    let isNegative: Bool
    private let pairs: Set<String>
    private let words: Set<String>
    /// 英単語の語幹と、そのうち文の途中で大文字から始まるもの（Alice）
    private let english: Set<String>
    private let properNouns: Set<String>
    /// 「AではなくB」の A
    private let rejected: Set<String>
    /// 反対の意味になる語の組のうち、どちら側が出てくるか
    private let poles: (one: Set<Int>, other: Set<Int>)
    /// 「AからB」の順番と、「リリース前」の向き
    private let moves: Set<[String]>
    private let bounds: [(word: String, isAfter: Bool)]

    init(_ raw: String) {
        // 英語の数の語（two engineers）は、数字にそろえる
        let plain = EnglishDates.withDigits(raw.precomposedStringWithCompatibilityMapping)
        text = Self.normalize(plain)
        numbers = Self.numbers(text)
        marks = Self.marks(plain.lowercased())
        // 会社と役職は、付いた形で比べる（田中社長と田中部長）
        names = Set(text.matches(of: Pattern.names).map { String($0.output.2 == nil ? $0.output.0 : $0.output.1) })
        // 日本語の文の「A案」の A は、冠詞ではない
        let isEnglish = !text.contains { $0.isLetter && !$0.isASCII }
        let latin = plain.matches(of: Pattern.latin).filter { !isEnglish || !Self.fillers.contains($0.output.lowercased()) }
        english = Set(latin.map { Self.stem($0.output.lowercased()) })
        properNouns = Set(latin.filter { word in
            isEnglish && word.output.first!.isUppercase && plain[..<word.range.lowerBound].last { $0 != " " }.map { !".!?:\n".contains($0) } ?? false
        }.map { Self.stem($0.output.lowercased()) })
        let spelled = latin.compactMap { word in Self.spelledDays[word.output.lowercased()] ?? EnglishDates.weekdays[word.output.lowercased()].map { $0 + "曜" } }
        days = Set(text.matches(of: Pattern.days).map { $0.output == "本日" ? "今日" : String($0.output) }).union(spelled)
        isNegative = Self.isNegative(text, raw: raw)
        rejected = Set(text.matches(of: Pattern.rejected).map { String($0.output.1) })
        let chars = Array(text)
        pairs = Set(zip(chars, chars.dropFirst()).map { String([$0, $1]) })
        words = Set(text.matches(of: Pattern.words).map { String($0.output) })
        // on と off は、on Friday の on と分けるために、turn と組で見る
        poles = Self.poles(text, words, english.union(plain.matches(of: Pattern.switched).map { Self.stem("switch-" + $0.output.1.lowercased()) }))
        moves = Set(text.matches(of: Pattern.moved).map { [String($0.output.1), String($0.output.2)] }
            + plain.matches(of: Pattern.movedFrom).map { [$0.output.1.lowercased(), $0.output.2.lowercased()] }
            + plain.matches(of: Pattern.movedTo).map { [$0.output.2.lowercased(), $0.output.1.lowercased()] })
        bounds = text.matches(of: Pattern.bounds).map { (String($0.output.1), $0.output.2 == nil) }
    }

    /// note の内容が、この行に入っているか。違うのに「入っている」とすると、メモが黙って消える。迷ったら入っていないとする。
    /// claimed は、AI がこのメモをもとに書いたと言っているとき。言い換えてよいので、語の半分より多くが重なればよい
    func covers(_ note: MinutesText, claimed: Bool = false) -> Bool {
        guard isNegative == note.isNegative, note.days.isSubset(of: days), note.names.allSatisfy(text.contains), note.properNouns.isSubset(of: english), hasMarks(of: note), !contradicts(note) else { return false }
        guard claimed else { return numbers == note.numbers && holds(note) }
        // 順番も見る（300万円から500万円に、500万円から300万円に）
        guard Self.contains(numbers, note.numbers) else { return false }
        // 数字はそれだけで話が決まることが多いので、桁の数だけ重く見る
        let digits = note.numbers.reduce(0) { $0 + $1.count(where: \.isNumber) }
        let total = digits + note.words.count + note.english.count, found = digits + note.words.count(where: text.contains) + note.english.intersection(english).count
        return total == 0 ? holds(note) : found * 2 > total
    }

    /// 番号のない行が、メモの一部を写したものか
    func isTaken(from note: MinutesText) -> Bool {
        text.count > 3 && isNegative == note.isNegative && days.isSubset(of: note.days) && marks.isSubset(of: note.marks.union(["¥"])) && !contradicts(note) && Self.contains(note.numbers, numbers) && note.holds(self)
    }

    /// 漢字とカタカナと英字の語がすべてあり、続く 2 文字の組の 7 割がある
    private func holds(_ other: MinutesText) -> Bool {
        guard !other.pairs.isEmpty else { return text.contains(other.text) }
        return other.words.allSatisfy(text.contains) && other.english.isSubset(of: english) && other.pairs.count(where: pairs.contains) * 10 >= other.pairs.count * 7
    }

    /// some が、この順番で all に出てくるか
    private static func contains(_ all: [String], _ some: [String]) -> Bool {
        var rest = all[...]
        return some.allSatisfy { n in
            guard let i = rest.firstIndex(of: n) else { return false }
            rest = rest[(i + 1)...]
            return true
        }
    }

    // MARK: - 逆の内容

    private static let opposites = [
        ("上げ", "下げ"), ("上が", "下が"), ("賛成", "反対"), ("増や", "減ら"), ("増え", "減"), ("増加", "減少"), ("増額", "減額"), ("可決", "否決"), ("開始", "終了"), ("承認", "却下"), ("延長", "短縮"),
        ("前倒し", "後ろ倒し"), ("追加", "削除"), ("有効", "無効"), ("拡大", "縮小"), ("許可", "禁止"), ("成功", "失敗"), ("必要", "不要"),
        ("オン", "オフ"), ("以上", "以下"), ("以上", "未満"), ("有料", "無料"), ("早め", "遅ら"), ("早く", "遅く"),
    ]
    private static let englishOpposites = [
        ("raise", "lower"), ("increase", "decrease"), ("accept", "reject"), ("approve", "reject"), ("agree", "disagree"), ("start", "stop"), ("earlier", "later"), ("before", "after"),
        ("add", "remove"), ("enable", "disable"), ("open", "close"), ("buy", "sell"), ("more", "less"), ("more", "fewer"), ("include", "exclude"), ("switch-on", "switch-off"),
    ].map { (stem($0.0), stem($0.1)) }

    private static func poles(_ text: String, _ words: Set<String>, _ english: Set<String>) -> (Set<Int>, Set<Int>) {
        // カタカナの語は、丸ごと同じときだけ（オンラインはオンではない）
        func isFound(_ word: String) -> Bool { word.first == "オ" ? words.contains(word) : text.contains(word) }
        func found(_ side: (((String, String)) -> String)) -> Set<Int> {
            Set(opposites.indices.filter { isFound(side(opposites[$0])) } + englishOpposites.indices.filter { english.contains(side(englishOpposites[$0])) }.map { $0 + opposites.count })
        }
        return (found(\.0), found(\.1))
    }

    /// 語はほとんど同じで、意味が逆か
    private func contradicts(_ other: MinutesText) -> Bool {
        for (a, b) in [(self, other), (other, self)] {
            // 片方だけが「未確定」で、もう片方が「確定」
            for m in a.text.matches(of: Pattern.denied) where !["未来", "非常"].contains(m.output.0) && !b.text.contains(m.output.0) && b.text.contains(m.output.1) { return true }
            if !a.poles.one.subtracting(a.poles.other).isDisjoint(with: b.poles.other.subtracting(b.poles.one)) { return true }
            if a.moves.contains(where: { b.moves.contains([$0[1], $0[0]]) && !b.moves.contains($0) }) { return true }
            for (word, isAfter) in a.bounds {
                let same = b.bounds.filter { $0.word.hasSuffix(word) }
                if !same.isEmpty, !same.contains(where: { $0.isAfter == isAfter }) { return true }
            }
        }
        return !rejected.isEmpty && !other.rejected.isEmpty && !rejected.isSuperset(of: other.rejected) && !other.rejected.isSuperset(of: rejected)
    }

    // MARK: - 記号

    /// 円は「予算は300万」のように省いて書くので、行にほかの通貨がなければ、同じとみなす
    private func hasMarks(of note: MinutesText) -> Bool {
        let missing = note.marks.subtracting(marks), extra = marks.subtracting(note.marks)
        return (missing.isEmpty || missing == ["¥"] && extra.isDisjoint(with: Self.currencies.values))
            && !extra.contains { $0.first!.isLetter && note.english.contains(Self.stem($0.filter(\.isLetter))) }
    }

    private static let currencies = ["$": "$", "ドル": "$", "¥": "¥", "円": "¥", "€": "€", "ユーロ": "€", "£": "£", "ポンド": "£"]

    private static func marks(_ text: String) -> Set<String> {
        Set(text.matches(of: Pattern.marks).map { m in
            if let money = m.output.1 ?? m.output.2 { return currencies[String(money)] ?? String(money) }
            return String(m.output.3 ?? m.output.4 ?? m.output.0)
        })
    }

    /// 同じ文か。書き方の違いだけをなくし、記号の違いは残す
    static func key(_ raw: String) -> String {
        ([normalize(raw)] + marks(raw.precomposedStringWithCompatibilityMapping.lowercased()).sorted()).joined(separator: "\n")
    }

    // MARK: - 英単語

    private static let spelledDays = ["today": "今日", "tomorrow": "明日", "yesterday": "昨日"]

    private static let fillers: Set<String> = [
        "the", "a", "an", "to", "of", "for", "on", "in", "at", "by", "is", "are", "was", "be", "been", "will", "we", "i", "you", "it", "and", "or", "that", "this", "with", "as", "our", "about", "s", "ll", "re", "ve",
    ]

    /// booked・booking・books → book。辞書は使わず、両方が同じように変わればよい
    static func stem(_ word: String) -> String {
        var word = word
        if let end = ["ing", "ed", "es", "s"].first(where: { word.hasSuffix($0) && word.count - $0.count >= 3 }) { word.removeLast(end.count) }
        if word.count > 3, word.last == "e" || word.last == word.dropLast().last { word.removeLast() }
        return word
    }

    /// 空白で挟んだ英単語の列（" ask tim s team "）。単語の切れ目を見て探すため。句読点と日本語のところで行を分ける
    static func latinWords(_ raw: String) -> String {
        var out = " ", isInside = false
        for c in raw.precomposedStringWithCompatibilityMapping.lowercased() {
            if c.isLetter || c.isNumber, c.unicodeScalars.first!.value < 0x2E80 {
                out.append(c)
                isInside = true
                continue
            }
            if isInside { out += " " }
            isInside = false
            if !c.isWhitespace && !".'’-".contains(c) || c.isNewline, !out.hasSuffix("\n ") { out += "\n " }
        }
        return isInside ? out + " " : out
    }

    static func isHan(_ c: Character) -> Bool { c.unicodeScalars.first!.properties.isIdeographic }

    /// 正規表現は、書いた場所で作ると、呼ぶたびに作り直される
    private enum Pattern {
        static let names = #/([\p{Han}\p{Katakana}ーa-z]{1,12}?)(?:(さん|さま|様|氏|くん|君)|社(?!長)|部長|課長|係長|室長|社長|専務|常務|主任|店長|先生)/#
        static let latin = #/[A-Za-z]+/#
        static let switched = #/\b(?:turn|switch)(?:s|ed|ing|es)?\b[^.\n]{0,40}?\b(on|off)\b/#.ignoresCase()
        static let moved = #/([\p{Han}\p{Katakana}ーa-z0-9]{1,12})(?:さん|さま|くん)?から([\p{Han}\p{Katakana}ーa-z0-9]{1,12})/#
        static let movedFrom = #/\bfrom (?:the )?(\w{1,30}) to (?:the )?(\w{1,30})/#.ignoresCase()
        static let movedTo = #/\bto (?:the )?(\w{1,30}) from (?:the )?(\w{1,30})/#.ignoresCase()
        static let bounds = #/([\p{Han}\p{Katakana}ーa-z0-9]{1,12}?)の?(?:(まで|以前|前(?![後半回提日倒]))|以降|以後|後(?![ろ半日任倒]))/#
        static let days = #/[月火水木金土日]曜|再来週|来週|今週|先週|再来月|来月|今月|先月|明後日|明日|今日|本日|昨日|午前|午後/#
        static let words = #/\p{Han}|[\p{Katakana}ー]+/#
        /// 長さを決めておく。決めないと、数字だけが続く長い行で、長さの 2 乗の時間がかかる
        static let rejected = #/([\p{Han}\p{Katakana}ーa-z0-9]{1,12})(?:では|じゃ)な[くい]/#
        static let denied = #/[未不非](\p{Han}{1,2})/#
        static let marks = #/([$¥€£])|[\d万億兆千百]\s*(ドル|円|ユーロ|ポンド)|([a-z](?:\++|\#))|([<>≤≥≦≧])(?=\s*[$¥€£]?\d)/#
        static let duties = #/な(?:いと|ければ|くては|くちゃ|きゃ)(?:いけ|なら|だめ|ダメ|駄目)(?:ない|ません|ず)?|な(?:いと|きゃ|くちゃ)$|忘れ(?:ない|ず)|かもしれ(?:ない|ません)|しかない|違いない|少な[いくけ]|間?もなく/#
        static let negative = #/ない|なく|なかった|ません|せず|なし|無し|やめ|止め|中止|見送|却下|不要|禁止|撤回|取り消|キャンセル|断[らりるっ]/#
        static let englishNegative = #/\b(?:not|no|never|without|cancel(?:led|ed)?|cannot)\b|n['’]t\b/#
        static let numbers = #/-?\d+(?:\.\d+)*[万億兆%]*/#
        static let minus = #/マイナス(?=[\d一二三四五六七八九十百千])/#
    }

    private static func isNegative(_ text: String, raw: String) -> Bool {
        // 「返さないといけない」「忘れずに」は、することを言っている
        let plain = text.replacing(Pattern.duties, with: "")
        if plain.contains(Pattern.negative) { return true }
        return raw.lowercased().contains(Pattern.englishNegative)
    }

    // MARK: - 数字

    static func numbers(_ normalized: String) -> [String] { normalized.matches(of: Pattern.numbers).map { String($0.output) } }

    /// 全角と半角、大文字と小文字、漢数字、空白と記号の違いをなくす。
    /// 数字の間の記号（1.5・10:30・1/12・3〜5）とマイナスは残す。消すと、1.5% と 15%、3〜5 人と 35 人が同じになる
    static func normalize(_ raw: String) -> String {
        let text = raw.precomposedStringWithCompatibilityMapping.lowercased().replacing("パーセント", with: "%")
        let chars = Array(arabize(Array(text.replacing(Pattern.minus, with: "-"))))
        func isDigit(_ c: Character) -> Bool { c.isASCII && c.isNumber }
        var out: [Character] = [], i = 0
        while i < chars.count {
            if isWord(chars[i]) {
                out.append(chars[i])
                i += 1
                continue
            }
            var j = i
            while j < chars.count, !isWord(chars[j]) { j += 1 }
            if j < chars.count, isDigit(chars[j]) {
                if let last = out.last, isDigit(last) {
                    out += separator(chars[i..<j], before: chars[j...])
                } else if minus.contains(chars[j - 1]), j - i > 1 || out.last.map({ !$0.isASCII && !"年月日時分".contains($0) }) ?? true {
                    out.append("-")
                }
            }
            i = j
        }
        return String(out)
    }

    private static let minus: Set<Character> = ["-", "−", "–", "‐", "▲", "△"]

    private static func isWord(_ c: Character) -> Bool { c.isLetter || c.isNumber || c == "%" }

    private static func separator(_ marks: ArraySlice<Character>, before next: ArraySlice<Character>) -> String {
        let plain = marks.filter { !$0.isWhitespace }
        guard plain.count == 1, let mark = plain.first else { return "," }
        switch mark {
        case ".", ":", "/": return String(mark)
        case "~", "〜", "-", "−", "–", "‐", "—", "―": return "~"
        // 桁の区切り（150,000）。並べた数字（3,5）とは、後ろが 3 桁かで見分ける
        case ",": return marks.count == 1 && next.prefix(while: { $0.isASCII && $0.isNumber }).count == 3 ? "" : ","
        default: return ","
        }
    }

    private static let digits: [Character: Int] = ["一": 1, "二": 2, "三": 3, "四": 4, "五": 5, "六": 6, "七": 7, "八": 8, "九": 9, "〇": 0]
    private static let units: [Character: Int] = ["十": 10, "百": 100, "千": 1000]

    /// 漢数字を、前後の文を見ずに算用数字にする。JapaneseNumbers は「三日月」「一緒」のような語を変えないように文脈で決めるので、
    /// 短い「来月三日」では変わらず、書き起こしの「来月3日」と合わない。比べるだけなら、両方が同じように変わればよい
    private static func arabize(_ chars: [Character]) -> [Character] {
        func isNumeral(_ c: Character) -> Bool { c.isASCII && c.isNumber || digits[c] != nil || units[c] != nil || "万億兆".contains(c) }
        guard chars.contains(where: { digits[$0] != nil || units[$0] != nil }) else { return chars }
        var out: [Character] = [], i = 0
        while i < chars.count {
            guard isNumeral(chars[i]) else {
                out.append(chars[i])
                i += 1
                continue
            }
            var j = i
            while j < chars.count, isNumeral(chars[j]) { j += 1 }
            let run = chars[i..<j]
            i = j
            guard run.contains(where: { !$0.isASCII }), let number = value(run) else {
                out += run
                continue
            }
            out += number
            // 一点五 → 1.5
            if j + 1 < chars.count, chars[j] == "点", digits[chars[j + 1]] != nil {
                out.append(".")
                i = j + 1
                while i < chars.count, let d = digits[chars[i]] {
                    out += String(d)
                    i += 1
                }
            }
        }
        return out
    }

    /// 三千万 → 3000万、3千 → 3000、二〇二六 → 2026。「二三日」（2 日か 3 日）のように決められないものは nil
    private static func value(_ run: ArraySlice<Character>) -> String? {
        if run.allSatisfy({ digits[$0] != nil }) {
            guard run.count == 1 || run.contains("〇") && run.contains(where: { $0 != "〇" }) else { return nil }
            return run == ["〇"] ? nil : run.map { String(digits[$0]!) }.joined()
        }
        var out = "", total = 0, number: Int?, isPlain = false
        for c in run {
            if let d = c.isASCII ? c.wholeNumberValue : digits[c] {
                guard number == nil || c.isASCII && isPlain, (number ?? 0) < 1_000_000_000 else { return nil }
                number = (number ?? 0) * 10 + d
                isPlain = c.isASCII
            } else if let unit = units[c] {
                guard (number ?? 1) < 10 else { return nil }
                total += (number ?? 1) * unit
                number = nil
            } else {
                guard total + (number ?? 0) > 0 else { return nil }
                out += String(total + (number ?? 0)) + String(c)
                (total, number) = (0, nil)
            }
        }
        return total + (number ?? 0) > 0 ? out + String(total + (number ?? 0)) : out
    }

    /// word が text に入っているか（どちらも normalize した文）。端の数字は、前後に数字が続かないときだけ同じとみなす（30万 は 130万 に入っていない）
    static func contains(_ text: String, _ word: String) -> Bool {
        guard let first = word.first, let last = word.last else { return false }
        guard first.isNumber || last.isNumber else { return text.contains(word) }
        return text.ranges(of: word).contains { range in
            let before = text[..<range.lowerBound].suffix(2), after = text[range.upperBound...].prefix(2)
            let continuesBefore = first.isNumber && (before.last?.isNumber == true || before.last == "." && before.first?.isNumber == true)
            let continuesAfter = last.isNumber && (after.first?.isNumber == true || after.first == "." && after.last?.isNumber == true)
            return !continuesBefore && !continuesAfter
        }
    }
}
