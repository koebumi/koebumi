import AVFoundation
import AudioToolbox
import CoreAudio

// この Mac で鳴っている音を録る（Core Audio の tap）。会議にボットは入れない。
// システム音声の録音の許可を調べる公開の API はない。許可がないと、失敗ではなく無音が届く

private func address(_ selector: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
}

private let system = AudioObjectID(kAudioObjectSystemObject)

private func read<T>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, _ initial: T, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> T? {
    var address = address(selector, scope), value = initial, size = UInt32(MemoryLayout<T>.size)
    let status = withUnsafeMutablePointer(to: &value) { AudioObjectGetPropertyData(object, &address, 0, nil, &size, $0) }
    return status == noErr ? value : nil
}

struct SystemAudioError: LocalizedError {
    var step: String
    var status: OSStatus
    var errorDescription: String? { t("この Mac の音を録れません（\(step) \(status)）", "Could not record this Mac’s audio (\(step) \(status))") }
}

private func check(_ status: OSStatus, _ step: String) throws {
    if status != noErr { throw SystemAudioError(step: step, status: status) }
}

/// Core Audio が知っているプロセス
enum AudioProcess {
    static func all() -> [AudioObjectID] { list() ?? [] }

    /// 読めなければ nil
    static func list() -> [AudioObjectID]? { objects(system, kAudioHardwarePropertyProcessObjectList) }

    /// 読めないか、空なら nil
    private static func objects(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> [AudioObjectID]? {
        var address = address(selector, scope), size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(object, &address, 0, nil, &size) == noErr, size > 0 else { return nil }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &ids) == noErr else { return nil }
        return Array(ids.prefix(Int(size) / MemoryLayout<AudioObjectID>.size))
    }

    static func pid(_ object: AudioObjectID) -> pid_t? { read(object, kAudioProcessPropertyPID, pid_t(-1)).flatMap { $0 > 0 ? $0 : nil } }
    static func isPlaying(_ object: AudioObjectID) -> Bool { read(object, kAudioProcessPropertyIsRunningOutput, UInt32(0)) == 1 }
    /// 入力と出力を使っているか。読めなければ nil。
    /// ほとんどのプロセスは何も動かしていない。1 つ聞くのに 0.1 ミリ秒ほどかかるので、動いているものだけ詳しく聞く
    static func use(_ object: AudioObjectID) -> (input: Bool, output: Bool)? {
        guard let isRunning = read(object, kAudioProcessPropertyIsRunning, UInt32(0)) else { return nil }
        guard isRunning == 1 else { return (false, false) }
        guard let input = read(object, kAudioProcessPropertyIsRunningInput, UInt32(0)), let output = read(object, kAudioProcessPropertyIsRunningOutput, UInt32(0)) else { return nil }
        return (input == 1, output == 1)
    }
    /// アプリでないプロセスでは空
    static func bundleID(_ object: AudioObjectID) -> String {
        read(object, kAudioProcessPropertyBundleID, nil as Unmanaged<CFString>?)??.takeRetainedValue() as String? ?? ""
    }

    static func objects(pids: Set<pid_t>) -> [AudioObjectID] { all().filter { pid($0).map(pids.contains) ?? false } }

    /// Koebumi 自身。まだ音を使っていなければ空
    static func own() -> [AudioObjectID] { objects(pids: [getpid()]) }

    /// Koebumi のほかに、音の出力を動かしているアプリがあるか。鳴らしているのが無音でも true になる
    static func isAnyOtherPlaying() -> Bool { all().contains(where: isOtherPlaying) }
    private static func isOtherPlaying(_ object: AudioObjectID) -> Bool { isPlaying(object) && pid(object) != getpid() }

    /// Koebumi のほかのアプリが音を出している装置と、出しているアプリがあるか。会議アプリは、既定と違う装置を選べる。
    /// どのアプリも出していないか、アプリの装置を読めなければ、既定の出力装置 output を入れる
    static func outlets(output: AudioObjectID?) -> (outlets: [AudioOutlet], isPlaying: Bool) {
        let players = all().filter(isOtherPlaying)
        let used = players.map { objects($0, kAudioProcessPropertyDevices, kAudioObjectPropertyScopeOutput) }
        var devices = Set(used.flatMap { $0 ?? [] })
        if let output, used.isEmpty || used.contains(nil) { devices.insert(output) }
        return (devices.sorted().map(outlet), !players.isEmpty)
    }

