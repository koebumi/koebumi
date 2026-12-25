import AppKit

extension CLI {
    /// 開発用: `--meeting-window-report <会議のフォルダ>`。会議の画面の記録（window/）から、何が読めたかをまとめて標準出力に出す。
    /// 出力はクラウドの AI に渡せるように、名前・題名・URL などの文を含まない。フォルダの場所や macOS のエラーの文も、利用者の名前が入ることがあるので出さない
    static func meetingWindowReport(_ args: [String]) -> Int32 {
        guard let i = args.firstIndex(of: "--meeting-window-report"), i + 1 < args.count else {
            print("usage: Koebumi --meeting-window-report <meeting folder>")
            return 2
        }
        guard let report = try? ProbeReport(URL(fileURLWithPath: args[i + 1], isDirectory: true)) else {
            print("ERROR: この会議には、画面の記録（window/events.jsonl）がありません")
            return 1
        }
        print(report.text(), terminator: "")
        report.saveNames()
        return 0
    }

    /// 開発用: `--meeting-window-tree <pid> <秒>`。動いているアプリの木を、録音なしで読み、同じ伏せた報告を出す。
    /// 画像は撮らない。読んだ文は一時フォルダに置き、報告を出したら消す。変えた設定は、終わるときに戻す。Ctrl-C で止めても、同じ片付けをする
    static func meetingWindowTree(_ args: [String]) -> Int32 {
        guard let i = args.firstIndex(of: "--meeting-window-tree"), i + 2 < args.count, let pid = pid_t(args[i + 1]), let seconds = TimeInterval(args[i + 2]),
              seconds > 0, seconds <= MeetingWindowProbe.maxDuration else {
            print("usage: Koebumi --meeting-window-tree <pid> <seconds>")
            return 2
        }
        guard let bundleID = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier else {
            print("ERROR: この番号のアプリは動いていません")
            return 1
        }
        var sources = MeetingWindowProbe.Sources()
        sources.camera = NoCamera()
        sources.makeMonitor = { FixedAudioUse(bundleID: bundleID, onChange: $0) }
        // ほかのアプリも残す。前の Koebumi が戻せなかった設定を、アプリが終わったとみなして忘れないように
        let running = sources.processes
        sources.processes = { running().filter { $0.pid == pid || $0.bundleID != bundleID } }
        let interrupted = DispatchSemaphore(value: 0), signals = [SIGINT, SIGTERM].map { onSignal($0, interrupted) }
        defer { signals.forEach { $0.cancel() } }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("koebumi-window-tree-\(UUID().uuidString)", isDirectory: true)
        guard let text = recordTree(in: folder, sources, for: seconds, until: interrupted) else {
            print("ERROR: 記録できませんでした")
            return 1
        }
        print(text, terminator: "")
        return 0
    }

    /// 合図が来たら、終わる代わりに知らせる
    nonisolated static func onSignal(_ number: Int32, _ semaphore: DispatchSemaphore) -> any DispatchSourceSignal {
        signal(number, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
        source.setEventHandler { semaphore.signal() }
        source.resume()
        return source
    }

    /// 決めた秒数か、合図が来るまで folder に記録し、設定を戻し、folder を消してから、伏せた報告を返す
    nonisolated static func recordTree(in folder: URL, _ sources: MeetingWindowProbe.Sources, for seconds: TimeInterval, until interrupted: DispatchSemaphore) -> String? {
        defer { try? FileManager.default.removeItem(at: folder) }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        } catch {
            return nil
        }
        let clock = sources.clock, start = clock(), probe = MeetingWindowProbe(folder: folder, now: { clock() - start }, sources: sources)
        probe.start()
        _ = interrupted.wait(timeout: .now() + seconds)
        probe.stop()
        probe.waitUntilFinished()
        return try? ProbeReport(folder).text()
    }
}

/// 何も撮らない
private struct NoCamera: ProbeCamera {
    var isAllowed: Bool { false }
    func windows() async throws -> [ProbeCameraWindow] { [] }
    func capture(_ id: UInt32) async throws -> CGImage { throw CancellationError() }
}

/// 決めたアプリが、ずっとマイクを使っているとみなす
private final class FixedAudioUse: AudioUseMonitoring {
    let bundleID: String
    let onChange: @Sendable ([AppAudioUse]) -> Void
    init(bundleID: String, onChange: @escaping @Sendable ([AppAudioUse]) -> Void) { (self.bundleID, self.onChange) = (bundleID, onChange) }
    func start() { onChange([AppAudioUse(app: MeetingApp(id: bundleID), input: true, output: true)]) }
    func stop() {}
    func check(_ done: @escaping @Sendable ([AppAudioUse]?) -> Void) { done(nil) }
}
