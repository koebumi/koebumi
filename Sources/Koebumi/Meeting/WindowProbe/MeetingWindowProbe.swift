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
    /// 聞いた要素が、もうない
    case gone
}

extension ProbeAnswer: Equatable where Value: Equatable {}

/// アクセシビリティの読み方。テストで差し替える
protocol ProbeTreeSource: Sendable {
    /// 許可があるか。許可のダイアログは出さない
    var isAllowed: Bool { get }
    /// アプリのウインドウ。返事がなければ nil。別のデスクトップにあるウインドウは入らない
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
        /// Web の会議のページの外側の、スクロールする領域
        var scrolls: [ProbeElement] = []
        var reader: ProbeTreeReader?
        /// 通話を切るボタンと、マイクのボタン
        var controls: Set<ProbeElement> = []
        /// 前に聞いたとき、返事がなかったボタン。次は後に回す
        var silentControls: Set<ProbeElement> = []
        /// ボタンを子に持っていた要素。ボタンが消えたら、ここから先に探す
        var spots: Set<ProbeElement> = []
        /// 会議の画面から移った回数
        var leaves = 0
        /// 返事がなかった要素の回数と、最後の時刻
        var silent: [ProbeElement: (count: Int, at: TimeInterval)] = [:]
        /// 最後に記録した見分けの結果
        var logged: ProbeEvent.Window?
        /// 会議として記録している
        var isOpen = false
        /// 会議だと 1 度分かってからの様子
        var status: ProbeEvent.Status?
        var isListed = true
        /// ウインドウの URL がなくなった時刻
        var noAddressSince: TimeInterval?
        /// 一覧になく、返事もないウインドウには、この時刻まで聞かない
        var asksAgainAt: TimeInterval = -.infinity

