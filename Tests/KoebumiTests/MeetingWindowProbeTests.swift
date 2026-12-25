import ApplicationServices
import Foundation
import Testing
@testable import Koebumi

// MARK: - 作り物の会議

/// 作り物のアクセシビリティの木。要素は名前で見分ける
private final class FakeTree: ProbeTreeSource, @unchecked Sendable {
    struct Item {
        var node: ProbeNode
        var children: [String] = []
    }

    struct State {
        var items: [String: Item] = [:]
        var windows: [pid_t: [String]] = [:]
        var flags: [String: Bool] = [:]
        /// 受け付ける設定
        var accepted: Set<String> = ["AXManualAccessibility", "AXEnhancedUserInterface"]
        /// この設定が真になるまで、ページの中身を出さない
        var needs: String?
        var sets: [String] = []
        var reads = 0
        var isAllowed = true
        var isBusy = false
        /// 1 要素を読むのにかかる時間
        var cost: TimeInterval = 0
    }

    let state = Locked(State())
    let clock: Locked<TimeInterval>

    init(_ clock: Locked<TimeInterval> = Locked(0)) { self.clock = clock }

    var isAllowed: Bool { state.withLock { $0.isAllowed } }
    static func element(_ name: String) -> ProbeElement { ProbeElement(AnyHashable(name)) }

    func windows(_ pid: pid_t) -> [ProbeElement]? { state.withLock { $0.isBusy ? nil : ($0.windows[pid] ?? []).map(Self.element) } }
    func document(_ window: ProbeElement) -> String? { nil }
    func flag(_ pid: pid_t, _ attribute: String) -> Bool? { state.withLock { $0.flags[attribute] } }

    func setFlag(_ pid: pid_t, _ attribute: String, _ value: Bool) -> Bool {
        state.withLock {
            $0.sets.append("\(attribute)=\(value)")
            guard $0.accepted.contains(attribute) else { return false }
            $0.flags[attribute] = value
            return true
        }
    }

    func read(_ element: ProbeElement) -> ProbeRead {
        let (result, cost): (ProbeRead, TimeInterval) = state.withLock { state in
            state.reads += 1
            if state.isBusy { return (.busy, state.cost) }
            guard let item = state.items[element.raw.base as! String] else { return (.gone, state.cost) }
            let isHidden = item.node.role == ProbeNode.webArea && state.needs.map { state.flags[$0] != true } == true
            return (.node(item.node, children: isHidden ? [] : item.children.map(Self.element)), state.cost)
        }
        clock.withLock { $0 += cost }
        return result
    }

    func set(_ name: String, _ node: ProbeNode, _ children: [String] = []) { state.withLock { $0.items[name] = Item(node: node, children: children) } }
    func change(_ name: String, _ body: (inout Item) -> Void) { state.withLock { body(&$0.items[name]!) } }
}

private final class FakeCamera: ProbeCamera, @unchecked Sendable {
    struct Failure: Error {}
    let list = Locked<[ProbeCameraWindow]>([])
    let image = Locked<CGImage?>(nil)
    let allowed = Locked(true)
    let shots = Locked(0)
    var isAllowed: Bool { allowed.value }
    func windows() async throws -> [ProbeCameraWindow] { list.value }
    func capture(_ id: UInt32) async throws -> CGImage {
        shots.withLock { $0 += 1 }
        guard let image = image.value else { throw Failure() }
        return image
    }
}

private final class FakeMonitor: AudioUseMonitoring, @unchecked Sendable {
    let apps: [String]
    let onChange: @Sendable ([AppAudioUse]) -> Void
    let isStopped: Locked<Bool>
    init(_ apps: [String], _ isStopped: Locked<Bool>, _ onChange: @escaping @Sendable ([AppAudioUse]) -> Void) { (self.apps, self.isStopped, self.onChange) = (apps, isStopped, onChange) }
    func start() { onChange(apps.map { AppAudioUse(app: MeetingApp(id: $0), input: true, output: true) }) }
    func stop() { isStopped.value = true }
    func check(_ done: @escaping @Sendable ([AppAudioUse]?) -> Void) { done(nil) }
}

private func rect(_ x: Int, _ y: Int, _ width: Int, _ height: Int) -> ProbeRect { ProbeRect(x: x, y: y, width: width, height: height) }

/// CoreGraphics で描いた会議の画面
private struct Scene {
    var tiles = 4
    var isDark = true
    /// 話している人のタイルの番号と、枠の色
    var speaker: Int?
    var color = CGColor(srgbRed: 0.1, green: 0.8, blue: 0.3, alpha: 1)
    var thickness: CGFloat = 3
    /// 共有中の資料
    var slide = false
    /// 映像の模様を変える
    var seed = 0
    static let size = CGSize(width: 960, height: 600)

    var tileRects: [CGRect] {
        if slide { return (0..<tiles).map { CGRect(x: 740, y: 20 + CGFloat($0) * 92, width: 200, height: 84) } }
        let columns = tiles == 1 ? 1 : tiles <= 4 ? 2 : 3, rows = (tiles + columns - 1) / columns
        let width = (Self.size.width - 40) / CGFloat(columns), height = (Self.size.height - 100) / CGFloat(rows)
        return (0..<tiles).map { CGRect(x: 20 + CGFloat($0 % columns) * width + 6, y: 20 + CGFloat($0 / columns) * height + 6, width: width - 12, height: height - 12) }
    }

