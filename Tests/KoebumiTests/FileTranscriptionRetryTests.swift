@preconcurrency import AudioCommon
import AVFoundation
import Foundation
import Network
import Testing
@testable import Koebumi

/// 決めた順に応答する、この Mac の中だけの HTTP サーバー
final class FakeHTTPServer: @unchecked Sendable {
    struct Reply {
        var status: Int
        var headers: [String: String] = [:]
        var body: String
        static func text(_ text: String) -> Reply { Reply(status: 200, body: "{\"text\":\"\(text)\"}") }
    }

    private let listener: NWListener
    private let lock = NSLock()
    private var replies: [Reply]
    private var count = 0

    /// replies を使い切ったら、最後のものを返し続ける
    init(_ replies: [Reply]) throws {
        self.replies = replies
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
    }

    var requests: Int { lock.withLock { count } }

    func start() async throws -> String {
        listener.newConnectionHandler = { [self] connection in
            connection.start(queue: .global())
            receive(connection, Data())
        }
        await withCheckedContinuation { (ready: CheckedContinuation<Void, Never>) in
            listener.stateUpdateHandler = { [listener] in
                if case .ready = $0 {
                    listener.stateUpdateHandler = nil
                    ready.resume()
                }
            }
            listener.start(queue: .global())
        }
        return "http://127.0.0.1:\(listener.port!.rawValue)/v1"
    }

    func stop() { listener.cancel() }

    private func receive(_ connection: NWConnection, _ received: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [self] data, _, isComplete, error in
            let all = received + (data ?? Data())
            guard let end = all.range(of: Data("\r\n\r\n".utf8)) else {
                if !isComplete, error == nil { receive(connection, all) }
                return
            }
            let head = String(decoding: all[..<end.lowerBound], as: UTF8.self).lowercased()
            let length = head.split(separator: "\r\n").first { $0.hasPrefix("content-length:") }
                .flatMap { Int($0.dropFirst(15).trimmingCharacters(in: .whitespaces)) } ?? 0
            guard all.count - end.upperBound >= length else {
                if !isComplete, error == nil { receive(connection, all) }
                return
            }
            let reply = lock.withLock {
                count += 1
                return replies.count > 1 ? replies.removeFirst() : replies[0]
            }
            var text = "HTTP/1.1 \(reply.status) X\r\nContent-Length: \(reply.body.utf8.count)\r\nConnection: close\r\n"
            for (name, value) in reply.headers { text += "\(name): \(value)\r\n" }
            connection.send(content: Data((text + "\r\n" + reply.body).utf8), completion: .contentProcessed { _ in connection.cancel() })
        }
    }
}

@Suite struct CloudFileTranscriptionTests {
    /// サーバーにつないだ、クラウドのエンジンの書き起こし
    @MainActor private func transcriber(_ baseURL: String) -> FileTranscriber {
        var settings = AppSettings()
        SpeechEngineChoice.cloud(.custom).apply(to: &settings)
        settings.sttBaseURLs[STTProvider.custom.rawValue] = baseURL
        return FileTranscriber(settings: settings, language: "ja-JP", vocabulary: [], dictionary: [], aliases: [:])
    }

