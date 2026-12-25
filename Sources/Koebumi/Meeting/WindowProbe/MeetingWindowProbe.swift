import AppKit
import Foundation

/// 会議の画面を記録するもの。録音の側からは、始めることと止めることだけができ、結果も失敗も受け取らない
protocol MeetingWindowProbing: AnyObject, Sendable {
    /// どちらもすぐ戻る
    func start()
    func stop()
}

/// 聞いた結果。値がないのと、返事がないのを分ける
enum ProbeAnswer<Value> {
    case value(Value)
    /// その属性がないか、値がない
    case missing
    /// 決めた時間の中に返事がない
    case busy
}

extension ProbeAnswer: Equatable where Value: Equatable {}

/// アクセシビリティの読み方。テストで差し替える
protocol ProbeTreeSource: Sendable {
    /// 許可があるか。許可のダイアログは出さない
    var isAllowed: Bool { get }
    /// アプリのウインドウ。返事がなければ nil
    func windows(_ pid: pid_t) -> [ProbeElement]?
    /// frame は画面の中の位置で返す
    func read(_ element: ProbeElement) -> ProbeRead
    /// ウインドウが今見せているページの URL
    func document(_ window: ProbeElement) -> ProbeAnswer<String>
    /// 撮る側の番号（CGWindowID）。引けなければ nil
    func windowID(_ window: ProbeElement) -> UInt32?
    /// アプリの設定（AXManualAccessibility など）
    func flag(_ pid: pid_t, _ attribute: String) -> ProbeAnswer<Bool>
    /// 失敗が返っても、変わっていることがある（Chrome はいつもそうなる）
    func setFlag(_ pid: pid_t, _ attribute: String, _ value: Bool) -> Bool
}

struct ProbeCameraWindow: Equatable, Sendable {
    var id: UInt32
    var size: CGSize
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
    /// 1 回に木を読む時間と、1 回にウインドウを探す時間の上限（秒）。会議アプリを止める時間を、全体の 3 割ほどまでにする
    static let readTime: TimeInterval = 0.1
    /// ウインドウを探し直す間隔（秒）
    static let searchEvery: TimeInterval = 1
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
        var settings = ProbeSettings.shared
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

    /// 会議のウインドウか、通話のボタンが出れば会議になるウインドウだと、見分けた結果
    private struct Place {
        var kind: MeetingWindowKind
        var reason: MeetingWindowRules.Reason
        /// Web の会議のページ
        var page: MeetingWebPage?
        /// 通話のボタンが両方ある間だけ、会議とみなす
        var needsControls = false
    }

    /// queue の中で覚えておくウインドウ
    private struct Tracked {
        let number: Int
        let process: ProbeProcess
        let window: ProbeElement
        /// 見分けた結果。会議でないか、まだ分からなければ nil
        var place: Place?
        /// 最後に見分けようとした時刻と、ページを探している途中のもの
        var searchedAt: TimeInterval = -.infinity
        var search: ProbePageSearch?
        /// 木を読む根。Web の会議では、ほかのタブに届かないように、確かめたページにする
        var root: ProbeElement?
        var reader: ProbeTreeReader?
        /// 通話を切るボタンと、マイクのボタン
        var controls: Set<ProbeElement> = []
        /// 返事がなかった要素の回数と、最後の時刻
        var silent: [ProbeElement: (count: Int, at: TimeInterval)] = [:]
        /// 最後に記録した見分けの結果。会議として記録している間だけ、kind が入る
        var logged: ProbeEvent.Window?
        var isOpen: Bool { logged?.kind != nil }

        mutating func setRoot(_ element: ProbeElement?, _ limits: ProbeTreeReader.Limits) {
            root = element
            reader = element.map { ProbeTreeReader(root: $0, limits: limits) }
        }
    }

    private enum Check {
        case meeting
        /// 会議のページやアプリだが、通話のボタンがそろっていない
        case waiting
        case changed, busy
    }

