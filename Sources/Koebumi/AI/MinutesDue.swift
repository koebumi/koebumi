import Foundation

/// 期限の向き。「金曜まで」と「金曜以降」は、日が同じでも逆のことを言っている
enum DueBound: String {
    case before, after

    /// 英語では日付の前に付くので、日本語の書き方に置き換えた文に、この字で残す（normalize しても消えない字）
    var mark: String { self == .before ? "ǁ" : "ǂ" }

    /// 日や出来事のすぐ後に付いた向き。「前回」「後半」「前後」は向きではない
    static let suffix = #/(?:頃|ごろ)?の?(?:(まで|以前|より前|前(?![後半回提日倒]))|以降|以後|より後|後(?![ろ半日任]))/#

    /// 文の頭に付いた向きと、その長さ
    static func leading(_ text: Substring) -> (bound: Self, length: Int)? {
        guard let first = text.first, "頃ごのま以よ前後".contains(first), let m = text.prefixMatch(of: suffix) else { return nil }
        return (m.output.1 == nil ? .after : .before, m.output.0.count)
    }

    /// 片方にしか向きがなければ、逆とは言えない。会議に両方の向きがあるときも同じ。pointed は「それまでに」のような、近くの別の語を指す向き
    static func isReversed(_ mine: Self?, _ theirs: some Collection<Self>, pointed: Set<Self>) -> Bool {
        guard let mine else { return false }
        return !theirs.isEmpty && !theirs.contains(mine) && !pointed.contains(mine)
    }
}

