import CoreAudio
import Foundation

/// どのアプリがマイクと音の出力を使っているかを見張るもの。テストで差し替える
protocol AudioUseMonitoring: AnyObject, Sendable {
    func start()
    func stop()
    /// 今の状態を一覧から読み直して渡す。すぐ戻り、done は専用のキューから呼ばれる。
    /// 読めないプロセスが 1 つでもあれば、少し待って読み直し、それでも読めなければ nil
    func check(_ done: @escaping @Sendable ([AppAudioUse]?) -> Void)
}

/// Core Audio に、アプリがマイクと音の出力を使っているかを聞き続ける。録音はせず、許可も要らない。
/// Core Audio の呼び出しは返るまでに時間がかかることがあるので、すべて専用のキューで行う
final class AudioUseMonitor: AudioUseMonitoring, @unchecked Sendable {
    /// 知らせが届かなかったときのための、読み直しの間隔。
    /// macOS 27 では、IsRunningInput・IsRunningOutput は値が変わっても知らせが来ない。代わりに IsRunning と Devices の知らせを使う。
    /// それも届かないプロセスがあった（システムの音声認識）ので、読み直しもやめられない
    static let interval: TimeInterval = 5
    /// プロセスの一覧は、増減の知らせが来たときに読む。知らせが届かなかったときのために、読み直しの何回かに 1 回だけ、一覧も読む
    private static let listEvery = 12

    /// 見張っているプロセス。object も pid も使い回されるので、始まった時刻も合わせて見分ける
    struct Process: Hashable {
        var object: AudioObjectID
        var pid: pid_t
        var started: UInt64
    }

    /// Core Audio とプロセスの読み方。読めなければ nil。テストで差し替える
    struct Source: Sendable {
        var list: @Sendable () -> [AudioObjectID]? = { AudioProcess.list() }
        var pid: @Sendable (AudioObjectID) -> pid_t? = { AudioProcess.pid($0) }
        var started: @Sendable (pid_t) -> UInt64? = { AudioAppResolver.started($0) }
        var path: @Sendable (pid_t) -> String = { AudioAppResolver.path($0) }
        var bundleID: @Sendable (AudioObjectID) -> String = { AudioProcess.bundleID($0) }
        var use: @Sendable (AudioObjectID) -> (input: Bool, output: Bool)? = { AudioProcess.use($0) }
    }

    /// check で読めなかったときに、次に読み直すまでの時間（秒）。プロセスが作られたり消えたりしている間は、一瞬だけ読めないことがある。
    /// 待つ間も録音は続くが、知らせは「0 秒後」のまま変わらないので、合わせて 2 秒までにする
    static let retries: [TimeInterval] = [0.1, 0.3, 0.6, 1]

    private struct Watched {
        var path: String
        var bundleID: String
        var app: MeetingApp?
        /// 最後に読めた値
        var use = (input: false, output: false)
    }

    private let queue = DispatchQueue(label: "Koebumi.AudioUseMonitor", qos: .utility)
    private let resolver: AudioAppResolver
    private let source: Source
    private let retries: [TimeInterval]
    private let onChange: @Sendable ([AppAudioUse]) -> Void
    private let isStopped = Locked(false)
    // ここから下は queue でだけ使う
    private var watched: [Process: Watched] = [:]
    /// 見張らないと決めたプロセス
    private var skipped: Set<Process> = []
    private var listener: AudioProcess.Listener?
    private var timer: DispatchSourceTimer?
    private var isReading = false
    private var needsList = true
    private var reads = 0
    private var last: [AppAudioUse]?

    /// onChange は、専用のキューから、使い方が変わったときだけ呼ぶ
    init(resolver: AudioAppResolver = .live, source: Source = Source(), retries: [TimeInterval] = AudioUseMonitor.retries, onChange: @escaping @Sendable ([AppAudioUse]) -> Void) {
        self.resolver = resolver
        self.source = source
        self.retries = retries
        self.onChange = onChange
    }