    private func file() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).wav")
        try WAV.encode(RecordedAudio(samples: (0..<16000).map { 0.3 * sin(Float($0) * 0.2) })).write(to: url)
        return url
    }

    /// 書き起こして、文と、待った秒数を返す
    private func run(_ server: FakeHTTPServer) async throws -> (texts: [String], waits: [TimeInterval], failure: String?) {
        var transcriber = await transcriber(try await server.start())
        let url = try file(), box = Collected()
        defer {
            server.stop()
            try? FileManager.default.removeItem(at: url)
        }
        transcriber.pause = { await box.add($0) }
        do {
            try await transcriber.run(url) { if let section = $1 { await box.add(section.text) } }
        } catch { return (await box.texts, await box.waits, error.localizedDescription) }
        return (await box.texts, await box.waits, nil)
    }

    private let limited = #"{"error":{"message":"Upgrade in billing settings","type":"requests","code":"rate_limit_exceeded"}}"#

    @Test func rateLimitsAreWaitedOut() async throws {
        let server = try FakeHTTPServer([.init(status: 429, headers: ["Retry-After": "7"], body: limited),
                                         .init(status: 503, body: "busy"), .init(status: 529, headers: ["Retry-After": "90"], body: "busy"), .text("文。")])
        let result = try await run(server)
        #expect(result.texts == ["文。"] && result.failure == nil)
        #expect(result.waits == [7, 10, 90], "伝えられた長さがあれば従い、なければ間隔を延ばす")
        #expect(server.requests == 4)
    }

    @Test func itGivesUpAfterFiveRetries() async throws {
        let server = try FakeHTTPServer([.init(status: 429, body: limited)])
        let result = try await run(server)
        #expect(result.waits == [5, 10, 20, 40, 60])
        #expect(server.requests == 6 && result.texts.isEmpty && result.failure?.contains("429") == true)
    }

    @Test(arguments: [#"{"error":{"type":"insufficient_quota","code":"insufficient_quota"}}"#, #"{"detail":{"status":"quota_exceeded"}}"#])
    func runningOutOfCreditStopsRightAway(body: String) async throws {
        let server = try FakeHTTPServer([.init(status: 429, headers: ["Retry-After": "1"], body: body)])
        let result = try await run(server)
        #expect(result.waits.isEmpty && server.requests == 1 && result.failure != nil)
    }

    @Test func otherErrorsAndVeryLongWaitsAreNotRetried() {
        #expect(ServiceLimit.wait(TranscriptionError.http(500, ""), retries: 0) == nil)
        #expect(ServiceLimit.wait(TranscriptionError.http(401, ""), retries: 0) == nil)
        #expect(ServiceLimit.wait(CancellationError(), retries: 0) == nil)
        #expect(ServiceLimit.wait(TranscriptionError.http(429, "", retryAfter: 3600), retries: 0) == nil)
        #expect(ServiceLimit.wait(TranscriptionError.http(429, "", retryAfter: 301), retries: 0) == nil)
        #expect(ServiceLimit.wait(TranscriptionError.http(429, "", retryAfter: 300), retries: 0) == 300)
        #expect(ServiceLimit.wait(TranscriptionError.http(429, "", retryAfter: 90), retries: 2) == 90, "伝えられた長さより早くやり直さない")
        #expect((0...5).map { ServiceLimit.wait(TranscriptionError.http(429, "", retryAfter: 0), retries: $0) } == [0, 2, 4, 8, 16, nil])
    }

    @Test func retryAfterIsSecondsOrADate() {
        let now = Date(timeIntervalSince1970: 1_792_567_650)  // 2026-10-21 07:27:30 GMT
        #expect(ServiceLimit.seconds(retryAfter: " 12 ") == 12)
        #expect(ServiceLimit.seconds(retryAfter: "Wed, 21 Oct 2026 07:28:00 GMT", now: now) == 30)
        #expect(ServiceLimit.seconds(retryAfter: "Wed, 21 Oct 2026 07:00:00 GMT", now: now) == 0)
        #expect(ServiceLimit.seconds(retryAfter: "soon") == nil)
    }

    /// 画面に出し、待っている間も取り消せる
    @MainActor @Test func waitingIsShownAndCanBeCanceled() async throws {
        let server = try FakeHTTPServer([.init(status: 429, headers: ["Retry-After": "60"], body: limited)])
        let transcriber = transcriber(try await server.start())
        let url = try file()
        defer {
            server.stop()
            try? FileManager.default.removeItem(at: url)
        }
        let store = FileTranscriptionStore(.init(transcriber: { _, _ in transcriber }, isDictating: { false }))
        store.open(url)
        await store.finishWork()
        store.start(SettingsStore(preview: AppSettings()))
        for _ in 0..<1000 where !store.isPausedByService { try await Task.sleep(for: .milliseconds(5)) }
        #expect(store.isPausedByService && store.phase == .running)
        store.cancel()
        await store.finishWork()
        #expect(!store.isPausedByService && store.phase == .ready && server.requests == 1)
    }
}

/// この Mac のモデルの、順番待ちと読み込み直し
@Suite struct LocalQueueTests {
    /// 合図するまで認識が終わらないモデル
    private final class SlowModel: SpeechRecognitionModel, @unchecked Sendable {
        let gate = DispatchSemaphore(value: 0), lock = NSLock()
        private var count = 0
        var calls: Int { lock.withLock { count } }
        var inputSampleRate: Int { 16_000 }
        func transcribe(audio: [Float], sampleRate: Int, language: String?) -> String {
            lock.withLock { count += 1 }
            gate.wait()
            return "文"
        }
    }

    private func files(_ load: @escaping @Sendable () throws -> SpeechRecognitionModel) -> LocalModelFiles {
        LocalModelFiles(isDownloaded: { _ in true }, hasPartialFiles: { _ in false }, load: { _, _, _ in try load() }, markReady: { _ in }, delete: { _ in }, unload: { _ in })
    }

    private let audio = RecordedAudio(samples: [Float](repeating: 0.1, count: 16000))
    private let request = TranscriptionRequest(languages: ["ja-JP"], vocabulary: [])

    @Test func canceledWorkThatIsStillWaitingIsSkipped() async throws {
        let model = SlowModel()
        let runtime = LocalSpeechRuntime(files: files { model })
        func start() -> Task<String, Error> { Task { try await runtime.transcribe(audio, with: .qwen3Large, request: request, removeFillers: true) } }
        let first = start()
        for _ in 0..<1000 where model.calls == 0 { try await Task.sleep(for: .milliseconds(5)) }
        let waiting = (0..<3).map { _ in start() }
        try await Task.sleep(for: .milliseconds(50))
        waiting.forEach { $0.cancel() }
        for _ in 0..<4 { model.gate.signal() }
        #expect(try await first.value == "文", "始まっている認識は最後まで行う")
        for task in waiting { await #expect(throws: CancellationError.self) { try await task.value } }
        #expect(model.calls == 1)
    }

    @Test func aStoppedWorkerIsLoadedAgainWhenResuming() async throws {
        /// 1 文目を返し、次の依頼で落ちる speech worker と、落ちない worker
        @Sendable func worker(crashes: Bool) throws -> URL {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("koebumi-fake-speech-\(UUID().uuidString)")
            try """
            #!/bin/sh
            echo '{"type":"ready","protocol":4,"version":"0.20.0","defaults":{},"model":{}}'
            n=0
            while IFS= read -r line; do
              case "$line" in *'"type":"transcribe"'*)
                n=$((n + 1))
                [ \(crashes ? 1 : 0) = 1 ] && [ $n = 2 ] && exit 9
                id=$(printf '%s' "$line" | sed -E 's/.*"id":"([^"]*)".*/\\1/')
                echo "{\\"type\\":\\"end\\",\\"id\\":\\"$id\\",\\"text\\":\\"文${n}。\\",\\"stop\\":\\"complete\\"}" ;;
              esac
            done
            """.write(to: url, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
            return url
        }
        let lock = NSLock()
        nonisolated(unsafe) var loads = 0
        let runtime = LocalSpeechRuntime(files: files {
            let n = lock.withLock { loads += 1; return loads }
            return try SpeechCppModel(executable: try worker(crashes: n == 1), modelFile: URL(fileURLWithPath: "/tmp/fake.gguf"))
        })
        let request = request
        let transcriber = FileTranscriber(recognize: { .text(try await runtime.transcribe($0, with: .haas15, request: request, removeFillers: true)) })
        let tone = (0..<16000).map { 0.3 * sin(Float($0) * 0.2) }, silence = [Float](repeating: 0, count: 32000)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).wav")
        try WAV.encode(RecordedAudio(samples: tone + silence + tone + silence + tone)).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let box = Collected()
        await #expect(throws: TranscriptionError.self) {
            try await transcriber.run(url) { position, section in await box.add(position, section) }
        }
        let first = await box.texts
        #expect(first == ["文1。"])
        try await transcriber.run(url, from: await box.position) { position, section in await box.add(position, section) }
        let all = await box.texts
        #expect(all == ["文1。", "文1。", "文2。"])
        #expect(lock.withLock { loads } == 2)
    }
}

/// 録音アプリや動画編集ソフトが書き出す、いろいろなファイル
@Suite struct AudioFormatTests {
    private func temporary(_ ext: String) -> URL { FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).\(ext)") }

    /// channels の中身を、そのまま各チャンネルに書く
    private func write(_ channels: [[Float]], to url: URL, _ settings: [String: Any]) throws {
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 44100, channels: AVAudioChannelCount(channels.count), interleaved: false)!
        let file = try AVAudioFile(forWriting: url, settings: settings.merging([AVSampleRateKey: 44100, AVNumberOfChannelsKey: channels.count]) { $1 })
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(channels[0].count))!
        buffer.frameLength = buffer.frameCapacity
        for (i, samples) in channels.enumerated() { samples.withUnsafeBufferPointer { buffer.floatChannelData![i].update(from: $0.baseAddress!, count: samples.count) } }
        try file.write(from: buffer)
    }

    private let aac: [String: Any] = [AVFormatIDKey: kAudioFormatMPEG4AAC, AVEncoderBitRateKey: 64000]
    private let pcm: [String: Any] = [AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false]

    private func tone(_ seconds: Double, _ level: Float = 0.3) -> [Float] { (0..<Int(seconds * 44100)).map { level * sin(Float($0) * 0.07) } }
    private func silence(_ seconds: Double) -> [Float] { [Float](repeating: 0, count: Int(seconds * 44100)) }

    private func sections(_ url: URL, from start: Double = 0) async throws -> (all: [Float], sections: [AudioSection]) {
        let reader = try await AudioFileReader(url, from: start)
        var sectioner = AudioSectioner(from: reader.position), all: [Float] = [], found: [AudioSection] = []
        let queue = DispatchQueue(label: "test.file-reading")
        while let next = try await FileTranscriber.read(reader, on: queue) {
            all += next
            found += sectioner.append(next)
        }
        return (all, found + sectioner.finish())
    }

    private func start(_ section: AudioSection) -> Double { Double(section.voice.lowerBound) / 16000 }

    @Test func compressedAudioKeepsItsTimes() async throws {
        let url = temporary("m4a")
        defer { try? FileManager.default.removeItem(at: url) }
        try write([silence(2) + tone(1) + silence(3) + tone(1) + silence(1)], to: url, aac)
        let found = try await sections(url).sections
        try #require(found.count == 2)
        #expect(abs(start(found[0]) - 2) < 0.1 && abs(start(found[1]) - 6) < 0.1)
        // 途中から読んでも、同じ時刻になる
        let rest = try await sections(url, from: 4).sections
        #expect(rest.count == 1 && abs(start(rest[0]) - 6) < 0.1)
    }

    @Test func aTrackThatStartsLateKeepsItsTimes() async throws {
        let source = temporary("m4a"), movie = temporary("mov")
        defer { for url in [source, movie] { try? FileManager.default.removeItem(at: url) } }
        try write([tone(1) + silence(3) + tone(1)], to: source, aac)
        let asset = AVURLAsset(url: source), composition = AVMutableComposition()
        let track = try #require(composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid))
        let from = try #require(try await asset.loadTracks(withMediaType: .audio).first)
        try track.insertTimeRange(try await from.load(.timeRange), of: from, at: CMTime(seconds: 3, preferredTimescale: 44100))
        let export = try #require(AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough))
        try await export.export(to: movie, as: .mov)
        let found = try await sections(movie).sections
        try #require(found.count == 2)
        #expect(abs(start(found[0]) - 3) < 0.1 && abs(start(found[1]) - 7) < 0.1)
    }

    @Test func oppositeStereoChannelsAreNotCanceledOut() async throws {
        let url = temporary("wav")
        defer { try? FileManager.default.removeItem(at: url) }
        let left = tone(1), right = left.map { -$0 * 0.9 }
        try write([left, right], to: url, pcm)
        #expect(try await sections(url).all.map(abs).max()! > 0.25)
    }

    @Test func ordinaryStereoAndMonoKeepTheirLevel() async throws {
        for channels in [[tone(1)], [tone(1), tone(1)]] {
            let url = temporary("wav")
            defer { try? FileManager.default.removeItem(at: url) }
            try write(channels, to: url, pcm)
            let peak = try await sections(url).all.map(abs).max()!
            #expect(abs(peak - 0.3) < 0.02, "\(channels.count) チャンネル: \(peak)")
        }
        // 片方だけに声があるときは、今までどおり平均する
        #expect(AudioFileReader.mono([0.4, 0, -0.4, 0]) == [0.2, -0.2])
    }
}

@Suite struct TranscribeFileCommandTests {
    @MainActor @Test func placesThatCannotBeWrittenAreFoundFirst() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path)
            try? FileManager.default.removeItem(at: dir)
        }
        let file = dir.appendingPathComponent("a.srt").path
        #expect(CLI.outputProblem(file) == nil)
        #expect(CLI.outputProblem(dir.path) != nil)
        #expect(CLI.outputProblem(dir.path + "/none/a.srt") != nil)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: dir.path)
        #expect(CLI.outputProblem(file) != nil)
    }
}

actor Collected {
    var texts: [String] = []
    var waits: [TimeInterval] = []
    var position: TimeInterval = 0
    func add(_ text: String) { texts.append(text) }
    func add(_ wait: TimeInterval) { waits.append(wait) }
    func add(_ position: TimeInterval, _ section: TranscribedSection?) {
        self.position = position
        if let section { texts.append(section.text) }
    }
}
