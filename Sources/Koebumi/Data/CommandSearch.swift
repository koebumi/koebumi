import Foundation

/// 検索で比べるための表記。全角・半角、大文字・小文字、カタカナ・ひらがなの違いをなくす。
/// 履歴が数千件でも入力を待たせないよう、UTF-8 のバイト列で持って比べる。
struct SearchText: Sendable, Equatable {
    let bytes: [UInt8]

    init(_ s: String) { bytes = Array(Self.fold(s).utf8) }

    var isEmpty: Bool { bytes.isEmpty }

    static func fold(_ s: String) -> String {
        // NFKC で幅と合成済みの文字をそろえてから、かなと大文字をそろえる
        var out = String.UnicodeScalarView()
        for scalar in s.precomposedStringWithCompatibilityMapping.lowercased().unicodeScalars {
            switch scalar.value {
            case 0x30A1...0x30F6, 0x30FD, 0x30FE: out.append(Unicode.Scalar(scalar.value - 0x60)!)
            default: out.append(scalar)
            }
        }
        return String(out)
    }

    func hasPrefix(_ other: SearchText) -> Bool { bytes.starts(with: other.bytes) }

    func contains(_ other: SearchText) -> Bool {
        guard !other.isEmpty, other.bytes.count <= bytes.count else { return false }
        return bytes.withUnsafeBytes { hay in
            other.bytes.withUnsafeBytes { needle in
                memmem(hay.baseAddress!, hay.count, needle.baseAddress!, needle.count) != nil
            }
        }
    }

    /// 漢字を含む文の読み（履歴 → りれき）。漢字がなければ、表記と同じなので nil
    static func reading(_ s: String) -> SearchText? {
        guard s.unicodeScalars.contains(where: { isKanji($0) }) else { return nil }
        let source = s as NSString
        let tokenizer = CFStringTokenizerCreate(nil, source, CFRange(location: 0, length: source.length),
                                                kCFStringTokenizerUnitWord, Locale(identifier: "ja") as CFLocale)
        var out = ""
        var end = 0
        while CFStringTokenizerAdvanceToNextToken(tokenizer) != [] {
            let r = CFStringTokenizerGetCurrentTokenRange(tokenizer)
            if r.location > end { out += source.substring(with: NSRange(location: end, length: r.location - end)) }
            end = r.location + r.length
            let surface = source.substring(with: NSRange(location: r.location, length: r.length))
            if surface.unicodeScalars.contains(where: { isKanji($0) }),
               let latin = CFStringTokenizerCopyCurrentTokenAttribute(tokenizer, kCFStringTokenizerAttributeLatinTranscription) as? String,
               let kana = latin.applyingTransform(.latinToHiragana, reverse: false) {
                out += kana
            } else {
                out += surface
            }
        }
        if end < source.length { out += source.substring(from: end) }
        return SearchText(out)
    }

    private static func isKanji(_ u: Unicode.Scalar) -> Bool {
        (0x4E00...0x9FFF).contains(u.value) || (0x3400...0x4DBF).contains(u.value) || u.value == 0x3005
    }
}

/// ⌘K の窓に出す候補の 1 つ。選んだときに何をするかは id から決める（UI/CommandCatalog.swift）
struct CommandItem: Identifiable, Equatable, Sendable {
    /// 並び順は、同じくらいよく合ったときにまとまりを出す順
    enum Kind: Int, CaseIterable, Sendable { case action, page, setting, dictionary, history }

    var id: String
    var kind: Kind
    var title: String
    var subtitle: String? = nil
    var symbol: String
    /// 表示しないが、検索で拾う語
    var keywords: [String] = []
    /// 履歴の日時
    var date: Date? = nil
}

/// 比べる形にした候補
struct IndexedCommand: Sendable {
    var item: CommandItem
    fileprivate var title: SearchText
    fileprivate var titleReading: SearchText?
    fileprivate var keywords: [SearchText]
    fileprivate var details: [SearchText]

    /// 読みは文の解析が要り、1 件に 0.3 ミリ秒ほどかかるので、窓では後から足す（withReading）
    init(_ item: CommandItem, reading: Bool = true) {
        self.item = item
        title = SearchText(item.title)
        keywords = item.keywords.map { SearchText($0) }
        details = item.subtitle.map { [SearchText($0)] } ?? []
        if reading { self = withReading() }
    }

    func withReading() -> IndexedCommand {
        var copy = self
        copy.titleReading = SearchText.reading(item.title)
        // 履歴の keywords は整形前の全文で、読みは表に出る文とほぼ同じになるので作らない
        if item.kind != .history { copy.keywords += item.keywords.compactMap { SearchText.reading($0) } }
        return copy
    }
}

/// 合い方の良さ。小さいほど先に出す
enum MatchQuality: Int, Comparable, Sendable {
    case exact, titlePrefix, titleContains, readingPrefix, readingContains, keywordPrefix, keywordContains, detailContains, homophone

