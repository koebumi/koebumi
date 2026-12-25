import AppKit
import Foundation

/// 会議の画面を記録するもの。録音の側からは、始めることと止めることだけができ、結果も失敗も受け取らない
protocol MeetingWindowProbing: AnyObject, Sendable {
    /// どちらもすぐ戻る
    func start()
    func stop()
}

struct ProbeProcess: Hashable, Sendable {
    var pid: pid_t
    var bundleID: String
}

/// アクセシビリティの読み方。テストで差し替える
protocol ProbeTreeSource: Sendable {
    /// 許可があるか。許可のダイアログは出さない
    var isAllowed: Bool { get }
    /// アプリのウインドウ。返事がなければ nil
    func windows(_ pid: pid_t) -> [ProbeElement]?
    /// frame は画面の中の位置で返す
    func read(_ element: ProbeElement) -> ProbeRead
    func document(_ window: ProbeElement) -> String?
    /// アプリの設定（AXManualAccessibility など）。読めなければ nil
    func flag(_ pid: pid_t, _ attribute: String) -> Bool?
    func setFlag(_ pid: pid_t, _ attribute: String, _ value: Bool) -> Bool
}

struct ProbeCameraWindow: Equatable, Sendable {
    var id: UInt32
    var pid: pid_t
    var bundleID: String
    var title: String
    var frame: CGRect
    var isOnScreen: Bool
}

/// ウインドウの撮り方。テストで差し替える
protocol ProbeCamera: Sendable {
    var isAllowed: Bool { get }
    func windows() async throws -> [ProbeCameraWindow]
    func capture(_ id: UInt32) async throws -> CGImage
}

/// 会議のウインドウの画像とアクセシビリティの木を、録音の間だけ会議のフォルダの window/ に記録する。
/// Zoom・Teams・Meet の画面から何が読めるかを調べるための、隠し機能。オンにするには `defaults write <bundle ID> probeMeetingWindow -bool true`。
/// 録音のスレッドもメインスレッドも使わず、失敗したら自分だけが止まる
final class MeetingWindowProbe: MeetingWindowProbing, @unchecked Sendable {
    static let settingKey = "probeMeetingWindow"
    static let maxDuration: TimeInterval = 600
    static let interval: TimeInterval = 0.5
    /// 1 回に木を読む時間の上限（秒）。会議アプリを止める時間を、全体の 2 割までにする
    static let readTime: TimeInterval = 0.1
    /// ウインドウを探し直す間隔（秒）
    static let searchEvery: TimeInterval = 1
    /// 空きがこれより少なければ撮らない。録音の側が「空きが少ない」と知らせる値より、先に止める
    static let minimumSpace: Int64 = 2 * MeetingHealth.lowDisk
    /// 記録の大きさの上限（バイト）
    static let maxSize = 1_500_000_000

    struct Sources: Sendable {
        var tree: any ProbeTreeSource = LiveProbeTree()
        var camera: any ProbeCamera = LiveProbeCamera()
        var makeMonitor: @Sendable (@escaping @Sendable ([AppAudioUse]) -> Void) -> any AudioUseMonitoring = { AudioUseMonitor(onChange: $0) }
        var processes: @Sendable () -> [ProbeProcess] = {
            NSWorkspace.shared.runningApplications.compactMap { app in app.bundleIdentifier.map { ProbeProcess(pid: app.processIdentifier, bundleID: $0) } }
        }
        var freeSpace: @Sendable (URL) -> Int64? = { MeetingHealth.freeSpace($0) }
        /// かかった時間を測る時計
        var clock: @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
        var limits = ProbeTreeReader.Limits()
        var maxSize = MeetingWindowProbe.maxSize
    }

    /// 隠し設定がオフなら何も作らない
    static func ifEnabled(folder: URL, now: @escaping @Sendable () -> TimeInterval, defaults: UserDefaults = .standard,
                          sources: () -> Sources = { Sources() }) -> MeetingWindowProbe? {
        defaults.bool(forKey: settingKey) ? MeetingWindowProbe(folder: folder, now: now, sources: sources()) : nil
    }

