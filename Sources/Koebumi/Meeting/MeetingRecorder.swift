import Foundation

/// 届いた音声を、会議の時計に合わせてファイルに書き足す。会議の長さの分をメモリに持つことはしない
final class MeetingRecorder: @unchecked Sendable {
    /// 録音の様子。1 秒に何度も読む
    struct Status: Equatable, Sendable {
        /// 前に読んでからの、いちばん大きい音（0...1）
        var microphoneLevel: Float = 0
        var systemLevel: Float = 0
        /// 完全な無音ではない音が、最後に届いた時刻（会議の始まりからの秒数）。まだなければ nil
        var microphoneHeard: TimeInterval?
        var systemHeard: TimeInterval?
        /// Mac の音が、無音でも、最後に届いた時刻。鳴らしているアプリがなければ、無音も届かないことがある
        var systemArrived: TimeInterval?
        /// 書けなくなった理由
        var failure: String?
    }

    let microphone: MeetingTrack
    /// 対面の会議では nil
    let system: MeetingTrack?

    private let now: @Sendable () -> TimeInterval
    /// 画面が読むので、ファイルに書くのを待たせない
    private let status = Locked(Status())
    // ここから下は queue でだけ使う
    private let queue = DispatchQueue(label: "Koebumi.MeetingRecorder", qos: .userInitiated)
    /// 書くのを待っている音声の数の上限。ディスクが詰まっている間に、メモリを使い切らない。
    /// 1 秒に 100 個ずつ届いても 10 秒分以上ある。あふれたら渡す側を待たせ、録れなかったところは、時刻合わせで無音になる
    private let room = DispatchSemaphore(value: 2000)
    private var writers: [MeetingChannel: MeetingTrackWriter] = [:]
    private var muted = MutedSpans()
    private var timer: DispatchSourceTimer?

    /// folder に録音のファイルを作る。now は会議の始まりからの秒数
    init(folder: URL, kind: Meeting.Kind, now: @escaping @Sendable () -> TimeInterval) throws {
        self.now = now
        let microphone = try MeetingTrackWriter(folder.appendingPathComponent(MeetingFiles.microphone))
        writers[.microphone] = microphone
        self.microphone = microphone.track
        if kind == .online {
            let system = try MeetingTrackWriter(folder.appendingPathComponent(MeetingFiles.system))
            writers[.system] = system
            self.system = system.track
        } else {
            system = nil
        }
        // 時刻は queue の外で読み、書くのを待っている音声の後ろに並ぶ。queue の中で読むと、ディスクが詰まった後に、
        // 待っている音声を届いていないとみなして無音で埋め、その音声を捨ててしまう
        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .userInitiated))
        timer.schedule(deadline: .now() + 0.5, repeating: 0.5)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let time = self.now()
            queue.async { self.catchUp(to: time) }
        }
        timer.resume()
        self.timer = timer
    }

    deinit { timer?.cancel() }

    /// 届いた音声を書く。ふだんは、ファイルに書くのを待たない
    func receive(_ channel: MeetingChannel, _ samples: [Float], at time: TimeInterval) {
        room.wait()
        queue.async { [self] in
            defer { room.signal() }
            guard let writer = writers[channel], !samples.isEmpty else { return }
            var samples = samples
            // 消音したマイクや、許可のない tap からは、ぴったり 0 の音が届く。部屋が静かなだけなら、小さな雑音が入る
            let isHeard = samples.contains { $0 != 0 }
            if channel == .microphone { muted.apply(to: &samples, at: time) }
            let level = Resampler16k.level(samples)
            status.withLock {
                switch channel {
                case .microphone:
                    if isHeard { $0.microphoneHeard = time }
                    $0.microphoneLevel = max($0.microphoneLevel, level)
                case .system:
                    $0.systemArrived = time
                    if isHeard { $0.systemHeard = time }
                    $0.systemLevel = max($0.systemLevel, level)
                }
            }
            attempt { try writer.append(samples, at: time) }
        }
    }

    /// 音声入力をしている間は、マイクの側に無音を書く
    func muteMicrophone(_ isMuted: Bool) {
        let time = now()
        queue.async { [self] in muted.set(isMuted, at: time) }
    }

    /// 今の様子。音の大きさは、読むたびに測り直す
    func takeStatus() -> Status {
        status.withLock {
            defer { ($0.microphoneLevel, $0.systemLevel) = (0, 0) }
            return $0
        }
    }

    /// 録音の終わり。2 本を同じ長さにそろえて閉じ、録れた長さ（秒）を返す。書き終えるまで戻らないので、メインスレッドから呼ばない
    func finish() -> TimeInterval {
        let end = now()
        return queue.sync {
            timer?.cancel()
            timer = nil
            // 最後の音声は、止めた時刻をわずかに過ぎることがある
            let length = max(end, writers.values.map { Double($0.timeline.written) / MeetingTimeline.rate }.max() ?? 0)
            for writer in writers.values { attempt { try writer.finish(at: length) } }
            close()
            return Double(max(microphone.count, system?.count ?? 0)) / MeetingTimeline.rate
        }
    }

    private func catchUp(to now: TimeInterval) {
        for writer in writers.values { attempt { try writer.catchUp(to: now) } }
    }

    /// 書けなくなったら（空きがないなど）、書けた分を残して、もう書かない
    private func attempt(_ write: () throws -> Void) {
        guard status.value.failure == nil else { return }
        do { try write() } catch {
            NSLog("Koebumi: could not write the meeting audio: \((error as NSError).domain) \((error as NSError).code)")
            status.withLock { $0.failure = error.localizedDescription }
            close()
        }
    }

    private func close() {
        for writer in writers.values { writer.close() }
        writers = [:]
    }
}