    static func < (a: MatchQuality, b: MatchQuality) -> Bool { a.rawValue < b.rawValue }
}

struct CommandGroup: Identifiable, Equatable, Sendable {
    var kind: CommandItem.Kind?  // nil は最近使ったもの
    var items: [CommandItem]
    var id: Int { kind?.rawValue ?? -1 }
}

enum CommandSearch {
    /// まとまりごとに出す件数の上限
    static func limit(_ kind: CommandItem.Kind) -> Int {
        switch kind {
        case .action, .page: return 5
        case .setting, .history: return 6
        case .dictionary: return 4
        }
    }

    /// 空白で区切った語のすべてに合う候補を、種類ごとにまとめて返す。いちばんよく合った候補を含む種類が先頭に来る。
    /// 合い方が同じなら、最近使ったものを先にする
    static func search(_ query: String, in commands: [IndexedCommand], recent: [String] = []) -> [CommandGroup] {
        let terms = Self.terms(query)
        guard !terms.isEmpty else { return suggestions(commands.map(\.item), recent: recent) }
        let recency = Dictionary(recent.enumerated().map { ($1, $0) }, uniquingKeysWith: min)

        struct Hit {
            var item: CommandItem
            var quality: MatchQuality
            var recency: Int
            var order: Int
        }
        func better(_ a: Hit, _ b: Hit) -> Bool {
            (a.quality.rawValue, a.recency, a.order) < (b.quality.rawValue, b.recency, b.order)
        }
        var hits: [CommandItem.Kind: [Hit]] = [:]
        for (order, command) in commands.enumerated() {
            guard let quality = quality(of: command, terms: terms) else { continue }
            hits[command.item.kind, default: []].append(Hit(item: command.item, quality: quality, recency: recency[command.item.id] ?? .max, order: order))
        }
        return hits
            .map { kind, list in (kind, list.sorted(by: better)) }
            .sorted { a, b in
                let x = a.1[0], y = b.1[0]
                if x.quality != y.quality { return x.quality < y.quality }
                if x.recency != y.recency { return x.recency < y.recency }
                return a.0.rawValue < b.0.rawValue
            }
            .map { kind, list in CommandGroup(kind: kind, items: list.prefix(limit(kind)).map(\.item)) }
    }

    /// まだ何も入力していないとき。最近使ったものと、操作・画面を出す
    static func suggestions(_ items: [CommandItem], recent: [String]) -> [CommandGroup] {
        let byID = Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let used = recent.compactMap { byID[$0] }.prefix(4)
        let usedIDs = Set(used.map(\.id))
        var groups: [CommandGroup] = used.isEmpty ? [] : [CommandGroup(kind: nil, items: Array(used))]
        for kind in [CommandItem.Kind.action, .page] {
            let rest = items.filter { $0.kind == kind && !usedIDs.contains($0.id) }.prefix(limit(kind))
            if !rest.isEmpty { groups.append(CommandGroup(kind: kind, items: Array(rest))) }
        }
        return groups
    }

    /// 1 行に出す文。先頭から出すと合った所が欄に入らないときだけ、前を「…」で省く。
    /// fits は、その文字が欄に収まるかを返す
    static func excerpt(_ text: String, around query: String, fits: (String) -> Bool) -> String {
        guard let first = query.split(whereSeparator: \.isWhitespace).first,
              let range = text.range(of: first, options: [.caseInsensitive, .widthInsensitive]),
              // 後ろが切れるときは、末尾にも「…」が付く
              !fits(text[..<range.upperBound] + (range.upperBound < text.endIndex ? "…" : "")) else { return text }
        // 分かち書きの文は、単語の途中から始めない
        func wordStart(_ i: String.Index) -> String.Index {
            guard i > text.startIndex, i < range.lowerBound, !text[text.index(before: i)].isWhitespace,
                  let space = text[i..<range.lowerBound].firstIndex(where: \.isWhitespace) else { return i }
            return text.index(after: space)
        }
        // 合った所の 10 文字前から出す。残りがすべて入って幅が余るなら、余った分だけ前を増やす
        let near = text.index(range.lowerBound, offsetBy: -10, limitedBy: text.startIndex) ?? text.startIndex
        var low = 0, high = text.distance(from: text.startIndex, to: near)
        while low < high {
            let mid = (low + high) / 2
            if fits("…" + text[text.index(text.startIndex, offsetBy: mid)...]) { high = mid } else { low = mid + 1 }
        }
        return "…" + text[wordStart(text.index(text.startIndex, offsetBy: low))...]
    }

    struct Term: Sendable {
        var text: SearchText
        var reading: SearchText?
    }