        mutating func setRoot(_ element: ProbeElement?, _ limits: ProbeTreeReader.Limits) {
            root = element
            reader = element.map { ProbeTreeReader(root: $0, limits: limits) }
        }
    }

    /// 撮る前と後で比べるもの。どれかが違えば、画像を捨てる
    private struct Shot: Equatable {
        var number: Int
        var leaves: Int
        /// 画面の中の、ウインドウの位置と、画像に残す範囲。ウインドウ全体を残すなら nil
        var frame: ProbeRect?
        var area: ProbeRect?
    }

    private enum Check: Equatable {
        case meeting
        /// 会議のページやアプリだが、通話のボタンがそろっていない
        case waiting
        case changed
        /// 確かめられない。理由は noAnswer か noAddress
        case unknown(ProbeEvent.Reason)
        /// ウインドウがもうない
        case gone

        /// 書かずに捨てる理由
        var reason: ProbeEvent.Reason? {
            switch self {
            case .meeting: nil
            case .waiting, .changed, .gone: .notMeeting
            case .unknown(let reason): reason
            }
        }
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
            for window in tracked.keys { forget(window) }
            return pause(.tree, .noAccessibility)
        }
        pause(.tree, nil)
        if sources.clock() - searchedAt >= Self.searchEvery {
            searchedAt = sources.clock()
            search()
        }
        // どのウインドウにも順番が回るように、始めるところをずらす
        let windows = tracked.values.filter { $0.place != nil && $0.asksAgainAt <= sources.clock() }.sorted { $0.number < $1.number }.map(\.window)
        turn += 1
        var left = Self.readTime
        for i in windows.indices where left > 0 && !isStopped.value { left -= read(windows[(i + turn) % windows.count], for: left) }
    }

    /// マイクを使っているアプリのウインドウのうち、まだ会議だと分かっていないものを見分ける
    private func search() {
        let users = users.value
        guard !users.isEmpty else { return }
        let processes = sources.processes()
        for window in tracked.values where !processes.contains(window.process) { forget(window.window) }
        for process in processes where process.pid != getpid() && MeetingWindowRules.owns(process.bundleID, windowsOf: users) {
            guard !isStopped.value, let windows = sources.tree.windows(process.pid) else { continue }
            // 一覧にないだけでは、閉じたとは言えない。要素がなくなるまで聞き続ける
            for window in tracked.values where window.process == process && window.isListed != windows.contains(window.window) {
                tracked[window.window]?.isListed.toggle()
                tracked[window.window]?.asksAgainAt = -.infinity
                if let status = window.status { note(window.window, status.state, status.reason) }
            }
            for window in windows where tracked[window] == nil {
                lastNumber += 1
                tracked[window] = Tracked(number: lastNumber, process: process, window: window)
            }
        }
        // 時間が切れたら、残りは次に見る
        let end = sources.clock() + Self.readTime
        for window in tracked.values.filter({ $0.place == nil && $0.asksAgainAt <= end }).sorted(by: { ($0.searchedAt, $0.number) < ($1.searchedAt, $1.number) }) {
            guard !isStopped.value, sources.clock() < end else { return }
            if !identify(window.window, until: end) { forget(window.window) }
        }
    }

    /// ウインドウがもうなければ false
    private func identify(_ element: ProbeElement, until end: TimeInterval) -> Bool {
        guard var window = tracked[element] else { return true }
        let start = sources.clock()
        defer { tracked[element] = window }
        switch window.process.bundleID {
        case MeetingWindowRules.zoomApp, MeetingWindowRules.teamsApp:
            let node: ProbeNode
            switch sources.tree.read(element) {
            case .node(let new, _): node = new
            case .gone: return false
            case .busy, .skipped:
                rest(&window)
                return true
            }
            window.place = place(app: window.process.bundleID, title: node.title ?? "")
            if window.place != nil { window.setRoot(element, sources.limits) }
            if window.place?.reason != .title { logUnknown(&window) }
        default:
            switch sources.tree.document(element) {
            case .value(let url): window.place = MeetingWindowRules.meetingPage(url).map { place($0, .document) }
            case .gone: return false
            case .busy: rest(&window)
            case .missing:
                // ウインドウが URL を教えないアプリ。ページを探すのは重いので、なかったら 5 秒休む
                guard window.search != nil || start - window.searchedAt >= 5 else { return true }
                var search = window.search ?? ProbePageSearch(element)
                let result = search.step(hasTime: { sources.clock() < end && !isStopped.value }, read: sources.tree.read)
                window.search = nil
                switch result {
                case .found(let page, let node, let scrolls):
                    guard let url = node.url else { logUnknown(&window); break }
                    window.place = MeetingWindowRules.meetingPage(url).map { place($0, .webArea) }
                    if window.place != nil {
                        window.setRoot(page, sources.limits)
                        window.scrolls = scrolls
                    }
                case .none: logUnknown(&window)
                case .more: window.search = search
                }
            }
        }
        window.searchedAt = start
        return true
    }

    /// 別のデスクトップにあって返事もないウインドウに、続けて聞かない
    private func rest(_ window: inout Tracked) {
        if !window.isListed { window.asksAgainAt = sources.clock() + 2 }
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
            case .gone: return .gone
            case .busy, .skipped: return .unknown(.noAnswer)
            }
        case .document:
            switch sources.tree.document(element) {
            case .value(let url):
                tracked[element]?.noAddressSince = nil
                guard isSame(url) else { return .changed }
            case .gone: return .gone
            case .busy: return .unknown(.noAnswer)
            case .missing:
                // 少しの間だけなくなることがある。続くなら、ページの URL で確かめる
                let since = window.noAddressSince ?? sources.clock()
                tracked[element]?.noAddressSince = since
                guard sources.clock() - since >= 5 else { return .unknown(.noAddress) }
                if let other = checkPage(window, isSame) { return other }
            }
            // ページの要素は、裏のタブに移っても、別のページに移っても読める
            guard let root = window.root else { break }
            switch sources.tree.read(root) {
            case .node(let node, _):
                guard node.url != nil else { return .unknown(.noAddress) }
                guard isSame(node.url) else { return .changed }
            case .gone: return .changed
            case .busy, .skipped: return .unknown(.noAnswer)
            }
        case .webArea: if let other = checkPage(window, isSame) { return other }
        }
        guard place.needsControls else { return .meeting }
        // 返事がないボタンがあっても、ほかのボタンでそろえば会議だと言える
        var hangsUp = false, mutes = false, isSilent = false
        for control in window.controls.filter({ !window.silentControls.contains($0) }) + window.controls.intersection(window.silentControls) {
            switch sources.tree.read(control) {
            case .busy, .skipped:
                isSilent = true
                tracked[element]?.silentControls.insert(control)
            case .gone: tracked[element]?.controls.remove(control)
            case .node(let node, _):
                tracked[element]?.silentControls.remove(control)
                let found = MeetingWindowRules.callControl(node)
                if !found.hangsUp, !found.mutes { tracked[element]?.controls.remove(control) }
                (hangsUp, mutes) = (hangsUp || found.hangsUp, mutes || found.mutes)
                if hangsUp, mutes { return .meeting }
            }
        }
        return isSilent ? .unknown(.noAnswer) : .waiting
    }

    /// 前にボタンがあった所だけを見て、また現れたボタンを探す。大きい木を読み直すのを待たない
    private func findControls(_ element: ProbeElement, until end: TimeInterval) {
        guard let window = tracked[element] else { return }
        let buttons = window.spots.flatMap { spot -> [ProbeElement] in
            guard sources.clock() < end, case .node(_, let children) = sources.tree.read(spot) else { return [] }
            return children
        }
        for button in buttons.prefix(50) where sources.clock() < end {
            guard case .node(let node, _) = sources.tree.read(button) else { continue }
            let found = MeetingWindowRules.callControl(node)
            if found.hangsUp || found.mutes { tracked[element]?.controls.insert(button) }
        }
    }

    /// ウインドウの中のいちばん外側のページが、会議のページか。そうなら nil
    private func checkPage(_ window: Tracked, _ isSame: (String?) -> Bool) -> Check? {
        switch sources.tree.read(window.window) {
        case .node: break
        case .gone: return .gone
        case .busy, .skipped: return .unknown(.noAnswer)
        }
        var search = ProbePageSearch(window.window)
        let end = sources.clock() + Self.readTime
        switch search.step(hasTime: { sources.clock() < end }, read: sources.tree.read) {
        case .found(let page, let node, _):
            guard node.url != nil else { return .unknown(.noAddress) }
            return isSame(node.url) && (window.root == nil || page == window.root) ? nil : .changed
        case .none: return .unknown(.noAddress)
        case .more: return .unknown(.noAnswer)
        }
    }

    /// 会議か、URL で会議の候補だと分かったウインドウの様子を、変わったときだけ書く
    private func note(_ element: ProbeElement, _ state: ProbeEvent.Status.State, _ reason: ProbeEvent.Reason? = nil) {
        guard let window = tracked[element], window.status != nil || window.logged?.kind != nil else { return }
        let status = ProbeEvent.Status(state: state, reason: reason, isListed: window.isListed)
        guard status != window.status else { return }
        tracked[element]?.status = status
        var event = ProbeEvent(.status, at: now(), window: window.number)
        event.status = status
        log.value?.append([event])
    }

    /// なくなったウインドウを忘れる
    private func forget(_ element: ProbeElement) {
        guard let window = tracked.removeValue(forKey: element), window.status != nil else { return }
        log.value?.append([ProbeEvent(.closed, at: now(), window: window.number)])
    }

    /// 会議としての記録を区切る。次に会議だと分かったら、木を初めから読み直す
    private func close(_ element: ProbeElement, _ reason: ProbeEvent.Reason) {
        guard let window = tracked[element] else { return }
        tracked[element]?.setRoot(window.root, sources.limits)
        guard window.isOpen else { return }
        tracked[element]?.isOpen = false
        if reason == .notMeeting { tracked[element]?.leaves += 1 }
        var event = ProbeEvent(.closed, at: now(), window: window.number)
        event.reason = reason
        log.value?.append([event])
    }

    /// 会議だと確かめられなかったウインドウを、結果に合わせて片付ける
    private func leave(_ element: ProbeElement, _ check: Check) {
        switch check {
        case .meeting: break
        case .gone: forget(element)
        case .unknown(let reason):
            if tracked[element] != nil { rest(&tracked[element]!) }
            note(element, .unknown, reason)
        case .waiting:
            // 開いていなければ、ボタンを探している途中の木を、続きから読む。中身が出ていないだけかは、読んでから決める
            guard tracked[element]?.isOpen == true else { break }
            close(element, .notMeeting)
            note(element, .away)
        case .changed:
            reset(element)
            note(element, .away)
        }
    }

    /// 会議でなくなったウインドウを、見分けるところからやり直す
    private func reset(_ element: ProbeElement) {
        close(element, .notMeeting)
        tracked[element]?.place = nil
        tracked[element]?.leaves += 1
        tracked[element]?.controls = []
        tracked[element]?.spots = []
        tracked[element]?.scrolls = []
        tracked[element]?.setRoot(nil, sources.limits)
        searchedAt = -.infinity
    }

    /// 確かめる → 読む → 確かめる → 書く。読むのに使った時間を返す
    private func read(_ element: ProbeElement, for limit: TimeInterval) -> TimeInterval {
        logCandidate(element)
        var before = check(element)
        if case .unknown(let reason) = before, let window = tracked[element], window.isOpen { log.value?.append([skipped(.tree, reason, at: now(), window: window.number)]) }
        leave(element, before)
        let start = sources.clock(), end = start + limit, time = now()
        if before == .waiting, tracked[element]?.spots.isEmpty == false {
            findControls(element, until: end)
            before = check(element)
            leave(element, before)
        }
        guard before == .meeting || before == .waiting else { return 0 }
        guard var window = tracked[element], let place = window.place else { return 0 }
        // 会議だと分かる前にボタンを探して読んだ分は書いていないので、初めから読み直す
        if before == .meeting, !window.isOpen { window.setRoot(window.root, sources.limits) }
        var events: [ProbeEvent] = [], origin = CGPoint.zero, info: ProbeEvent.Window?
        if before == .meeting {
            // 読めなければ、位置もずれるので、この回は読まない
            guard case .node(let node, _) = sources.tree.read(element) else {
                leave(element, .unknown(.noAnswer))
                return sources.clock() - start
            }
            let frame = node.frame?.cgRect ?? .zero
            origin = frame.origin
            info = ProbeEvent.Window(bundleID: window.process.bundleID, kind: place.kind, reason: place.reason, title: node.title, subrole: node.subrole,
                                     width: Int(frame.width), height: Int(frame.height))
        }
        var hasContent: Bool?
        if window.root == nil {
            var search = window.search ?? ProbePageSearch(element)
            let result = search.step(hasTime: { sources.clock() < end && !isStopped.value }, read: sources.tree.read) { $0.url.flatMap(MeetingWindowRules.meetingPage) == place.page }
            window.search = nil
            switch result {
            case .found(let page, _, let scrolls):
                window.setRoot(page, sources.limits)
                window.scrolls = scrolls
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
            window.spots.formUnion(window.controls.compactMap(reader.parent))
            // 木から外れたボタンは、要素が残っていても数えない
            if reader.isWhole { (window.controls, window.spots) = (window.controls.filter(reader.contains), window.spots.filter(reader.contains)) }
            hasContent = reader.hasContent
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
            if let reason = after.reason {
                log.value?.append([skipped(.discardedTree, reason, at: time, window: window.number)])
                close(element, reason)
                leave(element, after)
                return spent
            }
            tracked[element]?.isOpen = true
            if var info, info != window.logged {
                // 題名を読んだときだけ、ほかのタブだったかもしれない。同じ題名でなければ、題名は次の回に書く
                if case .node(let node, _) = sources.tree.read(element), node.title == info.title {} else { info.title = nil }
                tracked[element]?.logged = info
                var event = ProbeEvent(.window, at: time, window: window.number)
                event.window = info
                events.insert(event, at: 0)
            }
            log.value?.append(events)
            note(element, hasContent == true ? .read : .empty)
        } else if let hasContent {
            // 通話のボタンがない。中身が出ていれば、会議の画面ではない
            note(element, hasContent ? .away : .empty)
        }
        if let hasContent, place.kind != MeetingWindowKind(service: .zoom, form: .app) { ask(window.process, hasContent) }
        return spent
    }

    /// URL で会議の候補だと分かったウインドウは、中身が読めなくても残す。題名は、会議だと確かめるまで書かない
    private func logCandidate(_ element: ProbeElement) {
        guard let window = tracked[element], let place = window.place, place.page != nil, window.logged?.kind != place.kind else { return }
        let info = ProbeEvent.Window(bundleID: window.process.bundleID, kind: place.kind, reason: place.reason, width: 0, height: 0)
        tracked[element]?.logged = info
        var event = ProbeEvent(.window, at: now(), window: window.number)
        event.window = info
        log.value?.append([event])
    }

    /// 会議のページの中身が空なら、出してもらう。どの頼み方で読めたかを残す
    private func ask(_ process: ProbeProcess, _ hasContent: Bool) {
        if access[process] == nil {
            var first: [String: Bool] = [:]
            for (_, attribute) in ProbeAccess.steps { if case .value(let isOn) = sources.tree.flag(process.pid, attribute) { first[attribute] = isOn } }
            access[process] = ProbeAccess(first: first)
        }
        let result = access[process]?.observe(hasContent: hasContent, at: sources.clock()) { attribute, wasOnAtFirst in
            switch sources.tree.flag(process.pid, attribute) {
            case .value(true): return .alreadyOn
            case .busy: return .noAnswer
            case .missing, .gone:
                log.value?.append([skipped(.tree, .settingUnreadable, at: now())])
                return .unavailable
            case .value(false): break
            }
            guard wasOnAtFirst || sources.settings.remember(process, attribute) else {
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
        let meetings = await onQueue { [self] in tracked.values.filter { $0.isOpen && $0.asksAgainAt <= sources.clock() }.sorted { $0.number < $1.number }.map { (window: $0.window, number: $0.number) } }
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

    /// 今撮るなら、どこを残すか。ブラウザのタブの名前や、並べた別のページを入れないように、会議のページの範囲だけにする。決められなければ nil
    private func shot(_ element: ProbeElement) -> Shot? {
        guard let window = tracked[element], let place = window.place else { return nil }
        var shot = Shot(number: window.number, leaves: window.leaves)
        let page: ProbeElement, scrolls: [ProbeElement]
        if place.page != nil {
            guard let root = window.root else { return nil }
            (page, scrolls) = (root, window.scrolls)
        } else {
            // アプリ版は、ページがなければウインドウ全体を残す
            guard place.kind.service == .teams, let found = window.reader?.page else { return shot }
            (page, scrolls) = found
        }
        for part in [element, page] + scrolls {
            guard case .node(let node, _) = sources.tree.read(part), let frame = node.frame else { return nil }
            shot.frame = shot.frame ?? frame
            shot.area = ProbeRect(frame.cgRect.intersection(shot.area?.cgRect ?? frame.cgRect))
            guard let area = shot.area, area.width > 0, area.height > 0 else { return nil }
        }
        return shot
    }

    /// area は、ウインドウの中の位置（ポイント）。端の画素は、少しでも外にかかれば入れない
    static func crop(_ image: CGImage, _ area: ProbeRect, of size: CGSize) -> CGImage? {
        let x = CGFloat(image.width) / size.width, y = CGFloat(image.height) / size.height, rect = area.cgRect
        let left = (rect.minX * x).rounded(.up), top = (rect.minY * y).rounded(.up)
        let width = (rect.maxX * x).rounded(.down) - left, height = (rect.maxY * y).rounded(.down) - top
        return width > 0 && height > 0 ? image.cropping(to: CGRect(x: left, y: top, width: width, height: height)) : nil
    }

    /// 確かめる → 撮る → 確かめる → 切り抜く → 書く
    private func capture(_ window: ProbeElement, _ number: Int, _ listed: [ProbeCameraWindow], _ log: ProbeLog) async {
        // 確かめるのを最後にして、確かめてから撮るまでを短くする
        let (shot, id, before) = await onQueue { [self] in (self.shot(window), sources.tree.windowID(window), check(window)) }
        let time = now(), start = sources.clock()
        if let reason = before.reason { return log.append([skipped(.image, reason, at: time, window: number)]) }
        guard let id else { return log.append([skipped(.image, .noWindowNumber, at: time, window: number)]) }
        guard let found = listed.first(where: { $0.id == id }) else { return log.append([skipped(.image, .notListed, at: time, window: number)]) }
        guard let shot else { return log.append([skipped(.image, .noArea, at: time, window: number)]) }
        // 一覧を作った後に大きさが変わったウインドウは、倍率が分からない
        if let frame = shot.frame, abs(CGFloat(frame.width) - found.size.width) > 1 || abs(CGFloat(frame.height) - found.size.height) > 1 {
            return log.append([skipped(.image, .moved, at: time, window: number)])
        }
        waiting.value = (start, .captureStuck)
        do {
            var image = try await sources.camera.capture(id)
            let ms = (sources.clock() - start) * 1000
            let (after, last) = await onQueue { [self] in (check(window), self.shot(window)) }
            // 録音が止まった後に届いた画像は残さない
            guard !isStopped.value else { return }
            if let reason = after.reason { return log.append([skipped(.discardedImage, reason, at: time, window: number)]) }
            guard last == shot else {
                let reason: ProbeEvent.Reason = last == nil ? .noArea : (last?.number, last?.leaves) == (shot.number, shot.leaves) ? .moved : .notMeeting
                return log.append([skipped(.discardedImage, reason, at: time, window: number)])
            }
            var event = ProbeEvent(.image, at: time, window: number)
            (event.width, event.height) = (Int(found.size.width), Int(found.size.height))
            if let frame = shot.frame, let area = shot.area?.moved(from: frame.cgRect.origin) {
                guard let cropped = Self.crop(image, area, of: found.size) else { return log.append([skipped(.discardedImage, .noArea, at: time, window: number)]) }
                image = cropped
                (event.area, event.width, event.height) = (area, area.width, area.height)
            }
            images += 1
            event.file = String(format: "%05d-w%d.heic", images, number)
            guard log.write(image, name: event.file ?? "") else { return log.append([skipped(.image, .encodeFailed, at: time, window: number)]) }
            (event.ms, event.isOnScreen) = (ms, found.isOnScreen)
            log.append([event])
        } catch {
            var event = skipped(.image, .captureFailed, at: time, window: number, code: (error as NSError).code)
            event.isOnScreen = found.isOnScreen
            log.append([event])
        }
    }
}
