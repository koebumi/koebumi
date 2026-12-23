import Combine
import Foundation

struct DictionaryEntry: Codable, Identifiable, Equatable {
    enum Source: String, Codable { case manual, auto }

    var id = UUID()
    var term: String
    var source: Source
    var createdAt = Date()
    /// 音声認識での聞き取られ方（自動追加では直される前の語）。カンマか読点で区切って複数書ける。
    var replaced: String?
    /// 自動で追加した語に、手で足した聞き取られ方。replaced にも同じものを入れておく（前の版は replaced だけを読む）
    var heardByHand: [String]?
    /// 手で登録した語に、自動で学んで足した聞き取られ方。印のないものは、手で登録したものとみなす
    var heardByLearning: [String]?

    var aliases: [String] {
        Self.splitHeard(replaced ?? "").filter { $0 != term }
    }

    /// 手で登録した聞き取られ方か。同音語がありうるものでも、認識結果を必ず置き換える
    func isByHand(_ heard: String) -> Bool {
        switch source {
        case .manual: return heardByLearning?.contains(heard) != true
        case .auto: return heardByHand?.contains(heard) == true
        }
    }

    /// カンマか読点で区切った聞き取られ方を分ける。同じものは 1 つにまとめる
    static func splitHeard(_ text: String) -> [String] {
        text.split(whereSeparator: { ",、，".contains($0) || $0.isNewline })
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .reduce(into: []) { if !$1.isEmpty, !$0.contains($1) { $0.append($1) } }
    }

    /// 聞き取られ方の一覧を入れ替える。byHand は、いま手で足したもの。byLearning は、いま自動で学んだもの
    mutating func setHeard(_ list: [String], byHand added: [String] = [], byLearning learned: [String] = []) {
        replaced = list.isEmpty ? nil : list.joined(separator: ", ")
        let hand = list.filter { added.contains($0) || (isByHand($0) && !learned.contains($0)) }
        let rest = list.filter { !hand.contains($0) }
        switch source {
        case .manual: heardByLearning = rest.isEmpty ? nil : rest
        case .auto: heardByHand = hand.isEmpty ? nil : hand
        }
    }

    /// 入力欄に書いた聞き取られ方を、今ある一覧の後ろに足す。同じものと、単語そのものは足さない
    static func addingHeard(_ text: String, to list: [String], term: String) -> [String] {
        var out = list
        for heard in splitHeard(text) where heard != term && !out.contains(heard) { out.append(heard) }
        return out
    }
}

enum DictionaryFilter: String, CaseIterable, Identifiable {
    case all, auto, manual
    var id: String { rawValue }
    var title: String {
        switch self {
        case .all: return t("すべて", "All")
        case .auto: return t("自動追加", "Auto-added")
        case .manual: return t("手動追加", "Manually added")
        }
    }
}

/// 個人辞書。音声認識のヒント（contextual strings / prompt）と整形時の綴り指定に使う。
/// エージェントが動かす CLI（`Koebumi --dictionary add`）も同じファイルに書くので、書き換える前と知らせを受けたときに読み直す。
@MainActor
final class DictionaryStore: ObservableObject {
    static let shared = DictionaryStore()

    /// CLI が辞書を書き換えたことを、動いているアプリに知らせる
    static let changedNotification = Notification.Name("io.github.koebumi.Koebumi.dictionaryChanged")

    enum AddResult: Equatable {
        case added
        /// 既にある語に、新しい聞き取られ方だけを足した
        case addedHeard([String])
        case unchanged
        /// 空か、長すぎる（80 文字まで）
        case invalid
    }

    @Published private(set) var entries: [DictionaryEntry] = []
    /// nil ならファイルに読み書きしない（テスト用）
    private let file: URL?
    /// 最後に読んだか書いたときのファイルの更新日時。違っていれば、ほかのプロセスが書き換えている
    private var fileDate: Date?

    init(file: URL? = Storage.file("dictionary.json")) {
        self.file = file
        load()
    }

    private func load() {
        guard let file else { return }
        entries = Storage.load([DictionaryEntry].self, at: file) ?? []
        fileDate = Storage.modificationDate(of: file)
    }

    /// ほかのプロセスがファイルを書き換えていたら読み直す。書き換える前に呼び、古い一覧で上書きしないようにする
    func reloadIfChanged() {
        guard let file, Storage.modificationDate(of: file) != fileDate else { return }
        load()
    }