    /// 木を読む側が見つけ、撮る側が使う
    private struct Target {
        var number: Int
        var pid: pid_t
        var title: String
        var frame: CGRect
    }

    /// 木を読む側が覚えておくウインドウ
    private struct Tracked {
        var number: Int
        var process: ProbeProcess
        var title: String
        var frame: CGRect
        /// ページと、それを最後に探した時刻
        var page: (element: ProbeElement, url: String?)?
        var searchedAt: TimeInterval = -.infinity
        var hangsUp = false, mutes = false
        /// 最後に記録した見分けの結果。まだなら nil
        var logged: ProbeEvent.Window?
        /// 会議のウインドウなら記録し、分からないアプリのウインドウなら通話のボタンを探す
        var reader: ProbeTreeReader?
    }

    private struct Changed {
        var process: ProbeProcess
        var attribute: String
    }

    private let folder: URL
    /// 会議の始まりからの秒数。録音のファイルは、装置が変わっても無音で埋めてこの時計に合わせてある（MeetingTimeline）ので、同じ時計を読めばずれない。
    /// スリープと途中の停止では録音そのものが終わるので、ここでも終わる
    private let now: @Sendable () -> TimeInterval
    private let sources: Sources

    private let isStopped = Locked(false)
    private let log = Locked<ProbeLog?>(nil)
    private let users = Locked<Set<String>>([])
    private let targets = Locked<[Target]>([])
    private let lastNumber = Locked(0)
    /// 許可がないことなどを、同じ理由で何度も書かない
    private let paused = Locked<[ProbeEvent.Part: ProbeEvent.Reason]>([:])
    private let capturingSince = Locked<TimeInterval?>(nil)
    private let finished = DispatchGroup()
    private let monitor = Locked<(any AudioUseMonitoring)?>(nil)
    private let quitObserver = Locked<NSObjectProtocol?>(nil)

    private let queue = DispatchQueue(label: "Koebumi.MeetingWindowProbe", qos: .utility)
    // ここから下は queue でだけ使う
    private var timer: DispatchSourceTimer?
    private var tracked: [ProbeElement: Tracked] = [:]
    private var access: [ProbeProcess: ProbeAccess] = [:]
    private var changed: [Changed] = []
    private var searchedAt: TimeInterval = -.infinity
    private var turn = 0

    // ここから下は撮る側でだけ使う
    private var listed: [ProbeCameraWindow] = []
    private var listedAt: TimeInterval = -.infinity
    private var cameraIDs: [Int: UInt32] = [:]
    /// アクセシビリティの許可がないときに、撮る側だけで見つけたウインドウ
    private var numbers: [UInt32: Int] = [:]
    private var images = 0
    private var stopsImages = false
    private var checkedSpaceAt: TimeInterval = -.infinity

    init(folder: URL, now: @escaping @Sendable () -> TimeInterval, sources: Sources = Sources()) {
        self.folder = folder
        self.now = now
        self.sources = sources
    }

    // MARK: - 始まりと終わり

