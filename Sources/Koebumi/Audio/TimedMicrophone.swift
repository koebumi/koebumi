import AVFoundation

extension DispatchQueue {
    /// body を行い、終わるまで limit 秒を限りに待つ。装置を閉じる処理が戻らなくても、呼んだ側は先へ進める。過ぎても body は裏で続く
    @discardableResult
    func finish(within limit: TimeInterval, _ body: @escaping () -> Void) -> Bool {
        let done = DispatchSemaphore(value: 0)
        async {
            body()
            done.signal()
        }
        return done.wait(timeout: .now() + limit) == .success
    }
}

/// 会議のマイク。AudioRecorder と同じ選び方のマイクで録り、録れた時刻を付けて渡す。音声はためない。
/// マイクが外れたり、既定のマイクが変わったりしたら、つなぎ直す
final class TimedMicrophone: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate, @unchecked Sendable {
    /// 録音用のキューから呼ばれる。2 つ目は、最初のサンプルが録れた時刻（mach_absolute_time）。分からなければ nil
    var onSamples: (([Float], UInt64?) -> Void)?

    /// マイクが替わったか、つなぎ直す。start の前に入れる
    var onChange: (() -> Void)?

    /// 届かなくなってから、つなぎ直すまでの長さ（秒）。Bluetooth のマイクは、つないでから音が届くまで 1〜2.5 秒かかる
    private static let stall: TimeInterval = 5

    private let queue = DispatchQueue(label: "Koebumi.TimedMicrophone", qos: .userInteractive)
    private let control = DispatchQueue(label: "Koebumi.TimedMicrophone.control")
    /// 設定で選んだマイク。nil なら自動検出
    private let selected = Locked<String?>(nil)
    /// 最後に音声が届いたか、つなぎ直した時刻
    private let lastArrival = Locked(ContinuousClock.now)
    /// 止めると決めた。閉じる処理が遅れて戻ってきても、もう音声を渡さず、つなぎ直さない
    private let isStopped = Locked(false)
    /// queue でだけ使う
    private var resampler = Resampler16k()
    /// 届く時刻の元になる時計を持つセッション。queue でだけ使う
    private var clockOwner: AVCaptureSession?
    // ここから下は control でだけ使う
    private var session: AVCaptureSession?
    private var current: String?
    private var poll: DispatchSourceTimer?

    var deviceUID: String? {
        get { selected.value }
        set { selected.value = newValue }
    }

    /// マイクを開くまで戻らないので、メインスレッドから呼ばない
    func start() throws {
        try control.sync {
            guard let device = Self.device(selected.value) else { throw RecorderError.noInput }
            try open(device)
            let timer = DispatchSource.makeTimerSource(queue: control)
            timer.schedule(deadline: .now() + 1, repeating: 1)
            timer.setEventHandler { [weak self] in self?.refresh() }
            timer.resume()
            poll = timer
        }
    }

    /// limit 秒より長くは待たない。録音ごとに作り直すので、遅れて閉じても次の録音には触れない
    func stop(waiting limit: TimeInterval = 2) {
        control.finish(within: limit) { [self] in
            poll?.cancel()
            poll = nil
            close()
        }
        isStopped.value = true
    }

    /// AudioRecorder と同じ選び方。選んだマイクが外れている間は、ほかのマイクで録る
    private static func device(_ selected: String?) -> AVCaptureDevice? {
        let uid = selected ?? AudioDevices.automaticInput()?.uid
        return uid.flatMap(AVCaptureDevice.init(uniqueID:)) ?? AVCaptureDevice.default(for: .audio)
    }

    /// 1 秒ごとに、使うマイクが変わったか、音声が止まっていないかを確かめる
    private func refresh() {
        guard poll != nil, !isStopped.value else { return }
        let device = Self.device(selected.value)
        let isStalled = session?.isRunning != true || .now - lastArrival.value > .seconds(Self.stall)
        guard device?.uniqueID != current || isStalled else { return }
        onChange?()
        close()
        guard let device else { return }
        do { try open(device) } catch { NSLog("Koebumi: could not reopen the microphone: \((error as NSError).code)") }
    }

    private func open(_ device: AVCaptureDevice) throws {
        let session = AVCaptureSession()
        let input: AVCaptureDeviceInput
        do { input = try AVCaptureDeviceInput(device: device) } catch { throw RecorderError.engine(error) }
        let output = AVCaptureAudioDataOutput()
        output.setSampleBufferDelegate(self, queue: queue)
        guard session.canAddInput(input), session.canAddOutput(output) else { throw RecorderError.noInput }
        session.addInput(input)
        session.addOutput(output)
        queue.sync {
            resampler = Resampler16k()
            clockOwner = session
        }
        lastArrival.value = .now
        session.startRunning()
        guard session.isRunning else { throw RecorderError.noInput }
        self.session = session
        current = device.uniqueID
    }

    private func close() {
        session?.stopRunning()
        // 止める前に届いていた音声を渡し終える（語尾を落とさない）
        queue.sync { clockOwner = nil }
        session = nil
        current = nil
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard !isStopped.value else { return }
        lastArrival.value = .now
        guard let buffer = Resampler16k.buffer(sampleBuffer), let out = resampler.convert(buffer) else { return }
        // 時刻はセッションの時計で届く。音声だけのセッションではマイクの時計のことがあるので、Mac の音と比べられるように、この Mac の時計に直す
        var time = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        if let clock = clockOwner?.synchronizationClock { time = CMSyncConvertTime(time, from: clock, to: CMClockGetHostTimeClock()) }
        onSamples?(Resampler16k.samples(out), time.isNumeric && time.seconds > 0 ? CMClockConvertHostTimeToSystemUnits(time) : nil)
    }
}
