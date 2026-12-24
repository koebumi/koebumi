import Foundation

/// 英語の日付と時刻を、日本語の書き方に置き換える（March third → 3月3日、tomorrow at 3 PM → 明日午後3時）。
/// 期限を比べる仕組み（MinutesDue）を、言語ごとに分けないため。よくある言い方だけを読み、残りの語は words に分けて比べる
struct EnglishDates {
    /// 日本語の書き方に置き換えた文。読めなかった英単語のところは、前後の日付がつながらないように区切る
    private(set) var text = ""
    /// 日付として読めなかった英単語（launch、q3）。by や the は除く
    private(set) var words: [String] = []
    /// 英単語に付いた向き（before the launch、launch 前）
    private(set) var bounds: [(word: String, bound: DueBound)] = []

    /// 空白を除いても残り、日付にも語にも当たらない文字
    private static let gap = "ǀ"

    private enum Token: Hashable {
        case word(String), number(String), comma, stop, other(Character)
    }

    private let tokens: [Token]
    /// 期限の欄か。会議の文では、may（〜してよい）、march（進む）、sat（座った）を日付とみなすには、前後の語が要る
    private let isDue: Bool

    init(_ raw: String, isDue: Bool = false) {
        self.isDue = isDue
        let plain = raw.precomposedStringWithCompatibilityMapping
        guard plain.contains(where: { $0.isASCII && $0.isLetter }) else {
            (tokens, text) = ([], raw)
            return
        }
        tokens = Self.tokens(plain.lowercased())
        // 向きは、後に続く 3 語までにかかる（before the new product launch）
        var i = 0, bound: DueBound?, reach = 0
        while i < tokens.count {
            if let (found, length) = date(at: i) {
                text += found
                (i, bound) = (i + length, nil)
                continue
            }
            if let found = self.bound(at: i) {
                text += found.mark
                (i, bound, reach) = (i + 1, found, 3)
                continue
            }
            switch tokens[i] {
            case .number(let n): text += n
            case .other(let c): text.append(c)
            case .stop:
                text += Self.gap
                bound = nil
            // 「2、3日」が 23 日にならないように残す
            case .comma:
                text += ","
                bound = nil
            case .word(let word) where Self.joining.contains(word): break
            case .word(let word):
                text += Self.gap
                words.append(word)
                if let found = bound, reach > 0 { bounds.append((word, found)) }
                reach -= 1
                // launch 前、launch の後
                let j = tokens.indices.contains(i + 1) && tokens[i + 1] == .other("の") ? i + 2 : i + 1
                if tokens.indices.contains(j), let found = [.other("前"): DueBound.before, .other("後"): .after][tokens[j]] {
                    bounds.append((word, found))
                    i = j
                }
            }
            i += 1
        }
    }

    // MARK: - 語に分ける

    private static func tokens(_ text: String) -> [Token] {
        let chars = Array(text)
        func isWord(_ i: Int) -> Bool { chars.indices.contains(i) && chars[i].isASCII && (chars[i].isLetter || chars[i].isNumber) }
        func isDigit(_ i: Int) -> Bool { isWord(i) && chars[i].isNumber }
        var out: [Token] = [], i = 0
        while i < chars.count {
            guard isWord(i) else {
                switch chars[i] {
                case ",", "、": out.append(.comma)
                // Dec. 28 のピリオドは、文の終わりではない
                case "." where chars[(i + 1)...].first { $0 != " " }.map({ $0.isASCII && $0.isNumber }) == true && out.last.map(isShortMonth) == true: break
                case ".", "!", "?", ";", "\n", "。": out.append(.stop)
                case "-" where isWord(i - 1) && isWord(i + 1) && !isDigit(i + 1): break
                case let c where !c.isWhitespace: out.append(.other(c))
                default: break
                }
                i += 1
                continue
            }
            var j = i
            // 3:30、1/12、1.5、150,000、p.m、o'clock は 1 つの語
            while isWord(j) || isWord(j - 1) && isWord(j + 1) && (".'’".contains(chars[j]) || ":/,".contains(chars[j]) && isDigit(j - 1) && isDigit(j + 1)) { j += 1 }
            var word = String(chars[i..<j])
            i = j
            if word.allSatisfy({ !$0.isLetter }) {
                out.append(.number(word))
                continue
            }
            for half in ["am", "pm"] where word.hasSuffix(half) || word.hasSuffix("\(half.first!).m") {
                let hour = word.dropLast(word.hasSuffix(half) ? 2 : 3)
                guard hour.allSatisfy({ $0.isNumber || $0 == ":" }) else { continue }
                if !hour.isEmpty { out.append(.number(String(hour))) }
                if word.hasSuffix(".m"), i < chars.count, chars[i] == "." { i += 1 }
                word = half
            }
            word = word.replacing("’", with: "'")
            if word.hasSuffix("'s") { word.removeLast(2) }
            out.append(.word(word.replacing("'", with: "")))
        }
        return out
    }

