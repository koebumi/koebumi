import Foundation

/// 質問に答えるときの資料の一覧。覚えておくのはファイルの場所だけで、中身は写さない。中身は、足したときと、録音を始めるときに読む
@MainActor
final class CueMaterialStore: ObservableObject {
    static let shared = CueMaterialStore(file: Storage.root.appendingPathComponent("meeting-materials.json"))

    struct Item: Codable, Identifiable, Equatable, Sendable {
        var id = UUID()
        var path: String
        /// 名前や場所を変えたファイルを追うための印
        var bookmark: Data?
    }

    enum State: Equatable, Sendable {
        case reading
        case ready(tokens: Int)
        /// 読めなかった理由。この資料だけを外して、ほかの資料で答える
        case problem(String)
    }

    /// 一覧に載せられる数
    static let maxItems = 50

    @Published private(set) var items: [Item] = []
    @Published private(set) var states: [UUID: State] = [:]
    /// 足せなかった理由
    @Published var notice: String?

    /// nil なら、ファイルに書かない（テストと画像の書き出し）
    private let file: URL?
    /// 最後に始めた読み込み。遅れて終わった前の読み込みで、新しい状態を上書きしない
    private var token = UUID()

    init(file: URL?) {
        self.file = file
        if let file, let saved = Storage.load([Item].self, at: file) { items = saved }
    }

    init(preview items: [(name: String, state: State)]) {
        file = nil
        for item in items {
            let entry = Item(path: "/tmp/" + item.name)
            self.items.append(entry)
            states[entry.id] = item.state
        }
    }

    // MARK: 一覧

    /// 同じ名前のファイルは、フォルダの名前を付けて見分ける
    var titles: [UUID: String] { Self.titles(items) }

    /// 送る資料の合計（トークン）
    var tokens: Int { items.reduce(0) { if case .ready(let tokens) = states[$1.id] { $0 + tokens } else { $0 } } }
    var usableCount: Int { items.filter { if case .ready = states[$0.id] { true } else { false } }.count }
    var isReading: Bool { states.values.contains(.reading) }

    /// 合計が多すぎるときの案内
    var overflow: CueMaterialsOverflow? {
        let titles = titles
        return CueMaterialsOverflow(items.compactMap { if case .ready(let tokens) = states[$0.id] { (titles[$0.id] ?? "", tokens) } else { nil } })
    }

    func add(_ urls: [URL]) {
        notice = nil
        var known = Set(items.map { URL(fileURLWithPath: $0.path).resolvingSymlinksInPath().path })
        var added = 0
        for url in urls {
            let url = url.resolvingSymlinksInPath()
            guard known.insert(url.path).inserted else { continue }
            guard items.count < Self.maxItems else {
                notice = t("資料は \(Self.maxItems) 件までです", "Up to \(Self.maxItems) documents")
                break
            }
            items.append(Item(path: url.path, bookmark: try? url.bookmarkData()))
            added += 1
        }
        guard added > 0 else { return }
        save()
        Task { await load() }
    }

    func remove(_ id: UUID) {
        items.removeAll { $0.id == id }
        states[id] = nil
        notice = nil
        save()
    }

    private func save() {
        if let file { Storage.save(items, at: file) }
    }

    // MARK: 読む

    /// 今のファイルの中身を読み直す。読めない資料は外し、理由を states に残す。合計が多すぎれば CueMaterialsOverflow を投げる
    @discardableResult
    func load() async -> Result<CueMaterials, CueMaterialsOverflow> {
        let token = UUID()
        self.token = token
        let items = items, titles = titles
        for item in items where states[item.id] == nil { states[item.id] = .reading }
        let results = await Task.detached(priority: .userInitiated) { items.map(Self.read) }.value
        var materials = CueMaterials(), sizes: [(title: String, tokens: Int)] = []
        var moved = false
        for (item, result) in zip(items, results) {
            // 読んでいる間に外した資料は、送らない
            guard let index = self.items.firstIndex(where: { $0.id == item.id }) else { continue }
            let state: State
            switch result.blocks {
            case .success(let blocks):
                let document = MaterialDocument(title: titles[item.id] ?? (item.path as NSString).lastPathComponent, blocks: blocks)
                let tokens = TokenEstimate.tokens(CueMaterials(documents: [document]).numberedText)
                materials.documents.append(document)
                sizes.append((document.title, tokens))
                state = .ready(tokens: tokens)
            case .failure(let problem):
                state = .problem(problem.localizedDescription)
            }
            guard self.token == token else { continue }
            if states[item.id] != state { states[item.id] = state }
            if result.item != item {
                self.items[index] = result.item
                moved = true
            }
        }
        if moved { save() }
        // 名前の順にする。順が変わると、前の会議のキャッシュに当たらない
        materials.documents.sort { $0.title < $1.title }
        if let overflow = CueMaterialsOverflow(sizes) { return .failure(overflow) }
        return .success(materials)
    }

    /// 量を画面に出すために、まだ読んでいない資料があれば読む
    func loadIfNeeded() async {
        if file != nil, items.contains(where: { states[$0.id] == nil }) { await load() }
    }

    private struct Reading: Sendable {
        var item: Item
        var blocks: Result<[MaterialDocument.Block], MaterialReader.Problem>
    }

    /// 書き換えの保存では、同じ場所に別のファイルが置かれることが多いので、まず元の場所を見る。なければ、名前や場所を変えたファイルを探す
    private nonisolated static func read(_ item: Item) -> Reading {
        var item = item
        var url = URL(fileURLWithPath: item.path)
        if !FileManager.default.fileExists(atPath: url.path) {
            var isStale = false
            guard let bookmark = item.bookmark, let found = try? URL(resolvingBookmarkData: bookmark, options: [.withoutUI, .withoutMounting], bookmarkDataIsStale: &isStale),
                  FileManager.default.fileExists(atPath: found.path), !found.pathComponents.contains(".Trash") else { return Reading(item: item, blocks: .failure(.missing)) }
            // 足したときと同じ形の場所にそろえる（見つかる場所は /private/var、足したときは /var のように食い違う）
            url = found.resolvingSymlinksInPath()
            item.path = url.path
        }
        do {
            let blocks = try autoreleasepool { try MaterialReader.blocks(url) }
            // 置き換わったファイルも、次から追えるようにする
            if let bookmark = try? url.bookmarkData() { item.bookmark = bookmark }
            return Reading(item: item, blocks: .success(blocks))
        } catch {
            return Reading(item: item, blocks: .failure(error as? MaterialReader.Problem ?? .broken))
        }
    }

    private static func titles(_ items: [Item]) -> [UUID: String] {
        let paths = items.map { ($0.id, URL(fileURLWithPath: $0.path).pathComponents) }
        var titles: [UUID: String] = [:]
        for (id, parts) in paths {
            let others = paths.filter { $0.0 != id && $0.1.last == parts.last }.map(\.1)
            // 見分けが付くところまで、上のフォルダの名前を足す
            var depth = 1
            while depth < parts.count, others.contains(where: { $0.suffix(depth) == parts.suffix(depth) }) { depth += 1 }
            titles[id] = parts.suffix(depth).joined(separator: "/")
        }
        return titles
    }
}
