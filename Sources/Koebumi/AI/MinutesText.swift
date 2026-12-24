import Foundation

/// 議事録の行とメモを比べるための形。書き方の違いはなくし、内容を変えるもの（数字・小数点・マイナス・否定・名前・曜日）は残す
struct MinutesText {
    let text: String
    /// 数字を出てきた順に（「3〜5」は 3 と 5、「1.2.0」は 1 つ）
    let numbers: [String]
    /// 1 つでも違えば別の話になる語: 人と会社の名前、曜日、「来週」など
    let names: Set<String>
    let days: Set<String>
    let isNegative: Bool
    private let pairs: Set<String>
    private let words: Set<String>

    init(_ raw: String) {
        text = Self.normalize(raw)
        numbers = Self.numbers(text)
        names = Set(text.matches(of: #/([\p{Han}\p{Katakana}ーa-z]{1,12})(さん|さま|様|氏|くん|君|社)/#).map { $0.output.2 == "社" ? String($0.output.0) : String($0.output.1) })
        days = Set(text.matches(of: #/[月火水木金土日]曜|再来週|来週|今週|先週|再来月|来月|今月|先月|明後日|明日|今日|本日|昨日|午前|午後/#).map { $0.output == "本日" ? "今日" : String($0.output) })
        isNegative = Self.isNegative(text, raw: raw)
        let chars = Array(text)
        pairs = Set(zip(chars, chars.dropFirst()).map { String([$0, $1]) })
        words = Set(text.matches(of: #/\p{Han}|[\p{Katakana}ー]+|[a-z]+/#).map { String($0.output) })
    }

    /// note の内容が、この行に入っているか。違うのに「入っている」とすると、メモが黙って消える。迷ったら入っていないとする。
    /// claimed は、AI がこのメモをもとに書いたと言っているとき。言い換えてよいので、語の半分より多くが重なればよい
    func covers(_ note: MinutesText, claimed: Bool = false) -> Bool {
        guard isNegative == note.isNegative, note.days.isSubset(of: days), note.names.allSatisfy(text.contains) else { return false }
        guard claimed else { return numbers == note.numbers && holds(note) }
        guard Self.contains(numbers, note.numbers) else { return false }
        // 数字はそれだけで話が決まることが多いので、桁の数だけ重く見る
        let digits = note.numbers.reduce(0) { $0 + $1.count(where: \.isNumber) }
        let total = digits + note.words.count, found = digits + note.words.count(where: text.contains)
        return total == 0 ? holds(note) : found * 2 > total
    }

    /// 番号のない行が、メモの一部を写したものか
    func isTaken(from note: MinutesText) -> Bool {
        text.count > 3 && isNegative == note.isNegative && days.isSubset(of: note.days) && Self.contains(note.numbers, numbers) && note.holds(self)
    }

    /// 漢字とカタカナと英字の語がすべてあり、続く 2 文字の組の 7 割がある
    private func holds(_ other: MinutesText) -> Bool {
        guard !other.pairs.isEmpty else { return text.contains(other.text) }
        return other.words.allSatisfy(text.contains) && other.pairs.count(where: pairs.contains) * 10 >= other.pairs.count * 7
    }

    private static func contains(_ all: [String], _ some: [String]) -> Bool {
        var rest = all
        return some.allSatisfy { n in rest.firstIndex(of: n).map { rest.remove(at: $0) } != nil }
    }

    private static func isNegative(_ text: String, raw: String) -> Bool {
        // 「返さないといけない」「忘れずに」は、することを言っている
        let plain = text.replacing(#/な(?:いと|ければ|くては|くちゃ|きゃ)(?:いけ|なら|だめ|ダメ|駄目)(?:ない|ません|ず)?|な(?:いと|きゃ|くちゃ)$|忘れ(?:ない|ず)|かもしれ(?:ない|ません)|しかない|違いない|少な[いくけ]|間?もなく/#, with: "")
        if plain.contains(#/ない|なく|なかった|ません|せず|なし|無し|やめ|止め|中止|見送|却下|不要|禁止|撤回|取り消|キャンセル|断[らりるっ]/#) { return true }
        return raw.lowercased().contains(#/\b(?:not|no|never|without|cancel(?:led|ed)?|cannot)\b|n['’]t\b/#)
    }

    // MARK: - 数字

    static func numbers(_ normalized: String) -> [String] { normalized.matches(of: #/-?\d+(?:\.\d+)*[万億兆%]*/#).map { String($0.output) } }

    /// 全角と半角、大文字と小文字、漢数字、空白と記号の違いをなくす。
    /// 数字の間の記号（1.5・10:30・1/12・3〜5）とマイナスは残す。消すと、1.5% と 15%、3〜5 人と 35 人が同じになる
    static func normalize(_ raw: String) -> String {
        let text = raw.precomposedStringWithCompatibilityMapping.lowercased().replacing("パーセント", with: "%")
        let chars = Array(arabize(Array(text.replacing(#/マイナス(?=[\d一二三四五六七八九十百千])/#, with: "-"))))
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