    private static func isShortMonth(_ token: Token) -> Bool {
        if case .word(let word) = token { months[word] != nil && word.count < 5 && !["may", "june", "july"].contains(word) } else { false }
    }

    /// by Friday、no later than Friday、not until Friday（金曜より後）
    private func bound(at i: Int) -> DueBound? {
        let isDenied = word(i - 1) == "not"
        switch word(i) {
        case "until", "till": return (i - 4..<i).contains { word($0).map { $0 == "not" || $0.hasSuffix("nt") && Self.denials.contains($0) } == true } ? .after : .before
        case "by", "before": return isDenied ? .after : .before
        case "after": return isDenied ? .before : .after
        case "than" where word(i - 1) == "later": return ["no", "not"].contains(word(i - 2)) ? .before : .after
        default: return nil
        }
    }

    private static let denials: Set<String> = ["dont", "wont", "cant", "doesnt", "isnt", "shouldnt"]

    private func word(_ i: Int) -> String? {
        if tokens.indices.contains(i), case .word(let word) = tokens[i] { word } else { nil }
    }

    /// 並んだ語を読み飛ばした先
    private func skip(_ words: Set<String>, from i: Int) -> Int {
        var i = i
        while let word = word(i), words.contains(word) { i += 1 }
        return i
    }

    // MARK: - 日付

    private static let joining: Set<String> = [
        "by", "on", "at", "in", "the", "a", "an", "of", "for", "to", "until", "till", "before", "after", "since", "about", "around", "during", "from", "within", "no", "later", "than", "latest", "due", "this", "coming",
    ]
    private static let numbers = Dictionary(uniqueKeysWithValues: zip(
        ["one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten", "eleven", "twelve", "thirteen", "fourteen", "fifteen", "sixteen", "seventeen", "eighteen", "nineteen", "twenty"], 1...))
        .merging(["thirty": 30]) { $1 }
    private static let ordinals = Dictionary(uniqueKeysWithValues: zip(
        ["first", "second", "third", "fourth", "fifth", "sixth", "seventh", "eighth", "ninth", "tenth", "eleventh", "twelfth", "thirteenth", "fourteenth", "fifteenth", "sixteenth", "seventeenth", "eighteenth", "nineteenth", "twentieth"], 1...))
        .merging(["thirtieth": 30]) { $1 }
    private static let months: [String: Int] = {
        let names = ["january", "february", "march", "april", "may", "june", "july", "august", "september", "october", "november", "december"]
        var out = ["sept": 9]
        for (i, name) in names.enumerated() { (out[name], out[String(name.prefix(3))]) = (i + 1, i + 1) }
        return out
    }()
    static let weekdays = ["monday": "月", "tuesday": "火", "wednesday": "水", "thursday": "木", "friday": "金", "saturday": "土", "sunday": "日"]
    private static let shortWeekdays = ["mon": "月", "tue": "火", "tues": "火", "wed": "水", "weds": "水", "thu": "木", "thur": "木", "thurs": "木", "fri": "金", "sat": "土", "sun": "日"]
    private static let units = ["day": "日", "week": "週間", "month": "ヶ月", "hour": "時間", "minute": "分", "year": "年"]
    private static let dayParts = ["morning": "朝", "afternoon": "午後", "evening": "夕方", "night": "夜"]
    private static let parts = ["early": "頭", "beginning": "頭", "start": "頭", "mid": "中旬", "middle": "中旬", "late": "下旬", "end": "末"]
    /// この後の may や march は、月のこと
    private static let beforeMonth: Set<String> = ["in", "by", "until", "till", "before", "after", "since", "about", "early", "mid", "late", "next", "last", "of", "around", "during"]

