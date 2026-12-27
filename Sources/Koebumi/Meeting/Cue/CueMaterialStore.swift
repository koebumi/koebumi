import Foundation

/// 質問に答えるときの資料の一覧。覚えておくのはファイルの場所だけで、中身は写さない。中身は、一覧を見せるときと録音を始めるときに、別のプロセスで読む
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
    /// 読んでいる途中のもの。別々の所から頼まれても、同じ資料は 1 度だけ読む。頼んだ所が全部やめたら、読むのもやめる
    private var jobs: [UUID: Job] = [:]
    /// 読んだ中身。変わっていない資料を読み直さないために、メモリにだけ置く。外した資料の分は、その場で捨てる
    private var cache: [UUID: Cached] = [:]
    /// 最後に足したもの。続けて足しても、足した順に一覧へ入れる
    private var adding: (id: UUID, task: Task<Void, Never>)?
    /// 足すファイルを確かめている途中
    @Published private(set) var isAdding = false

    private struct Job {
        var id = UUID()
        var task: Task<Void, Never>?
        var owners: Set<UUID> = []
    }

    /// 頼んだ所がなくなってから、読むのをやめるまでの秒数。資料を足したときなど、すぐに頼み直すことがある
    private static let handover = 0.1
    /// 一覧に足すときと、中身を読む前後に、ファイルの場所を確かめるのを待つ秒数。応答しないネットワーク上のファイルでは、終わらないことがある
    private static let addsWithin = 5.0, locatesWithin = 15.0
    /// 読んでいる間に書き換わったら、読み直す回数
    private nonisolated static let rereads = 2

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
    /// 全部の資料を読み終わり、量が分かっているか
    var isMeasured: Bool { items.allSatisfy { states[$0.id] != nil && states[$0.id] != .reading } }

    /// 使える資料がなく、一般的な知識で答えるのもオフのときの案内
    nonisolated static var needed: String {
        t("資料を足すか、「資料にないことは、一般的な知識で答える」をオンにすると答えられます。", "To get answers, add documents or turn on “Use general knowledge when documents don’t have it”.")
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

    /// 一覧に足す。中身は、一覧を見せている画面と、録音中の MeetingCues が読む。
    /// リンクの解決と印を作るところでファイルに触る。ネットワークの遅いファイルで画面が止まらないよう、メインスレッドの外で行う
    @discardableResult
    func add(_ urls: [URL]) -> Task<Void, Never> {
        notice = nil
        isAdding = true
        let previous = adding?.task, id = UUID()
        let task = Task {
            await previous?.value
            let paths = items.map(\.path)
            // 確かめられなければ、渡された場所のまま足す。読めない理由は、読むときに出る
            let (known, found) = await Blocking.run(within: Self.addsWithin) { Self.resolve(urls, paths) } ?? ([:], urls.map { Item(path: $0.path) })
            // 確かめている間に外したものは、足し直せる
            var seen = Set(items.map { known[$0.path] ?? $0.path })
            let new = found.filter { seen.insert($0.path).inserted }, room = max(0, Self.maxItems - items.count)
            if new.count > room { notice = t("資料は \(Self.maxItems) 件までです", "Up to \(Self.maxItems) documents") }
            if room > 0, !new.isEmpty {
                items += new.prefix(room)
                save()
            }
            if adding?.id == id { (adding, isAdding) = (nil, false) }
        }
        adding = (id, task)
        return task
    }

    /// 一覧にある場所と、足すファイルの、リンクをたどった先。たどった先が一覧にあるものは、足さない
    private nonisolated static func resolve(_ urls: [URL], _ paths: [String]) -> (known: [String: String], found: [Item]) {
        let known = Dictionary(paths.map { ($0, URL(fileURLWithPath: $0).resolvingSymlinksInPath().path) }) { $1 }
        let found = urls.map { url in
            let url = url.resolvingSymlinksInPath()
            return Item(path: url.path, bookmark: try? url.bookmarkData())
        }
        return (known, found)
    }

    func remove(_ id: UUID) {
        jobs.removeValue(forKey: id)?.task?.cancel()
        cache[id] = nil
        items.removeAll { $0.id == id }
        states[id] = nil
        notice = nil
        save()
    }

    private func save() {
        if let file { Storage.save(items, at: file) }
    }

    // MARK: 読む

    /// 今のファイルの中身を集める。変わった資料だけを読み、読めない資料は外して、理由を states に残す。合計が多すぎれば CueMaterialsOverflow を返す。
    /// 取り消すと、ほかに頼んだ所がなければ、読むのもやめる
    @discardableResult
    func load() async -> Result<CueMaterials, CueMaterialsOverflow> {
        let owner = UUID(), items = items
        let tasks = items.compactMap { join($0, owner) }
        await withTaskCancellationHandler {
            for task in tasks { await task.value }
        } onCancel: {
            Task { @MainActor in self.leave(owner) }
        }
        leave(owner)
        let titles = titles
        var materials = CueMaterials(), sizes: [(title: String, tokens: Int)] = []
        // 読んでいる間に外した資料は、送らない
        for item in self.items where items.contains(where: { $0.id == item.id }) {
            guard let title = titles[item.id], case .success(let content) = cache[item.id]?.content else { continue }
            materials.documents.append(MaterialDocument(title: title, blocks: content.blocks))
            sizes.append((title, content.tokens))
        }
        // 名前の順にする。順が変わると、前の会議のキャッシュに当たらない
        materials.documents.sort { $0.title < $1.title }
        if let overflow = CueMaterialsOverflow(sizes) { return .failure(overflow) }
        return .success(materials)
    }

    /// 量を画面に出すために、まだ読んでいない資料があれば読む
    func loadIfNeeded() async {
        if file != nil, items.contains(where: { states[$0.id] == nil || states[$0.id] == .reading }) { await load() }
    }

    /// 録音を始めるときと同じように読み直す。前に見た後で、書き換えたか消したファイルにも気付ける
    func refresh() async {
        guard file != nil else { return }
        forgetTemporary()
        await load()
    }

    /// 時間切れのように、次は読めるかもしれない失敗を忘れて、次の load で読み直す
    func forgetTemporary() {
        cache = cache.filter { if case .failure(let problem) = $0.value.content { !problem.isTemporary } else { true } }
    }

    /// 読んでいる途中ならそれに加わり、なければ始める
    private func join(_ item: Item, _ owner: UUID) -> Task<Void, Never>? {
        if jobs[item.id] == nil {
            var job = Job()
            let cached = cache[item.id], reader = reader, id = job.id
            job.task = Task.detached(priority: .userInitiated) { [weak self] in
                let reading = await Self.read(item, cached, reader)
                await self?.finish(id, reading)
            }
            jobs[item.id] = job
            if states[item.id] == nil { states[item.id] = .reading }
        }
        jobs[item.id]?.owners.insert(owner)
        return jobs[item.id]?.task
    }

    private func leave(_ owner: UUID) {
        for (item, job) in jobs where job.owners.contains(owner) {
            jobs[item]?.owners.remove(owner)
            guard jobs[item]?.owners.isEmpty == true else { continue }
            Task {
                try? await Task.sleep(for: .seconds(Self.handover))
                if let now = jobs[item], now.id == job.id, now.owners.isEmpty { cancel(item) }
            }
        }
    }

    private func cancel(_ item: UUID) {
        jobs.removeValue(forKey: item)?.task?.cancel()
        // 読んでいる途中のまま、止まって見えないようにする
        if states[item] == .reading { states[item] = nil }
    }

    private func finish(_ job: UUID, _ reading: Reading) {
        let id = reading.item.id
        // やめたものは jobs から消してある
        guard jobs[id]?.id == job else { return }
        jobs[id] = nil
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        // 名前を変えた資料を、新しい名前でもう一度足していた。同じ資料を 2 回送らない
        if items[index].path != reading.item.path, items.contains(where: { $0.id != id && $0.path == reading.item.path }) { return remove(id) }
        cache[id] = reading.cached
        let state: State
        switch reading.cached.content {
        case .success(let content): state = .ready(tokens: content.tokens)
        case .failure(let problem): state = .problem(problem.localizedDescription)
        }
        if states[id] != state { states[id] = state }
        if items[index] != reading.item {
            items[index] = reading.item
            save()
        }
    }

    /// ファイルが変わったかを見分ける印
    private struct Stamp: Equatable, Sendable {
        var device: Int32, inode: UInt64, size: Int64, modified: [Int], changed: [Int]

        init?(_ path: String) {
            var info = stat()
            guard stat(path, &info) == 0 else { return nil }
            (device, inode, size) = (info.st_dev, info.st_ino, info.st_size)
            modified = [info.st_mtimespec.tv_sec, info.st_mtimespec.tv_nsec]
            changed = [info.st_ctimespec.tv_sec, info.st_ctimespec.tv_nsec]
        }
    }

    private struct Cached: Sendable {
        /// 読む前の印。nil なら、次も読む
        var stamp: Stamp?
        var content: Result<(blocks: [MaterialDocument.Block], tokens: Int), MaterialReader.Problem>
    }

    private struct Reading: Sendable {
        var item: Item
        var cached: Cached
    }

    /// 書き換えの保存では、同じ場所に別のファイルが置かれることが多いので、まず元の場所を見る。なければ、名前や場所を変えたファイルを探す
    private nonisolated static func locate(_ item: Item) -> (item: Item, stamp: Stamp?)? {
        if FileManager.default.fileExists(atPath: item.path) { return (item, Stamp(item.path)) }
        var isStale = false
        guard let bookmark = item.bookmark, let found = try? URL(resolvingBookmarkData: bookmark, options: [.withoutUI, .withoutMounting], bookmarkDataIsStale: &isStale),
              FileManager.default.fileExists(atPath: found.path), !found.pathComponents.contains(".Trash") else { return nil }
        // 足したときと同じ形の場所にそろえる（見つかる場所は /private/var、足したときは /var のように食い違う）
        var item = item
        item.path = found.resolvingSymlinksInPath().path
        return (item, Stamp(item.path))
    }

    /// トークンの計算も、画面を止めないようここで済ませる
    private nonisolated static func read(_ old: Item, _ cached: Cached?, _ reader: Reader) async -> Reading {
        guard let found = await Blocking.run(within: locatesWithin, { locate(old) }) else { return Reading(item: old, cached: Cached(content: .failure(.timedOut))) }
        guard var (item, stamp) = found else { return Reading(item: old, cached: Cached(content: .failure(.missing))) }
        if let cached, let stamp, cached.stamp == stamp { return Reading(item: item, cached: cached) }
        let url = URL(fileURLWithPath: item.path)
        for turn in 0... {
            let result = await reader(url)
            // 置き換わったファイルも、次から追えるようにする
            guard let (now, bookmark) = await Blocking.run(within: locatesWithin, { (Stamp(url.path), try? url.bookmarkData()) }) else { break }
            // 読んでいる間に書き換わったら、古い中身を渡さない。書き換わり続けるファイルでは、最後に読んだ分を使う（印が違うので、次も読む）
            if now != stamp, now != nil, turn < rereads, !Task.isCancelled {
                stamp = now
                continue
            }
            switch result {
            case .success(let blocks):
                if let bookmark { item.bookmark = bookmark }
                let tokens = TokenEstimate.tokens(CueMaterials(documents: [MaterialDocument(title: url.lastPathComponent, blocks: blocks)]).numberedText)
                return Reading(item: item, cached: Cached(stamp: stamp, content: .success((blocks, tokens))))
            case .failure(let problem): return Reading(item: item, cached: Cached(stamp: stamp, content: .failure(problem)))
            }
        }
        return Reading(item: item, cached: Cached(content: .failure(.timedOut)))
    }

    private static func titles(_ items: [Item]) -> [UUID: String] {
        let paths = items.map { ($0.id, ($0.path as NSString).pathComponents) }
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

/// 終わらないかもしれない処理（応答しないネットワーク上のファイルなど）を、別のスレッドで行う
enum Blocking {
    /// 止まったスレッドがたまっても、ほかの処理の共有スレッドを使い切らないように分ける
    private static let queue = DispatchQueue(label: "koebumi.blocking", qos: .userInitiated, attributes: .concurrent)

    /// seconds 秒で終わらなければ nil。処理そのものは止められないので、結果だけを捨てる
    static func run<T: Sendable>(within seconds: Double, _ body: @escaping @Sendable () -> T) async -> T? {
        await withCheckedContinuation { (continuation: CheckedContinuation<T?, Never>) in
            let waiting = Locked<CheckedContinuation<T?, Never>?>(continuation)
            func finish(_ value: T?) { waiting.withLock { waiting in defer { waiting = nil }; return waiting }?.resume(returning: value) }
            queue.async { finish(body()) }
            CommandLineTool.clock.asyncAfter(deadline: .now() + seconds) { finish(nil) }
        }
    }
}
