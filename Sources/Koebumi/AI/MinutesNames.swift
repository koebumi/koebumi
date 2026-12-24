import Foundation

/// 会議の文から、名前として出てくる語を探す。文字が並んでいるだけでは、「リンク」のリンや「つもりです」のもりも名前になる。
/// 名前の切れ目を、文字の種類で見る。人名の一覧は持たない
struct MinutesNames {
    /// 小文字と半角にそろえた文と、字ごとの場所
    private let chars: [Character]
    private let places: [Character: [Int]]
    /// 大文字で始まる英単語（小文字にして持つ）。文の頭だけに出るものは、普通の語のことがあるので分ける
    private var capitalized: Set<String> = []
    private var heads: Set<String> = []
    private var lowercased: Set<String> = []

    init(_ raw: String) {
        let cased = Array(raw.precomposedStringWithCompatibilityMapping)
        let lower = cased.map { Character($0.lowercased()) }
        chars = lower
        places = Dictionary(grouping: lower.indices.filter { lower[$0].isLetter }) { lower[$0] }
        func isLatin(_ i: Int) -> Bool { cased.indices.contains(i) && cased[i].isLetter && cased[i].unicodeScalars.first!.value < 0x2E80 }
        var i = 0
        while i < cased.count {
            guard isLatin(i) else {
                i += 1
                continue
            }
            let start = i
            while isLatin(i) || isLatin(i - 1) && isLatin(i + 1) && cased[i] == "-" { i += 1 }
            let word = String(chars[start..<i])
            var before = start - 1
            while before >= 0, cased[before] == " " { before -= 1 }
            // 「Tim, can you…」は、呼びかけ。「timさん」は、小文字でも名前
            if !cased[start].isUppercase {
                lowercased.insert(word)
                if isTitle(at: i) { capitalized.insert(word) }
            } else if before >= 0 && !".!?:。\n".contains(cased[before]) || i < cased.count && cased[i] == "," || isTitle(at: i) || word.count > 1 && cased[start..<i].allSatisfy(\.isUppercase) {
                capitalized.insert(word)
            } else {
                heads.insert(word)
            }
        }
    }

    /// 名前にも普通の語にもなる語。文の頭では、どちらか分からない（Will you do it?）
    private static let ordinary: Set<String> = [
        "will", "mark", "may", "bill", "pat", "rob", "sue", "grant", "frank", "grace", "hope", "joy", "art", "drew", "chase", "dawn", "rose", "ray", "chip", "skip", "miles", "june", "april", "august", "summer", "faith", "max", "guy", "dean",
    ]

    /// 人の名前ではない担当。小文字で書くのが普通なので、小文字でもよい
    private static let groups: Set<String> = [
        "everyone", "everybody", "team", "marketing", "sales", "engineering", "design", "support", "legal", "finance", "accounting", "operations", "management", "product", "security",
    ]

    func isEnglishName(_ word: String) -> Bool {
        Self.groups.contains(word) && lowercased.contains(word) || capitalized.contains(word) || heads.contains(word) && !lowercased.contains(word) && !Self.ordinary.contains(word)
    }

    // MARK: - 日本語の名前

    private static let titles = ["さん", "さま", "様", "くん", "君", "ちゃん", "氏", "先生", "部長", "課長", "係長", "室長", "社長", "専務", "常務", "主任", "店長", "リーダー", "マネージャー", "チーム", "グループ", "メンバー", "担当", "側"]
    /// 名前の前後に、助詞なしで付く日付（来週林さんが、田中明日来ます）
    private static let days = ["今日", "本日", "明日", "昨日", "今週", "来週", "先週", "今月", "来月", "先月", "今回", "次回", "今年", "来年"]

    private func isTitle(at i: Int) -> Bool { starts(Self.titles, at: chars.indices.contains(i) && chars[i] == " " ? i + 1 : i) }

    private func starts(_ words: [String], at i: Int) -> Bool {
        chars.indices.contains(i) && words.contains { chars[i...].starts(with: $0) }
    }

    /// name が、名前の切れ目で出てくるか。間の空白と「・」は、あってもなくてもよい（田中 太郎）
    func contains(_ name: String) -> Bool {
        let name = name.precomposedStringWithCompatibilityMapping.lowercased().filter(\.isLetter).map { $0 }
        guard let first = name.first, let last = name.last, name.count > 1 || MinutesText.isHan(first) else { return false }
        return places[first, default: []].contains { start in
            var i = start + 1
            for c in name.dropFirst() {
                while i < chars.count, !chars[i].isLetter, chars[i] != "\n" { i += 1 }
                guard i < chars.count, chars[i] == c else { return false }
                i += 1
            }
            return isEdge(first, before: start, isShort: name.count == 1) && isEdge(last, after: i, isShort: name.count == 1)
        }
    }

    private func isEdge(_ first: Character, before start: Int, isShort: Bool) -> Bool {
        guard start > 0 else { return true }
        let previous = chars[start - 1]
        switch Kind(first) {
        case .katakana: return Kind(previous) != .katakana
        // 大和田の中の和田は見分けない。1 文字の姓だけは、ほかの姓の一部のことが多い（小林）
        case .han: return !isShort || Kind(previous) != .han || start > 1 && starts(Self.days, at: start - 2)
        // 「そのもりさん」のように、かなに続くこともある。敬称がなければ、isEdge(after:) が断る
        case .hiragana: return Kind(previous) != .hiragana || isTitled(from: start)
        case .other: return true
        }
    }

    private func isEdge(_ last: Character, after end: Int, isShort: Bool) -> Bool {
        guard end < chars.count, !isTitle(at: end) else { return true }
        let next = chars[end]
        switch Kind(last) {
        case .katakana: return Kind(next) != .katakana
        case .han:
            if isShort, Kind(next) == .hiragana { return starts(["が", "は", "に", "も", "と", "です"], at: end) }
            return Kind(next) != .han || starts(Self.days, at: end)
        case .hiragana: return Kind(next) != .hiragana || starts(["が", "は", "に", "も", "と", "で"], at: end)
        case .other: return true
        }
    }

    /// すぐ後のかなの並びが、敬称で終わる名前か（もりさん）
    private func isTitled(from start: Int) -> Bool {
        (start + 2...start + 5).contains(where: isTitle)
    }

    private enum Kind {
        case katakana, hiragana, han, other

        init(_ c: Character) {
            switch c.unicodeScalars.first!.value {
            case 0x30A1...0x30FA, 0x30FC: self = .katakana
            case 0x3041...0x309F: self = .hiragana
            case 0x3005: self = .han
            default: self = MinutesText.isHan(c) ? .han : .other
            }
        }
    }
}