    private func date(at i: Int) -> (String, Int)? {
        if let found = monthAndDay(at: i) ?? span(at: i) ?? time(at: i) { return found }
        guard let first = word(i) else { return nil }
        switch first {
        case "today": return ("今日", 1)
        case "tomorrow": return ("明日", 1)
        case "yesterday": return ("昨日", 1)
        case "tonight": return ("今日夜", 1)
        case "noon": return ("午後12時", 1)
        case "eod", "cob": return ("終業", 1)
        case "eow": return ("週末", 1)
        case "eom": return ("月末", 1)
        case "asap": return ("至急", 1)
        case "as" where word(i + 1) == "soon" && word(i + 2) == "as" && word(i + 3) == "possible": return ("至急", 4)
        case "day" where word(i + 1) == "after" && word(i + 2) == "tomorrow": return ("明後日", 3)
        case "week" where word(i + 1) == "after" && word(i + 2) == "next": return ("再来週", 3)
        case "month" where word(i + 1) == "after" && word(i + 2) == "next": return ("再来月", 3)
        case "this": return word(i + 1).flatMap { Self.dayParts[$0] }.map { ("今日" + $0, 2) } ?? period(at: i)
        default: break
        }
        if let part = Self.dayParts[first] { return (part, 1) }
        if let part = Self.parts[first], case let j = skip(["of"], from: i + 1) {
            if first == "end", let k = Optional(skip(["the", "this"], from: j)), ["day", "today"].contains(word(k)) { return ("終業", k + 1 - i) }
            // 「今月の終わり」と「月の終わり」は同じこと
            if case let k = skip(["the", "this"], from: j), let unit = word(k).flatMap({ ["week": "週", "month": "月", "year": "年"][$0] }) { return (unit + part, k + 1 - i) }
            if let (whole, length) = period(at: skip(["the"], from: j)) ?? month(at: j, isCertain: true).map({ ("\($0)月", 1) }) { return (whole + part, skip(["the"], from: j) + length - i) }
        }
        if let day = ordinal(at: i), day.isDigits { return ("\(day.value)日", day.length) }
        return period(at: i)
    }

    /// next week、this month、last Friday
    private func period(at i: Int) -> (String, Int)? {
        guard let first = word(i) else { return nil }
        if let day = weekday(at: i) { return (day + "曜", 1) }
        guard let shift = ["this": 0, "coming": 0, "next": 1, "following": 1, "last": 2][first], let second = word(i + 1) else { return nil }
        if let day = weekday(at: i + 1) { return (["", "来週の", "先週の"][shift] + day + "曜", 2) }
        let names = ["week": ["今週", "来週", "先週"], "month": ["今月", "来月", "先月"], "year": ["今年", "来年", "昨年"]]
        return names[second].map { ($0[shift], 2) }
    }

    private func weekday(at i: Int) -> String? {
        guard let word = word(i) else { return nil }
        if let day = Self.weekdays[word] { return day }
        let isWord = ["mon", "wed", "sat", "sun"].contains(word)
        return !isWord || isDue || integer(at: i + 1) != nil ? Self.shortWeekdays[word] : nil
    }

    private func month(at i: Int, isCertain: Bool = false) -> Int? {
        guard let word = word(i), let month = Self.months[word] else { return nil }
        let isWord = word == "may" || word == "march" || word.count == 3
        return !isWord || isCertain || isDue || self.word(i - 1).map(Self.beforeMonth.contains) == true ? month : nil
    }

    /// March 3、the third of March、June 21st, 2027
    private func monthAndDay(at i: Int) -> (String, Int)? {
        func year(_ i: Int) -> (String, Int) {
            let j = tokens.indices.contains(i) && tokens[i] == .comma ? i + 1 : i
            guard tokens.indices.contains(j), case .number(let n) = tokens[j], n.count == 4, n.hasPrefix("20") else { return ("", i) }
            return (n + "年", j + 1)
        }
        if let month = month(at: i, isCertain: true) {
            let j = skip(["the"], from: i + 1)
            if let day = ordinal(at: j) ?? integer(at: j), day.value <= 31, time(at: j) == nil, word(j + day.length).map({ Self.units[Self.singular($0)] == nil }) ?? true {
                let (year, end) = year(j + day.length)
                return ("\(year)\(month)月\(day.value)日", end - i)
            }
        } else if let day = ordinal(at: i) ?? integer(at: i), day.value <= 31, case let j = skip(["of"], from: i + day.length), let month = month(at: j, isCertain: true) {
            let (year, end) = year(j + 1)
            return ("\(year)\(month)月\(day.value)日", end - i)
        }
        guard let month = month(at: i) else { return nil }
        let (year, end) = year(i + 1)
        return ("\(year)\(month)月", end - i)
    }

