import AVFoundation
import Foundation
import Speech

/// 使い捨ての測定。1〜2 本の音声を実時間で流し、録音中に出る文（仮）と、区切れてから出る文（確定）の届いた時刻を 1 行ずつ書く
extension CLI {
    private actor BenchLog {
        let handle: FileHandle, start: ContinuousClock.Instant
        init(_ path: String, _ start: ContinuousClock.Instant) {
            FileManager.default.createFile(atPath: path, contents: nil)
            handle = FileHandle(forWritingAtPath: path)!
            self.start = start
        }
        func write(_ at: ContinuousClock.Instant, _ fields: [String: Any]) {
            var fields = fields
            let d = start.duration(to: at).components
            fields["t"] = Double(d.seconds) + Double(d.attoseconds) / 1e18
            handle.write(try! JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys]) + Data("\n".utf8))
        }
    }

    private actor BenchTurn {
        private var tail: Task<Void, Never>?
        func run<T: Sendable>(_ body: @escaping @Sendable () async -> T) async -> T {
            let before = tail
            let task = Task { await before?.value; return await body() }
            tail = Task { _ = await task.value }
            return await task.value
        }
    }

    static func liveBench(_ args: [String]) async -> Int32 {
        func values(_ flag: String) -> [String] { args.indices.filter { args[$0] == flag && $0 + 1 < args.count }.map { args[$0 + 1] } }
        let paths = values("--audio"), engine = values("--engine").first ?? "apple", finals = args.contains("--finals")
        guard let out = values("--out").first, !paths.isEmpty else { return 2 }
        do {
            var settings = AppSettings()
            settings.sttProvider = .local
            settings.sttModels["local"] = values("--stt-model").first ?? "haas-ja-v1.5"
            let request = TranscriptionRequest(languages: ["ja-JP"], vocabulary: [])
            let recognizer = LocalModelTranscriber(model: settings.localSpeechModel, removeFillers: true)
            var tracks: [[Float]] = []
            for path in paths {
                let reader = try await AudioFileReader(URL(fileURLWithPath: path))
                var samples: [Float] = []
                while let more = try reader.next() { samples += more }
                tracks.append(samples)
            }
            // モデルの読み込みは測らない
            _ = try? await recognizer.transcribe(RecordedAudio(samples: Array(tracks[0].prefix(32000))), request)
            let int16 = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000, channels: 1, interleaved: true)!
            if engine == "apple" {
                let module = SpeechTranscriber(locale: Locale(identifier: "ja-JP"), transcriptionOptions: [], reportingOptions: [.volatileResults, .fastResults], attributeOptions: [])
                let began = Date()
                if let install = try await AssetInventory.assetInstallationRequest(supporting: [module]) { try await install.downloadAndInstall() }
                print("部品の準備", String(format: "%.1f 秒", Date().timeIntervalSince(began)), await AssetInventory.status(forModules: [module]))
            }
            var feeds: [@Sendable (AVAudioPCMBuffer) -> Void] = [], stops: [@Sendable () -> Void] = []
            let start = ContinuousClock.now + .seconds(1)
            let log = BenchLog(out, start), turn = BenchTurn()
            for i in tracks.indices {
                let onLive: @Sendable (LiveTranscriptEvent) -> Void = { event in
                    let now = ContinuousClock.now
                    Task {
                        switch event {
                        case .progress(let confirmed, let tentative): await log.write(now, ["track": i, "kind": "draft", "text": confirmed + tentative, "confirmed": confirmed.count])
                        case .partial(let text): await log.write(now, ["track": i, "kind": "draft", "text": text, "confirmed": 0])
                        case .transcribing: await log.write(now, ["track": i, "kind": "busy"])
                        case .final: break
                        }
                    }
                }
                switch engine {
                case "apple":
                    guard let preview = try await AppleLivePreview.make(locale: Locale(identifier: "ja-JP"), vocabulary: [], format: int16, onLive: onLive) else {
                        print("Apple の認識を使えない"); return 1
                    }
                    feeds.append { float in
                        let buffer = AVAudioPCMBuffer(pcmFormat: int16, frameCapacity: float.frameLength)!
                        buffer.frameLength = float.frameLength
                        for k in 0..<Int(float.frameLength) { buffer.int16ChannelData![0][k] = Int16(max(-1, min(1, float.floatChannelData![0][k])) * 32767) }
                        preview.append(buffer)
                    }
                    stops.append { preview.stop() }
                case "none": feeds.append { _ in }
                default:
                    var live = request
                    live.onLive = onLive
                    guard let session = try await LocalModelTranscriber(model: LocalSpeechModel(rawValue: engine)!, removeFillers: true).makeSession(live) else {
                        print("セッションを作れない"); return 1
                    }
                    feeds.append { session.append($0) }
                    stops.append { session.cancel() }
                }
            }
            func usage() -> Double {
                var u = rusage(); getrusage(RUSAGE_SELF, &u)
                return Double(u.ru_utime.tv_sec + u.ru_stime.tv_sec) + Double(u.ru_utime.tv_usec + u.ru_stime.tv_usec) / 1e6
            }
            let before = usage()
            var sectioners = tracks.map { _ in AudioSectioner() }
            var position = 0
            let step = 1600, count = tracks.map(\.count).max()!
            await withTaskGroup(of: Void.self) { group in
                func recognize(_ section: AudioSection, _ i: Int, _ cut: Double) {
                    group.addTask {
                        await turn.run {
                            let began = ContinuousClock.now
                            let text = (try? await recognizer.transcribe(RecordedAudio(samples: section.samples), request)) ?? "失敗"
                            let done = ContinuousClock.now, d = began.duration(to: done).components
                            await log.write(done, ["track": i, "kind": "final", "text": text, "start": Double(section.voice.lowerBound) / 16000,
                                                   "end": Double(section.voice.upperBound) / 16000, "cut": cut, "took": Double(d.seconds) + Double(d.attoseconds) / 1e18])
                        }
                    }
                }
                while position < count {
                    // 届くのは、話し終わってから
                    try? await Task.sleep(until: start + .seconds(Double(position + step) / 16000), clock: .continuous)
                    for i in tracks.indices where position < tracks[i].count {
                        let chunk = Array(tracks[i][position..<min(position + step, tracks[i].count)])
                        let buffer = AVAudioPCMBuffer(pcmFormat: AudioRecorder.format, frameCapacity: AVAudioFrameCount(chunk.count))!
                        buffer.frameLength = AVAudioFrameCount(chunk.count)
                        chunk.withUnsafeBufferPointer { buffer.floatChannelData![0].update(from: $0.baseAddress!, count: chunk.count) }
                        feeds[i](buffer)
                        if finals { for section in sectioners[i].append(chunk) { recognize(section, i, Double(position + step) / 16000) } }
                    }
                    position += step
                }
                if finals { for i in tracks.indices { for section in sectioners[i].finish() { recognize(section, i, Double(count) / 16000) } } }
                try? await Task.sleep(for: .seconds(3))
            }
            stops.forEach { $0() }
            await log.write(.now, ["kind": "end", "cpu": usage() - before, "seconds": Double(count) / 16000])
            return 0
        } catch {
            print("ERROR: \(error)")
            return 1
        }
    }
}
