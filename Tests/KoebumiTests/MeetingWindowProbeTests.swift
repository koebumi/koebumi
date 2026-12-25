import AppKit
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
        /// 値を読めない設定
        var unreadable: Set<String> = []
        /// 変わったのに、失敗が返る設定
        var failsAfterChanging: Set<String> = []
        /// 偽に戻すのにかかる、本物の時間（秒）
        var restoreDelay: TimeInterval = 0
        /// 偽に戻す頼みを、この回数だけ失敗する
        var restoreFailures = 0
        var reads = 0
        var isAllowed = true
        var isBusy = false
        /// この要素を読んだら、続く読み取りに返事をしなくなる
        var busyAfter: String?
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
    func flag(_ pid: pid_t, _ attribute: String) -> Bool? { state.withLock { $0.unreadable.contains(attribute) || $0.isBusy ? nil : $0.flags[attribute] ?? false } }

    func setFlag(_ pid: pid_t, _ attribute: String, _ value: Bool) -> Bool {
        if !value { Thread.sleep(forTimeInterval: state.value.restoreDelay) }
        return state.withLock {
            $0.sets.append("\(attribute)=\(value)")
            guard $0.accepted.contains(attribute) else { return false }
            if !value, $0.restoreFailures > 0 {
                $0.restoreFailures -= 1
                return false
            }
            $0.flags[attribute] = value
            return !$0.failsAfterChanging.contains(attribute)
        }
    }

    func read(_ element: ProbeElement) -> ProbeRead {
        let (result, cost): (ProbeRead, TimeInterval) = state.withLock { state in
            state.reads += 1
            if state.isBusy { return (.busy, state.cost) }
            guard let item = state.items[element.raw.base as! String] else { return (.gone, state.cost) }
            if state.busyAfter == element.raw.base as? String { (state.isBusy, state.busyAfter) = (true, nil) }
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
    /// 撮っている間に起こすこと
    let onCapture = Locked<(@Sendable () -> Void)?>(nil)
    /// 一覧を頼まれたまま、返さない間
    let isListStuck = Locked(false)
    var isAllowed: Bool { allowed.value }
    func windows() async throws -> [ProbeCameraWindow] {
        while isListStuck.value { try await Task.sleep(for: .milliseconds(5)) }
        return list.value
    }
    func capture(_ id: UInt32) async throws -> CGImage {
        shots.withLock { $0 += 1 }
        onCapture.value?()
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
    let sources: MeetingWindowProbe.Sources
    let probe: MeetingWindowProbe
    let settings: URL
    let center = NotificationCenter()
    let running: Locked<[ProbeProcess]>
    static let pid: pid_t = 41

    init(app: String = "com.google.Chrome", mic: [String]? = nil, limits: ProbeTreeReader.Limits = .init(), maxSize: Int = 1_000_000_000) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        tree = FakeTree(time)
        var sources = MeetingWindowProbe.Sources()
        sources.tree = tree
        sources.camera = camera
        sources.makeMonitor = { [monitorStopped] in FakeMonitor(mic ?? [app], monitorStopped, $0) }
        running = Locked([ProbeProcess(pid: Self.pid, bundleID: app, startedAt: 5)])
        sources.processes = { [running] in running.value }
        settings = folder.appendingPathComponent("settings.json")
        sources.settings = ProbeSettings { [settings] in settings }
        sources.queue = DispatchQueue(label: "Koebumi.test")
        sources.center = center
        sources.freeSpace = { [free] _ in free.value }
        sources.clock = { [time] in time.value }
        sources.limits = limits
        sources.maxSize = maxSize
        self.sources = sources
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
        for title in ["Meet - abc-defg-hij - Google Chrome", "Google Meet - Meet - abc-defg-hij", "Meet - abc-defg-hij - Google Chrome – 仕事"] {
            #expect(verdict("com.google.Chrome", title) == web(.meet, .title))
            // about:blank などは、ページの URL とみなさない
            #expect(verdict("com.google.Chrome", title, pages: ["about:blank"]) == web(.meet, .title))
        }
        #expect(verdict("org.mozilla.firefox", "Zoom ミーティング — Mozilla Firefox") == web(.zoom, .title))
        for title in ["", "Meet the team - Google Chrome", "Zoom の使い方 - Google Chrome", "Microsoft Teams とは",
                      // 題名だけでは、会議かどうかを決められない
                      "Zoom Meeting Tips and Tricks | Example Blog", "Zoom 会議 の始め方", "Meet – the team", "Meet – 週の定例 - Google Chrome", "Chat | 相手 | Microsoft Teams",
                      "週の定例 | Microsoft Teams - Microsoft Edge", "Meet - abc-defg-hijk", "Meet - abc-defg-hij-klm"] { #expect(verdict("com.google.Chrome", title) == .unknown) }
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

    private func step(_ reader: inout ProbeTreeReader, _ tree: FakeTree, _ mirror: inout Mirror, at time: TimeInterval = 0, hasTime: () -> Bool = { true }, hasTimeForRecent: () -> Bool = { true }) -> ProbeTreeReader.Round {
        var changes: [ProbeTreeReader.Change] = []
        let round = reader.step(at: time, hasTime: hasTime, hasTimeForRecent: hasTimeForRecent, read: tree.read) { changes.append($0) }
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

    /// 変わり続ける要素が多くても、残りの要素に順番が回る
    @Test(arguments: [0.001, 0.0013, 0.002]) func manyChangingElementsDoNotStarveTheRest(_ cost: TimeInterval) {
        let clock = Locked<TimeInterval>(0), tree = FakeTree(clock)
        tree.set("root", ProbeNode(role: "AXWindow"), (0..<200).map { "g\($0)" })
        for i in 0..<200 { tree.set("g\(i)", ProbeNode(role: "AXGroup")) }
        tree.state.withLock { $0.cost = cost }
        var reader = ProbeTreeReader(root: FakeTree.element("root")), mirror = Mirror(), seenAt: Int?, laps = 0
        for i in 0..<400 where seenAt == nil {
            if i % 10 == 0 { for j in 0..<90 { tree.change("g\(j)") { $0.node.value = "\(i)" } } }
            if i == 100 { tree.change("g195") { $0.node.classes = ["on"] } }
            let start = clock.value
            if step(&reader, tree, &mirror, at: Double(i) / 2, hasTime: { clock.value < start + 0.1 }, hasTimeForRecent: { clock.value < start + 0.05 }).isComplete { laps += 1 }
            if mirror.nodes.values.contains(where: { $0.classes == ["on"] }) { seenAt = i }
        }
        #expect((seenAt ?? .max) <= 115 && laps > 5, "\(seenAt ?? -1) \(laps)")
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
        #expect(images.count == 5 && images.map(\.t) == [12, 12.5, 13, 13.5, 14])
        // 最後の 1 枚は、撮った後に確かめる前に止まったので残さない。ほかは縮めずに残す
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
        #expect(bench.tree.state.value.reads == 0 && bench.events.filter { $0.k == .image }.count == 3)
        #expect(bench.events.filter { $0.reason == .noAccessibility }.count == 1)
        #expect(bench.events.contains { $0.window?.reason == .title })
        bench.tree.state.withLock { $0.isAllowed = true }
        bench.camera.allowed.value = false
        await bench.run(until: 4)
        #expect(bench.events.filter { $0.reason == .noScreenCapture }.count == 1 && bench.events.filter { $0.k == .image }.count == 3)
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

    private func teams() throws -> Bench {
        let bench = try Bench(app: "com.microsoft.teams2")
        bench.tree.set("leave", ProbeNode(role: "AXButton", domID: "hangup-button"))
        bench.tree.set("mic", ProbeNode(role: "AXButton", domID: "microphone-button"))
        bench.open(title: "定例 | Microsoft Teams", url: "https://teams.microsoft.com/", content: ["leave", "mic"])
        return bench
    }

    private func log(_ bench: Bench) throws -> String { try String(contentsOf: bench.window.appendingPathComponent(MeetingFiles.events), encoding: .utf8) }

    @Test(arguments: [true, false]) func aTeamsWindowWithoutCallControlsIsNoLongerAMeeting(_ keepsTitle: Bool) async throws {
        let bench = try teams()
        #expect(bench.probe.open())
        await bench.run(until: 3)
        let shots = bench.camera.shots.value
        #expect(shots > 0)
        bench.tree.set("chat", ProbeNode(role: "AXStaticText", value: "ひみつの話"))
        bench.tree.change("page") { $0.children = ["chat"] }
        // 片方の要素は残っているが、木からは外れている
        bench.tree.state.withLock { $0.items["leave"] = nil }
        let title = keepsTitle ? "定例 | Microsoft Teams" : "ひみつの相手 | Microsoft Teams"
        bench.tree.change("window") { $0.node.title = title }
        bench.camera.list.withLock { $0[0].title = title }
        await bench.run(until: 20)
        bench.finish()
        #expect(bench.camera.shots.value <= shots + 2, "\(shots) \(bench.camera.shots.value)")
        #expect(try !log(bench).contains("ひみつ"))
    }

    @Test func callControlsSeenAtDifferentTimesAreNotAMeeting() async throws {
        let bench = try teams()
        bench.tree.change("page") { $0.children = ["leave"] }
        #expect(bench.probe.open())
        await bench.run(until: 3)
        bench.tree.change("page") { $0.children = [] }
        await bench.run(until: 6)
        bench.tree.change("page") { $0.children = ["mic"] }
        await bench.run(until: 9)
        bench.finish()
        #expect(bench.camera.shots.value == 0 && !bench.events.contains { $0.window?.kind != nil })
        // 会議と分からないウインドウの題名は残さない
        #expect(try !log(bench).contains("定例"))
    }

    @Test(arguments: [true, false]) func nothingIsCapturedWhileTheAppDoesNotAnswer(_ changesTitle: Bool) async throws {
        let bench = try Bench()
        addTile(bench)
        bench.open(title: "Meet - abc-defg-hij", url: Self.meet, content: ["tile"])
        #expect(bench.probe.open())
        await bench.run(until: 2)
        let shots = bench.camera.shots.value
        bench.tree.state.withLock { $0.isBusy = true }
        if changesTitle { bench.camera.list.withLock { $0[0].title = "ひみつの銀行" } }
        await bench.run(until: 30)
        // 題名が変わったらすぐ、変わらなくても 2 秒ほどで止める
        #expect(bench.camera.shots.value <= shots + (changesTitle ? 0 : 5), "\(shots) \(bench.camera.shots.value)")
        bench.tree.state.withLock { $0.isBusy = false }
        let stopped = bench.camera.shots.value
        await bench.run(until: 33)
        #expect(bench.camera.shots.value > stopped)
    }

    /// 撮っている間にタブが変わった。木と、許可がないときは一覧の題名で、撮った後にも確かめる
    @Test(arguments: [true, false]) func anImageTakenWhileThePageChangedIsNotKept(_ isAllowed: Bool) async throws {
        let bench = try Bench()
        bench.open(title: "Meet - abc-defg-hij", url: Self.meet, content: [])
        bench.tree.state.withLock { $0.isAllowed = isAllowed }
        #expect(bench.probe.open())
        await bench.run(until: 2)
        let shots = bench.camera.shots.value, time = bench.time.value
        #expect(shots > 0)
        bench.camera.onCapture.value = { [tree = bench.tree, camera = bench.camera] in
            tree.change("window") { $0.node.title = "ひみつの銀行" }
            tree.change("page") { $0.node.url = "https://example.com/" }
            camera.list.withLock { $0[0].title = "ひみつの銀行" }
        }
        await bench.run(until: 8)
        bench.finish()
        #expect(bench.camera.shots.value == shots + 1 && !bench.events.contains { $0.k == .image && $0.t >= time })
        let files = try FileManager.default.contentsOfDirectory(atPath: bench.window.path).filter { $0.hasSuffix(".heic") }
        #expect(files.count == bench.events.filter { $0.k == .image }.count)
    }

    /// 読んでいる途中で返事がなくなったら、読んだ文は、まだ会議だと分かるまで書かない
    @Test(arguments: [true, false]) func textReadBeforeTheAppStoppedAnsweringWaitsForConfirmation(_ isStillMeeting: Bool) async throws {
        let bench = try Bench()
        bench.tree.set("late", ProbeNode(role: "AXStaticText", value: "途中の文"))
        bench.open(title: "Meet - abc-defg-hij", url: Self.meet, content: [])
        #expect(bench.probe.open())
        await bench.run(until: 2)
        bench.tree.change("page") { $0.children = ["late"] }
        bench.tree.state.withLock { $0.busyAfter = "late" }
        await bench.run(until: 5)
        #expect(bench.tree.state.value.isBusy)
        #expect(try !log(bench).contains("途中の文"))
        bench.tree.state.withLock { $0.isBusy = false }
        if !isStillMeeting {
            bench.tree.change("window") { $0.node.title = "別のページ" }
            bench.tree.change("page") { $0.node.url = "https://example.com/" }
        }
        await bench.run(until: 8)
        bench.finish()
        #expect(try log(bench).contains("途中の文") == isStillMeeting)
    }

    @Test func aSettingThatChangedDespiteAnErrorIsRestored() async throws {
        let bench = try Bench()
        bench.open(title: "Meet - abc-defg-hij", url: Self.meet, content: [])
        bench.tree.state.withLock { $0.failsAfterChanging = ["AXManualAccessibility", "AXEnhancedUserInterface"] }
        #expect(bench.probe.open())
        await bench.run(until: 12)
        bench.finish()
        #expect(bench.tree.state.value.sets.contains("AXManualAccessibility=true") && !bench.tree.state.value.flags.values.contains(true))
    }

    @Test func aSettingWithAnUnknownValueIsNotTouched() async throws {
        let bench = try Bench()
        bench.open(title: "Meet - abc-defg-hij", url: Self.meet, content: [])
        bench.tree.state.withLock { $0.unreadable = ["AXManualAccessibility", "AXEnhancedUserInterface"] }
        #expect(bench.probe.open())
        await bench.run(until: 12)
        bench.finish()
        #expect(bench.tree.state.value.sets.isEmpty && bench.events.contains { $0.reason?.rawValue == "settingUnreadable" })
    }

    @Test func aFailedRestoreIsTriedAgain() async throws {
        let bench = try Bench()
        bench.open(title: "Meet - abc-defg-hij", url: Self.meet, content: [])
        #expect(bench.probe.open())
        await bench.run(until: 12)
        bench.tree.state.withLock { $0.restoreFailures = 1 }
        bench.finish()
        #expect(bench.tree.state.value.flags.count == 2 && !bench.tree.state.value.flags.values.contains(true))
    }

    /// 会議アプリの設定を 2 つとも変えたところまで進める
    private func asked(_ start: Bool = false) async throws -> Bench {
        let bench = try Bench()
        bench.open(title: "Meet - abc-defg-hij", url: Self.meet, content: [])
        if start { bench.probe.start() } else { #expect(bench.probe.open()) }
        bench.probe.waitUntilFinished()
        // start() の時計は止まっているので、読むたびに進める
        for _ in 0..<30 {
            bench.sources.queue.sync { bench.probe.treeRound() }
            bench.time.withLock { $0 += 0.5 }
        }
        #expect(bench.tree.state.value.flags == ["AXManualAccessibility": true, "AXEnhancedUserInterface": true])
        return bench
    }

    @Test func quittingRightAfterStoppingWaitsForTheRestore() async throws {
        let bench = try await asked(true)
        bench.tree.state.withLock { $0.restoreDelay = 0.1 }
        bench.probe.stop()
        bench.center.post(name: NSApplication.willTerminateNotification, object: nil)
        #expect(!bench.tree.state.value.flags.values.contains(true))
        bench.probe.waitUntilFinished()
        // 戻し終わったら、控えも残さない
        #expect(!FileManager.default.fileExists(atPath: bench.settings.path))
    }

    @Test func settingsLeftByACrashAreRestoredAtTheNextLaunch() async throws {
        let bench = try await asked()
        #expect(bench.sources.settings.entries().map(\.attribute) == ["AXManualAccessibility", "AXEnhancedUserInterface"])
        // 止めずに終わった後の、次の起動
        MeetingWindowProbe.restoreLeftovers(bench.sources)
        bench.sources.queue.sync {}
        #expect(!bench.tree.state.value.flags.values.contains(true) && bench.sources.settings.isEmpty)
        // 控えがなければ、何も読まず、何も変えない
        let sets = bench.tree.state.value.sets, reads = bench.tree.state.value.reads
        MeetingWindowProbe.restoreLeftovers(bench.sources)
        bench.sources.queue.sync {}
        #expect(bench.tree.state.value.sets == sets && bench.tree.state.value.reads == reads && bench.sources.settings.isEmpty)
    }

    @Test func settingsOfARestartedAppAreNotTouched() async throws {
        let bench = try await asked()
        let sets = bench.tree.state.value.sets
        // pid は同じでも、起動し直した別のプロセス
        bench.running.withLock { $0[0].startedAt = 6 }
        MeetingWindowProbe.restoreLeftovers(bench.sources)
        bench.sources.queue.sync {}
        #expect(bench.tree.state.value.sets == sets && bench.sources.settings.isEmpty)
    }

    @Test func settingsThatCannotBeRestoredStayOnRecord() async throws {
        let bench = try await asked()
        bench.tree.state.withLock { $0.restoreFailures = 100 }
        bench.finish()
        #expect(bench.events.contains { $0.reason == .settingNotRestored } && bench.sources.settings.entries().count == 2)
        // 次の録音は、残った設定を戻してから読むので「もともと読めた」と間違えない
        bench.tree.state.withLock { $0.restoreFailures = 0 }
        try FileManager.default.removeItem(at: bench.window)
        let next = MeetingWindowProbe(folder: bench.folder, now: { 0 }, sources: bench.sources)
        #expect(next.open() && !bench.tree.state.value.flags.values.contains(true))
        next.stop()
        next.waitUntilFinished()
    }

    @Test func theNextRecordingWaitsForTheRestore() async throws {
        let bench = try await asked()
        bench.tree.state.withLock { $0.restoreDelay = 0.1 }
        let folder = bench.folder.appendingPathComponent("next", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let flags = Locked<[Bool]>([])
        var sources = bench.sources
        sources.makeMonitor = { [tree = bench.tree, stopped = bench.monitorStopped] in
            flags.value = Array(tree.state.value.flags.values)
            return FakeMonitor([], stopped, $0)
        }
        let next = MeetingWindowProbe(folder: folder, now: { 0 }, sources: sources)
        bench.probe.stop()
        next.start()
        next.waitUntilFinished()
        #expect(flags.value == [false, false])
        next.stop()
        next.waitUntilFinished()
    }

    @Test func aSettingIsNotChangedWithoutARecord() async throws {
        let bench = try Bench()
        bench.open(title: "Meet - abc-defg-hij", url: Self.meet, content: [])
        #expect(bench.probe.open())
        // 控えの場所がフォルダなので、書けない
        try FileManager.default.createDirectory(at: bench.settings.appendingPathComponent("x"), withIntermediateDirectories: true)
        await bench.run(until: 12)
        #expect(bench.tree.state.value.sets.isEmpty && bench.events.contains { $0.reason == .settingNotRemembered })
    }

    @Test func aProcessIsKnownByItsStartTime() {
        let start = ProbeProcess.startTime(getpid())
        #expect((start ?? 0) > 1_600_000_000_000_000 && start == ProbeProcess.startTime(getpid()) && ProbeProcess.startTime(99_999_999) == nil)
    }

    @Test func browsersWithoutAMeetingAreNotAsked() async throws {
        let bench = try Bench()
        bench.open(title: "Example", url: "https://example.com/", content: [])
        #expect(bench.probe.open())
        await bench.run(until: 12)
        #expect(bench.tree.state.value.sets.isEmpty)
        // 会議らしい題名でも、URL が別のページなら頼まない
        bench.tree.change("window") { $0.node.title = "Meet – the team" }
        await bench.run(until: 24)
        #expect(bench.tree.state.value.sets.isEmpty && bench.camera.shots.value == 0)
    }

    @Test func aTitleThatOnlyLooksLikeAMeetingIsNotCaptured() async throws {
        let bench = try Bench()
        bench.open(title: "Meet – ひみつの定例", content: [])
        #expect(bench.probe.open())
        await bench.run(until: 12)
        // ページを読めるようにすることだけは頼む。読めれば URL で決まる
        #expect(!bench.tree.state.value.sets.isEmpty && bench.camera.shots.value == 0)
        bench.tree.state.withLock { $0.isAllowed = false }
        await bench.run(until: 15)
        bench.finish()
        #expect(try bench.camera.shots.value == 0 && !log(bench).contains("ひみつ"))
    }

    @Test func aLateSpeakerMarkIsFoundOnABusyScreen() async throws {
        let bench = try Bench()
        bench.open(title: "Meet - abc-defg-hij", url: Self.meet, content: (0..<200).map { "c\($0)" })
        for i in 0..<200 { bench.tree.set("c\(i)", ProbeNode(role: "AXGroup")) }
        bench.tree.state.withLock { $0.cost = 0.002 }
        bench.camera.allowed.value = false
        #expect(bench.probe.open())
        await bench.run(until: 90) { time in
            if Int(time * 2) % 10 == 0 { for j in 0..<90 { bench.tree.change("c\(j)") { $0.node.value = "\(time)" } } }
            if time >= 60 { bench.tree.change("c195") { $0.node.classes = ["on"] } }
        }
        #expect(bench.events.contains { $0.k == .change && $0.node?.classes == ["on"] })
    }

    @Test func theSizeLimitAlsoAppliesToTheTree() async throws {
        let bench = try Bench(maxSize: 3000)
        addTile(bench)
        bench.open(title: "Meet - abc-defg-hij", url: Self.meet, content: ["tile"])
        bench.camera.allowed.value = false
        #expect(bench.probe.open())
        await bench.run(until: 60) { time in bench.tree.change("name") { $0.node.value = "\(time)" } }
        bench.finish()
        #expect(try log(bench).utf8.count < 3500 && bench.events.last?.reason == .sizeLimit)
    }

    @Test func littleSpaceStopsTheTreeToo() async throws {
        let bench = try Bench()
        addTile(bench)
        bench.open(title: "Meet - abc-defg-hij", url: Self.meet, content: ["tile"])
        #expect(bench.probe.open())
        await bench.run(until: 2)
        bench.free.value = 1000
        await bench.run(until: 10)
        bench.probe.waitUntilFinished()
        #expect(bench.events.last?.reason == .lowDisk && (bench.events.last?.t ?? 99) <= 7.5)
    }

    @Test func aStuckWindowListIsReported() async throws {
        let bench = try Bench()
        bench.open(title: "Meet - abc-defg-hij", url: Self.meet, content: [])
        bench.camera.isListStuck.value = true
        #expect(bench.probe.open())
        let round = Task { await bench.probe.imageRound() }
        try await Task.sleep(for: .milliseconds(100))
        bench.time.value = 10
        bench.finish()
        bench.camera.isListStuck.value = false
        await round.value
        #expect(bench.events.contains { $0.reason?.rawValue == "listStuck" })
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

    @Test func nothingIsCapturedWithoutSpace() async throws {
        let bench = try Bench()
        addTile(bench)
        bench.open(title: "Meet - abc-defg-hij", url: Self.meet, content: ["tile"])
        bench.free.value = MeetingWindowProbe.minimumSpace - 1
        #expect(bench.probe.open())
        await bench.run(until: 2)
        bench.probe.waitUntilFinished()
        #expect(bench.camera.shots.value == 0 && bench.events.last?.reason == .lowDisk)
    }

    @Test func recordingEndsAfterTenMinutes() async throws {
        let bench = try Bench()
        addTile(bench)
        bench.open(title: "Meet - abc-defg-hij", url: Self.meet, content: ["tile"])
        #expect(bench.probe.open())
        await bench.run(until: 2)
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
        let redactor = ProbeRedactor(), labels = texts.map(redactor.label)
        #expect(labels[0].words == ["computer audio", "muted"] || labels[0].words == ["muted", "computer audio"])
        #expect(labels[0].token == labels[1].token && labels[1].words == ["is speaking"] && labels[2].words == ["話しています"] && labels[2].token == labels[3].token)
        #expect(labels[4].words.isEmpty && labels[5].token?.hasPrefix("T") == true && labels[6].token?.hasPrefix("T") == true)
        #expect(labels[3].shape == "5字・漢字")
        // 名前は、一覧と丸ごと同じものだけを出し、ほかは番号にする
        let names = ProbeRedactor()
        for name in ["kssMZb", "vdi-frame-occlusion", "hangup-button", "AXGroup", "AXStandardWindow"] { #expect(names.name(name) == name) }
        for (i, name) in ["tile-AliceSmith", "fui-Flex", "shareBar", "田中", "AXGroupTanaka", "kssmzb", "tile-kssMZb"].enumerated() { #expect(names.name(name) == "C\(i + 1)") }
        #expect(names.name("shareBar") == "C3")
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
        #expect(sharing.contains("共有中の語が現れた: 1 回") && sharing.contains("クラス C") && sharing.contains("is presenting"), "\(sharing)")
        #expect(text.contains("Meet の Web 版、Chrome、理由: ページの URL"))
    }

    /// 木のあらゆる場所に文を入れた記録から、報告を作る。文は 1 秒ごとに出たり消えたりして、相手の音と一緒に変わる
    private func report(texts: [String], ids: [String], isMeeting: Bool = true, ms: Double = 20) throws -> String {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("koebumi-report-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let log = try ProbeLog(meeting: folder, limit: .max), kind = isMeeting ? MeetingWindowKind(service: .meet, form: .web) : nil
        var events = [ProbeEvent(.start, at: 0)], id = 0
        for (i, text) in texts.enumerated() {
            var event = ProbeEvent(.window, at: 0, window: 1)
            event.window = ProbeEvent.Window(bundleID: "com.google.Chrome.app.\(ids[i % ids.count])", kind: kind, reason: isMeeting ? .title : nil, title: text, url: text,
                                             subrole: ids[i % ids.count], width: 900, height: 600)
            events.append(event)
        }
        var nodes: [ProbeNode] = []
        for text in texts {
            let frame = rect(10, 10, 100, 20)
            nodes += [ProbeNode(role: "AXGroup", title: text, frame: frame), ProbeNode(role: "AXGroup", label: text, frame: frame), ProbeNode(role: "AXGroup", value: text, frame: frame),
                      ProbeNode(role: "AXGroup", title: "\(text) is presenting", url: text), ProbeNode(role: text, subrole: text, identifier: text, domID: text, classes: [text], frame: frame)]
        }
        for name in ids {
            nodes += [ProbeNode(role: name, value: "a", frame: rect(1, 1, 5, 5)), ProbeNode(role: "AXGroup", subrole: name), ProbeNode(role: "AXGroup", identifier: name),
                      ProbeNode(role: "AXGroup", domID: name), ProbeNode(role: "AXGroup", classes: ["tile", name])]
        }
        for second in 0..<8 {
            var round = ProbeEvent(.round, at: Double(second), window: 1)
            (round.ms, round.count, round.isComplete) = (ms, 10, true)
            events.append(round)
            if second % 2 == 1 {
                for (i, node) in nodes.enumerated() { events.append(ProbeEvent(.add(id: id + i, parent: nil, node), at: Double(second), window: 1)) }
            } else if second > 0 {
                events.append(ProbeEvent(.remove(Array(id..<id + nodes.count)), at: Double(second), window: 1))
                id += nodes.count
            }
        }
        log.append(events)
        let levels = (0..<3000).map { Float($0 / 100 % 2 == 1 ? 0.3 : 0.00001).bitPattern.littleEndian }
        try levels.withUnsafeBytes { Data($0) }.write(to: MeetingFiles.window(in: folder).appendingPathComponent(MeetingFiles.systemLevels))
        return try ProbeReport(folder).text()
    }

    @Test func namesFoundByTheReviewAreNotPrinted() throws {
        let ids = ["participant-max-page", "aMShoji", "uJBrown", "rTSmith", "xKTsuji", "1JClark", "tile-123-456", "AXTanakaTaro"]
        let text = try report(texts: ["Max Page", "庄司 誠", "暗証番号 123456", "マイク"], ids: ids)
        for secret in ids + ["Max", "Page", "庄司", "誠", "123456", "「マイク」"] { #expect(!text.contains(secret), "\(secret)") }
        // 同じ名前には同じ番号が付くので、何が一緒に変わったかは分かる
        #expect(text.range(of: "(クラス|識別子) C[0-9]+（", options: .regularExpression) != nil)
    }

    /// 乱数で作った名前を、木のあらゆる場所に入れる
    @Test(arguments: 1...10) func randomNamesAreNeverPrinted(_ seed: Int) throws {
        var random = SystemSeed(UInt64(seed))
        func pick<T>(_ values: [T]) -> T { values[Int(random.next() % UInt64(values.count))] }
        let kanji = Array("佐藤鈴木高橋渡辺伊東山本中村小林加賀美咲翔太陽菜結衣蓮悠真"), kana = Array("アイウエオカキクケコサシスセソタチツテトナニマミムメモリルレロン")
        let consonants = ["", "k", "s", "t", "n", "h", "m", "r", "sh", "ts", "ch", "ky", "br", "cl", "sm", "schm"], vowels = ["a", "i", "u", "e", "o"]
        let common = ["Max", "Page", "Will", "Bar", "Chat", "Mark", "Grant", "Rose", "Hope", "Tile", "Main", "Host", "Card", "Drew", "Slide", "Stage", "Focus", "Frame"]
        func romaji() -> String { (0..<(2 + Int(random.next() % 2))).map { _ in pick(consonants) + pick(vowels) }.joined().capitalized + pick(["", "n", "th", "tz"]) }
        var texts: [String] = [], ids: [String] = [], secrets: Set<String> = []
        for _ in 0..<6 {
            let japanese = String((0..<4).map { _ in pick(kanji) }), katakana = String((0..<4).map { _ in pick(kana) })
            let first = pick([true, false]) ? romaji() : pick(common), last = pick([true, false]) ? romaji() : pick(common)
            let initial = pick(Array("ABCDEFGHJKLMNPRSTW").map(String.init)), small = pick(Array("abcxyz019").map(String.init))
            let digits = String(format: "%03d-%03d", Int(random.next() % 900) + 100, Int(random.next() % 900) + 100)
            texts += [japanese, "\(katakana)・\(japanese)", "\(first) \(last)", "\(last), \(initial).", "\(japanese) \(digits)", "https://example.com/\(first)-\(digits)", "\(first)さんが話しています"]
            let new = [first + last, "\(first)-\(last)".lowercased(), "participant-\(first)_\(last)", small + initial + last, initial + last, "tile-\(digits)", "AX\(first)\(last)", "AX" + last,
                       first.lowercased(), last, "\(first)\(digits.suffix(3))", japanese, digits]
            ids += new
            secrets.formUnion(new + [first, last, katakana, digits.replacingOccurrences(of: "-", with: "")])
        }
        let text = try report(texts: texts, ids: ids)
        for secret in secrets.union(texts) {
            // 役割の名前（AXGroup など）の一部になる短い語は、語として出ていないかを見る
            let pattern = "(?<![A-Za-z0-9])\(NSRegularExpression.escapedPattern(for: secret))(?![A-Za-z0-9])"
            let isFound = secret.count >= 6 ? text.localizedCaseInsensitiveContains(secret) : text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
            #expect(!isFound, "\(secret)")
        }
        #expect(text.contains("### 相手の音と一緒に変わる印") && text.contains("P1"))
    }

    @Test func aSlowFirstRoundDoesNotBreakTheReport() throws {
        #expect(try report(texts: ["a"], ids: ["b"], ms: 2000).contains("### 画面の共有"))
    }

    @Test func undecidedWindowsAreOnlyCounted() throws {
        let text = try report(texts: ["ひみつ"], ids: ["b"], isMeeting: false)
        #expect(text.contains("不明 1 個") && !text.contains("## ウインドウ"))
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