    func start() {
        // 変えた会議アプリの設定を、Koebumi を終了するときにも戻す。会議アプリが固まっていても、終了を長く待たせない
        quitObserver.value = NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: nil) { [weak self] _ in
            guard let self else { return }
            stop()
            _ = finished.wait(timeout: .now() + 0.6)
        }
        queue.async { [weak self] in
            guard let self, open() else { return }
            let timer = DispatchSource.makeTimerSource(queue: queue)
            // 前の回が長引いている間に来た分は、まとめて 1 回になる
            timer.schedule(deadline: .now(), repeating: Self.interval, leeway: .milliseconds(20))
            timer.setEventHandler { [weak self] in self?.treeRound() }
            timer.resume()
            self.timer = timer
            Task.detached(priority: .utility) { [weak self] in
                while let wait = await self?.imageTurn() { try? await Task.sleep(for: .seconds(wait)) }
            }
        }
    }

    /// 記録する場所を作り、マイクを使うアプリを見張り始める。作れなければ、この会議では何もしない
    func open() -> Bool {
        guard !isStopped.value, let log = try? ProbeLog(meeting: folder, limit: sources.maxSize) else { return false }
        self.log.value = log
        log.append([ProbeEvent(.start, at: now())])
        let monitor = sources.makeMonitor { [weak self] uses in
            guard let self else { return }
            let new = Set(uses.filter(\.input).map(\.app.id))
            // ミュートでマイクを放すアプリもあるので、一度使ったアプリは覚えておく
            let added = users.withLock { users in
                defer { users.formUnion(new) }
                return new.subtracting(users)
            }
            guard !added.isEmpty else { return }
            var event = ProbeEvent(.apps, at: now())
            event.apps = added.sorted()
            log.append([event])
        }
        self.monitor.value = monitor
        monitor.start()
        return true
    }

    func stop() { stop(.recordingStopped) }

    private func stop(_ reason: ProbeEvent.Reason) {
        let isFirst = isStopped.withLock { stopped in
            defer { stopped = true }
            return !stopped
        }
        guard isFirst else { return }
        finished.enter()
        if let observer = quitObserver.value { NotificationCenter.default.removeObserver(observer) }
        let end = now()
        // 読んでいる途中の要素の返事を待ってから、設定を戻す
        queue.async { [self] in
            timer?.cancel()
            timer = nil
            restore()
            monitor.value?.stop()
            monitor.value = nil
            var events: [ProbeEvent] = []
            if let since = capturingSince.value, sources.clock() - since > 3 { events.append(skipped(.image, .captureStuck, at: end)) }
            var event = ProbeEvent(.stop, at: end)
            event.reason = reason
            log.value?.append(events + [event])
            (tracked, access) = ([:], [:])
            finished.leave()
        }
    }

    /// 止め終えるのを待つ（テスト用）
    func waitUntilFinished() { queue.sync {} }

    private func restore() {
        guard !changed.isEmpty else { return }
        // pid は使い回されるので、同じアプリがまだ動いているときだけ戻す
        let running = Set(sources.processes())
        // 変えたのは、元が真ではなかったものだけ
        for change in changed.reversed() where running.contains(change.process) { _ = sources.tree.setFlag(change.process.pid, change.attribute, false) }
        changed = []
    }

    private var canGoOn: Bool {
        guard !isStopped.value else { return false }
        if now() >= Self.maxDuration {
            stop(.timeLimit)
            return false
        }
        guard log.value?.isWritable == true else {
            stop(.writeFailed)
            return false
        }
        return true
    }

    private func skipped(_ part: ProbeEvent.Part, _ reason: ProbeEvent.Reason, at time: TimeInterval, window: Int? = nil, code: Int? = nil) -> ProbeEvent {
        var event = ProbeEvent(.skip, at: time, window: window)
        (event.part, event.reason, event.code) = (part, reason, code)
        return event
    }

    /// 読む側か撮る側の全体を休む理由。変わったときだけ書く
    private func pause(_ part: ProbeEvent.Part, _ reason: ProbeEvent.Reason?) {
        let isNew = paused.withLock { paused in
            defer { paused[part] = reason }
            return paused[part] != reason
        }
        if isNew, let reason { log.value?.append([skipped(part, reason, at: now())]) }
    }

    private func newNumber() -> Int {
        lastNumber.withLock {
            $0 += 1
            return $0
        }
    }

    // MARK: - 木を読む（queue で動く）

    func treeRound() {
        guard canGoOn else { return }
        guard sources.tree.isAllowed else {
            targets.value = []
            tracked = [:]
            return pause(.tree, .noAccessibility)
        }
        pause(.tree, nil)
        if sources.clock() - searchedAt >= Self.searchEvery {
            searchedAt = sources.clock()
            search()
        }
        let end = sources.clock() + Self.readTime
        // どのウインドウにも順番が回るように、始めるところをずらす
        let windows = tracked.filter { $0.value.reader != nil }.sorted { $0.value.number < $1.value.number }.map(\.key)
        turn += 1
        for i in windows.indices {
            guard !isStopped.value, sources.clock() < end else { return }
            read(windows[(i + turn) % windows.count], until: end)
        }
    }

    private func read(_ element: ProbeElement, until end: TimeInterval) {
        guard var window = tracked[element], var reader = window.reader else { return }
        // ウインドウを動かしただけで、すべての要素が動いたことにしない
        if case .node(let node, _) = sources.tree.read(element), let frame = node.frame { window.frame = frame.cgRect }
        let origin = window.frame.origin, isMeeting = window.logged?.kind != nil, start = sources.clock(), time = now()
        var events: [ProbeEvent] = []
        let round = reader.step(at: time) {
            !isStopped.value && sources.clock() < end
        } read: { element in
            let read = sources.tree.read(element)
            guard case .node(var node, let children) = read else { return read }
            node.frame = node.frame?.moved(from: origin)
            return .node(node, children: children)
        } emit: { change in
            if isMeeting { events.append(ProbeEvent(change, at: now(), window: window.number)) }
            switch change {
            case .add(_, _, let node), .change(_, let node):
                let control = MeetingWindowRules.callControl(node)
                window.hangsUp = window.hangsUp || control.hangsUp
                window.mutes = window.mutes || control.mutes
            case .remove: break
            }
        }
        window.reader = reader
        tracked[element] = window
        if isMeeting {
            var event = ProbeEvent(.round, at: time, window: window.number)
            event.ms = (sources.clock() - start) * 1000
            event.count = round.count
            event.isComplete = round.isComplete
            event.isTruncated = round.isTruncated
            event.isBusy = round.isBusy
            events.append(event)
        }
        log.value?.append(events)
        if round.isGone { forget(element) }
    }

    private func forget(_ element: ProbeElement) {
        guard let window = tracked.removeValue(forKey: element) else { return }
        targets.withLock { $0.removeAll { $0.number == window.number } }
        if window.logged != nil { log.value?.append([ProbeEvent(.closed, at: now(), window: window.number)]) }
    }

    /// マイクを使っているアプリのウインドウを見直す
    private func search() {
        let users = users.value
        guard !users.isEmpty else { return }
        for process in sources.processes() where MeetingWindowRules.owns(process.bundleID, windowsOf: users) {
            guard !isStopped.value, let app = MeetingWindowRules.app(process.bundleID) else { continue }
            guard let windows = sources.tree.windows(process.pid) else { continue }
            for gone in tracked.filter({ $0.value.process == process && !windows.contains($0.key) }).keys { forget(gone) }
            var hasPage = false
            for window in windows {
                guard !isStopped.value else { return }
                if update(window, process, app) { hasPage = true }
            }
            if !windows.isEmpty, app.needsAsking || hasPage { ask(process, hasPage: hasPage) }
        }
        targets.value = tracked.values.filter { $0.logged?.kind != nil }.sorted { $0.number < $1.number }
            .map { Target(number: $0.number, pid: $0.process.pid, title: $0.title, frame: $0.frame) }
    }

    /// 1 つのウインドウを見分け直す。ページの中身が読めたかを返す
    private func update(_ element: ProbeElement, _ process: ProbeProcess, _ app: MeetingWindowRules.App) -> Bool {
        let node: ProbeNode
        switch sources.tree.read(element) {
        case .node(let read, _): node = read
        case .gone:
            forget(element)
            return false
        case .busy: return tracked[element]?.page != nil
        }
        let title = node.title ?? "", frame = node.frame?.cgRect ?? .zero
        var window = tracked[element] ?? Tracked(number: newNumber(), process: process, title: title, frame: frame)
        let isSameTitle = window.title == title
        (window.title, window.frame) = (title, frame)
        var hasPage = false
        if app != .zoom {
            // タブを切り替えると、題名が変わる
            if !isSameTitle || sources.clock() - window.searchedAt >= 5 { window.page = nil }
            if let page = window.page, case .node(let node, let children) = sources.tree.read(page.element) {
                window.page?.url = node.url
                hasPage = !children.isEmpty
            } else {
                window.page = nil
                window.searchedAt = sources.clock()
                if let found = findPage(element) {
                    window.page = (found.element, found.url)
                    hasPage = found.hasContent
                }
            }
        }
        let document = sources.tree.document(element)
        let facts = MeetingWindowFacts(bundleID: process.bundleID, title: title, document: document, pages: [window.page?.url].compactMap { $0 },
                                       hasCallControls: window.hangsUp && window.mutes)
        var kind: MeetingWindowKind?, reason: MeetingWindowRules.Reason?
        switch MeetingWindowRules.verdict(facts) {
        case .meeting(let found, let why): (kind, reason) = (found, why)
        case .unknown:
            // ページを読み込み直している間など。題名が同じなら、同じ会議とみなす
            if isSameTitle, let logged = window.logged { (kind, reason) = (logged.kind, logged.reason) }
        case .other: break
        }
        let wasMeeting = window.logged?.kind != nil
        if kind == nil, wasMeeting {
            log.value?.append([ProbeEvent(.closed, at: now(), window: window.number)])
            (window.reader, window.logged) = (nil, nil)
        }
        // 会議と分からないブラウザのウインドウの題名は、会議と関係のないページのものなので残さない
        let isOther = kind == nil && app.isBrowser
        let new = ProbeEvent.Window(bundleID: process.bundleID, kind: kind, reason: reason, title: isOther ? nil : title,
                                    url: isOther ? nil : document ?? window.page?.url, subrole: node.subrole, width: Int(frame.width), height: Int(frame.height))
        if window.logged != new {
            window.logged = new
            var event = ProbeEvent(.window, at: now(), window: window.number)
            event.window = new
            log.value?.append([event])
        }
        if kind != nil, !wasMeeting {
            window.reader = ProbeTreeReader(root: element, hidesTabs: app.isBrowser, limits: sources.limits)
        } else if kind == nil, !app.isBrowser, window.reader == nil {
            window.reader = ProbeTreeReader(root: element, limits: sources.limits)
        }
        tracked[element] = window
        return hasPage
    }

    /// いちばん外側のページを探す。ブラウザの部品は数百個なので、上から順に見れば、ページの中に入る前に見つかる
    private func findPage(_ window: ProbeElement) -> (element: ProbeElement, url: String?, hasContent: Bool)? {
        let end = sources.clock() + Self.readTime / 2
        var queue = [window], seen: Set<ProbeElement> = [window], i = 0
        while i < queue.count, i < 400, sources.clock() < end, !isStopped.value {
            defer { i += 1 }
            switch sources.tree.read(queue[i]) {
            case .busy: return nil
            case .gone: continue
            case .node(let node, let children):
                if node.role == ProbeNode.webArea { return (queue[i], node.url, !children.isEmpty) }
                if node.subrole == ProbeNode.tabSubrole || node.role == "AXToolbar" { continue }
                for child in children where seen.insert(child).inserted { queue.append(child) }
            }
        }
        return nil
    }

    /// ページの中身を出してもらう。どの頼み方で読めたかを残す
    private func ask(_ process: ProbeProcess, hasPage: Bool) {
        var state = access[process] ?? ProbeAccess()
        guard !state.isSettled else { return }
        let old = state.level
        var next = state.observe(hasPage: hasPage, at: sources.clock())
        while let level = next, let attribute = level.attribute {
            // もともと真なら、変えていないので戻さない
            if sources.tree.flag(process.pid, attribute) != true {
                if sources.tree.setFlag(process.pid, attribute, true) {
                    changed.append(Changed(process: process, attribute: attribute))
                    break
                }
            }
            next = state.advance(at: sources.clock())
        }
        access[process] = state
        guard state.isSettled || state.level != old else { return }
        var event = ProbeEvent(.access, at: now())
        (event.bundleID, event.level, event.isSettled) = (process.bundleID, state.level, state.isSettled)
        log.value?.append([event])
    }

    // MARK: - 撮る

    /// 1 回撮って、次までに待つ秒数を返す。もう撮らないなら nil
    private func imageTurn() async -> TimeInterval? {
        let start = sources.clock()
        await imageRound()
        guard !isStopped.value, !stopsImages else { return nil }
        // 長引いたら、間に合わなかった回を飛ばす
        let spent = (sources.clock() - start).truncatingRemainder(dividingBy: Self.interval)
        return Self.interval - spent
    }

    func imageRound() async {
        guard canGoOn, !stopsImages, let log = log.value else { return }
        guard sources.camera.isAllowed else { return pause(.image, .noScreenCapture) }
        if sources.clock() - checkedSpaceAt >= 5 {
            checkedSpaceAt = sources.clock()
            if let free = sources.freeSpace(folder), free < Self.minimumSpace { return stopImages(.lowDisk) }
        }
        if log.isFull { return stopImages(.sizeLimit) }
        pause(.image, nil)
        if sources.clock() - listedAt >= Self.searchEvery {
            do {
                listed = try await sources.camera.windows()
                listedAt = sources.clock()
            } catch {
                return log.append([skipped(.image, .captureFailed, at: now(), code: (error as NSError).code)])
            }
        }
        let targets = sources.tree.isAllowed ? targets.value : targetsFromCamera()
        for target in targets {
            guard !isStopped.value else { return }
            guard let window = find(target) else {
                log.append([skipped(.image, .notListed, at: now(), window: target.number)])
                continue
            }
            await capture(window, target.number, log)
        }
    }

    private func stopImages(_ reason: ProbeEvent.Reason) {
        stopsImages = true
        pause(.image, reason)
    }

    private func capture(_ window: ProbeCameraWindow, _ number: Int, _ log: ProbeLog) async {
        let time = now(), start = sources.clock()
        capturingSince.value = start
        defer { capturingSince.value = nil }
        do {
            let image = try await sources.camera.capture(window.id)
            let ms = (sources.clock() - start) * 1000
            // 録音が止まった後に届いた画像は残さない
            guard !isStopped.value else { return }
            images += 1
            var event = ProbeEvent(.image, at: time, window: number)
            event.file = String(format: "%05d-w%d.heic", images, number)
            guard log.write(image, name: event.file ?? "") else { return log.append([skipped(.image, .encodeFailed, at: time, window: number)]) }
            (event.ms, event.isOnScreen) = (ms, window.isOnScreen)
            (event.width, event.height) = (Int(window.frame.width), Int(window.frame.height))
            log.append([event])
        } catch {
            var event = skipped(.image, .captureFailed, at: time, window: number, code: (error as NSError).code)
            event.isOnScreen = window.isOnScreen
            log.append([event])
            // ウインドウが閉じたのかもしれないので、一覧から見直す
            listedAt = -.infinity
        }
    }

    /// 木で見つけたウインドウを、撮る側の一覧から探す。番号を結ぶ公開の方法がないので、位置と大きさで決める
    private func find(_ target: Target) -> ProbeCameraWindow? {
        if let id = cameraIDs[target.number], let window = listed.first(where: { $0.id == id && $0.pid == target.pid }) { return window }
        let near = listed.filter { window in
            let a = window.frame, b = target.frame
            return window.pid == target.pid && abs(a.minX - b.minX) < 3 && abs(a.minY - b.minY) < 3 && abs(a.width - b.width) < 3 && abs(a.height - b.height) < 3
        }
        // 同じ位置に重なっていれば、題名の同じもの
        let found = near.count > 1 ? near.first { $0.title == target.title } : near.first
        cameraIDs[target.number] = found?.id
        return found
    }

    /// アクセシビリティの許可がないとき。題名だけで見分ける
    private func targetsFromCamera() -> [Target] {
        let users = users.value
        return listed.compactMap { window in
            guard MeetingWindowRules.owns(window.bundleID, windowsOf: users),
                  case .meeting(let kind, let reason) = MeetingWindowRules.verdict(MeetingWindowFacts(bundleID: window.bundleID, title: window.title)) else { return nil }
            let number = numbers[window.id] ?? newNumber()
            if numbers[window.id] == nil {
                numbers[window.id] = number
                cameraIDs[number] = window.id
                var event = ProbeEvent(.window, at: now(), window: number)
                event.window = ProbeEvent.Window(bundleID: window.bundleID, kind: kind, reason: reason, title: window.title,
                                                 width: Int(window.frame.width), height: Int(window.frame.height))
                log.value?.append([event])
            }
            return Target(number: number, pid: window.pid, title: window.title, frame: window.frame)
        }
    }
}