/// 録音中に知らせることと、止めるべきかを決める。装置を見ないので、テストで確かめられる
struct MeetingHealth {
    /// マイクの音がこれだけ届かなければ知らせる（秒）。Bluetooth のマイクは、つなぎ直しに 1〜2.5 秒かかる
    static let microphoneSilence: TimeInterval = 5
    /// ほかのアプリが音を出しているのに、これだけ無音が続いたら知らせる（秒）。
    /// 会議アプリは、誰も話していなくても出力を動かしていることがあるので、短くすると、始めるたびに出る
    static let systemSilence: TimeInterval = 15
    /// 空きがこれより少なければ知らせる。1 時間で 2 本の録音が約 230 MB になるので、4 時間分に当たる
    static let lowDisk: Int64 = 1_000_000_000
    /// 空きがこれより少なければ、録れた分を残して止める。書き起こしと、ほかのアプリが保存する分を残す
    static let fullDisk: Int64 = 200_000_000

    /// ほかのアプリの出力が動き始めた時刻
    private var playingSince: TimeInterval?

    /// 1 秒ごとに呼ぶ。free は空き（バイト）。分からなければ nil
    mutating func warnings(_ status: MeetingRecorder.Status, kind: Meeting.Kind, now: TimeInterval, isOtherAppPlaying: Bool, free: Int64?) -> [MeetingController.Warning] {
        var warnings: [MeetingController.Warning] = []
        if now - (status.microphoneHeard ?? 0) >= Self.microphoneSilence { warnings.append(.noMicrophone) }
        if kind == .online, isOtherAppPlaying {
            let since = playingSince ?? now
            playingSince = since
            // 一度でも音が聞こえていれば許可はあり、無音が届いているなら、誰も話していないだけ。
            // 無音さえ届かなくなったら、録れていない（SystemAudioTap が開き直しても戻らない）
            let last = status.systemHeard.map { max(since, status.systemArrived ?? $0) } ?? since
            if now - last >= Self.systemSilence { warnings.append(.noSystemAudio) }
        } else {
            playingSince = nil
        }
        if let free, free < Self.lowDisk { warnings.append(.lowDisk) }
        return warnings
    }

    /// folder のあるディスクの空き（バイト）。消しても困らないファイルを macOS が消して作れる分も含める
    static func freeSpace(_ folder: URL) -> Int64? {
        // URL は前に調べた値を覚えているので、毎回作り直す
        let folder = URL(fileURLWithPath: folder.path)
        let values = try? folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
        // 外付けのディスクなどでは、前の値が 0 になる
        if let free = values?.volumeAvailableCapacityForImportantUsage, free > 0 { return free }
        return values?.volumeAvailableCapacity.map(Int64.init)
    }
}
