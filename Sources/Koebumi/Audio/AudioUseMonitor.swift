import CoreAudio
import Foundation

/// どのアプリがマイクと音の出力を使っているかを見張るもの。テストで差し替える
protocol AudioUseMonitoring: AnyObject, Sendable {
    func start()
    func stop()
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

    private struct Watched {
        var process: Process
        var path: String
        var bundleID: String
        var app: MeetingApp?
    }

    private let queue = DispatchQueue(label: "Koebumi.AudioUseMonitor", qos: .utility)
    private let resolver: AudioAppResolver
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
    init(resolver: AudioAppResolver = .live, onChange: @escaping @Sendable ([AppAudioUse]) -> Void) {
        self.resolver = resolver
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
            listener.add(AudioObjectID(kAudioObjectSystemObject), [AudioProcess.list])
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
            listener.remove(AudioObjectID(kAudioObjectSystemObject), [AudioProcess.list])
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
        guard !isStopped.value, let listener else { return }
        if needsList {
            needsList = false
            updateProcesses(listener)
        }
        var uses: [String: AppAudioUse] = [:]
        // ほとんどのプロセスは何も動かしていない。1 つ聞くのに 0.1 ミリ秒ほどかかるので、動いているものだけ詳しく聞く
        for (key, process) in watched where AudioProcess.isRunning(key.object) {
            let input = AudioProcess.isCapturing(key.object), output = AudioProcess.isPlaying(key.object)
            guard input || output else { continue }
            // 名前を調べるのは、音を使ったプロセスだけにする
            let app = process.app ?? resolver.app(pid: key.pid, path: process.path, bundleID: process.bundleID)
            watched[key]?.app = app
            // 1 つのアプリが、いくつものプロセスで音を使うことがある
            var use = uses[app.id] ?? AppAudioUse(app: app)
            use.input = use.input || input
            use.output = use.output || output
            uses[app.id] = use
        }
        let now = uses.values.sorted { $0.app.id < $1.app.id }
        guard now != last else { return }
        last = now
        onChange(now)
    }

    private func updateProcesses(_ listener: AudioProcess.Listener) {
        let processes = Set(AudioProcess.all().compactMap { object in
            AudioProcess.pid(object).map { Process(object: object, pid: $0, started: AudioAppResolver.started($0)) }
        })
        for gone in watched.keys where !processes.contains(gone) {
            listener.remove(gone.object, AudioProcess.useChanges)
            watched[gone] = nil
        }
        skipped.formIntersection(processes)
        for process in processes where watched[process] == nil && !skipped.contains(process) {
            let path = AudioAppResolver.path(process.pid), bundleID = AudioProcess.bundleID(process.object)
            guard AudioAppResolver.isWatched(pid: process.pid, path: path, bundleID: bundleID) else {
                skipped.insert(process)
                continue
            }
            watched[process] = Watched(process: process, path: path, bundleID: bundleID)
            listener.add(process.object, AudioProcess.useChanges)
        }
    }
}

extension AudioProcess {
    static let list = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyProcessObjectList, mScope: kAudioObjectPropertyScopeGlobal,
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