    private let folder: URL
    /// 会議の始まりからの秒数。録音のファイルは、装置が変わっても無音で埋めてこの時計に合わせてある（MeetingTimeline）ので、同じ時計を読めばずれない。
    /// スリープと途中の停止では録音そのものが終わるので、ここでも終わる
    private let now: @Sendable () -> TimeInterval
    private let sources: Sources

    private let isStopped = Locked(false)
    private let log = Locked<ProbeLog?>(nil)
    private let users = Locked<Set<String>>([])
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
    private var lastNumber = 0

    /// 撮る側でだけ使う
    private var images = 0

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

    // MARK: - 木を読む（queue で動く）

    func treeRound() {
        guard canGoOn else { return }
        guard sources.tree.isAllowed else {
            tracked = [:]
            return pause(.tree, .noAccessibility)
        }
        pause(.tree, nil)
        if sources.clock() - searchedAt >= Self.searchEvery {
            searchedAt = sources.clock()
            search()
        }
        // どのウインドウにも順番が回るように、始めるところをずらす
        let windows = tracked.values.filter { $0.place != nil }.sorted { $0.number < $1.number }.map(\.window)
        turn += 1
        var left = Self.readTime
        for i in windows.indices where left > 0 && !isStopped.value { left -= read(windows[(i + turn) % windows.count], for: left) }
    }

    /// マイクを使っているアプリのウインドウのうち、まだ会議だと分かっていないものを見分ける
    private func search() {
        let users = users.value
        guard !users.isEmpty else { return }
        for process in sources.processes() where process.pid != getpid() && MeetingWindowRules.owns(process.bundleID, windowsOf: users) {
            guard !isStopped.value, let windows = sources.tree.windows(process.pid) else { continue }
            for gone in tracked.values where gone.process == process && !windows.contains(gone.window) {
                close(gone.window, nil)
                tracked[gone.window] = nil
            }
            for window in windows where tracked[window] == nil {
                lastNumber += 1
                tracked[window] = Tracked(number: lastNumber, process: process, window: window)
            }
        }
        // 時間が切れたら、残りは次に見る
        let end = sources.clock() + Self.readTime
        for window in tracked.values.filter({ $0.place == nil }).sorted(by: { ($0.searchedAt, $0.number) < ($1.searchedAt, $1.number) }) {
            guard !isStopped.value, sources.clock() < end else { return }
            identify(window.window, until: end)
        }
    }

    private func identify(_ element: ProbeElement, until end: TimeInterval) {
        guard var window = tracked[element] else { return }
        let start = sources.clock()
        defer { tracked[element] = window }
        switch window.process.bundleID {
        case MeetingWindowRules.zoomApp, MeetingWindowRules.teamsApp:
            guard case .node(let node, _) = sources.tree.read(element) else { break }
            window.place = place(app: window.process.bundleID, title: node.title ?? "")
            if window.place != nil { window.setRoot(element, sources.limits) }
            if window.place?.reason != .title { logUnknown(&window) }
        default:
            switch sources.tree.document(element) {
            case .value(let url): window.place = MeetingWindowRules.meetingPage(url).map { place($0, .document) }
            case .busy: break
            case .missing:
                // ウインドウが URL を教えないアプリ。ページを探すのは重いので、なかったら 5 秒休む
                guard window.search != nil || start - window.searchedAt >= 5 else { return }
                var search = window.search ?? ProbePageSearch(element)
                let result = search.step(hasTime: { sources.clock() < end && !isStopped.value }, read: sources.tree.read)
                window.search = nil
                switch result {
                case .found(let page, let node):
                    guard let url = node.url else { logUnknown(&window); break }
                    window.place = MeetingWindowRules.meetingPage(url).map { place($0, .webArea) }
                    if window.place != nil { window.setRoot(page, sources.limits) }
                case .none: logUnknown(&window)
                case .more: window.search = search
                }
            }
        }
        window.searchedAt = start
    }