    private static func outlet(_ device: AudioObjectID) -> AudioOutlet {
        let scope = kAudioObjectPropertyScopeOutput
        func value(_ selector: AudioObjectPropertySelector) -> UInt32? { read(device, selector, UInt32(0), scope) }
        var latency: TimeInterval?
        if let rate = read(device, kAudioDevicePropertyNominalSampleRate, 0.0), rate > 0, let base = value(kAudioDevicePropertyLatency) {
            let streams = objects(device, kAudioDevicePropertyStreams, scope) ?? []
            let slowest = streams.compactMap { read($0, kAudioStreamPropertyLatency, UInt32(0)) }.max() ?? 0
            latency = [base, value(kAudioDevicePropertySafetyOffset) ?? 0, value(kAudioDevicePropertyBufferFrameSize) ?? 0, slowest].reduce(0) { $0 + Double($1) } / rate
        }
        let uid = read(device, kAudioDevicePropertyDeviceUID, nil as Unmanaged<CFString>?)??.takeRetainedValue() as String?
        return AudioOutlet(device: device, transport: read(device, kAudioDevicePropertyTransportType, UInt32(0)), source: value(kAudioDevicePropertyDataSource),
                           isHeadphoneDevice: uid == "BuiltInHeadphoneOutputDevice", latency: latency,
                           volume: read(device, kAudioHardwareServiceDeviceProperty_VirtualMainVolume, Float(0), scope), isMuted: value(kAudioDevicePropertyMute) == 1)
    }
}

/// 録り方を変えるかを決める。Core Audio を呼ばないので、テストで確かめられる
struct TapPlan {
    /// 録音の前提。変わったら、録り直すか、対象のプロセスを変える
    struct Source: Equatable {
        /// 録るプロセスか、除くプロセス
        var processes: [AudioObjectID]
        /// 既定の出力装置
        var output: AudioObjectID?
        /// tap のサンプルレート。古い値のまま変換すると、音の高さと速さが狂う
        var sampleRate: Double?
    }
    enum Action: Equatable { case none, retarget, reopen }

    /// 録れているときの前提。開くのに失敗したら nil のままにして、次の見直しでやり直す
    private(set) var opened: Source?

    func action(for now: Source) -> Action {
        guard let opened, opened.output == now.output, opened.sampleRate == now.sampleRate else { return .reopen }
        return opened.processes == now.processes ? .none : .retarget
    }

    /// 開いた前提は、開く前に読んだもの。開いた後に読むと、開く間に変わったことを見落とす
    mutating func succeeded(_ source: Source) { opened = source }
    mutating func closed() {
        opened = nil
        playingSince = nil
    }

    /// ほかのアプリが音を出しているのに、無音さえこれだけ届かなければ、開き直す（秒）。マイクと同じ長さ
    static let stall: TimeInterval = 5
    /// ほかのアプリの出力が動き始めた時刻
    private var playingSince: TimeInterval?

    /// 1 秒ごとに呼ぶ。アプリが音を止めると、無音も届かなくなることがあるので、鳴らしている間だけを数える。
    /// 相手が黙っているだけなら無音が届くので、開き直さない
    mutating func isStalled(arrived: TimeInterval, isPlaying: Bool, now: TimeInterval) -> Bool {
        guard opened != nil, isPlaying else {
            playingSince = nil
            return false
        }
        let since = playingSince ?? now
        playingSince = since
        return now - max(since, arrived) >= Self.stall
    }
}

/// この Mac で鳴っている音を混ぜて録り、16 kHz モノラルで渡す。出力装置やサンプルレートが変わったら、録り直す
final class SystemAudioTap: @unchecked Sendable {
    enum Target {
        /// Koebumi 自身を除くすべて
        case everythingElse
        /// 指定したプロセスだけを、スピーカーには出さずに録る。録れることを、音を鳴らさずに確かめるためだけに使う
        case silenced(() -> [AudioObjectID])
    }