/// 期限の中の、日や時刻のまとまり。「今週中に確認します。来週の金曜は休みです」から「来週中」「今週の金曜」を作らせないために、
/// 語が会議のどこかにあるかではなく、何と組になって出てきたかを見る
struct MinutesDue {
    /// 大きい順
    enum Slot: Int, Comparable {
        case year, term, month, week, day, weekday, relativeDay, part, dayPart, hour, minute
        static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }
    }

    struct Phrase {
        var slots: [Slot: String] = [:]
        var bound: DueBound?
    }

    private(set) var phrases: [Phrase] = []
    /// 日や時刻として読めなかった残り（リリース前、1週間以内、年内）と、その向き
    private(set) var rest: [(word: String, bound: DueBound?)] = []
    /// 書き方をそろえた文
    let text: String
    /// 日付として読めなかった英単語
    let words: [String]
    let wordBounds: [(word: String, bound: DueBound)]

    /// 期限と比べる、会議の文のまとまり（根拠の近くか、会議の全体）
    struct Spoken {
        let phrases: [Phrase]
        let text: String
        let words: Set<String>
        let bounds: [String: Set<DueBound>]
        /// 「定例の後に話します。それまでに見ておいて」。何を指すかは読まず、近くの日や出来事のどれにも、その向きがあるとみなす
        let pointed: Set<DueBound>

        init(_ said: [MinutesDue]) {
            phrases = said.flatMap(\.phrases)
            text = said.map(\.text).joined(separator: "\n")
            words = Set(said.flatMap(\.words).flatMap { [$0, MinutesText.stem($0)] })
            bounds = Dictionary(said.flatMap(\.wordBounds).map { (MinutesText.stem($0.word), [$0.bound]) }, uniquingKeysWith: { $0.union($1) })
            pointed = Set(text.matches(of: Pattern.pointed).map { $0.output.1 ?? $0.output.2 == nil ? .after : .before })
        }
    }

    /// raw は書かれたままの文。isDue は、期限の欄に書かれた文か
    init(_ raw: String, isDue: Bool = false) {
        let english = EnglishDates(raw, isDue: isDue)
        (text, words, wordBounds) = (Self.unify(MinutesText.normalize(english.text)), english.words, english.bounds)
        var left = "", current = Phrase(), next: DueBound?, tail = text[...]
        func close() {
            if !current.slots.isEmpty { phrases.append(current) }
            current = Phrase()
        }
        while !tail.isEmpty {
            if let (atoms, length) = Self.atoms(tail, after: current.slots) {
                // 「3月4月」のように同じ大きさの語が続いたら、別のまとまり
                if atoms.contains(where: { current.slots[$0.key] != nil }) { close() }
                if current.slots.isEmpty { (current.bound, next) = (next, nil) }
                current.slots.merge(atoms) { $1 }
                left += " "
                tail = tail.dropFirst(length)
                if tail.first == "の" || tail.first == ",", Self.atoms(tail.dropFirst(), after: current.slots) != nil { tail = tail.dropFirst() }
                continue
            }
            if !current.slots.isEmpty {
                if let (bound, length) = DueBound.leading(tail) {
                    current.bound = bound
                    tail = tail.dropFirst(length)
                } else if let vague = ["頃", "ごろ", "中"].first(where: tail.hasPrefix) {
                    // 「今日中」は今日、「年末頃」は年末と比べる
                    tail = tail.dropFirst(vague.count)
                }
                close()
                left += " "
                continue
            }
            let c = tail.removeFirst()
            next = [DueBound.before, .after].first { $0.mark == String(c) }
            left.append(c)
        }
        close()
        rest = left.matches(of: Pattern.rest).compactMap { m in
            let word = m.output.1.trimmingCharacters(in: CharacterSet(charactersIn: ".~:/-"))
            guard !word.isEmpty else { return nil }
            // 「1週間後」は、数字と合わせて 1 つの語。「事前」「今後」も分けない
            if !word.contains(where: \.isNumber), let end = word.firstMatch(of: Pattern.bound), word.distance(from: word.startIndex, to: end.range.lowerBound) > 1 {
                return (String(word[..<end.range.lowerBound]), end.output.1 == nil ? .after : .before)
            }
            return (word, m.output.2 == nil ? nil : .before)
        }
    }

    /// 同じ意味の書き方をそろえる（3か月・3ヶ月・3カ月、今年中・年内、締め切り・締切、二三日・2〜3日）
    private static func unify(_ text: String) -> String {
        var text = text.replacing(Pattern.months, with: { "\($0.output.1)ヶ月" }).replacing(Pattern.ofBound, with: { $0.output.1 + $0.output.2 })
        for (from, to) in [("今年中", "年内"), ("本年中", "年内"), ("正午", "12時"), ("締め切り", "締切"), ("締切り", "締切"), ("〆切", "締切"), ("この後", "このあと"),
                           ("本年度", "今年度"), ("上半期", "上期"), ("下半期", "下期"), ("なるべく早く", "至急"), ("できるだけ早く", "至急"), ("なる早", "至急"), ("早急", "至急")] { text = text.replacing(from, with: to) }
        // 「2、3日」を 3 日と読まないように、日付として読まない形（二三日）にする
        return text.replacing(Pattern.fewDays) { m in
            guard let a = Int(m.output.2), let b = Int(m.output.3), b == a + 1 else { return String(m.output.0) }
            return m.output.1 + ["一", "二", "三", "四", "五", "六", "七", "八", "九"][(a - 1)...(b - 1)].joined() + "日"
        }
    }

    /// 正規表現は、書いた場所で作ると、呼ぶたびに作り直される。1 時間の会議では、ここだけで何万回にもなる
    private enum Pattern {
        static let rest = #/([\p{Han}\p{Katakana}ーa-z0-9.~:\/%\-]+)(まで)?/#
        static let pointed = #/(?:それ|そこ|そのとき|その時)(?:(まで|より前)|以降|より後)|(その前に)/#
        static let bound = #/(?:(以前|前)|以降|以後|後)$/#
        /// 「定例の後」と「定例後」
        static let ofBound = #/([\p{Han}\p{Katakana}ー])の((?:前|後)(?![後半回提日倒ろ任]))/#
        static let months = #/(\d)(?:か|カ|ヵ|ケ|ヶ|箇|個)月/#
        static let fewDays = #/(^|[^\d月\/.,~])([1-8])[,~]([2-9])日/#
        static let year = #/(\d{4})年/#
        static let month = #/(\d{1,2})月(?!間)/#
        static let slashed = #/(\d{1,2})\/(\d{1,2})(?![\d\/])日?/#
        static let day = #/(\d{1,2})日(?!間|後|以内|以上|前|目|ほど|くらい|ぐらい|程|分)/#
        static let time = #/(\d{1,2})(?:時(?!間)(?:(半)|(\d{1,2})分)?|:(\d{2}))/#
        static let shifted = #/(?:再来|今|来|先|翌)(週|月)/#
        static let shiftedYear = #/(?:再来|今|来|昨|去|翌)年度?/#
        static let term = #/[上下]期/#
        static let relative = #/今日|本日|明日|あした|明後日|あさって|昨日|当日/#
        static let weekday = #/([月火水木金土日])曜日?/#
        static let part = #/(週|月|年度|年)(末|初|明け|頭)め?/#
        static let dayPart = #/午前中?|午後|朝|昼|夕方|夜|深夜/#
        static let within = #/中旬|上旬|下旬|初旬|前半|後半|半ば|末|頭|初め|はじめ|明け|中|内|いっぱい/#
        static let scripts = #/\p{Han}+|[\p{Katakana}ー]+|[a-z]+/#
    }

    private static func atoms(_ text: Substring, after current: [Slot: String]) -> ([Slot: String], Int)? {
        guard let first = text.first, first.isNumber || "今来再先翌本明昨去当あ月火水木金土日週年午朝昼夕夜深末頭初は中内上下前後半い".contains(first) else { return nil }
        if let m = text.prefixMatch(of: Pattern.year) { return ([.year: String(m.output.1)], m.output.0.count) }
        if let m = text.prefixMatch(of: Pattern.month) { return ([.month: String(m.output.1)], m.output.0.count) }
        if let m = text.prefixMatch(of: Pattern.slashed) { return ([.month: String(m.output.1), .day: String(m.output.2)], m.output.0.count) }
        if let m = text.prefixMatch(of: Pattern.day) { return ([.day: String(m.output.1)], m.output.0.count) }
        if let m = text.prefixMatch(of: Pattern.time), let hour = Int(m.output.1) {
            var out: [Slot: String] = [.hour: String(hour % 12)]
            if let minute = m.output.2 != nil ? "30" : (m.output.3 ?? m.output.4).map(String.init), minute != "00" { out[.minute] = minute }
            // 13 時からは午後と決まる。書いてはいないので、食い違いを見るときだけに使う
            if hour > 12 { out[.dayPart] = "(午後)" }
            return (out, m.output.0.count)
        }
        if let m = text.prefixMatch(of: Pattern.shifted) { return ([m.output.1 == "週" ? .week : .month: String(m.output.0)], m.output.0.count) }
        if let m = text.prefixMatch(of: Pattern.shiftedYear) { return ([.year: m.output == "去年" ? "昨年" : String(m.output)], m.output.count) }
        if let m = text.prefixMatch(of: Pattern.term) { return ([.term: String(m.output)], m.output.count) }
        if let m = text.prefixMatch(of: Pattern.relative) {
            let word = String(m.output)
            return ([.relativeDay: ["本日": "今日", "あした": "明日", "あさって": "明後日"][word] ?? word], word.count)
        }
        if let m = text.prefixMatch(of: Pattern.weekday) { return ([.weekday: String(m.output.1)], m.output.0.count) }
        if let m = text.prefixMatch(of: Pattern.part) { return ([.part: String(m.output.1 + m.output.2)], m.output.0.count) }
        if let m = text.prefixMatch(of: Pattern.dayPart) { return ([.dayPart: m.output.hasPrefix("午前") ? "午前" : String(m.output)], m.output.count) }
        // 「中」や「末」は、週・月・年のすぐ後にあるときだけ
        guard let unit = current[.week] != nil ? "週" : current[.month] != nil ? "月" : current[.year].map({ $0.hasSuffix("度") ? "年度" : "年" }), current[.part] == nil, current[.day] == nil, current[.weekday] == nil,
              let m = text.prefixMatch(of: Pattern.within) else { return nil }
        let word = String(m.output)
        let part = ["いっぱい": "中", "内": "中", "末": unit + "末", "頭": unit + "頭", "初め": unit + "頭", "はじめ": unit + "頭", "明け": unit + "明け"][word] ?? word
        return ([.part: part], word.count)
    }

    /// 会議に出てくる言い方だけでできていて、向きが逆でないか。
    /// 別々に出てきた語は、つなげてよい（「来週の水曜は？」「金曜で」→ 来週の金曜）
    func isSpoken(in said: Spoken) -> Bool {
        // かなだけの期限（このあとすぐ、あとで）は、そのまま出てくるか
        if phrases.isEmpty, rest.isEmpty, words.isEmpty {
            let plain = text.hasSuffix("に") ? String(text.dropLast()) : text
            return plain.count > 1 && said.text.contains(plain)
        }
        return phrases.allSatisfy { due in
            // 「今月末」は、「月末」とだけ言うことが多い
            let required = due.slots.filter { slot, value in !value.hasPrefix("(") && !(value.hasPrefix("今") && slot < .day && due.slots[.part]?.hasSuffix("末") == true) }
            func isSame(_ slot: Slot, _ value: String, _ phrase: Phrase) -> Bool { phrase.slots[slot].map { $0 == value || $0 == "(\(value))" } ?? false }
            var found = said.phrases.filter { phrase in required.allSatisfy { isSame($0.key, $0.value, phrase) } && Self.agrees(due.slots, phrase.slots, above: nil) }
            if found.isEmpty {
                for (slot, value) in required {
                    let part = said.phrases.filter { isSame(slot, value, $0) && Self.agrees(due.slots, $0.slots, above: slot) }
                    guard !part.isEmpty else { return false }
                    found += part
                }
            }
            return !DueBound.isReversed(due.bound, found.compactMap(\.bound), pointed: said.pointed)
        } && rest.allSatisfy { word, bound in
            let isFound = MinutesText.contains(said.text, word)
                // 数字の付いた言い方（1週間以内）は、そのまま出てくるものだけ
                || !word.contains(where: \.isNumber) && word.matches(of: Pattern.scripts).allSatisfy { Self.isRephrased($0.output, said.text) }
            return isFound && (bound == nil || !DueBound.isReversed(bound, said.text.ranges(of: word).compactMap { DueBound.leading(said.text[$0.upperBound...])?.bound }, pointed: said.pointed))
        } && Self.isSpoken(words, said.words) && wordBounds.allSatisfy { !DueBound.isReversed($0.bound, said.bounds[MinutesText.stem($0.word)] ?? [], pointed: said.pointed) }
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
    private static func agrees(_ a: [Slot: String], _ b: [Slot: String], above: Slot?) -> Bool {
        func kind(_ slot: Slot, _ value: String) -> String {
            slot == .dayPart ? (["午前", "朝"].contains(value) ? "午前" : "午後") : value
        }
        return a.allSatisfy { slot, value in
            if let above, slot >= above { return true }
            return b[slot].map { kind(slot, $0) == kind(slot, value) } ?? true
        }
    }
}