    private func place(app: String, title: String) -> Place? {
        let isZoom = app == MeetingWindowRules.zoomApp, kind = MeetingWindowKind(service: isZoom ? .zoom : .teams, form: .app)
        if isZoom ? MeetingWindowRules.isZoomTitle(title) : MeetingWindowRules.isTeamsMeetingTitle(title) { return Place(kind: kind, reason: .title) }
        return isZoom ? nil : Place(kind: kind, reason: .controls, needsControls: true)
    }

    private func place(_ page: MeetingWebPage, _ reason: MeetingWindowRules.Reason) -> Place {
        Place(kind: MeetingWindowKind(service: page.service, form: .web), reason: reason, page: page, needsControls: page.service == .teams)
    }

    /// 会議かどうか決められないウインドウ。題名は、会議と関係のないものかもしれないので残さない
    private func logUnknown(_ window: inout Tracked) {
        guard window.logged == nil else { return }
        window.logged = ProbeEvent.Window(bundleID: window.process.bundleID, width: 0, height: 0)
        var event = ProbeEvent(.window, at: now(), window: window.number)
        event.window = window.logged
        log.value?.append([event])
    }

    /// 会議の画面だと、今言えるか。文を読む前と後、撮る前と後のどれも、ここで確かめる
    private func check(_ element: ProbeElement) -> Check {
        guard let window = tracked[element], let place = window.place else { return .changed }
        func isSame(_ url: String?) -> Bool { url.flatMap(MeetingWindowRules.meetingPage) == place.page }
        switch place.reason {
        case .title, .controls:
            switch sources.tree.read(element) {
            case .node(let node, _): if place.reason == .title, self.place(app: window.process.bundleID, title: node.title ?? "")?.reason != .title { return .changed }
            case .gone: return .changed
            case .busy, .skipped: return .busy
            }
        case .document:
            switch sources.tree.document(element) {
            case .value(let url): guard isSame(url) else { return .changed }
            case .missing: return .changed
            case .busy: return .busy
            }
            // ページの要素は、裏のタブに移っても、別のページに移っても読める
            guard let root = window.root else { break }
            switch sources.tree.read(root) {
            case .node(let node, _): guard isSame(node.url) else { return .changed }
            case .gone: return .changed
            case .busy, .skipped: return .busy
            }
        case .webArea:
            var search = ProbePageSearch(element)
            let end = sources.clock() + Self.readTime
            switch search.step(hasTime: { sources.clock() < end }, read: sources.tree.read) {
            case .found(let page, let node): guard page == window.root, isSame(node.url) else { return .changed }
            case .none: return .changed
            case .more: return .busy
            }
        }
        guard place.needsControls else { return .meeting }
        var hangsUp = false, mutes = false
        for control in window.controls {
            switch sources.tree.read(control) {
            case .busy, .skipped: return .busy
            case .gone: tracked[element]?.controls.remove(control)
            case .node(let node, _):
                let found = MeetingWindowRules.callControl(node)
                if !found.hangsUp, !found.mutes { tracked[element]?.controls.remove(control) }
                (hangsUp, mutes) = (hangsUp || found.hangsUp, mutes || found.mutes)
                if hangsUp, mutes { return .meeting }
            }
        }
        return .waiting
    }

    /// 会議としての記録を区切る。次に会議だと分かったら、木を初めから読み直す
    private func close(_ element: ProbeElement, _ reason: ProbeEvent.Reason?) {
        guard let window = tracked[element] else { return }
        tracked[element]?.setRoot(window.root, sources.limits)
        guard window.isOpen else { return }
        tracked[element]?.logged = nil
        var event = ProbeEvent(.closed, at: now(), window: window.number)
        event.reason = reason
        log.value?.append([event])
    }

    /// 会議でなくなったウインドウを、見分けるところからやり直す
    private func reset(_ element: ProbeElement) {
        close(element, .notMeeting)
        tracked[element]?.place = nil
        tracked[element]?.controls = []
        tracked[element]?.setRoot(nil, sources.limits)
        searchedAt = -.infinity
    }