    func image(scale: CGFloat = 2) -> CGImage {
        let context = CGContext(data: nil, width: Int(Self.size.width * scale), height: Int(Self.size.height * scale), bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        // 左上を原点にする
        context.translateBy(x: 0, y: Self.size.height * scale)
        context.scaleBy(x: scale, y: -scale)
        context.setFillColor(gray: isDark ? 0.1 : 0.96, alpha: 1)
        context.fill(CGRect(origin: .zero, size: Self.size))
        // 下の操作の帯。いつもある細い線
        context.setFillColor(gray: isDark ? 0.4 : 0.6, alpha: 1)
        context.fill(CGRect(x: 0, y: 540, width: Self.size.width, height: 1))
        var random = SystemSeed(UInt64(seed + 1))
        for (i, tile) in tileRects.enumerated() {
            // 映像。毎回変わる、いろいろな色の四角
            context.saveGState()
            context.addPath(CGPath(roundedRect: tile, cornerWidth: 8, cornerHeight: 8, transform: nil))
            context.clip()
            context.setFillColor(CGColor(srgbRed: 0.3, green: 0.25, blue: 0.2, alpha: 1))
            context.fill(tile)
            for _ in 0..<60 {
                func value() -> CGFloat { CGFloat(random.next() % 1000) / 1000 }
                context.setFillColor(CGColor(srgbRed: value(), green: value(), blue: value(), alpha: 1))
                context.fill(CGRect(x: tile.minX + value() * tile.width, y: tile.minY + value() * tile.height, width: 10 + value() * 40, height: 10 + value() * 40))
            }
            context.restoreGState()
            if speaker == i {
                context.setStrokeColor(color)
                context.setLineWidth(thickness)
                context.addPath(CGPath(roundedRect: tile.insetBy(dx: thickness / 2, dy: thickness / 2), cornerWidth: 8, cornerHeight: 8, transform: nil))
                context.strokePath()
            }
        }
        if slide {
            context.setFillColor(gray: 1, alpha: 1)
            context.fill(CGRect(x: 20, y: 20, width: 700, height: 500))
            context.setFillColor(gray: 0.2, alpha: 1)
            for line in 0..<8 { context.fill(CGRect(x: 60, y: 80 + line * 50, width: 300 + line * 30, height: 14)) }
        }
        return context.makeImage()!
    }
}

private struct SystemSeed: RandomNumberGenerator {
    var state: UInt64
    init(_ seed: UInt64) { state = seed &* 0x9E37_79B9_7F4A_7C15 }
    mutating func next() -> UInt64 {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return state >> 33
    }
}

/// 記録する部品に、作り物の木・画像・時計をつないだもの
private final class Bench: @unchecked Sendable {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("koebumi-window-\(UUID().uuidString)", isDirectory: true)
    let time = Locked<TimeInterval>(0)
    let tree: FakeTree
    let camera = FakeCamera()
    let monitorStopped = Locked(false)
    let free = Locked<Int64>(100_000_000_000)
    let probe: MeetingWindowProbe
    static let pid: pid_t = 41

    init(app: String = "com.google.Chrome", mic: [String]? = nil, limits: ProbeTreeReader.Limits = .init(), maxSize: Int = 1_000_000_000) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        tree = FakeTree(time)
        var sources = MeetingWindowProbe.Sources()
        sources.tree = tree
        sources.camera = camera
        sources.makeMonitor = { [monitorStopped] in FakeMonitor(mic ?? [app], monitorStopped, $0) }
        sources.processes = { [ProbeProcess(pid: Self.pid, bundleID: app)] }
        sources.freeSpace = { [free] _ in free.value }
        sources.clock = { [time] in time.value }
        sources.limits = limits
        sources.maxSize = maxSize
        probe = MeetingWindowProbe(folder: folder, now: { [time] in time.value }, sources: sources)
    }

    deinit { try? FileManager.default.removeItem(at: folder) }

    var window: URL { MeetingFiles.window(in: folder) }

    var events: [ProbeEvent] {
        let data = (try? Data(contentsOf: window.appendingPathComponent(MeetingFiles.events))) ?? Data()
        return data.split(separator: 10).compactMap { try? JSONDecoder().decode(ProbeEvent.self, from: $0) }
    }

    /// 1 つのウインドウを開く。中身は content の子
    func open(title: String, url: String? = nil, content: [String]) {
        tree.set("window", ProbeNode(role: "AXWindow", subrole: "AXStandardWindow", title: title, frame: rect(100, 50, 960, 600)), url == nil ? content : ["page"])
        if let url { tree.set("page", ProbeNode(role: ProbeNode.webArea, url: url, frame: rect(100, 50, 960, 600)), content) }
        tree.state.withLock { $0.windows[Self.pid] = ["window"] }
        camera.list.value = [ProbeCameraWindow(id: 7, pid: Self.pid, bundleID: "com.google.Chrome", title: title, frame: CGRect(x: 100, y: 50, width: 960, height: 600), isOnScreen: true)]
        if camera.image.value == nil { camera.image.value = Scene().image(scale: 1) }
    }

    func run(until end: TimeInterval, _ change: (TimeInterval) -> Void = { _ in }) async {
        while time.value < end {
            change(time.value)
            let start = time.value
            probe.treeRound()
            await probe.imageRound()
            time.value = max(time.value, start + 0.5)
        }
    }

    func finish() {
        probe.stop()
        probe.waitUntilFinished()
    }
}

// MARK: - 見分ける

@Suite struct MeetingWindowRulesTests {
    private typealias Rules = MeetingWindowRules

    private func verdict(_ app: String, _ title: String = "", document: String? = nil, pages: [String] = [], controls: Bool = false) -> Rules.Verdict {
        Rules.verdict(MeetingWindowFacts(bundleID: app, title: title, document: document, pages: pages, hasCallControls: controls))
    }

