import AppKit
import Foundation

/// 会議の画面を記録するもの。録音の側からは、始めることと止めることだけができ、結果も失敗も受け取らない
protocol MeetingWindowProbing: AnyObject, Sendable {
    /// どちらもすぐ戻る
    func start()
    func stop()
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
    /// アプリの設定（AXManualAccessibility など）。読めなければ nil。偽とは限らない
    func flag(_ pid: pid_t, _ attribute: String) -> Bool?
    /// 失敗が返っても、変わっていることがある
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
    /// 会議だと最後に確かめてから、これだけたったら、撮るのも文を書くのも止める（秒）
    static let confirmedFor: TimeInterval = 2
    /// 空きがこれより少なければ、記録を止める。録音の側が「空きが少ない」と知らせる値より、先に止める
    static let minimumSpace: Int64 = 2 * MeetingHealth.lowDisk
    /// 記録の大きさの上限（バイト）
    static let maxSize = 1_500_000_000

    struct Sources: Sendable {
        var tree: any ProbeTreeSource = LiveProbeTree()
        var camera: any ProbeCamera = LiveProbeCamera()
        var makeMonitor: @Sendable (@escaping @Sendable ([AppAudioUse]) -> Void) -> any AudioUseMonitoring = { AudioUseMonitor(onChange: $0) }
        var processes: @Sendable () -> [ProbeProcess] = {
            NSWorkspace.shared.runningApplications.compactMap { app in app.bundleIdentifier.map { ProbeProcess(pid: app.processIdentifier, bundleID: $0, startedAt: ProbeProcess.startTime(app.processIdentifier)) } }
        }
        var freeSpace: @Sendable (URL) -> Int64? = { MeetingHealth.freeSpace($0) }
        /// かかった時間を測る時計
        var clock: @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
        var limits = ProbeTreeReader.Limits()
        var maxSize = MeetingWindowProbe.maxSize
        var settings = ProbeSettings()
        var queue = MeetingWindowProbe.sharedQueue
        var center = NotificationCenter.default
    }

    /// どの会議の部品も同じ列を使う。すぐ録音し直しても、前の部品が設定を戻し終わってから、次の部品が読む
    private static let sharedQueue = DispatchQueue(label: "Koebumi.MeetingWindowProbe", qos: .utility)

    /// 前の Koebumi が戻せずに終わった設定を戻す。起動したときに呼ぶ。控えのファイルがなければ何もしない
    static func restoreLeftovers(_ sources: Sources = Sources()) {
        guard !sources.settings.isEmpty else { return }
        sources.queue.async { sources.settings.restore(sources.tree, sources.processes) }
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
        var confirmedAt: TimeInterval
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
        /// 通話を切るボタンと、マイクのボタン。今もあるかを、そのつど読み直して確かめる
        var controls: Set<ProbeElement> = []
        /// 会議だと最後に確かめたとき、読み始めた時刻
        var confirmedAt: TimeInterval = -.infinity
        /// 最後に記録した見分けの結果。まだなら nil
        var logged: ProbeEvent.Window?
        /// 会議のウインドウなら記録し、分からないアプリのウインドウなら通話のボタンを探す
        var reader: ProbeTreeReader?
        /// 読んだ後に、まだ会議だとは確かめられていない違い。確かめられるまで書かない
        var held: [ProbeEvent] = []
        /// reader が、木を最後まで読んだことがある
        var isWhole = false
        var isMeeting: Bool { logged?.kind != nil }
    }

    private struct Pending {
        var image: CGImage
        var window: UInt32
        var event: ProbeEvent
        var takenAt: TimeInterval
    }

    /// 会議だと言えるものが、まだあるか
    private enum Check { case same, changed, busy }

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
    /// 撮る側が macOS に頼んだまま、返事を待っているもの
    private let waiting = Locked<(since: TimeInterval, reason: ProbeEvent.Reason)?>(nil)
    private let checkedSpaceAt = Locked(-TimeInterval.infinity)
    private let finished = DispatchGroup()
    private let monitor = Locked<(any AudioUseMonitoring)?>(nil)
    private let quitObserver = Locked<NSObjectProtocol?>(nil)