    /// CLI からの知らせを受けて読み直す（アプリの起動時に呼ぶ）
    func observeOtherProcesses() {
        DistributedNotificationCenter.default().addObserver(forName: Self.changedNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.reloadIfChanged() }
        }
    }

    static func announceChange() {
        DistributedNotificationCenter.default().postNotificationName(changedNotification, object: nil, userInfo: nil, deliverImmediately: true)
    }

    var terms: [String] { entries.map(\.term) }

    /// 聞き取られ方 → 正しい表記（認識結果の置き換えに使う）。
    /// 自動で学んだものは、漢字・ひらがなの聞き取られ方では置き換えない（「公園 → 講演」のような同音語の直しは文脈次第のため）。
    /// 手で登録したものは、どの字でも必ず置き換え、同じ聞き取られ方を自動で学んでいても手で登録した方を使う
    var aliases: [String: String] {
        var map = allAliases.filter { alias, _ in !Self.needsContext(alias) }
        for e in entries.reversed() {
            for a in e.aliases where e.isByHand(a) { map[a] = e.term }
        }
        return map
    }

    /// 置き換えずに、AI に文脈を見て直してもらう聞き取られ方
    var aliasHints: [String: String] {
        let aliases = aliases
        return allAliases.filter { alias, _ in aliases[alias] == nil }
    }

    private var allAliases: [String: String] {
        var map: [String: String] = [:]
        for e in entries.reversed() {
            for a in e.aliases { map[a] = e.term }
        }
        return map
    }

    /// 漢字・ひらがなを含む（同音語がありうる）
    nonisolated static func needsContext(_ alias: String) -> Bool {
        alias.contains { [.han, .kana].contains(CharClass($0)) && !CharClass.isKatakana($0) }
    }

    /// 新しい語を登録したら true
    @discardableResult
    func add(_ term: String, source: DictionaryEntry.Source, replaced: String? = nil) -> Bool {
        register(term, heard: replaced.map { [$0] } ?? [], source: source) == .added
    }

    /// 語を登録する。既にある語なら、まだない聞き取られ方だけを足す。聞き取られ方はカンマか読点で区切ってもよい
    @discardableResult
    func register(_ term: String, heard: [String], source: DictionaryEntry.Source = .manual) -> AddResult {
        reloadIfChanged()
        let trimmed = term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 80 else { return .invalid }
        var newHeard: [String] = []
        for h in heard.flatMap({ $0.split(whereSeparator: { ",、，".contains($0) }) }) {
            let h = h.trimmingCharacters(in: .whitespaces)
            if !h.isEmpty, h != trimmed, !newHeard.contains(h) { newHeard.append(h) }
        }
        if let i = entries.firstIndex(where: { $0.term == trimmed }) {
            // 自動で学んだ聞き取られ方を手でも登録したら、手で足したものとして扱う
            newHeard.removeAll { entries[i].aliases.contains($0) && (source == .auto || entries[i].isByHand($0)) }
            guard !newHeard.isEmpty else { return .unchanged }
            let list = entries[i].aliases
            entries[i].setHeard(list + newHeard.filter { !list.contains($0) },
                                byHand: source == .manual ? newHeard : [], byLearning: source == .auto ? newHeard : [])
            save()
            return .addedHeard(newHeard)
        }
        entries.insert(DictionaryEntry(term: trimmed, source: source, replaced: newHeard.isEmpty ? nil : newHeard.joined(separator: ", ")), at: 0)
        save()
        return .added
    }

    /// 直した語を自動で追加する。辞書が変わったら true（取り消せるのは、ここで変えたものだけ）。
    /// 逆向きの直し（前に覚えた A → B を、B → A と直した）は新しい方を残す。置き換えが行ったり来たりしないように。
    @discardableResult
    func learn(_ term: String, replaced: String) -> Bool {
        reloadIfChanged()
        if entries.contains(where: { $0.term == replaced && $0.aliases.contains(term) && $0.isByHand(term) }) { return false }
        let before = entries
        if removeAlias(term, from: replaced) { save() }
        add(term, source: .auto, replaced: replaced)
        return entries != before
    }

    /// 自動で追加した直しを取り消す（同じ入力の中で、その語をさらに直したか、元に戻したとき）
    func forget(_ term: String, replaced: String) {
        reloadIfChanged()
        if removeAlias(replaced, from: term) { save() }
    }

    /// 自動で学んだ聞き取られ方を外す。自動で追加した語で、ほかに聞き取られ方がなければ語ごと消す
    private func removeAlias(_ alias: String, from term: String) -> Bool {
        guard let i = entries.firstIndex(where: { $0.term == term && $0.aliases.contains(alias) && !$0.isByHand(alias) }) else { return false }
        let rest = entries[i].aliases.filter { $0 != alias }
        if rest.isEmpty, entries[i].source == .auto {
            entries.remove(at: i)
        } else {
            entries[i].setHeard(rest)
        }
        return true
    }

    /// 編集シートで直した内容を反映する。original はシートを開いた時点の語。
    /// 開いている間に CLI や自動追加で足されたものを消さないよう、開いた時点から変えた所だけを、最新の内容に当てる。
    /// typed は、シートの欄に入力した聞き取られ方。自動で学んだものと同じでも、手で足したものとして扱う
    func update(_ original: DictionaryEntry, term: String, heard: [String], typed: [String] = []) {
        reloadIfChanged()
        guard let i = entries.firstIndex(where: { $0.id == original.id }) else { return }
        let trimmed = term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        var entry = entries[i]
        if trimmed != original.term { entry.term = trimmed }
        let before = original.aliases, latest = entries[i].aliases
        let added = heard.filter { (!before.contains($0) || typed.contains($0)) && $0 != entry.term }
        let kept = latest.filter { (heard.contains($0) || !before.contains($0)) && $0 != entry.term }
        entry.setHeard(kept + added.filter { !kept.contains($0) }, byHand: added)
        guard entry != entries[i] else { return }
        entries[i] = entry
        save()
    }

    /// 聞き取られ方を書き換える（辞書の一覧で、その場で足したり消したりするとき）。
    /// ほかで変わった聞き取られ方を消さないよう、足すものと消すものだけを渡す
    func editHeard(_ entry: DictionaryEntry, adding text: String = "", removing removed: String? = nil) {
        reloadIfChanged()
        guard let i = entries.firstIndex(where: { $0.id == entry.id }) else { return }
        let list = DictionaryEntry.addingHeard(text, to: entries[i].aliases.filter { $0 != removed }, term: entries[i].term)
        var entry = entries[i]
        entry.setHeard(list, byHand: DictionaryEntry.splitHeard(text))
        guard entry != entries[i] else { return }
        entries[i] = entry
        save()
    }

    func delete(_ entry: DictionaryEntry) {
        reloadIfChanged()
        entries.removeAll { $0.id == entry.id }
        save()
    }

    /// 語を名前で消す（CLI から）。見つからなければ false
    @discardableResult
    func remove(term: String) -> Bool {
        reloadIfChanged()
        let trimmed = term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard entries.contains(where: { $0.term == trimmed }) else { return false }
        entries.removeAll { $0.term == trimmed }
        save()
        return true
    }

    /// CSV を取り込む。1 列目を単語、3 列目を聞き取られ方として扱い、見出し行（"word" / "term" / "単語"）は飛ばす。
    @discardableResult
    func importCSV(_ text: String) -> Int {
        var count = 0
        for row in Self.parseCSVRows(text) where add(row.term, source: .manual, replaced: row.heard) {
            count += 1
        }
        return count
    }

    func exportCSV() -> String {
        "term,source,heard_as\n" + entries.map {
            "\(Self.csvEscape($0.term)),\($0.source.rawValue),\(Self.csvEscape($0.replaced ?? ""))"
        }.joined(separator: "\n") + "\n"
    }

    nonisolated static func parseCSV(_ text: String) -> [String] {
        parseCSVRows(text).map(\.term)
    }

    nonisolated static func parseCSVRows(_ text: String) -> [(term: String, heard: String?)] {
        var result: [(String, String?)] = []
        for line in text.components(separatedBy: .newlines) {
            let fields = csvFields(line.trimmingCharacters(in: .whitespaces)).map { $0.trimmingCharacters(in: .whitespaces) }
            guard let first = fields.first, !first.isEmpty else { continue }
            if ["word", "term", "単語", "words", "terms"].contains(first.lowercased()) { continue }
            let heard = fields.count >= 3 && !fields[2].isEmpty ? fields[2] : nil
            result.append((first, heard))
        }
        return result
    }

    /// 1 行をカンマで区切る（"..." で囲んだ値の中のカンマと "" に対応）
    nonisolated private static func csvFields(_ line: String) -> [String] {
        var fields: [String] = []
        var value = ""
        var quoted = false
        var chars = line.makeIterator()
        var pending: Character? = nil
        while let c = pending ?? chars.next() {
            pending = nil
            if quoted {
                if c == "\"" {
                    if let next = chars.next() {
                        if next == "\"" { value.append("\"") } else { quoted = false; pending = next }
                    } else {
                        quoted = false
                    }
                } else {
                    value.append(c)
                }
            } else if c == "\"" && value.isEmpty {
                quoted = true
            } else if c == "," {
                fields.append(value)
                value = ""
            } else {
                value.append(c)
            }
        }
        if !line.isEmpty { fields.append(value) }
        return fields
    }

    nonisolated private static func csvEscape(_ s: String) -> String {
        s.contains(",") || s.contains("\"") ? "\"" + s.replacingOccurrences(of: "\"", with: "\"\"") + "\"" : s
    }

    private func save() {
        guard let file else { return }
        Storage.save(entries, at: file)
        fileDate = Storage.modificationDate(of: file)
    }
}