    private func web(_ service: MeetingWindowKind.Service, _ reason: Rules.Reason) -> Rules.Verdict { .meeting(.init(service: service, form: .web), reason) }

    @Test(arguments: [
        ("https://meet.google.com/abc-defg-hij", MeetingWindowKind.Service.meet), ("https://MEET.google.com./x?a=1", .meet), ("https://teams.microsoft.com/v2/", .teams),
        ("https://teams.live.com/meet/1", .teams), ("https://teams.cloud.microsoft/", .teams), ("https://zoom.us/wc/1/join", .zoom), ("https://us02web.zoom.us/j/1", .zoom),
    ]) func meetingHostsAreFound(_ url: String, _ service: MeetingWindowKind.Service) {
        #expect(verdict("com.google.Chrome", pages: [url]) == web(service, .webArea))
        #expect(verdict("com.apple.Safari", document: url) == web(service, .document))
    }

    @Test(arguments: [
        "https://meet.google.com.example.com/abc-defg-hij", "https://example.com/?u=https://meet.google.com/", "https://notzoom.us/", "https://zoom.us.example.com/",
        "https://meet.google.com@example.com/", "https://example.com/meet.google.com", "https://evil-teams.microsoft.com.example/",
    ]) func lookalikeHostsAreNotMeetings(_ url: String) {
        // 題名が会議らしくても、URL が読めれば URL で決める
        #expect(verdict("com.google.Chrome", "Meet - abc-defg-hij - Google Chrome", pages: [url]) == .other)
    }

