import Foundation

/// 質問に答えるときの資料の一覧。覚えておくのはファイルの場所だけで、中身は写さない。中身は、足したときと、録音を始めるときに、別のプロセスで読む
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

    typealias Reader = @Sendable (URL) async -> Result<[MaterialDocument.Block], MaterialReader.Problem>

    /// 一覧に載せられる数
    static let maxItems = 50

    @Published private(set) var items: [Item] = []
    @Published private(set) var states: [UUID: State] = [:]
    /// 足せなかった理由
    @Published var notice: String?

    /// nil なら、ファイルに書かない（テストと画像の書き出し）
    private let file: URL?
    private let reader: Reader
    /// 今の一覧を読んでいる途中のもの。足したときと録音を始めたときが重なっても、同じ資料を二重に読まない
    private var loading: (items: [Item], task: Task<Result<CueMaterials, CueMaterialsOverflow>, Never>)?
    /// 最後に始めた読み込み。遅れて終わった前の読み込みで、新しい状態を上書きしない
    private var token = UUID()

    /// reader を変えるのは、テストだけ
    init(file: URL?, reader: @escaping Reader = { await MaterialProcess.read($0) }) {
        self.file = file
        self.reader = reader
        if let file, let saved = Storage.load([Item].self, at: file) { items = saved }
    }

    init(preview items: [(name: String, state: State)]) {
        file = nil
        reader = { _ in .failure(.missing) }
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

    /// 使える資料がなく、一般的な知識で答えるのもオフのときの案内
    static var needed: String {
        t("資料を足すか、「資料にないことは、一般的な知識で答える」をオンにすると答えられます。", "To get answers, add documents, or turn on general knowledge in Settings.")
    }

    /// 読めない資料と、その理由。長くならないよう、始めの 2 つだけ
    var unreadable: String? {
        let titles = titles
        let problems = items.compactMap { item in if case .problem(let reason) = states[item.id] { t("「\(titles[item.id] ?? "")」は読めません: \(reason)。", "Can’t read “\(titles[item.id] ?? "")”: \(reason).") } else { nil } }
        guard !problems.isEmpty else { return nil }
        return problems.prefix(2).joined(separator: "\n") + (problems.count > 2 ? t("\nほか \(problems.count - 2) 件", "\nand \(problems.count - 2) more") : "")
    }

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

    /// 今のファイルの中身を読み直す。読めない資料は外し、理由を states に残す。合計が多すぎれば CueMaterialsOverflow を返す
    @discardableResult
    func load() async -> Result<CueMaterials, CueMaterialsOverflow> {
        if let loading, loading.items == items { return await loading.task.value }
        let token = UUID(), items = items
        self.token = token
        let task = Task { await read(items, token) }
        loading = (items, task)
        let result = await task.value
        if self.token == token { loading = nil }
        return result
    }

    private func read(_ items: [Item], _ token: UUID) async -> Result<CueMaterials, CueMaterialsOverflow> {
        let titles = titles, reader = reader
        for item in items where states[item.id] == nil { states[item.id] = .reading }
        let results = await Task.detached(priority: .userInitiated) { await Self.read(items, titles, reader) }.value
        var materials = CueMaterials(), sizes: [(title: String, tokens: Int)] = []
        var moved = false
        for (item, result) in zip(items, results) {
            // 読んでいる間に外した資料は、送らない
            guard let index = self.items.firstIndex(where: { $0.id == item.id }) else { continue }
            let state: State
            switch result.content {
            case .success(let (document, tokens)):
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
        var content: Result<(document: MaterialDocument, tokens: Int), MaterialReader.Problem>
    }

    /// 同時に読む数。多いと、録音と書き起こしの邪魔になる
    private nonisolated static let width = 4

    /// 結果は items と同じ順。番号付けとトークンの計算も、画面を止めないようここで済ませる
    private nonisolated static func read(_ items: [Item], _ titles: [UUID: String], _ reader: @escaping Reader) async -> [Reading] {
        await withTaskGroup(of: (Int, Reading).self) { group in
            var results = [Reading?](repeating: nil, count: items.count), next = 0
            func add() {
                guard next < items.count else { return }
                let index = next, item = items[index]
                next += 1
                group.addTask { (index, await read(item, title: titles[item.id] ?? (item.path as NSString).lastPathComponent, reader)) }
            }
            for _ in 0..<width { add() }
            for await (index, reading) in group {
                results[index] = reading
                add()
            }
            return results.compactMap { $0 }
        }
    }

    /// 書き換えの保存では、同じ場所に別のファイルが置かれることが多いので、まず元の場所を見る。なければ、名前や場所を変えたファイルを探す
    private nonisolated static func read(_ item: Item, title: String, _ reader: Reader) async -> Reading {
        var item = item
        var url = URL(fileURLWithPath: item.path)
        if !FileManager.default.fileExists(atPath: url.path) {
            var isStale = false
            guard let bookmark = item.bookmark, let found = try? URL(resolvingBookmarkData: bookmark, options: [.withoutUI, .withoutMounting], bookmarkDataIsStale: &isStale),
                  FileManager.default.fileExists(atPath: found.path), !found.pathComponents.contains(".Trash") else { return Reading(item: item, content: .failure(.missing)) }
            // 足したときと同じ形の場所にそろえる（見つかる場所は /private/var、足したときは /var のように食い違う）
            url = found.resolvingSymlinksInPath()
            item.path = url.path
        }
        switch await reader(url) {
        case .success(let blocks):
            // 置き換わったファイルも、次から追えるようにする
            if let bookmark = try? url.bookmarkData() { item.bookmark = bookmark }
            let document = MaterialDocument(title: title, blocks: blocks)
            return Reading(item: item, content: .success((document, TokenEstimate.tokens(CueMaterials(documents: [document]).numberedText))))
        case .failure(let problem): return Reading(item: item, content: .failure(problem))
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