    static func terms(_ query: String) -> [Term] {
        query.split(whereSeparator: \.isWhitespace).map { Term(text: SearchText(String($0)), reading: SearchText.reading(String($0))) }
            .filter { !$0.text.isEmpty }
    }

    /// すべての語のうち、いちばん弱い合い方。1 つでも合わなければ nil
    static func quality(of command: IndexedCommand, terms: [Term]) -> MatchQuality? {
        var worst = MatchQuality.exact
        for term in terms {
            guard let q = quality(of: command, term: term) else { return nil }
            worst = max(worst, q)
        }
        return worst
    }

    private static func quality(of c: IndexedCommand, term: Term) -> MatchQuality? {
        let q = term.text
        if c.title == q { return .exact }
        if c.title.hasPrefix(q) { return .titlePrefix }
        if c.title.contains(q) { return .titleContains }
        if let r = c.titleReading {
            if r.hasPrefix(q) { return .readingPrefix }
            if r.contains(q) { return .readingContains }
        }
        if c.keywords.contains(where: { $0.hasPrefix(q) }) { return .keywordPrefix }
        if c.keywords.contains(where: { $0.contains(q) }) { return .keywordContains }
        if c.details.contains(where: { $0.contains(q) }) { return .detailContains }
        // 漢字で探したとき、別の漢字やかなで書いてあるものも読みで拾う（渡辺 → 渡邉・わたなべ）。1 文字の読みは当たりすぎるので使わない
        if let reading = term.reading, reading.bytes.count >= 6 {
            if c.titleReading?.contains(reading) == true || c.title.contains(reading)
                || c.keywords.contains(where: { $0.contains(reading) }) { return .homophone }
        }
        return nil
    }
}

/// 最近使った候補の id（新しい順）
enum RecentCommands {
    static let limit = 12

    static func adding(_ id: String, to list: [String]) -> [String] {
        Array(([id] + list.filter { $0 != id }).prefix(limit))
    }
}

/// ⌘K の窓で、文字以外のキーをどう扱うか
enum PaletteKey: Equatable {
    case up, down, submit, close
    /// 何もしない
    case ignore

    /// 変換中（未確定の文字があるとき）は nil を返し、キーを日本語入力に任せる。
    /// Tab は、任せると入力が窓の後ろの画面へ移るので、候補の移動に使い、変換中は何もしない
    static func action(for selector: Selector, composing: Bool) -> PaletteKey? {
        let name = NSStringFromSelector(selector)
        guard !composing else { return ["insertTab:", "insertBacktab:"].contains(name) ? .ignore : nil }
        switch name {
        case "moveUp:", "insertBacktab:": return .up
        case "moveDown:", "insertTab:": return .down
        case "insertNewline:": return .submit
        case "cancelOperation:": return .close
        default: return nil
        }
    }

    /// 端まで行ったら反対の端に回る
    static func move(_ index: Int, by offset: Int, count: Int) -> Int {
        guard count > 0 else { return 0 }
        return ((index + offset) % count + count) % count
    }
}

/// 候補を裏で比べる形にして探す。比べる形は、窓を開き直しても使い回す
actor CommandIndex {
    static let shared = CommandIndex()

    /// 候補の出どころ。数の少ないものから順に用意する
    enum Part: CaseIterable { case fixed, dictionary, history }

    private var parts: [Part: [IndexedCommand]] = [:]
    /// 読みまで用意できたもの
    private var cache: [Part: [String: IndexedCommand]] = [:]
    private var generation: [Part: Int] = [:]

    /// 候補を入れ替える。表記ではすぐに探せる。読みでも探せるようにするには、続けて addReadings を呼ぶ
    func load(_ items: [CommandItem], as part: Part) {
        generation[part, default: 0] += 1
        let old = cache[part] ?? [:]
        var kept: [String: IndexedCommand] = [:]
        parts[part] = items.map { item in
            guard let ready = old[item.id], ready.item == item else { return IndexedCommand(item, reading: false) }
            kept[item.id] = ready
            return ready
        }
        // 消した履歴の文が残らないように、いまある候補の分だけを残す
        cache[part] = kept
    }

    /// 読みを少しずつ足す。足し終えるまで待たずに探せる。途中で候補が入れ替わったら、そこでやめる
    func addReadings(to part: Part) async {
        let mine = generation[part]
        for i in (parts[part] ?? []).indices {
            guard let command = parts[part]?[i], cache[part]?[command.item.id] == nil else { continue }
            let ready = command.withReading()
            parts[part]?[i] = ready
            cache[part]?[command.item.id] = ready
            if i % 20 == 19 {
                await Task.yield()
                guard generation[part] == mine else { return }
            }
        }
    }

    func search(_ query: String, recent: [String]) -> [CommandGroup] {
        CommandSearch.search(query, in: Part.allCases.flatMap { parts[$0] ?? [] }, recent: recent)
    }
}