    @Test func titlesAreUsedOnlyWithoutURL() {
        for title in ["Meet - abc-defg-hij - Google Chrome", "Google Meet - Meet - abc-defg-hij", "Meet – 週の定例 - Google Chrome – 仕事"] {
            #expect(verdict("com.google.Chrome", title) == web(.meet, .title))
            // about:blank などは、ページの URL とみなさない
            #expect(verdict("com.google.Chrome", title, pages: ["about:blank"]) == web(.meet, .title))
        }
        #expect(verdict("com.microsoft.edgemac", "週の定例 | Microsoft Teams - Microsoft Edge") == web(.teams, .title))
        #expect(verdict("org.mozilla.firefox", "Zoom ミーティング — Mozilla Firefox") == web(.zoom, .title))
        for title in ["", "Meet the team - Google Chrome", "Zoom の使い方 - Google Chrome", "Microsoft Teams とは"] { #expect(verdict("com.google.Chrome", title) == .unknown) }
    }

    @Test func appWindows() {
        let zoom = Rules.Verdict.meeting(.init(service: .zoom, form: .app), .title)
        for title in ["Zoom Meeting", "Zoom ミーティング", "Zoom Webinar", "Zoom Meeting 40 分", "zoom share toolbar window", "zoom floating video window"] {
            #expect(verdict("us.zoom.xos", title) == zoom)
        }
        for title in ["Zoom Workplace", "Zoom", "設定", "Zoom Meetings and more"] { #expect(verdict("us.zoom.xos", title) == .unknown) }
        let teams = "com.microsoft.teams2"
        #expect(verdict(teams, "Meeting compact view | 定例 | Microsoft Teams") == .meeting(.init(service: .teams, form: .app), .title))
        // 会議とチャットの題名は同じ形なので、通話のボタンがあるときだけ会議とする
        #expect(verdict(teams, "定例 | Microsoft Teams") == .unknown)
        #expect(verdict(teams, "定例 | Microsoft Teams", controls: true) == .meeting(.init(service: .teams, form: .app), .controls))
    }

    @Test func webAppsBelongToTheBrowserUsingTheMicrophone() {
        #expect(Rules.owns("com.google.Chrome.app.abcdef", windowsOf: ["com.google.Chrome"]))
        #expect(!Rules.owns("com.google.Chrome.app.abcdef", windowsOf: ["com.brave.Browser"]))
        #expect(!Rules.owns("com.google.Chrome", windowsOf: ["com.google.Chrome.beta"]))
        #expect(!Rules.owns("com.example.recorder", windowsOf: ["com.example.recorder"]))
        #expect(verdict("com.google.Chrome.app.abcdef", pages: ["https://meet.google.com/"]) == web(.meet, .webArea))
    }

    @Test func callControls() {
        func control(_ title: String, role: String = "AXButton", id: String? = nil) -> [Bool] {
            let found = Rules.callControl(ProbeNode(role: role, domID: id, title: title))
            return [found.hangsUp, found.mutes]
        }
        #expect(control("Leave (⌘+Shift+H)") == [true, false] && control("退出") == [true, false] && control("", id: "hangup-button") == [true, false])
        #expect(control("ミュート解除") == [false, true] && control("", id: "microphone-button") == [false, true])
        #expect(control("Leave a comment") == [false, false] && control("退出", role: "AXStaticText") == [false, false])
    }
}

// MARK: - 木を読む

@Suite struct ProbeTreeReaderTests {
    /// 読んだ違いを重ねて、今の木を作り直す
    private struct Mirror {
        var nodes: [Int: ProbeNode] = [:]
        mutating func apply(_ change: ProbeTreeReader.Change) {
            switch change {
            case .add(let id, let parent, let node):
                #expect(nodes[id] == nil && (parent == nil || nodes[parent!] != nil))
                nodes[id] = node
            case .change(let id, let node):
                #expect(nodes[id] != nil && nodes[id] != node)
                nodes[id] = node
            case .remove(let ids): for id in ids { #expect(nodes.removeValue(forKey: id) != nil) }
            }
        }
        var titles: [String] { nodes.values.compactMap(\.title).sorted() }
    }

    private func tree(_ count: Int) -> FakeTree {
        let tree = FakeTree()
        tree.set("root", ProbeNode(role: "AXWindow"), (0..<count).map { "g\($0)" })
        for i in 0..<count {
            tree.set("g\(i)", ProbeNode(role: "AXGroup"), ["t\(i)"])
            tree.set("t\(i)", ProbeNode(role: "AXStaticText", title: "\(i)"))
        }
        return tree
    }

    private func step(_ reader: inout ProbeTreeReader, _ tree: FakeTree, _ mirror: inout Mirror, at time: TimeInterval = 0, hasTime: () -> Bool = { true }) -> ProbeTreeReader.Round {
        var changes: [ProbeTreeReader.Change] = []
        let round = reader.step(at: time, hasTime: hasTime, read: tree.read) { changes.append($0) }
        for change in changes { mirror.apply(change) }
        return round
    }

    @Test func aLargeTreeIsReadInParts() {
        let tree = tree(50)
        var reader = ProbeTreeReader(root: FakeTree.element("root"), limits: .init(elements: 20)), mirror = Mirror(), rounds = 0
        while rounds < 20 {
            rounds += 1
            let round = step(&reader, tree, &mirror)
            #expect(round.count <= 20)
            if round.isComplete { break }
        }
        #expect(rounds == 6 && mirror.nodes.count == 101)
        // 2 周目は、変わっていなければ何も出さない
        var changes = 0
        for _ in 0..<6 { _ = reader.step(at: 1, hasTime: { true }, read: tree.read) { _ in changes += 1 } }
        #expect(changes == 0)
        // 時間がなければ読まない
        #expect(step(&reader, tree, &mirror, hasTime: { false }).count == 0)
    }

    @Test func elementsThatDisappearMidwayAreRemoved() {
        let tree = tree(30)
        var reader = ProbeTreeReader(root: FakeTree.element("root"), limits: .init(elements: 20)), mirror = Mirror()
        _ = step(&reader, tree, &mirror)
        // 読む前に消えたもの、読んだ後に消えたもの、親だけ残して中身が消えたもの
        tree.state.withLock { state in
            state.items["g25"] = nil
            state.items["g3"] = nil
            state.items["t4"] = nil
            state.items["root"]!.children.removeAll { $0 == "g3" }
        }
        for i in 1..<20 { _ = step(&reader, tree, &mirror, at: Double(i)) }
        #expect(mirror.titles == (0..<30).filter { ![3, 4, 25].contains($0) }.map(String.init).sorted())
        tree.state.withLock { $0.items["root"] = nil }
        var isGone = false
        for i in 20..<30 where !isGone { isGone = step(&reader, tree, &mirror, at: Double(i)).isGone }
        #expect(isGone && mirror.nodes.isEmpty)
    }

    @Test func recentlyChangedElementsAreReadEveryTime() {
        let tree = tree(300)
        var reader = ProbeTreeReader(root: FakeTree.element("root"), limits: .init(elements: 40)), mirror = Mirror()
        while !step(&reader, tree, &mirror).isComplete {}
        func untilSeen(_ classes: [String], _ start: TimeInterval) -> Int {
            tree.change("g200") { $0.node.classes = classes }
            for i in 0..<100 {
                _ = step(&reader, tree, &mirror, at: start + Double(i) / 2)
                if mirror.nodes.values.contains(where: { $0.classes == classes }) { return i }
            }
            return .max
        }
        // 初めての変化は、順番が来るまで分からない。その後は、すぐに分かる
        #expect(untilSeen(["on"], 0) > 1)
        #expect(untilSeen(["off"], 20) == 0)
        #expect(untilSeen(["on"], 21) == 0)
        // 下に新しくできた要素も、同じ回に読む
        tree.set("new", ProbeNode(role: "AXImage", title: "new"))
        tree.change("g200") { $0.children.append("new") }
        _ = step(&reader, tree, &mirror, at: 22)
        #expect(mirror.titles.contains("new"))
    }

    @Test func aBusyAppDoesNotLoseElements() {
        let tree = tree(10)
        var reader = ProbeTreeReader(root: FakeTree.element("root")), mirror = Mirror()
        _ = step(&reader, tree, &mirror)
        tree.state.withLock { $0.isBusy = true }
        let before = tree.state.value.reads, round = step(&reader, tree, &mirror)
        // 1 つでも返事がなければ、その回はもう聞かない
        #expect(round.isBusy && tree.state.value.reads == before + 1 && mirror.nodes.count == 21)
        tree.state.withLock { $0.isBusy = false }
        for _ in 0..<3 { _ = step(&reader, tree, &mirror) }
        #expect(mirror.nodes.count == 21)
    }

    @Test func tooManyElementsAreCutAndCyclesEnd() {
        let tree = tree(100)
        tree.change("t1") { $0.children = ["root"] }
        var reader = ProbeTreeReader(root: FakeTree.element("root"), limits: .init(total: 60)), mirror = Mirror()
        let round = step(&reader, tree, &mirror)
        #expect(round.isComplete && round.isTruncated && mirror.nodes.count <= 60)
        for i in 0..<5 { _ = step(&reader, tree, &mirror, at: Double(i)) }
        #expect(mirror.nodes.count <= 60)
    }

    @Test func titlesOfBrowserTabsAreNotKept() {
        let tree = FakeTree()
        tree.set("root", ProbeNode(role: "AXWindow"), ["tab", "page"])
        tree.set("tab", ProbeNode(role: "AXRadioButton", subrole: "AXTabButton", title: "ほかのページ"))
        tree.set("page", ProbeNode(role: ProbeNode.webArea), ["inner"])
        tree.set("inner", ProbeNode(role: "AXRadioButton", subrole: "AXTabButton", title: "ページの中のタブ"))
        var reader = ProbeTreeReader(root: FakeTree.element("root"), hidesTabs: true), mirror = Mirror()
        _ = step(&reader, tree, &mirror)
        #expect(mirror.nodes.count == 4 && mirror.titles == ["ページの中のタブ"])
    }
}

// MARK: - 記録する

@Suite struct MeetingWindowProbeTests {
    private static let meet = "https://meet.google.com/abc-defg-hij"

    private func addTile(_ bench: Bench) {
        bench.tree.set("tile", ProbeNode(role: "AXGroup", classes: ["tile"], frame: rect(120, 70, 460, 250)), ["name"])
        bench.tree.set("name", ProbeNode(role: "AXStaticText", value: "田中 花子", frame: rect(130, 290, 80, 20)))
    }

    @Test func treeAndImagesAreRecordedOnTheMeetingClock() async throws {
        let bench = try Bench()
        addTile(bench)
        bench.open(title: "Meet - abc-defg-hij - Google Chrome", url: Self.meet, content: ["tile"])
        bench.time.value = 12
        #expect(bench.probe.open())
        await bench.run(until: 15)
        bench.finish()
        let events = bench.events, window = try #require(events.first { $0.k == .window }?.window)
        #expect(window.kind == .init(service: .meet, form: .web) && window.reason == .webArea)
        #expect(events.allSatisfy { $0.t >= 12 && $0.t <= 15 } && events.last?.k == .stop)
        #expect(events.contains { $0.k == .access && $0.level == .untouched && $0.isSettled == true } && bench.tree.state.value.sets.isEmpty)
        // 位置は、ウインドウの左上から数える
        #expect(events.contains { $0.node?.value == "田中 花子" && $0.node?.frame == rect(30, 240, 80, 20) })
        let images = events.filter { $0.k == .image }
        #expect(images.count == 6 && images.map(\.t) == [12, 12.5, 13, 13.5, 14, 14.5])
        // 縮めずに残す
        let pixels = try #require(ProbePixels.load(bench.window.appendingPathComponent(images[0].file!), width: 5000))
        #expect(pixels.width == 960 && pixels.height == 600)
        #expect(bench.monitorStopped.value)
    }

    @Test(arguments: ["AXManualAccessibility", "AXEnhancedUserInterface"]) func onlyChangedSettingsAreRestored(_ needed: String) async throws {
        let bench = try Bench()
        addTile(bench)
        bench.open(title: "Meet - abc-defg-hij", url: Self.meet, content: ["tile"])
        bench.tree.state.withLock { $0.needs = needed }
        #expect(bench.probe.open())
        await bench.run(until: 12)
        let level: ProbeAccess.Level = needed == "AXManualAccessibility" ? .manual : .enhanced
        #expect(bench.events.contains { $0.k == .access && $0.level == level && $0.isSettled == true })
        #expect(bench.events.contains { $0.node?.value == "田中 花子" })
        bench.finish()
        let sets = level == .manual ? ["AXManualAccessibility=true", "AXManualAccessibility=false"]
            : ["AXManualAccessibility=true", "AXEnhancedUserInterface=true", "AXEnhancedUserInterface=false", "AXManualAccessibility=false"]
        #expect(bench.tree.state.value.sets == sets)
    }

    @Test func settingsThatWereAlreadyOnOrRefusedStay() async throws {
        let bench = try Bench()
        bench.open(title: "Meet - abc-defg-hij", url: Self.meet, content: [])
        bench.tree.state.withLock {
            $0.flags = ["AXEnhancedUserInterface": true]
            $0.accepted = ["AXEnhancedUserInterface"]
        }
        #expect(bench.probe.open())
        await bench.run(until: 12)
        bench.finish()
        // 断られた設定と、もともと真だった設定は、戻さない
        #expect(bench.tree.state.value.sets == ["AXManualAccessibility=true"] && bench.tree.state.value.flags == ["AXEnhancedUserInterface": true])
        #expect(bench.events.contains { $0.k == .access && $0.level == .unreadable && $0.isSettled == true })
    }

    @Test func missingPermissionsSkipOnlyThatPart() async throws {
        let bench = try Bench()
        bench.open(title: "Meet - abc-defg-hij", url: Self.meet, content: [])
        bench.tree.state.withLock { $0.isAllowed = false }
        #expect(bench.probe.open())
        await bench.run(until: 2)
        #expect(bench.tree.state.value.reads == 0 && bench.events.filter { $0.k == .image }.count == 4)
        #expect(bench.events.filter { $0.reason == .noAccessibility }.count == 1)
        #expect(bench.events.contains { $0.window?.reason == .title })
        bench.tree.state.withLock { $0.isAllowed = true }
        bench.camera.allowed.value = false
        await bench.run(until: 4)
        #expect(bench.events.filter { $0.reason == .noScreenCapture }.count == 1 && bench.events.filter { $0.k == .image }.count == 4)
        #expect(bench.events.contains { $0.k == .round })
    }

    @Test func teamsMeetingsAreFoundByTheirCallControls() async throws {
        let bench = try Bench(app: "com.microsoft.teams2")
        bench.tree.set("leave", ProbeNode(role: "AXButton", domID: "hangup-button"))
        bench.tree.set("mic", ProbeNode(role: "AXButton", domID: "microphone-button"))
        bench.open(title: "定例 | Microsoft Teams", url: "https://teams.microsoft.com/", content: ["leave"])
        #expect(bench.probe.open())
        await bench.run(until: 3)
        // 会議と分かるまでは、木も画像も残さない
        #expect(!bench.events.contains { [.add, .image, .round].contains($0.k) } && bench.events.contains { $0.k == .window && $0.window?.kind == nil })
        bench.tree.change("page") { $0.children.append("mic") }
        await bench.run(until: 6)
        #expect(bench.events.contains { $0.window?.reason == .controls } && bench.events.contains { $0.k == .add } && bench.events.contains { $0.k == .image })
    }

    @Test func otherTabsAreNotRecorded() async throws {
        let bench = try Bench()
        addTile(bench)
        bench.open(title: "Meet - abc-defg-hij", url: Self.meet, content: ["tile"])
        #expect(bench.probe.open())
        await bench.run(until: 2)
        bench.tree.change("window") { $0.node.title = "ひみつのページ" }
        bench.tree.change("page") { $0.node.url = "https://example.com/secret" }
        let images = bench.camera.shots.value
        await bench.run(until: 6)
        bench.finish()
        #expect(bench.camera.shots.value <= images + 2 && bench.events.contains { $0.k == .closed })
        let text = try String(contentsOf: bench.window.appendingPathComponent(MeetingFiles.events), encoding: .utf8)
        #expect(!text.contains("ひみつのページ"))
    }

    @Test func aSlowAppIsNotAskedForLong() async throws {
        let bench = try Bench()
        bench.open(title: "Meet - abc-defg-hij", url: Self.meet, content: (0..<400).map { "c\($0)" })
        for i in 0..<400 { bench.tree.set("c\(i)", ProbeNode(role: "AXGroup")) }
        bench.tree.state.withLock { $0.cost = 0.002 }
        #expect(bench.probe.open())
        await bench.run(until: 20)
        let rounds = bench.events.filter { $0.k == .round }
        #expect(rounds.allSatisfy { ($0.ms ?? 0) <= 105 } && rounds.contains { $0.isComplete == true })
    }

    @Test func imagesStopWhenSpaceRunsOutAndRecordingEndsAfterTenMinutes() async throws {
        let bench = try Bench()
        addTile(bench)
        bench.open(title: "Meet - abc-defg-hij", url: Self.meet, content: ["tile"])
        bench.free.value = MeetingWindowProbe.minimumSpace - 1
        #expect(bench.probe.open())
        await bench.run(until: 2)
        #expect(bench.camera.shots.value == 0 && bench.events.filter { $0.reason == .lowDisk }.count == 1)
        bench.time.value = 600
        bench.probe.treeRound()
        bench.probe.waitUntilFinished()
        let reads = bench.tree.state.value.reads
        bench.probe.treeRound()
        #expect(bench.events.last?.reason == .timeLimit && bench.tree.state.value.reads == reads)
    }

    @Test func nothingIsMadeWhenOff() throws {
        let name = "koebumi-probe-\(UUID().uuidString)", defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let folder = FileManager.default.temporaryDirectory
        var made = 0
        let sources = {
            made += 1
            return MeetingWindowProbe.Sources()
        }
        #expect(MeetingWindowProbe.ifEnabled(folder: folder, now: { 0 }, defaults: defaults, sources: sources) == nil && made == 0)
        defaults.set(true, forKey: MeetingWindowProbe.settingKey)
        #expect(MeetingWindowProbe.ifEnabled(folder: folder, now: { 0 }, defaults: defaults, sources: sources) != nil && made == 1)
    }

    /// 本物の要素を、入れて取り出せるか。アプリには何も聞かないので、許可は要らない
    @Test func realElementsCanBeKept() {
        func make(_ pid: pid_t) -> ProbeElement { ProbeElement(AnyHashable(AXUIElementCreateApplication(pid))) }
        #expect(Set([make(99_999_999), make(99_999_999), make(99_999_998)]).count == 2)
        var pid: pid_t = 0
        if let element = LiveProbeTree.element(make(99_999_999)) { AXUIElementGetPid(element, &pid) }
        #expect(pid == 99_999_999 && LiveProbeTree.element(FakeTree.element("x")) == nil)
    }

    @Test func aBrokenFolderStopsOnlyTheProbe() async throws {
        let bench = try Bench()
        // window という名前のファイルがあって、フォルダを作れない
        try Data().write(to: bench.window)
        bench.probe.start()
        bench.probe.waitUntilFinished()
        bench.probe.treeRound()
        await bench.probe.imageRound()
        bench.finish()
        #expect(bench.tree.state.value.reads == 0 && bench.camera.shots.value == 0)
    }

    @MainActor @Test func deletingAudioKeepsTheWindowAndDeletingTheMeetingRemovesIt() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("koebumi-window-store-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MeetingStore(root: root), meeting = Meeting(kind: .online)
        store.save(meeting)
        let folder = try #require(store.folder(meeting.id)), log = try ProbeLog(meeting: folder, limit: 1_000_000)
        let quiet = [Float](repeating: 0, count: 1600), loud = [Float](repeating: 0.5, count: 1600)
        try MeetingTrackWriter.encode((quiet + loud)[...]).write(to: folder.appendingPathComponent(MeetingFiles.system))
        try MeetingTrackWriter.encode(quiet[...]).write(to: folder.appendingPathComponent(MeetingFiles.microphone))
        store.deleteAudio(meeting.id)
        let levels = try #require(ProbeLevels.load(MeetingFiles.systemLevels, audio: MeetingFiles.system, in: folder))
        #expect(levels.count == 20 && levels[..<10].allSatisfy { $0 == 0 } && levels[10...].allSatisfy { abs($0 - 0.5) < 0.001 })
        #expect(ProbeLevels.load(MeetingFiles.microphoneLevels, audio: MeetingFiles.microphone, in: folder)?.count == 10)
        store.delete(meeting.id)
        // 消した後に届いた画像で、フォルダが戻らない
        #expect(!log.write(Scene().image(scale: 1), name: "late.heic") && !FileManager.default.fileExists(atPath: folder.path))
    }
}

// MARK: - 画像

@Suite struct ProbeBorderTests {
    static let colors: [(Double, Double, Double)] = [(0.13, 0.8, 0.35), (0.95, 0.85, 0.2), (0.1, 0.45, 0.95), (0.5, 0.35, 0.9)]

    @Test(arguments: 1...6, colors.indices) func theSpeakersBorderIsFoundInAnyColor(_ tiles: Int, _ color: Int) throws {
        let (red, green, blue) = Self.colors[color]
        for isDark in [true, false] {
            for slide in [false, true] {
                var scene = Scene(tiles: tiles, isDark: isDark, slide: slide, seed: tiles * 10 + color)
                scene.speaker = tiles - 1
                scene.color = CGColor(srgbRed: red, green: green, blue: blue, alpha: 1)
                // 保存するときの圧縮も通す
                let data = try #require(ProbeLog.encode(scene.image()))
                let url = FileManager.default.temporaryDirectory.appendingPathComponent("koebumi-\(UUID().uuidString).heic")
                try data.write(to: url)
                defer { try? FileManager.default.removeItem(at: url) }
                let pixels = try #require(ProbePixels.load(url, width: 960)), target = ProbeColor(red: Int(red * 255), green: Int(green * 255), blue: Int(blue * 255))
                let found = pixels.borders().filter { $0.color.distance(target) <= 90 }
                #expect(found.count == 1 && ProbePixels.isSame(found.first?.rect ?? .zero, scene.tileRects[tiles - 1], within: 6),
                        "\(tiles) \(color) \(isDark) \(slide) \(found)")
                scene.speaker = nil
                let silent = try #require(ProbePixels(scene.image(), width: 960))
                #expect(!silent.borders().contains { $0.color.distance(target) <= 90 && ProbePixels.isSame($0.rect, scene.tileRects[tiles - 1], within: 6) })
            }
        }
    }

    @Test func theLargestStillAreaIsTheSlide() throws {
        let frames = try (0..<4).map { try #require(ProbePixels(Scene(slide: true, seed: $0).image(scale: 1), width: 960)).cells() }
        let still = try #require(ProbePixels.largestStill(frames))
        #expect(still.rect.width * 24 >= 680 && still.rect.height * 24 >= 480 && still.detail > 0.1)
    }
}

// MARK: - 報告

@Suite struct ProbeReportTests {
    @Test(arguments: [0, 0.4, 1.2]) func theLagIsFound(_ lag: TimeInterval) throws {
        let sound = (0..<600).map { ($0 / 37) % 2 == 1 }, shift = Int((lag * 10).rounded())
        let marks: [Bool?] = sound.indices.map { $0 < shift ? false : sound[$0 - shift] }
        let match = try #require(ProbeCorrelation(sound: sound).best(marks))
        #expect(abs(match.lag - lag) < 0.01 && match.difference > 0.95)
        // 音がずっと鳴っていれば、比べられない
        #expect(ProbeCorrelation(sound: [Bool](repeating: true, count: 600)).best(marks) == nil)
    }

    @Test func onlyKnownWordsArePrinted() {
        let texts = ["Alice Smith, Computer audio muted", "Alice Smith is speaking", "田中 花子さんが話しています", "田中 花子", "commuter", "tanaka@example.com", "明日の 10:00 に会いましょう。"]
        let redactor = ProbeRedactor(texts: texts), labels = texts.map(redactor.label)
        #expect(labels[0].words == ["computer audio", "muted"] || labels[0].words == ["muted", "computer audio"])
        #expect(labels[0].token == labels[1].token && labels[1].words == ["is speaking"] && labels[2].words == ["話しています"] && labels[2].token == labels[3].token)
        #expect(labels[4].words.isEmpty && labels[5].token?.hasPrefix("T") == true && labels[6].token?.hasPrefix("T") == true)
        #expect(labels[3].shape == "5字・漢字")
        for name in ["kssMZb", "oZRSLe", "fui-Flex", "vdi-frame-occlusion", "shareBar"] { #expect(redactor.className(name) == name) }
        for name in ["tile-AliceSmith", "tilealicesmithx", "a@b.co", "user-12345", "090-1234-567", "https___x", "田中", "x y", "w-[10px]"] { #expect(redactor.className(name) != name) }
        // 記録の文に出てこない名前も出さない
        for name in ["tile-TanakaTaro", "tanaka", "TanakaT", "AnnLee", "SatoKST", "satoKST", "Schmidt", "ASchmid", "McCoy", "user-suzuki", "f1tanaka", "tile-kssMZb", "acme-corp"] {
            #expect(redactor.className(name) != name, "\(name)")
        }
        #expect(redactor.identifier("kssMZb") != "kssMZb")
        #expect(redactor.identifier("microphone-button") == "microphone-button")
        // 識別子は、記録の文に出てこないローマ字の名前も出さない
        #expect(redactor.identifier("participant-sato") != "participant-sato")
        #expect(ProbeRedactor.role("AXGroup") == "AXGroup" && ProbeRedactor.role("田中") != "田中")
    }

    /// 40 秒の会議。相手は 5 秒ごとに話し、0.5 秒遅れて印と枠が出る。25 秒から資料を共有する
    @Test func theReportFindsMarksWithoutLeakingText() async throws {
        let secrets = ["田中", "花子", "Alice", "Smith", "AliceSmith", "alice", "abc-defg-hij", "meet.google.com", "https", "example.com", "ひみつ", "計画", "給料", "03-1234", "定例"]
        let bench = try Bench()
        bench.tree.set("tile0", ProbeNode(role: "AXGroup", identifier: "participant-alice@example.com", classes: ["oZRSLe", "tile-AliceSmith"], frame: rect(126, 76, 448, 238)), ["name0"])
        bench.tree.set("name0", ProbeNode(role: "AXStaticText", value: "Alice Smith", frame: rect(130, 290, 90, 16)))
        bench.tree.set("tile1", ProbeNode(role: "AXGroup", classes: ["oZRSLe"], label: "田中 花子, Computer audio muted", frame: rect(586, 76, 448, 238)), ["name1"])
        bench.tree.set("name1", ProbeNode(role: "AXStaticText", value: "田中 花子", frame: rect(590, 290, 90, 16)))
        bench.tree.set("chat", ProbeNode(role: "AXStaticText", value: "ひみつの計画です。給料は 03-1234-5678 へ https://example.com/x", frame: rect(700, 500, 200, 40)))
        bench.tree.set("input", ProbeNode(role: "AXTextArea", title: "Alice Smith にメッセージ", value: "alice@example.com", frame: rect(700, 560, 200, 40)))
        let content = ["tile0", "tile1", "chat", "input"]
        bench.open(title: "Meet – ひみつの定例 - Google Chrome", url: "https://meet.google.com/abc-defg-hij", content: content)
        bench.tree.set("banner", ProbeNode(role: "AXStaticText", classes: ["shareBar"], value: "Alice Smith is presenting", frame: rect(300, 60, 200, 20)))
        func isTalking(_ time: TimeInterval) -> Bool { time >= 0 && Int(time / 5) % 2 == 1 }
        #expect(bench.probe.open())
        var frame = 0
        await bench.run(until: 40) { time in
            let isOn = isTalking(time - 0.5), isSharing = time >= 25
            frame += 1
            bench.tree.change("tile0") { $0.node.classes = ["oZRSLe", "tile-AliceSmith"] + (isOn ? ["kssMZb"] : []) }
            bench.tree.change("page") { $0.children = content + (isSharing ? ["banner"] : []) }
            var scene = Scene(slide: isSharing, seed: frame)
            scene.speaker = isOn ? 0 : nil
            bench.camera.image.value = scene.image(scale: 1)
        }
        bench.finish()
        var samples = [Float](repeating: 0.0001, count: 40 * 16000)
        for i in samples.indices where isTalking(Double(i) / 16000) { samples[i] = 0.3 * sin(Float(i) * 0.1) }
        try MeetingTrackWriter.encode(samples[...]).write(to: bench.folder.appendingPathComponent(MeetingFiles.system))
        try MeetingTrackWriter.encode([Float](repeating: 0.0001, count: 40 * 16000)[...]).write(to: bench.folder.appendingPathComponent(MeetingFiles.microphone))
        ProbeLevels.save(in: bench.folder)
        for url in MeetingFiles.audio(in: bench.folder) { try FileManager.default.removeItem(at: url) }

        let text = try ProbeReport(bench.folder).text()
        for secret in secrets { #expect(!text.localizedCaseInsensitiveContains(secret), "\(secret)") }
        #expect(!text.contains(bench.folder.path) && !text.contains(NSUserName()))
        #expect(text == (try ProbeReport(bench.folder).text()))

        let marks = try #require(text.components(separatedBy: "### 相手の音と一緒に変わる印").last?.components(separatedBy: "###").first)
        let top = try #require(marks.split(separator: "\n").first { $0.hasPrefix("- ") })
        #expect(top.contains("クラス kssMZb") && top.contains("ずれ +0."), "\(marks)")
        let borders = try #require(text.components(separatedBy: "### 相手の音と一緒に現れる枠").last?.components(separatedBy: "###").first)
        // 名前の番号は、記録に出てきた順。タイルの説明と入力欄の題名の後に、Alice のタイルの名前が出てくる
        let place = try #require(borders.split(separator: "\n").first { $0.hasPrefix("- 横 ") })
        #expect(borders.contains("- 色 #1") && place.hasPrefix("- 横 26・縦 26・大きさ 448×23") && place.contains("重なる名前 P3"), "\(borders)")
        let sharing = try #require(text.components(separatedBy: "### 画面の共有").last)
        #expect(sharing.contains("共有中の語が現れた: 1 回") && sharing.contains("クラス shareBar") && sharing.contains("is presenting"), "\(sharing)")
        #expect(text.contains("Meet の Web 版、Chrome、理由: ページの URL"))
    }

    @Test func aRecordCutInTheMiddleCanBeRead() async throws {
        let bench = try Bench()
        bench.open(title: "Meet - abc-defg-hij", url: "https://meet.google.com/abc-defg-hij", content: [])
        #expect(bench.probe.open())
        await bench.run(until: 2)
        let url = bench.window.appendingPathComponent(MeetingFiles.events)
        try (Data(contentsOf: url) + Data(#"{"k":"add","t":2,"w"#.utf8)).write(to: url)
        try FileManager.default.removeItem(at: bench.window.appendingPathComponent(try #require(bench.events.first { $0.k == .image }?.file)))
        let text = try ProbeReport(bench.folder).text()
        #expect(text.contains("読めなかった行: 1") && text.contains("途中で切れている") && text.contains("開けなかった画像: 1 枚") && text.contains("大きさの記録がない"))
    }
}