    /// 確かめる → 読む → 確かめる → 書く。読むのに使った時間を返す
    private func read(_ element: ProbeElement, for limit: TimeInterval) -> TimeInterval {
        let before = check(element)
        switch before {
        case .meeting: break
        // 開いていなければ、ボタンを探している途中の木を、続きから読む
        case .waiting: if tracked[element]?.isOpen == true { close(element, .notMeeting) }
        case .changed:
            reset(element)
            return 0
        case .busy:
            if let window = tracked[element], window.isOpen { log.value?.append([skipped(.tree, .noAnswer, at: now(), window: window.number)]) }
            return 0
        }
        guard var window = tracked[element], let place = window.place else { return 0 }
        // 会議だと分かる前にボタンを探して読んだ分は書いていないので、初めから読み直す
        if before == .meeting, !window.isOpen { window.setRoot(window.root, sources.limits) }
        let start = sources.clock(), end = start + limit, time = now()
        var events: [ProbeEvent] = [], origin = CGPoint.zero, info = window.logged
        if before == .meeting, case .node(let node, _) = sources.tree.read(element) {
            let frame = node.frame?.cgRect ?? .zero
            origin = frame.origin
            info = ProbeEvent.Window(bundleID: window.process.bundleID, kind: place.kind, reason: place.reason, title: node.title, subrole: node.subrole,
                                     width: Int(frame.width), height: Int(frame.height))
            if info != window.logged {
                var event = ProbeEvent(.window, at: time, window: window.number)
                event.window = info
                events.append(event)
            }
        }
        var hasContent: Bool?
        if window.root == nil {
            var search = window.search ?? ProbePageSearch(element)
            let result = search.step(hasTime: { sources.clock() < end && !isStopped.value }, read: sources.tree.read) { $0.url.flatMap(MeetingWindowRules.meetingPage) == place.page }
            window.search = nil
            switch result {
            case .found(let page, _): window.setRoot(page, sources.limits)
            case .none: hasContent = false
            case .more: window.search = search
            }
        }
        if var reader = window.reader {
            let from = sources.clock()
            let round = reader.step(at: time) {
                !isStopped.value && sources.clock() < end
            } hasTimeForRecent: {
                sources.clock() < from + (end - from) / 2
            } read: { element in
                // いつも返事がない要素が 1 つあると、その後の確かめまで返事がなくなり、読んだものをいつも捨てることになる
                if let silent = window.silent[element], silent.count >= 2, sources.clock() - silent.at < 60 { return .skipped }
                switch sources.tree.read(element) {
                case .node(var node, let children):
                    if place.needsControls {
                        let control = MeetingWindowRules.callControl(node)
                        if control.hangsUp || control.mutes { window.controls.insert(element) }
                    }
                    node.frame = node.frame?.moved(from: origin)
                    return .node(node, children: children)
                case .busy where element != window.root:
                    window.silent[element] = ((window.silent[element]?.count ?? 0) + 1, sources.clock())
                    return .busy
                case let other: return other
                }
            } emit: { events.append(ProbeEvent($0, at: now(), window: window.number)) }
            // 木から外れたボタンは、要素が残っていても数えない
            if reader.isWhole { window.controls = window.controls.filter(reader.contains) }
            if access[window.process]?.isReadable != true { hasContent = reader.hasContent }
            window.reader = reader
            var event = ProbeEvent(.round, at: time, window: window.number)
            (event.ms, event.count) = ((sources.clock() - from) * 1000, round.count)
            (event.isComplete, event.isTruncated, event.isBusy) = (round.isComplete, round.isTruncated, round.isBusy)
            events.append(event)
        }
        let spent = sources.clock() - start
        tracked[element] = window
        if before == .meeting {
            let after = check(element)
            guard after == .meeting else {
                log.value?.append([skipped(.discardedTree, after == .busy ? .noAnswer : .notMeeting, at: time, window: window.number)])
                if after == .changed { reset(element) } else { close(element, after == .busy ? .noAnswer : .notMeeting) }
                return spent
            }
            tracked[element]?.logged = info
            log.value?.append(events)
        }
        if let hasContent, place.kind != MeetingWindowKind(service: .zoom, form: .app) { ask(window.process, hasContent) }
        return spent
    }