    /// 録音用のキューから呼ばれる。2 つ目は、最初のサンプルが鳴った時刻（mach_absolute_time）。分からなければ nil
    var onSamples: (([Float], UInt64?) -> Void)?
    /// 音の出口が替わったか、鳴る音が大きくなったか、録り直す。渡すのは、イヤホンかもしれない出口だけで鳴っているか。start の前に入れる
    var onChange: ((Bool) -> Void)?

    /// ヘッドセットをつなぐと、出力装置と音の形式が変わる。Koebumi 自身は、音を使い始めたときに一覧に現れる
    private static let changes = [address(kAudioHardwarePropertyDefaultOutputDevice), AudioProcess.listChange]

    private let target: Target
    private let queue = DispatchQueue(label: "Koebumi.SystemAudioTap", qos: .userInteractive)
    private let control = DispatchQueue(label: "Koebumi.SystemAudioTap.control")
    // ここから下は control でだけ使う
    private var plan = TapPlan()
    private var outlets: [AudioOutlet] = []
    private var lastError: String?
    private var description: CATapDescription?
    private var tap = AudioObjectID(kAudioObjectUnknown)
    private var device = AudioObjectID(kAudioObjectUnknown)
    private var ioProc: AudioDeviceIOProcID?
    private var listener: AudioProcess.Listener?
    private var poll: DispatchSourceTimer?
    /// 止めると決めた。control が空く前から見える
    private let isStopped = Locked(false)
    /// 音声（無音を含む）が最後に届いた時刻
    private let lastArrival = Locked<TimeInterval>(0)

    init(_ target: Target = .everythingElse) { self.target = target }

    /// 裏で録り始めて、すぐ戻る。録れなければ 1 秒ごとにやり直す。
    /// 初めてのときは、録音の許可に答えるまで Core Audio から戻らないので、その間は onSamples が呼ばれない
    func start() {
        control.async { [self] in
            guard !isStopped.value else { return }
            let listener = AudioProcess.Listener { [weak self] _ in self?.control.async { self?.refresh() } }
            self.listener = listener
            listener.add(system, Self.changes)
            // 通知が届かなくても追いつけるように、ときどき見直す
            let timer = DispatchSource.makeTimerSource(queue: control)
            timer.schedule(deadline: .now() + 1, repeating: 1)
            timer.setEventHandler { [weak self] in self?.refresh() }
            timer.resume()
            poll = timer
            refresh()
        }
    }

    /// 許可を待っている間は control が空かない。片付けは空いたときに行い、limit 秒より長くは待たない
    func stop(waiting limit: TimeInterval = 2) {
        control.finish(within: limit) { [self] in
            poll?.cancel()
            poll = nil
            listener?.remove(system, Self.changes)
            listener = nil
            close()
            // もう届いている音声を渡し終えてから、止めたことにする（語尾を落とさない）
            queue.sync {}
        }
        isStopped.value = true
    }

    private var processes: [AudioObjectID] {
        switch target {
        case .everythingElse: return AudioProcess.own().sorted()
        case .silenced(let list): return list().sorted()
        }
    }

    private func source(_ processes: [AudioObjectID]) -> TapPlan.Source {
        TapPlan.Source(processes: processes, output: read(system, kAudioHardwarePropertyDefaultOutputDevice, AudioObjectID(kAudioObjectUnknown)),
                       sampleRate: tap == kAudioObjectUnknown ? nil : read(tap, kAudioTapPropertyFormat, AudioStreamBasicDescription())?.mSampleRate)
    }

    private func refresh() {
        guard !isStopped.value, poll != nil else { return }
        let now = processes
        // 録る相手がまだいない
        if case .silenced = target, now.isEmpty { return }
        let source = source(now), (outlets, isPlaying) = AudioProcess.outlets(output: source.output), hasChanged = AudioOutlet.hasChanged(from: self.outlets, to: outlets)
        // 音量は、上がったときに比べられるように、下がった値も覚える
        self.outlets = outlets
        if hasChanged { tell() }
        switch plan.action(for: source) {
        case .none:
            if plan.isStalled(arrived: lastArrival.value, isPlaying: isPlaying, now: ProcessInfo.processInfo.systemUptime) {
                NSLog("Koebumi: system audio stopped arriving; reopening")
                reopen(now)
            }
        case .retarget:
            if let description {
                // tap を張り直さずに、対象だけを変える（録音が途切れない）
                description.processes = now
                var changed = address(kAudioTapPropertyDescription)
                var value: Unmanaged<CATapDescription> = .passUnretained(description)
                if AudioObjectSetPropertyData(tap, &changed, 0, nil, UInt32(MemoryLayout<Unmanaged<CATapDescription>>.size), &value) == noErr {
                    return plan.succeeded(source)
                }
            }
            reopen(now)
        case .reopen:
            reopen(now)
        }
    }

