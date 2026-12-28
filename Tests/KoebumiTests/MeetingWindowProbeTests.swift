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
        /// 持っていない設定と、返事がない設定
        var missing: Set<String> = [], silent: Set<String> = []
        /// ウインドウが教える URL と番号。URL は、タブを移るとすぐ変わる
        var documents: [String: String] = [:]
        var windowIDs: [String: UInt32] = [:]
        /// 別のデスクトップに移り、一覧が空になった
        var isElsewhere = false
        /// 変わったのに、失敗が返る設定
        var failsAfterChanging: Set<String> = []
        /// 偽に戻すのにかかる、本物の時間（秒）
        var restoreDelay: TimeInterval = 0
        /// 偽に戻す頼みを、この回数だけ失敗する
        var restoreFailures = 0
        var reads = 0
        /// ウインドウの URL を聞かれた回数
        var asks = 0
        var isAllowed = true
        var isBusy = false
        /// いつも返事がない要素。聞くと、その後 0.3 秒もほかの返事がない
        var stuck: Set<String> = []
        var busyUntil: TimeInterval = 0
        /// 1 要素を読むのにかかる時間
        var cost: TimeInterval = 0
    }

    let state = Locked(State())
    let clock: Locked<TimeInterval>
    /// 今は返事がない要素か。ウインドウの URL は document と聞く
    let isQuiet = Locked<(@Sendable (String) -> Bool)?>(nil)
    /// 要素を読んだ直後に起こすこと
    let onRead = Locked<(@Sendable (String) -> Void)?>(nil)

    init(_ clock: Locked<TimeInterval> = Locked(0)) { self.clock = clock }

    var isAllowed: Bool { state.withLock { $0.isAllowed } }
    static func element(_ name: String) -> ProbeElement { ProbeElement(AnyHashable(name)) }

    private func ask<T>(_ body: (State) -> T?) -> ProbeAnswer<T> {
        let time = clock.value
        return state.withLock { $0.isBusy || time < $0.busyUntil ? .busy : body($0).map { .value($0) } ?? .missing }
    }
    func windows(_ pid: pid_t) -> [ProbeElement]? {
        if state.value.isElsewhere { return [] }
        guard case .value(let windows) = ask({ ($0.windows[pid] ?? []).map(Self.element) }) else { return nil }
        return windows
    }
    func document(_ window: ProbeElement) -> ProbeAnswer<String> {
        state.withLock { $0.asks += 1 }
        if isQuiet.value?("document") == true { return .busy }
        let name = window.raw.base as! String, answer = ask { $0.documents[name] }
        return answer != .busy && state.value.items[name] == nil ? .gone : answer
    }
    func windowID(_ window: ProbeElement) -> UInt32? { state.withLock { $0.windowIDs[window.raw.base as! String] } }
    func flag(_ pid: pid_t, _ attribute: String) -> ProbeAnswer<Bool> {
        state.value.silent.contains(attribute) ? .busy : ask { $0.missing.contains(attribute) ? nil : $0.flags[attribute] ?? false }
    }

    func setFlag(_ pid: pid_t, _ attribute: String, _ value: Bool) -> Bool {
        if !value { Thread.sleep(forTimeInterval: state.value.restoreDelay) }
        return state.withLock {
            $0.sets.append("\(attribute)=\(value)")
            guard $0.accepted.contains(attribute), !$0.missing.contains(attribute), !$0.silent.contains(attribute) else { return false }
            if !value, $0.restoreFailures > 0 {
                $0.restoreFailures -= 1
                return false
            }
            $0.flags[attribute] = value
            return !$0.failsAfterChanging.contains(attribute)
        }
    }

    func read(_ element: ProbeElement) -> ProbeRead {
        let name = element.raw.base as! String, time = clock.value
        if isQuiet.value?(name) == true { return .busy }
        let (result, cost): (ProbeRead, TimeInterval) = state.withLock { state in
            state.reads += 1
            if state.isBusy || time < state.busyUntil { return (.busy, state.cost) }
            if state.stuck.contains(name) {
                state.busyUntil = time + 0.55
                return (.busy, 0.25)
            }
            guard let item = state.items[name] else { return (.gone, state.cost) }
            let isHidden = item.node.role == ProbeNode.webArea && state.needs.map { state.flags[$0] != true } == true
            return (.node(item.node, children: isHidden ? [] : item.children.map(Self.element)), state.cost)
        }
        clock.withLock { $0 += cost }
        onRead.value?(name)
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
    let captured = Locked<[UInt32]>([])
    var shots: Int { captured.value.count }
    /// 撮っている間に起こすこと
    let onCapture = Locked<(@Sendable () -> Void)?>(nil)
    /// 一覧を頼まれたら、これを呼んだ後、待たせているものを release() まで返さない
    let onStuckList = Locked<(@Sendable () -> Void)?>(nil)
    private let stuck = Locked<CheckedContinuation<Void, Never>?>(nil)
    func release() { stuck.value?.resume() }
    var isAllowed: Bool { allowed.value }
    func windows() async throws -> [ProbeCameraWindow] {
        if let onStuckList = onStuckList.value {
            await withCheckedContinuation {
                stuck.value = $0
                onStuckList()
            }
        }
        return list.value
    }
    func capture(_ id: UInt32) async throws -> CGImage {
        captured.withLock { $0.append(id) }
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
        settings = folder.appendingPathComponent("settings", isDirectory: true)
        try FileManager.default.createDirectory(at: settings, withIntermediateDirectories: true)
        // もう動いていない Koebumi の控えにする
        sources.settings = ProbeSettings(owner: 99_999_999) { [settings] in settings }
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

    /// 控えのファイルにある設定
    var remembered: [String] {
        ((try? FileManager.default.contentsOfDirectory(at: settings, includingPropertiesForKeys: nil)) ?? [])
            .flatMap { (try? JSONDecoder().decode([ProbeSettings.Entry].self, from: Data(contentsOf: $0))) ?? [] }.map(\.attribute)
    }

    /// 中身を出しているページだと分かるだけの、ボタン
    static let filler = (0..<5).map { "filler\($0)" }

    /// ウインドウを開く。url があれば、中身はページの子。ウインドウは URL を教える
    func open(_ window: String = "window", title: String, url: String? = nil, content: [String], isFilled: Bool = true) {
        for name in Self.filler { tree.set(name, ProbeNode(role: "AXButton")) }
        let content = content + (isFilled ? Self.filler : [])
        tree.set(window, ProbeNode(role: "AXWindow", subrole: "AXStandardWindow", title: title, frame: rect(100, 50, 960, 600)), url == nil ? content : [])
        let id: UInt32 = tree.state.withLock {
            $0.windows[Self.pid, default: []].append(window)
            $0.windowIDs[window] = UInt32(6 + $0.windows[Self.pid]!.count)
            return $0.windowIDs[window]!
        }
        if let url { show(window == "window" ? "page" : "page-\(window)", in: window, title: title, url: url, content: content) }
        camera.list.withLock { $0.append(ProbeCameraWindow(id: id, size: CGSize(width: 960, height: 600), isOnScreen: true)) }
        if camera.image.value == nil { camera.image.value = Scene().image(scale: 1) }
    }

    /// 別のタブに移る。前のタブのページの要素は、そのまま読める
    func show(_ page: String, in window: String = "window", title: String, url: String, content: [String]) {
        tree.set(page, ProbeNode(role: ProbeNode.webArea, url: url, frame: rect(100, 50, 960, 600)), content)
        back(to: page, in: window, title: title)
    }

    func back(to page: String, in window: String = "window", title: String) {
        tree.state.withLock {
            $0.items[window]!.node.title = title
            $0.items[window]!.children = [page]
            if $0.documents[window] != nil || $0.items[page]!.node.url != nil { $0.documents[window] = $0.items[page]!.node.url }
        }
    }

    func showBank() {
        tree.set("money", ProbeNode(role: "AXStaticText", value: "ひみつの残高"))
        show("bank", title: "ひみつの銀行", url: "https://example.com/secret", content: ["money"] + Self.filler)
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

    @Test(arguments: [
        ("https://meet.google.com/abc-defg-hij", MeetingWindowKind.Service.meet), ("https://MEET.google.com./abc-defg-hij?authuser=1#x", .meet), ("https://teams.microsoft.com/v2/", .teams),
        ("https://teams.live.com/v2/?a=%", .teams), ("https://teams.cloud.microsoft/", .teams), ("https://zoom.us/wc/123456789/join", .zoom), ("https://app.zoom.us/wc/12345678901/start?pwd=x", .zoom),
    ]) func meetingPagesAreFound(_ url: String, _ service: MeetingWindowKind.Service) { #expect(Rules.meetingPage(url)?.service == service) }

    @Test(arguments: [
        "https://meet.google.com.example.com/abc-defg-hij", "https://example.com/?u=https://meet.google.com/abc-defg-hij", "https://notzoom.us/wc/123456789/join", "https://zoom.us.example.com/wc/123456789",
        "https://meet.google.com@example.com/abc-defg-hij", "https://example.com/meet.google.com/abc-defg-hij", "https://evil-teams.microsoft.com.example/", "about:blank", "",
        // ホストは同じでも、会議の画面ではない
        "https://meet.google.com/", "https://meet.google.com/landing", "https://meet.google.com/abc-defg-hij/x", "https://zoom.us/profile", "https://us02web.zoom.us/j/123456789", "https://app.zoom.us/wc/home",
    ]) func otherPagesAreNotMeetings(_ url: String) { #expect(Rules.meetingPage(url) == nil) }

    @Test func appWindows() {
        for title in ["Zoom Meeting", "Zoom ミーティング", "Zoom Webinar", "Zoom Meeting 40 分", "zoom share toolbar window", "zoom floating video window"] { #expect(Rules.isZoomTitle(title)) }
        for title in ["Zoom Workplace", "Zoom", "設定", "Zoom Meetings and more"] { #expect(!Rules.isZoomTitle(title)) }
        #expect(Rules.isTeamsMeetingTitle("Meeting compact view | 定例 | Microsoft Teams") && !Rules.isTeamsMeetingTitle("定例 | Microsoft Teams"))
    }

    @Test func webAppsBelongToTheBrowserUsingTheMicrophone() {
        #expect(Rules.owns("com.google.Chrome.app.abcdef", windowsOf: ["com.google.Chrome"]))
        #expect(!Rules.owns("com.google.Chrome.app.abcdef", windowsOf: ["com.brave.Browser"]))
        #expect(!Rules.owns("com.google.Chrome", windowsOf: ["com.google.Chrome.beta"]))
        // 表にないアプリでも、マイクを使っていれば見る
        #expect(Rules.owns("com.example.browser", windowsOf: ["com.example.browser"]) && Rules.name("com.example.browser") == nil)
        #expect(["at.studio.AsideBrowser", "company.thebrowser.dia", "net.imput.helium", "com.google.Chrome.app.abcdef"].map(Rules.name) == ["Aside", "Dia", "Helium", "Chrome の Web アプリ"])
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
        #expect(window.kind == .init(service: .meet, form: .web) && window.reason == .document)
        #expect(events.allSatisfy { $0.t >= 12 && $0.t <= 15 } && events.last?.k == .stop)
        #expect(events.contains { $0.k == .access && $0.level == .untouched && $0.isSettled == true } && bench.tree.state.value.sets.isEmpty)
        // 位置は、ウインドウの左上から数える
        #expect(events.contains { $0.node?.value == "田中 花子" && $0.node?.frame == rect(30, 240, 80, 20) })
        let images = events.filter { $0.k == .image }
        #expect(images.map(\.t) == [12, 12.5, 13, 13.5, 14, 14.5] && Set(bench.camera.captured.value) == [7])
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
        bench.open(title: "Meet - abc-defg-hij", url: Self.meet, content: [], isFilled: false)
        bench.tree.state.withLock {
            $0.flags = ["AXEnhancedUserInterface": true]
            $0.accepted = ["AXEnhancedUserInterface"]
        }
        #expect(bench.probe.open())
        await bench.run(until: 12)
        bench.finish()
        // 断られた設定と、もともと真だった設定は、戻さない
        #expect(bench.tree.state.value.sets == ["AXManualAccessibility=true"] && bench.tree.state.value.flags == ["AXEnhancedUserInterface": true])
        #expect(bench.events.contains { $0.k == .access && $0.level == .unreadable })
    }

    @Test func missingPermissionsSkipOnlyThatPart() async throws {
        let bench = try Bench()
        bench.open(title: "Meet - abc-defg-hij", url: Self.meet, content: [])
        bench.tree.state.withLock { $0.isAllowed = false }
        #expect(bench.probe.open())
        await bench.run(until: 2)
        // 見分けられないので、撮ることもしない
        #expect(bench.tree.state.value.reads == 0 && bench.camera.shots == 0)
        #expect(bench.events.filter { $0.reason == .noAccessibility }.count == 1)
        bench.tree.state.withLock { $0.isAllowed = true }
        bench.camera.allowed.value = false
        await bench.run(until: 4)
        #expect(bench.events.filter { $0.reason == .noScreenCapture }.count == 1 && bench.camera.shots == 0)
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

    /// タブを移って戻る。別のタブの画面と文は残らず、戻れば続ける
    @Test func otherTabsAreNotRecorded() async throws {
        let bench = try Bench()
        addTile(bench)
        bench.open(title: "Meet - abc-defg-hij", url: Self.meet, content: ["tile"])
        #expect(bench.probe.open())
        await bench.run(until: 2)
        bench.showBank()
        let shots = bench.camera.shots
        await bench.run(until: 6)
        #expect(bench.camera.shots == shots && bench.events.contains { $0.k == .closed && $0.reason == .notMeeting })
        bench.back(to: "page", title: "Meet - abc-defg-hij")
        await bench.run(until: 9)
        bench.finish()
        #expect(bench.camera.shots > shots && bench.events.contains { $0.k == .add && $0.t >= 6 })
        #expect(try !log(bench).contains("ひみつ") && !log(bench).contains("secret"))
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
        let shots = bench.camera.shots
        #expect(shots > 0)
        bench.tree.set("chat", ProbeNode(role: "AXStaticText", value: "ひみつの話"))
        bench.tree.change("page") { $0.children = ["chat"] }
        // 片方の要素は残っているが、木からは外れている
        bench.tree.state.withLock { $0.items["leave"] = nil }
        let title = keepsTitle ? "定例 | Microsoft Teams" : "ひみつの相手 | Microsoft Teams"
        bench.tree.change("window") { $0.node.title = title }
        await bench.run(until: 20)
        bench.finish()
        #expect(bench.camera.shots <= shots + 2, "\(shots) \(bench.camera.shots)")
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
        #expect(bench.camera.shots == 0 && !bench.events.contains { $0.window?.kind != nil })
        // 会議と分からないウインドウの題名は残さない
        #expect(try !log(bench).contains("定例"))
    }

    @Test func nothingIsCapturedWhileTheAppDoesNotAnswer() async throws {
        let bench = try Bench()
        addTile(bench)
        bench.open(title: "Meet - abc-defg-hij", url: Self.meet, content: ["tile"])
        #expect(bench.probe.open())
        await bench.run(until: 2)
        let shots = bench.camera.shots
        bench.tree.state.withLock { $0.isBusy = true }
        await bench.run(until: 30)
        #expect(bench.camera.shots == shots)
        bench.tree.state.withLock { $0.isBusy = false }
        await bench.run(until: 33)
        bench.finish()
        #expect(bench.camera.shots > shots)
        // 印がないのと、返事がないのを、報告で見分けられる
        let text = try ProbeReport(bench.folder).text()
        #expect(text.contains("確かめる間に返事がなかった: 木 56 回、画像 56 回"), "\(text)")
    }

    @Test func anImageTakenWhileThePageChangedIsNotKept() async throws {
        let bench = try Bench()
        bench.open(title: "Meet - abc-defg-hij", url: Self.meet, content: [])
        #expect(bench.probe.open())
        await bench.run(until: 2)
        let shots = bench.camera.shots, time = bench.time.value
        #expect(shots > 0)
        bench.camera.onCapture.value = { [weak bench] in bench?.showBank() }
        await bench.run(until: 8)
        bench.finish()
        #expect(bench.camera.shots == shots + 1 && !bench.events.contains { $0.k == .image && $0.t >= time })
        #expect(bench.events.contains { $0.part == .discardedImage && $0.reason == .notMeeting })
        let files = try FileManager.default.contentsOfDirectory(atPath: bench.window.path).filter { $0.hasSuffix(".heic") }
        #expect(files.count == bench.events.filter { $0.k == .image }.count)
    }

    /// 読んでいる途中でタブを移り、返事がなくなり、その間に会議のタブへ戻る。同じ要素の中で別のページに移る場合も試す
    @Test(arguments: [true, false]) func textReadWhileThePageChangedIsNotKept(_ staysInTheElement: Bool) async throws {
        let bench = try Bench()
        bench.tree.set("late", ProbeNode(role: "AXStaticText", value: "会議の文"))
        bench.open(title: "Meet - abc-defg-hij", url: Self.meet, content: [])
        #expect(bench.probe.open())
        await bench.run(until: 2)
        bench.tree.change("page") { $0.children = ["late", "money"] + Bench.filler }
        bench.tree.set("money", ProbeNode(role: "AXStaticText", value: "会議のお金"))
        bench.tree.onRead.value = { [weak bench] name in
            guard let bench else { return }
            if name == "money" {
                bench.tree.onRead.value = nil
                bench.tree.state.withLock { $0.isBusy = true }
            }
            guard name == "late" else { return }
            bench.showBank()
            if staysInTheElement {
                bench.tree.change("page") { $0.node.url = "https://example.com/secret" }
                bench.back(to: "page", title: "ひみつの銀行")
            }
        }
        await bench.run(until: 18)
        #expect(bench.tree.state.value.isBusy)
        bench.tree.set("money", ProbeNode(role: "AXStaticText", value: "会議のお金"))
        bench.tree.change("page") { $0.node.url = Self.meet }
        bench.back(to: "page", title: "Meet - abc-defg-hij")
        bench.tree.state.withLock { $0.isBusy = false }
        await bench.run(until: 22)
        bench.finish()
        #expect(try !log(bench).contains("ひみつ") && !log(bench).contains("secret") && log(bench).contains("会議のお金"))
        #expect(bench.events.contains { $0.part == .discardedTree })
    }

    /// 銀行のウインドウと、同じ大きさの会議のウインドウを重ねる
    @Test func onlyTheMeetingWindowsAreCaptured() async throws {
        let bench = try Bench()
        bench.open("bank", title: "ひみつの銀行", url: "https://example.com/secret", content: [])
        bench.open(title: "Meet - abc-defg-hij", url: Self.meet, content: [])
        bench.open("second", title: "Meet - abc-defg-hij", url: "https://meet.google.com/xyz-defg-hij", content: [])
        #expect(bench.probe.open())
        await bench.run(until: 10)
        bench.finish()
        let ids = bench.camera.captured.value
        #expect(ids.filter { $0 == 8 }.count == 20 && ids.filter { $0 == 9 }.count == 20 && ids.count == 40)
        #expect(try !log(bench).contains("ひみつ"))
    }

    @Test func aWindowWithoutANumberIsNotCaptured() async throws {
        let bench = try Bench()
        bench.open(title: "Meet - abc-defg-hij", url: Self.meet, content: [])
        bench.tree.state.withLock { $0.windowIDs = [:] }
        #expect(bench.probe.open())
        await bench.run(until: 2)
        #expect(bench.camera.shots == 0 && bench.events.contains { $0.reason == .noWindowNumber } && bench.events.contains { $0.k == .add })
    }

    /// Teams の Web 版は、通話が終わっても同じページのまま、チャットに戻る
    @Test func teamsOnTheWebIsAMeetingOnlyDuringACall() async throws {
        let bench = try Bench()
        bench.tree.set("leave", ProbeNode(role: "AXButton", domID: "hangup-button"))
        bench.tree.set("mic", ProbeNode(role: "AXButton", domID: "microphone-button"))
        bench.tree.set("chat", ProbeNode(role: "AXStaticText", value: "ひみつの話"))
        bench.open(title: "チャット | Microsoft Teams", url: "https://teams.microsoft.com/v2/", content: ["chat"])
        #expect(bench.probe.open())
        await bench.run(until: 5)
        #expect(bench.camera.shots == 0 && !bench.events.contains { $0.k == .add })
        bench.tree.change("page") { $0.children = ["leave", "mic"] + Bench.filler }
        await bench.run(until: 10)
        let shots = bench.camera.shots
        #expect(shots > 0 && bench.events.contains { $0.k == .add })
        bench.tree.change("page") { $0.children = ["chat"] + Bench.filler }
        bench.tree.state.withLock { ($0.items["leave"], $0.items["mic"]) = (nil, nil) }
        await bench.run(until: 15)
        bench.finish()
        #expect(try bench.camera.shots == shots && !log(bench).contains("ひみつ"))
    }

    private enum Elsewhere: CaseIterable { case readable, silent, gone, otherTab, quit }

    /// 会議のウインドウを別のデスクトップに 10 秒置いて、戻す
    @Test(arguments: Elsewhere.allCases) private func aWindowOnAnotherDesktopIsNotClosed(_ kind: Elsewhere) async throws {
        let bench = try Bench()
        addTile(bench)
        bench.camera.image.value = Scene().image(scale: 0.1)
        bench.open(title: "Meet - abc-defg-hij", url: Self.meet, content: ["tile"])
        #expect(bench.probe.open())
        await bench.run(until: 10)
        let asks = bench.tree.state.value.asks
        bench.tree.state.withLock {
            $0.isElsewhere = true
            if kind == .silent { $0.isBusy = true }
            if kind == .gone { $0.items["window"] = nil }
        }
        if kind == .otherTab { bench.showBank() }
        if kind == .quit { bench.running.value = [] }
        await bench.run(until: 14.9)
        bench.tree.change("name") { $0.node.value = "佐藤 次郎" }
        await bench.run(until: 20)
        if kind == .silent { #expect(bench.tree.state.value.asks - asks <= 8) }
        let whileAway = bench.events.filter { $0.t >= 12 }
        bench.tree.state.withLock { ($0.isElsewhere, $0.isBusy) = (false, false) }
        await bench.run(until: 30)
        bench.finish()
        let text = try ProbeReport(bench.folder).text(), closed = bench.events.filter { $0.k == .closed }
        #expect(try !log(bench).contains("ひみつ") && !log(bench).contains("secret"))
        switch kind {
        case .readable:
            #expect(closed.isEmpty && whileAway.contains { $0.node?.value == "佐藤 次郎" } && whileAway.contains { $0.k == .image })
            #expect(text.contains("会議だと分かってからの 30.0 秒: 読めた 30.0 秒（100%）") && text.contains("など）: 10.0 秒（33%）。その間は 読めた 10.0 秒"), "\(text)")
        case .silent:
            #expect(closed.isEmpty && !whileAway.contains { $0.k == .round || $0.k == .image } && bench.events.contains { $0.node?.value == "佐藤 次郎" })
            #expect(text.contains("分からない時間のうち: 返事がない 10."), "\(text)")
        case .gone, .quit: #expect(closed.map(\.reason) == [nil] && !whileAway.contains { $0.w == 1 && $0.k != .closed } && text.contains("ウインドウが閉じた: 1 回") && text.contains("会議だと分かってからの 10."), "\(text)")
        case .otherTab: #expect(closed.map(\.reason) == [.notMeeting] && !whileAway.contains { $0.k == .round } && text.contains("会議の画面でない 20.0 秒"), "\(text)")
        }
    }

    /// ウインドウの URL が、少しの間か、ずっとなくなる。ずっとなら、ページの URL で確かめる
    @Test(arguments: [0.5, 12, 13]) func aMissingAddressIsNotAnotherPage(_ length: TimeInterval) async throws {
        let bench = try Bench(), movesToBank = length == 13
        bench.camera.image.value = Scene().image(scale: 0.1)
        addTile(bench)
        bench.open(title: "Meet - abc-defg-hij", url: Self.meet, content: ["tile"])
        #expect(bench.probe.open())
        await bench.run(until: 5)
        if movesToBank { bench.showBank() }
        bench.tree.state.withLock { $0.documents = [:] }
        await bench.run(until: 5 + length)
        if !movesToBank { bench.tree.state.withLock { $0.documents["window"] = Self.meet } }
        await bench.run(until: 20)
        bench.finish()
        let rounds = bench.events.filter { $0.k == .round }.map(\.t), closed = bench.events.filter { $0.k == .closed }
        #expect(!rounds.contains { $0 >= 5 && $0 < 5 + min(length, 5) } && rounds.contains { $0 >= 11 } == !movesToBank)
        #expect(closed.map(\.reason) == (movesToBank ? [.notMeeting] : []) && bench.events.contains { $0.status?.reason == .noAddress })
        #expect(try !log(bench).contains("ひみつ"))
    }

    /// 片方のウインドウだけ、中身が出ないか、ページもない
    @Test(arguments: [true, false]) func aWindowWithoutContentIsReportedByItself(_ hasPage: Bool) async throws {
        let bench = try Bench()
        bench.camera.image.value = Scene().image(scale: 0.1)
        bench.open(title: "Meet", url: Self.meet, content: [])
        bench.open("second", title: "Meet", url: "https://meet.google.com/xyz-defg-hij", content: [], isFilled: false)
        if !hasPage { bench.tree.change("second") { $0.children = [] } }
        #expect(bench.probe.open())
        await bench.run(until: 10)
        bench.finish()
        let sections = try ProbeReport(bench.folder).text().components(separatedBy: "## ウインドウ ")
        #expect(sections[1].contains("読めた 10.0 秒（100%）、中身が出ない 0.0 秒") && sections[2].contains("読めた 0.0 秒（0%）、中身が出ない 10.0 秒（100%）"), "\(sections)")
    }

    /// タブの帯（ウインドウの上 80 ポイント）と右半分の銀行が赤い、会議の画面
    private static func painted(split: Bool) -> CGImage {
        let context = CGContext(data: nil, width: 1920, height: 1200, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        context.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 1920, height: 1200))
        context.setFillColor(CGColor(srgbRed: 0, green: 1, blue: 0, alpha: 1))
        // CoreGraphics は左下が原点
        context.fill(CGRect(x: 0, y: 0, width: split ? 960 : 1920, height: 1040))
        return context.makeImage()!
    }

    /// 画像の四隅の画素に、赤があるか
    private static func hasRed(_ url: URL) throws -> Bool {
        let source = try #require(CGImageSourceCreateWithURL(url as CFURL, nil)), image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        var pixels = [UInt8](repeating: 0, count: image.width * image.height * 4)
        let context = CGContext(data: &pixels, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return stride(from: 0, to: pixels.count, by: 4).contains { pixels[$0] > 128 }
    }

    private enum Layout: CaseIterable { case belowTabs, split, scrolled }

    /// 画像には、会議のページのほかに、タブの帯も、並べた別のページも入れない
    @Test(arguments: Layout.allCases) private func imagesShowOnlyTheMeetingPage(_ layout: Layout) async throws {
        let bench = try Bench()
        bench.camera.image.value = Self.painted(split: layout == .split)
        bench.open(title: "Meet", url: Self.meet, content: [])
        let visible = rect(100, 130, layout == .split ? 480 : 960, 520)
        // Safari では、スクロールするとページの要素が、上のタブの帯の後ろまで伸びる
        bench.tree.change("page") { $0.node.frame = layout == .scrolled ? rect(100, -400, 960, 3000) : visible }
        if layout == .scrolled {
            bench.tree.set("scroll", ProbeNode(role: "AXScrollArea", frame: visible), ["page"])
            bench.tree.change("window") { $0.children = ["scroll"] }
        }
        #expect(bench.probe.open())
        await bench.run(until: 1.5)
        bench.finish()
        let images = bench.events.filter { $0.k == .image }
        #expect(images.count >= 2 && images.allSatisfy { $0.width == visible.width && $0.height == 520 })
        for image in images { #expect(try !Self.hasRed(bench.window.appendingPathComponent(image.file!))) }
        #expect(try log(bench).split(separator: "\n").filter { $0.contains("\"image\"") && $0.contains("\"y\":80") }.count == images.count)
    }

    /// 位置が読めないか、撮っている間に変わったら、捨てて理由を残す
    @Test(arguments: ["none", "empty", "moved", "windowMoved"]) func anImageWithoutACertainPlaceIsNotKept(_ kind: String) async throws {
        let bench = try Bench()
        bench.camera.image.value = Scene().image(scale: 0.1)
        bench.open(title: "Meet", url: Self.meet, content: [])
        if kind == "none" { bench.tree.change("page") { $0.node.frame = nil } }
        if kind == "empty" { bench.tree.change("page") { $0.node.frame = rect(5000, 5000, 100, 100) } }
        bench.camera.onCapture.value = { [tree = bench.tree] in
            tree.change(kind == "moved" ? "page" : "window") { $0.node.frame!.height -= kind.hasSuffix("oved") ? 10 : 0 }
        }
        #expect(bench.probe.open())
        await bench.run(until: 3)
        bench.finish()
        #expect(!bench.events.contains { $0.k == .image } && bench.events.contains { $0.k == .round })
        #expect(try log(bench).contains((kind.hasSuffix("oved") ? "\"moved\"" : "\"noArea\"")))
    }

    /// ほかのアプリが真にしていた設定が、読めた後か、読めないと決めた後に、偽になる
    @Test(arguments: [true, false]) func aSettingTurnedOffByAnotherAppIsAskedAgain(_ wasReadable: Bool) async throws {
        let bench = try Bench()
        bench.camera.allowed.value = false
        bench.tree.state.withLock {
            ($0.missing, $0.flags) = (["AXManualAccessibility"], ["AXEnhancedUserInterface": true])
            $0.needs = wasReadable ? "AXEnhancedUserInterface" : "x"
        }
        bench.open(title: "Meet", url: Self.meet, content: [])
        #expect(bench.probe.open())
        await bench.run(until: 40) { [tree = bench.tree] time in
            if time == 20 { tree.state.withLock { ($0.flags["AXEnhancedUserInterface"], $0.needs) = (false, "AXEnhancedUserInterface") } }
        }
        #expect(bench.events.last { $0.k == .status }?.status?.state == .read)
        bench.finish()
        // 初めに見た値が真だったので、会議の後も真のまま
        #expect(bench.tree.state.value.sets == ["AXEnhancedUserInterface=true"] && bench.remembered.isEmpty)
    }

    /// ほかのアプリと取り合いになっても、切り替え続けない。初めは偽だったので、終わったら偽に戻す
    @Test func aContestedSettingIsNotAskedAllTheTime() async throws {
        let bench = try Bench()
        bench.camera.allowed.value = false
        bench.tree.state.withLock { ($0.missing, $0.needs) = (["AXManualAccessibility"], "AXEnhancedUserInterface") }
        bench.open(title: "Meet", url: Self.meet, content: [])
        #expect(bench.probe.open())
        await bench.run(until: 60) { [tree = bench.tree] _ in tree.state.withLock { $0.flags["AXEnhancedUserInterface"] = false } }
        let asks = bench.tree.state.value.sets.count
        #expect(asks >= 3 && asks <= 6, "\(asks)")
        await bench.run(until: 75)
        bench.finish()
        #expect(bench.tree.state.value.flags["AXEnhancedUserInterface"] == false && bench.tree.state.value.sets.last == "AXEnhancedUserInterface=false")
    }

    private enum Unread: CaseIterable { case emptyTeams, laterCheck, window }

    /// URL で会議だと分かるのに読めないウインドウも、理由と一緒に報告に出す
    @Test(arguments: Unread.allCases) private func aMeetingThatCannotBeReadIsReported(_ kind: Unread) async throws {
        let bench = try Bench(), asks = Locked(0)
        bench.open(title: "ひみつの題名", url: kind == .emptyTeams ? "https://teams.microsoft.com/v2/" : Self.meet, content: [], isFilled: kind != .emptyTeams)
        if kind == .laterCheck { bench.camera.allowed.value = false }
        bench.tree.isQuiet.value = { name in
            switch kind {
            case .emptyTeams: false
            case .window: name == "window"
            case .laterCheck: name == "document" && asks.withLock { $0 += 1; return $0 > 1 && $0 % 2 == 1 }
            }
        }
        #expect(bench.probe.open())
        await bench.run(until: 10)
        bench.finish()
        let text = try ProbeReport(bench.folder).text()
        #expect(text.contains("会議 1 個、不明 0 個") && text.contains("会議だが読めなかった"), "\(text)")
        #expect(text.contains(kind == .emptyTeams ? "中身が出ない 10.0 秒" : "返事がない 10.0 秒"), "\(text)")
        #expect(try !log(bench).contains("ひみつ") && bench.camera.shots == 0)
    }

    /// 通話のボタンのほかに、返事をしないボタンがある
    @Test func aSilentButtonDoesNotHideTheCall() async throws {
        // 確かめる順番は決まっていないので、名前を変えて何度か試す
        for i in 0..<12 {
            let bench = try Bench(), names = ["leave\(i)", "mic\(i)", "other\(i)"]
            bench.camera.allowed.value = false
            for (name, title) in zip(names, ["Leave", "Mute", "Mute"]) { bench.tree.set(name, ProbeNode(role: "AXButton", title: title)) }
            bench.open(title: "Teams", url: "https://teams.microsoft.com/v2/", content: names)
            bench.tree.isQuiet.value = { [time = bench.time] in $0 == names[2] && time.value > 5 }
            #expect(bench.probe.open())
            await bench.run(until: 15)
            #expect(bench.events.contains { $0.k == .round && $0.t > 10 }, "\(i)")
        }
    }

    /// 撮っている 2 秒の間に、銀行に移って戻る
    @Test func anImageAcrossAVisitToAnotherTabIsNotKept() async throws {
        let bench = try Bench()
        bench.camera.image.value = Scene().image(scale: 0.1)
        bench.open(title: "Meet", url: Self.meet, content: [])
        bench.camera.onCapture.value = { [weak bench] in
            guard let bench, bench.time.value == 5 else { return }
            func round() {
                bench.time.withLock { $0 += 0.5 }
                bench.probe.treeRound()
            }
            bench.showBank()
            round()
            bench.back(to: "page", title: "Meet")
            for _ in 0..<3 { round() }
        }
        #expect(bench.probe.open())
        await bench.run(until: 10)
        bench.finish()
        #expect(!bench.events.contains { $0.k == .image && $0.t == 5 } && bench.events.contains { $0.k == .image && $0.t > 7 })
        #expect(bench.events.contains { $0.part == .discardedImage && $0.reason == .notMeeting })
    }

    /// 大きい Teams の木で、通話のボタンが 10 秒ごとに 0.5 秒だけ消える
    @Test func buttonsThatFlickerAreFoundAgainAtOnce() async throws {
        let bench = try Bench(app: "com.microsoft.teams2"), many = (0..<5000).map { "x\($0)" }
        bench.camera.allowed.value = false
        for name in many { bench.tree.set(name, ProbeNode(role: "AXStaticText", value: name)) }
        let groups = (0..<10).map { "g\($0)" }
        for (i, group) in groups.enumerated() { bench.tree.set(group, ProbeNode(role: "AXGroup"), Array(many[i * 500..<(i + 1) * 500])) }
        func buttons(_ isThere: Bool) {
            for (name, id) in [("leave", "hangup-button"), ("mic", "microphone-button")] {
                if isThere { bench.tree.set(name, ProbeNode(role: "AXButton", identifier: id)) } else { bench.tree.state.withLock { $0.items[name] = nil } }
            }
            bench.tree.set("bar", ProbeNode(role: "AXGroup"), isThere ? ["leave", "mic"] : [])
        }
        buttons(true)
        bench.open(title: "定例 | Microsoft Teams", content: groups + ["bar"])
        #expect(bench.probe.open())
        await bench.run(until: 60) { buttons($0.truncatingRemainder(dividingBy: 10) != 9.5) }
        bench.finish()
        let text = try ProbeReport(bench.folder).text(), share = text.firstMatch(of: #/読めた [0-9.]+ 秒（([0-9]+)%）/#).flatMap { Int($0.output.1) }
        #expect((share ?? 0) >= 85, "\(text.split(separator: "\n").first { $0.contains("分かってから") } ?? "")")
    }

    /// 前の確かめの後にタブを移り、題名を読んだ後に戻る
    @Test func aTitleReadOnAnotherTabIsNotKept() async throws {
        let bench = try Bench(), step = Locked(0)
        bench.camera.allowed.value = false
        bench.open(title: "Meet", url: Self.meet, content: [])
        bench.tree.onRead.value = { [weak bench] name in
            guard let bench, bench.time.value >= 3 else { return }
            if step.value == 0, name == "page" {
                step.value = 1
                bench.showBank()
            } else if step.value == 1, name == "window" {
                step.value = 2
                bench.back(to: "page", title: "Meet")
            }
        }
        #expect(bench.probe.open())
        await bench.run(until: 6)
        bench.finish()
        #expect(try step.value == 2 && !log(bench).contains("ひみつ") && bench.events.contains { $0.window?.title == "Meet" })
    }

    /// `--meeting-window-tree` を Ctrl-C で止めても、設定を戻し、伏せる前の文を消してから、報告を返す
    @Test func interruptingTheTreeCommandCleansUp() throws {
        let bench = try Bench(), interrupted = DispatchSemaphore(value: 0), folder = bench.folder.appendingPathComponent("tree", isDirectory: true)
        bench.camera.allowed.value = false
        bench.tree.state.withLock { ($0.missing, $0.needs) = (["AXEnhancedUserInterface"], "AXManualAccessibility") }
        bench.open(title: "ひみつの会議", url: Self.meet, content: [])
        // 本物の合図を送る。SIGINT は、テストを動かす側も使う
        let source = CLI.onSignal(SIGUSR2, interrupted)
        defer { source.cancel() }
        var sources = bench.sources
        sources.clock = { ProcessInfo.processInfo.systemUptime }
        // 設定を変えたら、止める
        sources.processes = { [tree = bench.tree, running = bench.running] in
            if tree.state.value.flags["AXManualAccessibility"] == true { kill(getpid(), SIGUSR2) }
            return running.value
        }
        let start = Date(), text = CLI.recordTree(in: folder, sources, for: 600, until: interrupted)
        #expect(text?.contains("会議 1 個") == true && text?.contains("ひみつ") == false && Date().timeIntervalSince(start) < 300)
        #expect(!FileManager.default.fileExists(atPath: folder.path))
        #expect(bench.tree.state.value.sets == ["AXManualAccessibility=true", "AXManualAccessibility=false"] && bench.remembered.isEmpty)
    }

    /// ウインドウの URL は会議のままでも、読んでいるページが別のページになったら、読まない
    @Test func aPageThatNavigatesAwayIsNotRead() async throws {
        let bench = try Bench()
        bench.open(title: "Meet", url: Self.meet, content: [])
        #expect(bench.probe.open())
        await bench.run(until: 3)
        bench.tree.set("money", ProbeNode(role: "AXStaticText", value: "ひみつの残高"))
        bench.tree.change("page") { ($0.node.url, $0.children) = ("https://example.com/secret", ["money"] + Bench.filler) }
        await bench.run(until: 6)
        bench.finish()
        #expect(try !log(bench).contains("ひみつ") && !bench.events.contains { $0.k == .image && $0.t >= 3 })
    }

    /// ウインドウが URL を教えないアプリでも、タブの多いウインドウの中から、続きを探して見つける
    @Test func aPageIsFoundBehindManyTabs() async throws {
        let bench = try Bench(app: "com.example.browser")
        bench.open(title: "週の定例", url: Self.meet, content: [])
        bench.tree.state.withLock { ($0.documents, $0.cost) = ([:], 0.001) }
        for i in 0..<250 { bench.tree.set("tab\(i)", ProbeNode(role: "AXRadioButton", subrole: ProbeNode.tabSubrole, title: "ひみつ")) }
        bench.tree.change("window") { $0.children = (0..<60).map { "tab\($0)" } + ["page"] }
        #expect(bench.probe.open())
        await bench.run(until: 20)
        bench.finish()
        #expect(bench.camera.shots > 0 && bench.events.contains { $0.window?.reason == .webArea })
        let text = try ProbeReport(bench.folder).text()
        #expect(try !log(bench).contains("ひみつ") && text.contains("Meet の Web 版、ほかのブラウザ"), "\(text)")
    }

    @Test func manyWindowsDoNotKeepTheBrowserBusy() async throws {
        let bench = try Bench()
        for i in 0..<60 { bench.tree.set("tab\(i)", ProbeNode(role: "AXRadioButton", subrole: ProbeNode.tabSubrole)) }
        for i in 0..<30 { bench.open("w\(i)", title: "x", content: (0..<60).map { "tab\($0)" }) }
        bench.tree.state.withLock { $0.cost = 0.001 }
        #expect(bench.probe.open())
        await bench.run(until: 60)
        #expect(Double(bench.tree.state.value.reads) * 0.001 < 60 * 0.12)
    }

    /// 1 つの要素だけがいつも時間切れになり、その後しばらくほかの返事もない
    @Test func oneStuckElementDoesNotStopTheRecord() async throws {
        let bench = try Bench()
        addTile(bench)
        bench.tree.state.withLock { $0.stuck = ["stuck"] }
        bench.open(title: "Meet - abc-defg-hij", url: Self.meet, content: ["tile", "stuck"])
        #expect(bench.probe.open())
        await bench.run(until: 30)
        #expect(bench.events.contains { $0.node?.value == "田中 花子" } && bench.events.filter { $0.k == .round }.count > 40)
    }

    @Test func anAppThatAnswersSlowlyIsStillRead() async throws {
        let bench = try Bench()
        addTile(bench)
        bench.open(title: "Meet - abc-defg-hij", url: Self.meet, content: ["tile"])
        bench.tree.state.withLock { $0.cost = 0.06 }
        #expect(bench.probe.open())
        await bench.run(until: 30)
        #expect(bench.events.contains { $0.node?.value == "田中 花子" })
    }

    /// Chrome は AXManualAccessibility を持たず、もう 1 つの設定は、変わっても失敗を返す。初めのうちは返事もない
    @Test func aSettingWithoutAnAnswerIsTriedAgain() async throws {
        let bench = try Bench()
        addTile(bench)
        bench.open(title: "Meet - abc-defg-hij", url: Self.meet, content: ["tile"])
        bench.tree.state.withLock {
            ($0.missing, $0.silent) = (["AXManualAccessibility"], ["AXEnhancedUserInterface"])
            ($0.needs, $0.failsAfterChanging) = ("AXEnhancedUserInterface", ["AXEnhancedUserInterface"])
        }
        #expect(bench.probe.open())
        await bench.run(until: 15) { [tree = bench.tree] time in if time >= 4.5 { tree.state.withLock { $0.silent = [] } } }
        #expect(bench.events.contains { $0.k == .access && $0.level == .enhanced && $0.isSettled == true } && !bench.events.contains { $0.level == .unreadable })
        #expect(bench.events.contains { $0.node?.value == "田中 花子" })
        bench.finish()
        #expect(bench.tree.state.value.sets == ["AXEnhancedUserInterface=true", "AXEnhancedUserInterface=false"])
    }

    /// 設定はもともと真で、中身が遅れて出る
    @Test func contentThatComesLateCorrectsTheReport() async throws {
        let bench = try Bench()
        bench.open(title: "Meet - abc-defg-hij", url: Self.meet, content: [], isFilled: false)
        bench.tree.state.withLock { ($0.missing, $0.flags) = (["AXManualAccessibility"], ["AXEnhancedUserInterface": true]) }
        #expect(bench.probe.open())
        await bench.run(until: 20) { [tree = bench.tree] time in if time >= 15 { tree.change("page") { $0.children = Bench.filler } } }
        bench.finish()
        let last = bench.events.last { $0.k == .access }
        #expect(last?.level == .untouched && last?.isSettled == true && bench.tree.state.value.sets.isEmpty)
    }

    @Test func aSettingThatChangedDespiteAnErrorIsRestored() async throws {
        let bench = try Bench()
        bench.open(title: "Meet - abc-defg-hij", url: Self.meet, content: [], isFilled: false)
        bench.tree.state.withLock { $0.failsAfterChanging = ["AXManualAccessibility", "AXEnhancedUserInterface"] }
        #expect(bench.probe.open())
        await bench.run(until: 12)
        bench.finish()
        #expect(bench.tree.state.value.sets.contains("AXManualAccessibility=true") && !bench.tree.state.value.flags.values.contains(true))
    }

    @Test func aSettingWithAnUnknownValueIsNotTouched() async throws {
        let bench = try Bench()
        bench.open(title: "Meet - abc-defg-hij", url: Self.meet, content: [], isFilled: false)
        bench.tree.state.withLock { $0.missing = ["AXManualAccessibility", "AXEnhancedUserInterface"] }
        #expect(bench.probe.open())
        await bench.run(until: 12)
        bench.finish()
        #expect(bench.tree.state.value.sets.isEmpty && bench.events.contains { $0.reason?.rawValue == "settingUnreadable" })
    }

    @Test func aFailedRestoreIsTriedAgain() async throws {
        let bench = try Bench()
        bench.open(title: "Meet - abc-defg-hij", url: Self.meet, content: [], isFilled: false)
        #expect(bench.probe.open())
        await bench.run(until: 12)
        bench.tree.state.withLock { $0.restoreFailures = 1 }
        bench.finish()
        #expect(bench.tree.state.value.flags.count == 2 && !bench.tree.state.value.flags.values.contains(true))
    }

    /// 会議アプリの設定を 2 つとも変えたところまで進める
    private func asked(_ start: Bool = false) async throws -> Bench {
        let bench = try Bench()
        bench.open(title: "Meet - abc-defg-hij", url: Self.meet, content: [], isFilled: false)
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
        #expect(bench.sources.settings.isEmpty)
    }

    /// 止めずに終わった後の、次の起動
    private func relaunch(_ bench: Bench) -> ProbeSettings {
        var sources = bench.sources
        sources.settings = ProbeSettings { [settings = bench.settings] in settings }
        MeetingWindowProbe.restoreLeftovers(sources)
        sources.queue.sync {}
        return sources.settings
    }

    @Test func settingsLeftByACrashAreRestoredAtTheNextLaunch() async throws {
        let bench = try await asked()
        #expect(bench.remembered == ["AXManualAccessibility", "AXEnhancedUserInterface"])
        #expect(relaunch(bench).isEmpty && !bench.tree.state.value.flags.values.contains(true))
        // 控えがなければ、何も読まず、何も変えない
        let sets = bench.tree.state.value.sets, reads = bench.tree.state.value.reads
        #expect(relaunch(bench).isEmpty && bench.tree.state.value.sets == sets && bench.tree.state.value.reads == reads)
    }

    @Test func settingsOfARestartedAppAreNotTouched() async throws {
        let bench = try await asked()
        let sets = bench.tree.state.value.sets
        // pid は同じでも、起動し直した別のプロセス
        bench.running.withLock { $0[0].startedAt = 6 }
        #expect(relaunch(bench).isEmpty && bench.tree.state.value.sets == sets)
    }

    @Test(arguments: [nil, "[]", "{"]) func settingsAreRestoredWithoutTheFile(_ broken: String?) async throws {
        let bench = try await asked()
        for file in try FileManager.default.contentsOfDirectory(at: bench.settings, includingPropertiesForKeys: nil) {
            if let broken { try Data(broken.utf8).write(to: file) } else { try FileManager.default.removeItem(at: file) }
        }
        bench.finish()
        #expect(!bench.tree.state.value.flags.values.contains(true) && bench.sources.settings.isEmpty)
    }

    @Test func settingsUsedByAnotherRunningKoebumiStay() async throws {
        let bench = try await asked(), other = ProbeSettings(owner: getppid()) { [settings = bench.settings] in settings }
        #expect(other.remember(bench.running.value[0], "AXOther"))
        #expect(!relaunch(bench).isEmpty && bench.remembered == ["AXOther"] && !bench.tree.state.value.sets.contains("AXOther=false"))
    }

    @Test func settingsThatCannotBeRestoredStayOnRecord() async throws {
        let bench = try await asked()
        bench.tree.state.withLock { $0.restoreFailures = 100 }
        bench.finish()
        #expect(bench.events.contains { $0.reason == .settingNotRestored } && bench.remembered.count == 2)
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
        bench.open(title: "Meet - abc-defg-hij", url: Self.meet, content: [], isFilled: false)
        #expect(bench.probe.open())
        // 控えの場所がなくて、書けない
        try FileManager.default.removeItem(at: bench.settings)
        await bench.run(until: 12)
        #expect(bench.tree.state.value.sets.isEmpty && bench.events.contains { $0.reason == .settingNotRemembered })
    }

    @Test func aProcessIsKnownByItsStartTime() {
        let start = ProbeProcess.startTime(getpid())
        #expect((start ?? 0) > 1_600_000_000_000_000 && start == ProbeProcess.startTime(getpid()) && ProbeProcess.startTime(99_999_999) == nil)
    }

    @Test(arguments: ["https://example.com/", "https://zoom.us/profile", "https://meet.google.com/landing"]) func pagesWithoutAMeetingAreNotAskedOrKept(_ url: String) async throws {
        let bench = try Bench()
        // 会議らしい題名でも、URL で決める
        bench.open(title: "Meet - abc-defg-hij", url: url, content: [], isFilled: false)
        #expect(bench.probe.open())
        await bench.run(until: 12)
        bench.finish()
        #expect(bench.tree.state.value.sets.isEmpty && bench.camera.shots == 0 && !bench.events.contains { $0.w != nil })
    }

    @Test func aWindowWithoutAnAddressIsOnlyCounted() async throws {
        let bench = try Bench()
        bench.open(title: "Meet - ひみつの定例", content: [], isFilled: false)
        #expect(bench.probe.open())
        await bench.run(until: 12)
        bench.finish()
        #expect(try bench.tree.state.value.sets.isEmpty && bench.camera.shots == 0 && !log(bench).contains("ひみつ"))
        #expect(try ProbeReport(bench.folder).text().contains("会議 0 個、不明 1 個"))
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
        let (asked, ask) = AsyncStream.makeStream(of: Void.self)
        bench.camera.onStuckList.value = { ask.yield() }
        #expect(bench.probe.open())
        bench.probe.treeRound()
        let round = Task { await bench.probe.imageRound() }
        for await _ in asked { break }
        bench.time.value = 10
        bench.finish()
        bench.camera.release()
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
        #expect(bench.camera.shots == 0 && bench.events.last?.reason == .lowDisk)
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
        #expect(bench.tree.state.value.reads == 0 && bench.camera.shots == 0)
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
        let content = ["tile0", "tile1", "chat", "input"] + Bench.filler
        bench.open(title: "Meet – ひみつの定例 - Google Chrome", url: "https://meet.google.com/abc-defg-hij", content: content, isFilled: false)
        // 画像は、ウインドウの (12, 8) から始まる
        bench.tree.change("page") { $0.node.frame = rect(112, 58, 940, 580) }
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

        // 番号と元の名前の表は、Mac の中のファイルにだけ書く
        let report = try ProbeReport(bench.folder), again = report.text()
        report.saveNames()
        #expect(try again == text && String(contentsOf: bench.window.appendingPathComponent(MeetingFiles.names), encoding: .utf8).contains("\ttile-AliceSmith\n"))

        let marks = try #require(text.components(separatedBy: "### 相手の音と一緒に変わる印").last?.components(separatedBy: "###").first)
        let top = try #require(marks.split(separator: "\n").first { $0.hasPrefix("- ") })
        #expect(top.contains("クラス kssMZb") && top.contains("ずれ +0."), "\(marks)")
        let borders = try #require(text.components(separatedBy: "### 相手の音と一緒に現れる枠").last?.components(separatedBy: "###").first)
        // 名前の番号は、記録に出てきた順。タイルの説明と入力欄の題名の後に、Alice のタイルの名前が出てくる
        let place = try #require(borders.split(separator: "\n").first { $0.hasPrefix("- 横 ") })
        #expect(borders.contains("- 色 #") && place.hasPrefix("- 横 26・縦 26・大きさ 448×23") && place.contains("、色 #1") && place.contains("重なる名前 P3"), "\(borders)")
        let sharing = try #require(text.components(separatedBy: "### 画面の共有").last)
        #expect(sharing.contains("共有中の語が現れた: 1 回") && sharing.contains("クラス C") && sharing.contains("is presenting"), "\(sharing)")
        #expect(text.contains("Meet の Web 版、Chrome、理由: ウインドウの URL"))
    }

    /// いつも 1 つあり、話すと 2 つになるクラス。途中で 3 秒、別のタブに移り、戻った後は 2 秒かけて木を読み直す。
    /// 35 秒からの 2 秒は、ウインドウが隠れて中身が出ない
    @Test func leavingTheTabDoesNotHideTheMark() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("koebumi-report-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let log = try ProbeLog(meeting: folder, limit: .max), tile = ProbeNode(role: "AXGroup", classes: ["kssMZb"]), plain = ProbeNode(role: "AXGroup")
        var window = ProbeEvent(.window, at: 0, window: 1)
        window.window = ProbeEvent.Window(bundleID: "com.google.Chrome", kind: .init(service: .meet, form: .web), reason: .document, width: 900, height: 600)
        var events = [window]
        for half in 0..<80 where !(42..<48).contains(half) {
            let time = Double(half) / 2, isReading = (48..<52).contains(half), node = half / 10 % 2 == 1 ? tile : plain
            if half == 0 || half == 52 { events += [ProbeEvent(.add(id: half, parent: nil, tile), at: time, window: 1), ProbeEvent(.add(id: half + 1, parent: nil, node), at: time, window: 1)] }
            if half % 10 == 0, half > 0, !isReading { events.append(ProbeEvent(.change(id: half < 42 ? 1 : 53, node), at: time, window: 1)) }
            if half == 70 || half == 74 {
                var event = ProbeEvent(.status, at: time, window: 1)
                event.status = .init(state: half == 70 ? .empty : .read)
                events += [event] + (half == 70 ? [ProbeEvent(.remove([52, 53]), at: time, window: 1)] : [80, 81].map { ProbeEvent(.add(id: $0, parent: nil, tile), at: time, window: 1) })
            }
            var round = ProbeEvent(.round, at: time, window: 1)
            (round.ms, round.count, round.isComplete) = (10, 2, !isReading)
            events.append(round)
            if half == 41 {
                var closed = ProbeEvent(.closed, at: 21, window: 1)
                closed.reason = .notMeeting
                events.append(closed)
            }
        }
        log.append(events)
        let levels = (0..<4000).map { Float($0 / 500 % 2 == 1 ? 0.3 : 0.00001).bitPattern.littleEndian }
        try levels.withUnsafeBytes { Data($0) }.write(to: MeetingFiles.window(in: folder).appendingPathComponent(MeetingFiles.systemLevels))
        let text = try ProbeReport(folder).text(), marks = text.components(separatedBy: "### 相手の音と一緒に変わる印").last?.components(separatedBy: "###").first
        #expect(marks?.range(of: "クラス kssMZb.*差 \\+(9[0-9]|100)、", options: .regularExpression) != nil && text.contains("会議の画面から移った: 1 回"), "\(text)")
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
            event.window = ProbeEvent.Window(bundleID: "com.google.Chrome.app.\(ids[i % ids.count])", kind: kind, reason: isMeeting ? .title : nil, title: text,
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