    /// 会議のページの中身が空なら、出してもらう。どの頼み方で読めたかを残す
    private func ask(_ process: ProbeProcess, _ hasContent: Bool) {
        let result = access[process, default: ProbeAccess()].observe(hasContent: hasContent, at: sources.clock()) { attribute in
            switch sources.tree.flag(process.pid, attribute) {
            case .value(true): return .alreadyOn
            case .busy: return .noAnswer
            case .missing:
                log.value?.append([skipped(.tree, .settingUnreadable, at: now())])
                return .unavailable
            case .value(false): break
            }
            guard sources.settings.remember(process, attribute) else {
                log.value?.append([skipped(.tree, .settingNotRemembered, at: now())])
                return .unavailable
            }
            // 失敗が返っても、変わっていないと確かめられなければ、効くのを待つ
            return sources.tree.setFlag(process.pid, attribute, true) || sources.tree.flag(process.pid, attribute) != .value(false) ? .asked : .unavailable
        }
        guard let result else { return }
        var event = ProbeEvent(.access, at: now())
        (event.bundleID, event.level, event.isSettled) = (process.bundleID, result.level, result.isSettled)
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

    private func onQueue<T: Sendable>(_ body: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { done in queue.async { done.resume(returning: body()) } }
    }

    func imageRound() async {
        guard canGoOn, let log = log.value else { return }
        guard sources.camera.isAllowed else { return pause(.image, .noScreenCapture) }
        pause(.image, nil)
        let meetings = await onQueue { [self] in tracked.values.filter(\.isOpen).sorted { $0.number < $1.number }.map { (window: $0.window, number: $0.number) } }
        guard !meetings.isEmpty else { return }
        waiting.value = (sources.clock(), .listStuck)
        defer { waiting.value = nil }
        let listed: [ProbeCameraWindow]
        do {
            listed = try await sources.camera.windows()
        } catch {
            return log.append([skipped(.image, .captureFailed, at: now(), code: (error as NSError).code)])
        }
        for (window, number) in meetings where !isStopped.value { await capture(window, number, listed, log) }
    }

    /// 確かめる → 撮る → 確かめる → 書く
    private func capture(_ window: ProbeElement, _ number: Int, _ listed: [ProbeCameraWindow], _ log: ProbeLog) async {
        func reason(_ check: Check) -> ProbeEvent.Reason? { check == .meeting ? nil : check == .busy ? .noAnswer : .notMeeting }
        let (before, id) = await onQueue { [self] in (check(window), sources.tree.windowID(window)) }
        let time = now(), start = sources.clock()
        if let reason = reason(before) { return log.append([skipped(.image, reason, at: time, window: number)]) }
        guard let id else { return log.append([skipped(.image, .noWindowNumber, at: time, window: number)]) }
        guard let found = listed.first(where: { $0.id == id }) else { return log.append([skipped(.image, .notListed, at: time, window: number)]) }
        waiting.value = (start, .captureStuck)
        do {
            let image = try await sources.camera.capture(id), ms = (sources.clock() - start) * 1000
            let after = await onQueue { [self] in check(window) }
            // 録音が止まった後に届いた画像は残さない
            guard !isStopped.value else { return }
            if let reason = reason(after) { return log.append([skipped(.discardedImage, reason, at: time, window: number)]) }
            images += 1
            var event = ProbeEvent(.image, at: time, window: number)
            event.file = String(format: "%05d-w%d.heic", images, number)
            guard log.write(image, name: event.file ?? "") else { return log.append([skipped(.image, .encodeFailed, at: time, window: number)]) }
            (event.ms, event.isOnScreen) = (ms, found.isOnScreen)
            (event.width, event.height) = (Int(found.size.width), Int(found.size.height))
            log.append([event])
        } catch {
            var event = skipped(.image, .captureFailed, at: time, window: number, code: (error as NSError).code)
            event.isOnScreen = found.isOnScreen
            log.append([event])
        }
    }
}