    private func tell() { onChange?(!outlets.isEmpty && outlets.allSatisfy(\.mayBeEarphones)) }

    /// 失敗したら、1 秒ごとの見直しでやり直す
    private func reopen(_ now: [AudioObjectID]) {
        tell()
        close()
        var failure: String?
        do { try open(now) } catch { failure = error.localizedDescription }
        guard failure != lastError else { return }
        lastError = failure
        if let failure { NSLog("Koebumi: system audio capture failed: \(failure)") }
    }

    private func open(_ processes: [AudioObjectID]) throws {
        // 開くのには、許可を待って 1 分ほどかかることがある。その間の変化に次の見直しで気付けるように、先に読む
        let output = source(processes).output
        let description: CATapDescription
        switch target {
        case .everythingElse:
            description = CATapDescription(monoGlobalTapButExcludeProcesses: processes)
            // 会議の音を、利用者にも聞こえるままにする
            description.muteBehavior = .unmuted
        case .silenced:
            description = CATapDescription(monoMixdownOfProcesses: processes)
            description.muteBehavior = .muted
        }
        description.name = "Koebumi"
        description.isPrivate = true
        try check(AudioHardwareCreateProcessTap(description, &tap), "tap")
        self.description = description
        do {
            guard var stream = read(tap, kAudioTapPropertyFormat, AudioStreamBasicDescription()),
                  let format = AVAudioFormat(streamDescription: &stream) else { throw SystemAudioError(step: "format", status: 0) }
            // 出力の装置は入れず、tap だけの集約デバイスにする。装置を入れると、ヘッドセットのマイクの音まで混ざることがある
            let aggregate: [String: Any] = [
                kAudioAggregateDeviceNameKey: "Koebumi",
                kAudioAggregateDeviceUIDKey: UUID().uuidString,
                kAudioAggregateDeviceIsPrivateKey: true,
                kAudioAggregateDeviceTapAutoStartKey: false,
                kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: description.uuid.uuidString, kAudioSubTapDriftCompensationKey: true]],
            ]
            try check(AudioHardwareCreateAggregateDevice(aggregate as CFDictionary, &device), "aggregate")
            let resampler = Resampler16k()
            try check(AudioDeviceCreateIOProcIDWithBlock(&ioProc, device, queue) { [weak self] _, input, time, _, _ in
                guard let self, !isStopped.value else { return }
                lastArrival.value = ProcessInfo.processInfo.systemUptime
                guard let buffer = AVAudioPCMBuffer(pcmFormat: format, bufferListNoCopy: input, deallocator: nil),
                      buffer.frameLength > 0, let out = resampler.convert(buffer) else { return }
                let isValid = time.pointee.mFlags.contains(.hostTimeValid) && time.pointee.mHostTime > 0
                onSamples?(Resampler16k.samples(out), isValid ? time.pointee.mHostTime : nil)
            }, "io")
            // 初めてのときは、許可のダイアログに答えるまで戻らない。1 分ほどで時間切れ（0x10004003）になり、次の見直しでやり直す
            try check(AudioDeviceStart(device, ioProc), "start")
            // サンプルレートは、変換に使っているもの
            plan.succeeded(TapPlan.Source(processes: processes, output: output, sampleRate: stream.mSampleRate))
        } catch {
            close()
            throw error
        }
    }

    private func close() {
        plan.closed()
        if device != kAudioObjectUnknown {
            if let ioProc {
                AudioDeviceStop(device, ioProc)
                AudioDeviceDestroyIOProcID(device, ioProc)
            }
            AudioHardwareDestroyAggregateDevice(device)
        }
        if tap != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tap) }
        ioProc = nil
        description = nil
        device = AudioObjectID(kAudioObjectUnknown)
        tap = AudioObjectID(kAudioObjectUnknown)
    }
}
