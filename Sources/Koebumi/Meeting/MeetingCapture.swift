import AVFoundation

/// 録音する 2 つの音
enum MeetingChannel: Sendable {
    case microphone
    /// この Mac で鳴っている音
    case system
}

/// 会議の音の元。本物の装置と、CLI・テストで使う作った音声を差し替える
protocol MeetingCapture: AnyObject, Sendable {
    /// 会議の始まりからの秒数。録り始めてから止めるまで、戻らずに進む
    var now: TimeInterval { get }
    /// 録り始める。deliver には、最初のサンプルが録れた時刻（now と同じ時計）を付けて渡す。どのスレッドから呼んでもよい。
    /// マイクを開けなければエラーを投げる。Mac の音は、録れなくても続ける
    func start(_ kind: Meeting.Kind, deliver: @escaping @Sendable (MeetingChannel, [Float], TimeInterval) -> Void) async throws
    /// 止める。もう届いている音声は、戻る前に渡し終える
    func stop() async
    /// 使うマイク。録音中に変わることがある。nil なら自動検出
    func selectMicrophone(_ uid: String?)
    /// 音の出口（スピーカーやイヤホン）かマイクが替わるか、鳴る音が大きくなったら呼ぶ。録り始める前に渡す。
    /// 渡すのは、イヤホンかもしれない出口だけで鳴っているか。出口が替わっていなければ nil
    func watchDevices(_ changed: @escaping @Sendable (Bool?) -> Void)
    /// ほかのアプリが音の出力を動かしているか
    var isOtherAppPlaying: Bool { get }
}

extension MeetingCapture {
    func watchDevices(_ changed: @escaping @Sendable (Bool?) -> Void) {}
}

/// マイクと、この Mac で鳴っている音
final class LiveMeetingCapture: MeetingCapture, @unchecked Sendable {
    private let microphone = TimedMicrophone()
    private let system = SystemAudioTap()
    private let usesSystem = Locked(false)
    private let origin = mach_absolute_time()

    var now: TimeInterval { Self.seconds(mach_absolute_time(), since: origin) }

    private static func seconds(_ time: UInt64, since origin: UInt64) -> TimeInterval {
        // 録り始めるより前の時刻が届くこともある（装置の中にたまっていた音声）
        time >= origin ? AVAudioTime.seconds(forHostTime: time - origin) : -AVAudioTime.seconds(forHostTime: origin - time)
    }

    /// 届いた時刻を、会議の始まりからの秒数に直す。時刻がないか、今の時刻と合わないときは、今までに録れたものとみなす
    static func position(of time: TimeInterval?, count: Int, now: TimeInterval) -> TimeInterval {
        let arrival = now - Double(count) / MeetingTimeline.rate
        // Mac が混んでいると遅れて届くが、10 秒も前の音は装置にたまらない。先の時刻は、装置の遅れの見積もりの分（0.5 秒）まで認める
        guard let time, time > now - 10, time < now + 0.5 else { return arrival }
        return time
    }

    func selectMicrophone(_ uid: String?) { microphone.deviceUID = uid }

    func watchDevices(_ changed: @escaping @Sendable (Bool?) -> Void) { (system.onChange, microphone.onChange) = ({ changed($0) }, { changed(nil) }) }

    var isOtherAppPlaying: Bool { AudioProcess.isAnyOtherPlaying() }

    func start(_ kind: Meeting.Kind, deliver: @escaping @Sendable (MeetingChannel, [Float], TimeInterval) -> Void) async throws {
        func forward(_ channel: MeetingChannel) -> ([Float], UInt64?) -> Void {
            { [weak self] samples, time in
                guard let self else { return }
                deliver(channel, samples, Self.position(of: time.map { Self.seconds($0, since: self.origin) }, count: samples.count, now: now))
            }
        }
        microphone.onSamples = forward(.microphone)
        system.onSamples = forward(.system)
        try await Self.offMain { [microphone] in try microphone.start() }
        guard kind == .online else { return }
        usesSystem.value = true
        system.start()
    }

    func stop() async {
        try? await Self.offMain { [self] in
            microphone.stop()
            if usesSystem.value { system.stop() }
        }
    }

    /// 装置の開け閉めは数百ミリ秒かかる。画面も、並行処理用のスレッドも止めない
    private static func offMain(_ body: @escaping () throws -> Void) async throws {
        let body = UncheckedBox(body)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            DispatchQueue.global(qos: .userInitiated).async { continuation.resume(with: Result { try body.value() }) }
        }
    }
}