    /// in two weeks、within a week、3 days from now
    private func span(at i: Int) -> (String, Int)? {
        let lead = word(i), hasLead = ["in", "within", "after"].contains(lead), j = hasLead ? i + 1 : i
        guard let count = ["a", "an"].contains(word(j)) ? (1, 1, false) : integer(at: j), let unit = word(j + count.length).flatMap({ Self.units[Self.singular($0)] }) else { return nil }
        var end = j + count.length + 1, tail = lead == "within" ? "以内" : hasLead ? "後" : ""
        if word(end) == "from", ["now", "today"].contains(word(end + 1)) {
            (tail, end) = ("後", end + 2)
        } else if !hasLead, let word = word(end), let after = ["later": "後", "ago": "前"][word] {
            (tail, end) = (after, end + 1)
        }
        // 「a day」だけでは、期限とは言えない
        guard !tail.isEmpty || count.value > 1 else { return nil }
        return ("\(count.value)\(unit)\(tail)", end - i)
    }

    /// 3 PM、3:30 p.m.、ten o'clock、at 10、half past five
    private func time(at i: Int) -> (String, Int)? {
        let isAt = word(i) == "at", j = isAt ? i + 1 : i
        var clock: (text: String, length: Int)?
        if let hour = integer(at: j), hour.value <= 24 { clock = ("\(hour.value)時", hour.length) }
        if tokens.indices.contains(j), case .number(let n) = tokens[j], n.wholeMatch(of: Self.minutes) != nil { clock = (n, 1) }
        if let past = ["half": "30", "quarter": "15"][word(j) ?? ""], word(j + 1) == "past", let hour = integer(at: j + 2), hour.value <= 12 {
            clock = ("\(hour.value):\(past)", 2 + hour.length)
        }
        guard let clock else { return nil }
        let end = j + clock.length
        switch word(end) {
        case "am": return ("午前" + clock.text, end + 1 - i)
        case "pm": return ("午後" + clock.text, end + 1 - i)
        case "oclock": return (clock.text, end + 1 - i)
        case _ where word(j + 1) == "past": return (clock.text, end - i)
        case let next: return isAt && next.map(Self.joining.contains) ?? isAt ? (clock.text, end - i) : nil
        }
    }

    private static let minutes = #/\d{1,2}:\d{2}/#

    /// two engineers → 2 engineers。one は「this one」のように数でないことが多いので、そのままにする
    static func withDigits(_ text: String) -> String {
        text.replacing(spelled) { m in
            let parts = m.output.lowercased().split(whereSeparator: { !$0.isLetter }).compactMap { numbers[String($0)] }
            return String(parts.reduce(0, +))
        }
    }

    private static let spelled = #/\b(?:(?:twenty|thirty)[ \-](?:one|two|three|four|five|six|seven|eight|nine)|two|three|four|five|six|seven|eight|nine|ten|eleven|twelve|thirteen|fourteen|fifteen|sixteen|seventeen|eighteen|nineteen|twenty|thirty)\b/#.ignoresCase()

    private static func singular(_ word: String) -> String { word.hasSuffix("s") ? String(word.dropLast()) : word }

    private typealias Count = (value: Int, length: Int, isDigits: Bool)

    private func integer(at i: Int) -> Count? {
        if tokens.indices.contains(i), case .number(let n) = tokens[i] { return Int(n).map { ($0, 1, true) } }
        guard let first = word(i).flatMap({ Self.numbers[$0] }) else { return nil }
        if first >= 20, let second = word(i + 1).flatMap({ Self.numbers[$0] }), second < 10 { return (first + second, 2, false) }
        return (first, 1, false)
    }

    /// 15th、third、twenty-first
    private func ordinal(at i: Int) -> Count? {
        guard let word = word(i) else { return nil }
        if ["st", "nd", "rd", "th"].contains(where: word.hasSuffix), let n = Int(word.dropLast(2)), (1...31).contains(n) { return (n, 1, true) }
        if let n = Self.ordinals[word] { return (n, 1, false) }
        guard let tens = Self.numbers[word], tens >= 20, let ones = self.word(i + 1).flatMap({ Self.ordinals[$0] }), ones < 10 else { return nil }
        return (tens + ones, 2, false)
    }
}