    func start() {
        queue.async { [self] in
            guard !isStopped.value, listener == nil else { return }
            let listener = AudioProcess.Listener { [weak self] selector in
                self?.queue.async {
                    guard let self else { return }
                    if selector == kAudioHardwarePropertyProcessObjectList { self.needsList = true }
                    self.readSoon()
                }
            }
            self.listener = listener
            listener.add(AudioObjectID(kAudioObjectSystemObject), [AudioProcess.listChange])
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + Self.interval, repeating: Self.interval, leeway: .seconds(1))
            timer.setEventHandler { [weak self] in
                guard let self else { return }
                reads += 1
                if reads % Self.listEvery == 0 { needsList = true }
                read()
            }
            timer.resume()
            self.timer = timer
            read()
        }
    }

    /// すぐ戻る。戻った後に onChange が 1 度だけ呼ばれることがある
    func stop() {
        isStopped.value = true
        queue.async { [self] in
            timer?.cancel()
            timer = nil
            guard let listener else { return }
            listener.remove(AudioObjectID(kAudioObjectSystemObject), [AudioProcess.listChange])
            for process in watched.keys { listener.remove(process.object, AudioProcess.useChanges) }
            watched = [:]
            self.listener = nil
        }
    }

    /// 1 つの変化で知らせがいくつも届くので、まとめて読む
    private func readSoon() {
        guard !isReading, !isStopped.value else { return }
        isReading = true
        queue.asyncAfter(deadline: .now() + 0.05) { [weak self] in self?.read() }
    }

    private func read() {
        isReading = false
        guard !isStopped.value, let now = current() else { return }
        tell(now.uses)
    }

    /// テスト用。知らせを待たずに、ふだんの見張りと同じように読む
    func readNow(_ done: @escaping @Sendable () -> Void) {
        queue.async { [self] in
            read()
            done()
        }
    }

    private func tell(_ now: [AppAudioUse]) {
        guard now != last else { return }
        last = now
        onChange(now)
    }

    func check(_ done: @escaping @Sendable ([AppAudioUse]?) -> Void) {
        queue.async { [self] in check(retries[...], done) }
    }

    private func check(_ retries: ArraySlice<TimeInterval>, _ done: @escaping @Sendable ([AppAudioUse]?) -> Void) {
        guard !isStopped.value else { return done(nil) }
        needsList = true
        if let now = current(), now.isComplete {
            // 返事が捨てられても、変わったことは伝わるようにする
            tell(now.uses)
            return done(now.uses)
        }
        guard let wait = retries.first else { return done(nil) }
        queue.asyncAfter(deadline: .now() + wait) { [self] in check(retries.dropFirst(), done) }
    }

    /// 今の使い方。プロセスの一覧が読めなければ nil。isComplete は、一覧にあるプロセスをすべて読めて、前の値で補っていないか
    private func current() -> (uses: [AppAudioUse], isComplete: Bool)? {
        if needsList {
            guard updateProcesses() else { return nil }
        }
        var uses: [String: AppAudioUse] = [:]
        for (key, process) in watched {
            var use = process.use
            if let new = source.use(key.object) {
                use = new
                watched[key]?.use = new
            } else {
                // 読めなかっただけでは、使い終わったことにしない。もうないプロセスなら、次に一覧を読んだときに外れる
                needsList = true
            }
            guard use.input || use.output else { continue }
            // 名前を調べるのは、音を使ったプロセスだけにする
            let app = process.app ?? resolver.app(pid: key.pid, path: process.path, bundleID: process.bundleID)
            watched[key]?.app = app
            // 1 つのアプリが、いくつものプロセスで音を使うことがある
            var sum = uses[app.id] ?? AppAudioUse(app: app)
            sum.input = sum.input || use.input
            sum.output = sum.output || use.output
            uses[app.id] = sum
        }
        // 読めないものがあると、次に一覧から読み直すことになっている
        return (uses.values.sorted { $0.app.id < $1.app.id }, !needsList)
    }

    /// 一覧が読めなければ false。前の一覧のままにして、次にまた読む
    private func updateProcesses() -> Bool {
        guard let objects = source.list() else { return false }
        needsList = false
        let known = Dictionary(grouping: Array(watched.keys) + skipped, by: \.object)
        var processes: Set<Process> = []
        for object in objects {
            let old = known[object]?.first
            guard let pid = source.pid(object) else {
                // 一覧にはあるので、前に見分けたプロセスのままとみなす
                if let old { processes.insert(old) }
                needsList = true
                continue
            }
            if let started = source.started(pid) {
                processes.insert(Process(object: object, pid: pid, started: started))
            } else {
                processes.insert(old.flatMap { $0.pid == pid ? $0 : nil } ?? Process(object: object, pid: pid, started: 0))
            }
        }
        for gone in watched.keys where !processes.contains(gone) {
            listener?.remove(gone.object, AudioProcess.useChanges)
            watched[gone] = nil
        }
        skipped.formIntersection(processes)
        for process in processes where watched[process] == nil && !skipped.contains(process) {
            let path = source.path(process.pid), bundleID = source.bundleID(process.object)
            guard AudioAppResolver.isWatched(pid: process.pid, path: path, bundleID: bundleID) else {
                // 場所が読めないと、アプリかどうかも分からない。見張らないと決めずに、次にまた調べる
                if path.isEmpty, process.pid != getpid() { needsList = true } else { skipped.insert(process) }
                continue
            }
            watched[process] = Watched(path: path, bundleID: bundleID)
            listener?.add(process.object, AudioProcess.useChanges)
        }
        return true
    }
}