    private var queue: DispatchQueue { sources.queue }
    // ここから下は queue でだけ使う
    private var timer: DispatchSourceTimer?
    private var tracked: [ProbeElement: Tracked] = [:]
    private var access: [ProbeProcess: ProbeAccess] = [:]
    private var searchedAt: TimeInterval = -.infinity
    private var turn = 0

    // ここから下は撮る側でだけ使う
    private var listed: [ProbeCameraWindow] = []
    /// 撮る側の一覧で見た題名と、それを初めて見た時刻
    private var titles: [UInt32: (title: String, since: TimeInterval)] = [:]
    private var cameraIDs: [Int: UInt32] = [:]
    /// アクセシビリティの許可がないときに、撮る側だけで見つけたウインドウ
    private var numbers: [UInt32: Int] = [:]
    private var images = 0
    /// 撮ったが、撮り終わった後にまだ会議だとは確かめられていない画像
    private var pending: [Pending] = []

    init(folder: URL, now: @escaping @Sendable () -> TimeInterval, sources: Sources = Sources()) {
        self.folder = folder
        self.now = now
        self.sources = sources
    }

    // MARK: - 始まりと終わり

    func start() {
        // 変えた会議アプリの設定を、Koebumi を終了するときにも戻す。会議アプリが固まっていても、終了を長く待たせない。
        // 間に合わなければ、控えを見て次の起動で戻す
        quitObserver.value = sources.center.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: nil) { [weak self] _ in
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
        // 前の録音で戻せなかったもの。残っていると「もともと真だった」と読み違える
        sources.settings.restore(sources.tree, sources.processes)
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
            if !stopped { finished.enter() }
            defer { stopped = true }
            return !stopped
        }
        guard isFirst else { return }
        let end = now()
        // 読んでいる途中の要素の返事を待ってから、設定を戻す
        queue.async { [self] in
            timer?.cancel()
            timer = nil
            var events: [ProbeEvent] = []
            if sources.settings.restore(sources.tree, sources.processes) > 0 { events.append(skipped(.tree, .settingNotRestored, at: end)) }
            monitor.value?.stop()
            monitor.value = nil
            if let waiting = waiting.value, sources.clock() - waiting.since > 3 { events.append(skipped(.image, waiting.reason, at: end)) }
            var event = ProbeEvent(.stop, at: end)
            event.reason = reason
            log.value?.append(events + [event], isLast: true)
            (tracked, access) = ([:], [:])
            // 終了の見張りは、設定を戻し終わってから外す
            finished.leave()
            if let observer = quitObserver.value { sources.center.removeObserver(observer) }
            quitObserver.value = nil
        }
    }

    /// 止め終えるのを待つ（テスト用）
    func waitUntilFinished() { queue.sync {} }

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
        guard log.value?.isFull != true else {
            stop(.sizeLimit)
            return false
        }
        let clock = sources.clock(), checksSpace = checkedSpaceAt.withLock { checked in
            guard clock - checked >= 5 else { return false }
            checked = clock
            return true
        }
        if checksSpace, let free = sources.freeSpace(folder), free < Self.minimumSpace {
            stop(.lowDisk)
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
        defer { refreshTargets() }
        for i in windows.indices {
            guard !isStopped.value, sources.clock() < end else { return }
            read(windows[(i + turn) % windows.count], until: end)
        }
    }

    private func isConfirmed(_ time: TimeInterval) -> Bool { sources.clock() - time <= Self.confirmedFor }

    private func refreshTargets() {
        targets.value = tracked.values.filter { $0.isMeeting && isConfirmed($0.confirmedAt) }.sorted { $0.number < $1.number }
            .map { Target(number: $0.number, pid: $0.process.pid, title: $0.title, frame: $0.frame, confirmedAt: $0.confirmedAt) }
    }

    /// 会議だと決めたときと同じものが、今も読めるか。読めたら、確かめた時刻を進める
    private func check(_ element: ProbeElement) -> Check {
        guard var window = tracked[element], let logged = window.logged else { return .changed }
        let start = sources.clock()
        switch sources.tree.read(element) {
        case .busy: return .busy
        case .gone: return .changed
        case .node(let node, _):
            guard (node.title ?? "") == window.title else { return .changed }
            // ウインドウを動かしただけで、すべての要素が動いたことにしない
            if let frame = node.frame { window.frame = frame.cgRect }
        }
        switch logged.reason {
        case .title: break
        case .document: guard sources.tree.document(element) == logged.url else { return .changed }
        case .webArea:
            guard let page = window.page else { return .changed }
            switch sources.tree.read(page.element) {
            case .busy: return .busy
            case .node(let node, _) where node.url == page.url: break
            case .node, .gone: return .changed
            }
        case .controls:
            guard let hasControls = findControls(&window) else { return .busy }
            guard hasControls else {
                tracked[element] = window
                return .changed
            }
        case nil: return .changed
        }
        window.confirmedAt = start
        tracked[element] = window
        return .same
    }

    /// 通話を切るボタンとマイクのボタンの両方が、今あるか。返事がなければ nil
    private func findControls(_ window: inout Tracked) -> Bool? {
        var hangsUp = false, mutes = false
        for element in window.controls {
            switch sources.tree.read(element) {
            case .busy: return nil
            case .gone: window.controls.remove(element)
            case .node(let node, _):
                let control = MeetingWindowRules.callControl(node)
                if !control.hangsUp, !control.mutes { window.controls.remove(element) }
                (hangsUp, mutes) = (hangsUp || control.hangsUp, mutes || control.mutes)
                if hangsUp, mutes { return true }
            }
        }
        return false
    }

    private func read(_ element: ProbeElement, until end: TimeInterval) {
        guard let old = tracked[element], let app = MeetingWindowRules.app(old.process.bundleID) else { return }
        // 会議だと今確かめられたときだけ読む。題名やページが変わっていたら、見分け直す
        if old.isMeeting {
            switch check(element) {
            case .same: break
            case .busy: return
            case .changed:
                tracked[element]?.confirmedAt = -.infinity
                _ = update(element, old.process, app)
            }
        }
        guard var window = tracked[element], var reader = window.reader else { return }
        guard !window.isMeeting || isConfirmed(window.confirmedAt) else { return }
        let origin = window.frame.origin, isMeeting = window.isMeeting, start = sources.clock(), time = now(), middle = start + (end - start) / 2
        let round = reader.step(at: time) {
            !isStopped.value && sources.clock() < end
        } hasTimeForRecent: {
            sources.clock() < middle
        } read: { element in
            let read = sources.tree.read(element)
            guard case .node(var node, let children) = read else { return read }
            if !app.isBrowser {
                let control = MeetingWindowRules.callControl(node)
                if control.hangsUp || control.mutes { window.controls.insert(element) }
            }
            node.frame = node.frame?.moved(from: origin)
            return .node(node, children: children)
        } emit: { change in
            if isMeeting { window.held.append(ProbeEvent(change, at: now(), window: window.number)) }
        }
        window.isWhole = window.isWhole || round.isComplete
        // 木から外れたボタンは、要素が残っていても数えない
        if window.isWhole { window.controls = window.controls.filter(reader.contains) }
        window.reader = reader
        tracked[element] = window
        if isMeeting {
            var event = ProbeEvent(.round, at: time, window: window.number)
            event.ms = (sources.clock() - start) * 1000
            event.count = round.count
            event.isComplete = round.isComplete
            event.isTruncated = round.isTruncated
            event.isBusy = round.isBusy
            log.value?.append([event])
        }
        if round.isGone { return forget(element) }
        guard isMeeting else { return }
        switch check(element) {
        case .same:
            log.value?.append(tracked[element]?.held ?? [])
            tracked[element]?.held = []
        // 読んでいる間に別の画面になっていたら、読んだものを捨て、会議だと分かったときに初めから読み直す
        case .changed: lose(element)
        // 返事が戻ったときに、もう一度確かめる
        case .busy: break
        }
    }

    /// 会議のウインドウではなくなった。ウインドウは見張り続ける
    private func lose(_ element: ProbeElement) {
        guard var window = tracked[element] else { return }
        if window.isMeeting { log.value?.append([ProbeEvent(.closed, at: now(), window: window.number)]) }
        (window.reader, window.logged, window.page, window.held, window.isWhole, window.confirmedAt) = (nil, nil, nil, [], false, -.infinity)
        tracked[element] = window
        targets.withLock { $0.removeAll { $0.number == window.number } }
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
            var hasPage = false, asks = false
            for window in windows {
                guard !isStopped.value else { return }
                let found = update(window, process, app)
                // 会議と関係のないページしか開いていないブラウザには、何も頼まない
                guard found.mayBeMeeting || !app.isBrowser else { continue }
                asks = true
                hasPage = hasPage || found.hasPage
            }
            if asks, app.needsAsking || hasPage { ask(process, hasPage: hasPage) }
        }
        refreshTargets()
    }

    /// 1 つのウインドウを見分け直す。会議かもしれないかと、ページの中身が読めたかを返す
    private func update(_ element: ProbeElement, _ process: ProbeProcess, _ app: MeetingWindowRules.App) -> (mayBeMeeting: Bool, hasPage: Bool) {
        if tracked[element]?.held.isEmpty == false, check(element) == .changed { lose(element) }
        let start = sources.clock(), node: ProbeNode
        switch sources.tree.read(element) {
        case .node(let read, _): node = read
        case .gone:
            forget(element)
            return (false, false)
        case .busy: return (tracked[element]?.isMeeting == true, tracked[element]?.page != nil)
        }
        let title = node.title ?? "", frame = node.frame?.cgRect ?? .zero
        var window = tracked[element] ?? Tracked(number: newNumber(), process: process, title: title, frame: frame)
        let isSameTitle = window.title == title
        (window.title, window.frame) = (title, frame)
        var hasPage = false
        if app != .zoom {
            // タブを切り替えると、題名が変わる
            if !isSameTitle || start - window.searchedAt >= 5 { window.page = nil }
            if let page = window.page, case .node(let node, let children) = sources.tree.read(page.element) {
                window.page?.url = node.url
                hasPage = !children.isEmpty
            } else {
                window.page = nil
                window.searchedAt = start
                if let found = findPage(element) {
                    window.page = (found.element, found.url)
                    hasPage = found.hasContent
                }
            }
        }
        let document = sources.tree.document(element), hasControls = app.isBrowser ? false : findControls(&window)
        let facts = MeetingWindowFacts(bundleID: process.bundleID, title: title, document: document, pages: [window.page?.url].compactMap { $0 }, hasCallControls: hasControls == true)
        var kind: MeetingWindowKind?, reason: MeetingWindowRules.Reason?
        let verdict = MeetingWindowRules.verdict(facts)
        switch verdict {
        case .meeting(let found, let why):
            (kind, reason) = (found, why)
            window.confirmedAt = start
        case .unknown:
            // ページを読み込み直している間や、返事がない間。会議ではなくなったとも言えないので、確かめられるまで撮らずに待つ
            if isSameTitle, window.isMeeting, window.logged?.reason != .controls || hasControls == nil {
                window.confirmedAt = -.infinity
                tracked[element] = window
                return (true, hasPage)
            }
        case .other: break
        }
        tracked[element] = window
        if kind == nil, window.isMeeting {
            lose(element)
            window = tracked[element] ?? window
        }
        // 会議と分からないウインドウの題名は、会議と関係のないページやチャットのものなので残さない。会議ではないと分かったものは、あったことも残さない
        let new = ProbeEvent.Window(bundleID: process.bundleID, kind: kind, reason: reason, title: kind == nil ? nil : title,
                                    url: kind == nil ? nil : document ?? window.page?.url, subrole: node.subrole, width: Int(frame.width), height: Int(frame.height))
        let wasMeeting = window.isMeeting
        if window.logged != new, verdict != .other {
            window.logged = new
            var event = ProbeEvent(.window, at: now(), window: window.number)
            event.window = new
            log.value?.append([event])
        }
        if kind != nil, !wasMeeting {
            window.reader = ProbeTreeReader(root: element, hidesTabs: app.isBrowser, limits: sources.limits)
            window.isWhole = false
        } else if kind == nil, !app.isBrowser, window.reader == nil {
            window.reader = ProbeTreeReader(root: element, limits: sources.limits)
            window.isWhole = false
        }
        tracked[element] = window
        return (kind != nil || verdict == .unknown && MeetingWindowRules.mayBeMeeting(title), hasPage)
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
            guard let value = sources.tree.flag(process.pid, attribute) else {
                // 読めない値を偽とみなすと、ほかの人（VoiceOver など）が真にした設定を、最後に切ってしまう
                log.value?.append([skipped(.tree, .settingUnreadable, at: now())])
                next = state.advance(at: sources.clock())
                continue
            }
            // もともと真なら、変えていないので戻さない
            if !value {
                if sources.settings.remember(process, attribute) {
                    // 失敗が返っても、変わっていないと確かめられなければ、効くのを待つ
                    if sources.tree.setFlag(process.pid, attribute, true) || sources.tree.flag(process.pid, attribute) != false { break }
                } else {
                    log.value?.append([skipped(.tree, .settingNotRemembered, at: now())])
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
        guard !isStopped.value else { return nil }
        // 長引いたら、間に合わなかった回を飛ばす
        let spent = (sources.clock() - start).truncatingRemainder(dividingBy: Self.interval)
        return Self.interval - spent
    }

    func imageRound() async {
        guard canGoOn, let log = log.value else { return }
        guard sources.camera.isAllowed else {
            pending = []
            return pause(.image, .noScreenCapture)
        }
        pause(.image, nil)
        // 撮るたびに一覧を取り直し、題名が変わっていないかを見る
        waiting.value = (sources.clock(), .listStuck)
        defer { waiting.value = nil }
        do {
            listed = try await sources.camera.windows()
        } catch {
            return log.append([skipped(.image, .captureFailed, at: now(), code: (error as NSError).code)])
        }
        let listedAt = sources.clock()
        for window in listed where titles[window.id]?.title != window.title { titles[window.id] = (window.title, listedAt) }
        let targets = sources.tree.isAllowed ? targets.value : targetsFromCamera()
        save(targets, log)
        for target in targets {
            guard !isStopped.value else { return }
            guard let window = find(target) else {
                log.append([skipped(.image, .notListed, at: now(), window: target.number)])
                continue
            }
            // 木の返事がない間に題名が変わったら、別のページかもしれない。題名が変わったのを見た後に、木でも確かめられるまで撮らない
            guard isConfirmed(target.confirmedAt), target.confirmedAt >= titles[window.id]?.since ?? .infinity else {
                log.append([skipped(.image, .notConfirmed, at: now(), window: target.number)])
                continue
            }
            await capture(window, target.number, log)
        }
    }

    /// 撮っている間に別の画面になったかもしれないので、撮り終わった後に、題名が同じで、木でも会議だと確かめられた画像だけを残す
    private func save(_ targets: [Target], _ log: ProbeLog) {
        var waiting: [Pending] = []
        for shot in pending {
            guard !isStopped.value else { break }
            let number = shot.event.w ?? 0, target = targets.first { $0.number == number }
            let isSameTitle = listed.contains { $0.id == shot.window } && (titles[shot.window]?.since ?? .infinity) <= shot.takenAt
            if isSameTitle, let target, target.confirmedAt >= shot.takenAt {
                images += 1
                var event = shot.event
                event.file = String(format: "%05d-w%d.heic", images, number)
                log.append([log.write(shot.image, name: event.file ?? "") ? event : skipped(.image, .encodeFailed, at: event.t, window: number)])
            } else if isSameTitle, target != nil, isConfirmed(shot.takenAt) {
                waiting.append(shot)
            } else {
                log.append([skipped(.image, .notConfirmed, at: shot.event.t, window: number)])
            }
        }
        pending = waiting
    }

    private func capture(_ window: ProbeCameraWindow, _ number: Int, _ log: ProbeLog) async {
        let time = now(), start = sources.clock()
        waiting.value = (start, .captureStuck)
        do {
            let image = try await sources.camera.capture(window.id)
            let ms = (sources.clock() - start) * 1000
            // 録音が止まった後に届いた画像は残さない
            guard !isStopped.value else { return }
            var event = ProbeEvent(.image, at: time, window: number)
            (event.ms, event.isOnScreen) = (ms, window.isOnScreen)
            (event.width, event.height) = (Int(window.frame.width), Int(window.frame.height))
            pending.append(Pending(image: image, window: window.id, event: event, takenAt: sources.clock()))
        } catch {
            var event = skipped(.image, .captureFailed, at: time, window: number, code: (error as NSError).code)
            event.isOnScreen = window.isOnScreen
            log.append([event])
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
            return Target(number: number, pid: window.pid, title: window.title, frame: window.frame, confirmedAt: .infinity)
        }
    }
}
