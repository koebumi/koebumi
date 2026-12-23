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

    /// 読みは文の解析が要るので、数の多い履歴では後から足す（withReading）
    init(_ item: CommandItem, reading: Bool = true) {
        self.item = item
        title = SearchText(item.title)
        titleReading = reading ? SearchText.reading(item.title) : nil
        keywords = item.keywords.map { SearchText($0) }
        details = item.subtitle.map { [SearchText($0)] } ?? []
        if reading {
            keywords += item.keywords.compactMap { SearchText.reading($0) }
        }
    }

    func withReading() -> IndexedCommand {
        var copy = self
        copy.titleReading = SearchText.reading(item.title)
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

    /// 長い文では、合った所が見えるように、その少し手前から出す
    static func excerpt(_ text: String, around query: String) -> String {
        guard let first = query.split(whereSeparator: \.isWhitespace).first,
              let range = text.range(of: first, options: [.caseInsensitive, .widthInsensitive]),
              width(text[..<range.lowerBound]) > 24,
              var start = text.index(range.lowerBound, offsetBy: -10, limitedBy: text.startIndex) else { return text }
        // 分かち書きの文は、単語の途中から始めない
        if !text[text.index(before: start)].isWhitespace, let space = text[start..<range.lowerBound].firstIndex(where: \.isWhitespace) { start = text.index(after: space) }
        return "…" + text[start...]
    }

    /// 全角 1 文字を 1 とした、おおよその幅
    private static func width(_ text: Substring) -> Double {
        text.reduce(0) { $0 + ($1.isASCII ? 0.5 : 1) }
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

    /// 変換中（未確定の文字があるとき）は nil を返し、キーを日本語入力に任せる
    static func action(for selector: Selector, composing: Bool) -> PaletteKey? {
        guard !composing else { return nil }
        switch NSStringFromSelector(selector) {
        case "moveUp:": return .up
        case "moveDown:": return .down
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

    private var fixed: [IndexedCommand] = []
    private var history: [IndexedCommand] = []
    private var cache: [String: IndexedCommand] = [:]
    private var generation = 0

    func load(_ items: [CommandItem]) {
        generation += 1
        fixed = items.map { reuse($0) ?? IndexedCommand($0) }
        for command in fixed { cache[command.item.id] = command }
    }

    /// 履歴はまず表記だけで探せるようにし、読みは少しずつ足す。足し終えるまで待たずに探せる
    func loadHistory(_ items: [CommandItem]) async {
        generation += 1
        let mine = generation
        var pending: [Int] = []
        history = items.enumerated().map { i, item in
            if let old = reuse(item) { return old }
            pending.append(i)
            return IndexedCommand(item, reading: false)
        }
        // 消した履歴の文が残らないようにする
        let live = Set((fixed + history).map(\.item.id))
        cache = cache.filter { live.contains($0.key) }
        for (n, i) in pending.enumerated() {
            if n % 50 == 49 { await Task.yield() }
            guard generation == mine, !Task.isCancelled else { return }
            history[i] = history[i].withReading()
            cache[history[i].item.id] = history[i]
        }
    }

    func search(_ query: String, recent: [String]) -> [CommandGroup] {
        CommandSearch.search(query, in: fixed + history, recent: recent)
    }

    private func reuse(_ item: CommandItem) -> IndexedCommand? {
        guard let old = cache[item.id], old.item == item else { return nil }
        return old
    }
}