extension AudioProcess {
    static let listChange = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyProcessObjectList, mScope: kAudioObjectPropertyScopeGlobal,
                                                       mElement: kAudioObjectPropertyElementMain)
    /// 音の使い方が変わったときに、知らせが届くもの。Devices は、入力と出力のそれぞれで使っている装置の一覧
    static let useChanges = [
        AudioObjectPropertyAddress(mSelector: kAudioProcessPropertyIsRunning, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain),
        AudioObjectPropertyAddress(mSelector: kAudioProcessPropertyDevices, mScope: kAudioObjectPropertyScopeInput, mElement: kAudioObjectPropertyElementMain),
        AudioObjectPropertyAddress(mSelector: kAudioProcessPropertyDevices, mScope: kAudioObjectPropertyScopeOutput, mElement: kAudioObjectPropertyElementMain),
    ]

    /// Core Audio の変化の知らせ。ブロックで登録する方は、Swift から渡すたびに別のブロックになり、外したつもりでも届き続ける
    /// （外す関数は成功を返す）。C の関数で登録すると、確かに外せる
    final class Listener: Sendable {
        /// 登録したときの番号 → 受け取るもの。外した後に遅れて届いても、もうないものを触らない
        private static let handlers = Locked<(last: Int, all: [Int: @Sendable (AudioObjectPropertySelector) -> Void])>((0, [:]))
        private static let callback: AudioObjectPropertyListenerProc = { _, count, addresses, number in
            let handler = handlers.withLock { $0.all[Int(bitPattern: number)] }
            for i in 0..<Int(count) { handler?(addresses[i].mSelector) }
            return noErr
        }

        private let number: Int

        /// handler は、Core Audio のスレッドから呼ばれる
        init(_ handler: @escaping @Sendable (AudioObjectPropertySelector) -> Void) {
            number = Self.handlers.withLock {
                $0.last += 1
                $0.all[$0.last] = handler
                return $0.last
            }
        }

        deinit { _ = Self.handlers.withLock { $0.all.removeValue(forKey: number) } }

        func add(_ object: AudioObjectID, _ addresses: [AudioObjectPropertyAddress]) {
            for var address in addresses { AudioObjectAddPropertyListener(object, &address, Self.callback, UnsafeMutableRawPointer(bitPattern: number)) }
        }

        func remove(_ object: AudioObjectID, _ addresses: [AudioObjectPropertyAddress]) {
            for var address in addresses { AudioObjectRemovePropertyListener(object, &address, Self.callback, UnsafeMutableRawPointer(bitPattern: number)) }
        }
    }
}
