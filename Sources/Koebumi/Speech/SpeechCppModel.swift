@preconcurrency import AudioCommon
import Foundation

// speech.cpp（https://github.com/nyosegawa/speech.cpp、MIT）の `speech worker` を子プロセスで動かし、音声認識に使う。
// speech-swift にない日本語のモデル（Haas・Kanaria）を、ggml と Metal で動かすため。
// アプリには `speech` コマンドを 1 つ同梱する（scripts/fetch-speech-cpp.sh、Contents/Helpers/speech）。
// やりとりは JSON Lines（https://github.com/nyosegawa/speech.cpp/blob/main/docs/worker.md）。

/// 同梱した speech.cpp のコマンドの場所
enum SpeechCpp {
    /// 動作を確かめた版。scripts/fetch-speech-cpp.sh で取ってくる版と同じにする
    static let version = "0.20.0"

    static var executable: URL? {
        candidates.first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    /// 探す順: 環境変数、アプリの中、swift build で作った実行ファイルのときはリポジトリの build/speech.cpp
    static var candidates: [URL] {
        var urls: [URL] = []
        if let path = ProcessInfo.processInfo.environment["KOEBUMI_SPEECH_CPP"], !path.isEmpty {
            urls.append(URL(fileURLWithPath: path))
        }
        urls.append(Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/speech"))
        // .build/<triple>/debug/Koebumi → <リポジトリ>/build/speech.cpp/speech
        if let exe = Bundle.main.executableURL?.resolvingSymlinksInPath() {
            var dir = exe.deletingLastPathComponent()
            for _ in 0..<4 {
                if dir.lastPathComponent == ".build" {
                    urls.append(dir.deletingLastPathComponent().appendingPathComponent("build/speech.cpp/speech"))
                    break
                }
                dir = dir.deletingLastPathComponent()
            }
        }
        return urls
    }
}

enum SpeechCppError: LocalizedError {
    case missingExecutable
    case workerFailed(String)
    case workerExited(String)
    case timedOut

    var errorDescription: String? {
        switch self {
        case .missingExecutable:
            return t("speech.cpp が見つかりません。アプリを入れ直してください（開発中は scripts/fetch-speech-cpp.sh を実行してください）",
                     "speech.cpp was not found. Reinstall the app (when developing, run scripts/fetch-speech-cpp.sh)")
        case .workerFailed(let message):
            return "speech.cpp: " + message
        case .workerExited(let detail):
            return t("speech.cpp が止まりました", "speech.cpp stopped") + (detail.isEmpty ? "" : ": " + detail)
        case .timedOut:
            return t("speech.cpp から返事がありません", "speech.cpp did not respond")
        }
    }
}

/// speech.cpp のワーカー 1 つ。モデルを 1 つ読み込んだまま、認識の依頼を 1 つずつ受ける。
/// 認識は LocalSpeechRuntime の認識用のキューからしか呼ばないので、依頼と返事の読み書きは同時に起きない。
final class SpeechCppModel: SpeechRecognitionModel, ModelMemoryManageable, @unchecked Sendable {
    /// 読み込みと最初のカーネルのコンパイルを待つ時間
    static let readyTimeout: TimeInterval = 180
    /// 1 回に送る音声（10 秒分）。1 行が長くなりすぎないよう分けて送る
    static let chunkSamples = 160_000

    let inputSampleRate = 16_000
    let modelFile: URL
    private let process: Process
    private let input: FileHandle
    private let output: LineReader
    private let log = StderrTail()
    private let lock = NSLock()
    private var loaded = true
    private var nextID = 0

    /// 重みのファイルを（無ければ Hugging Face から取ってきて）ワーカーに読み込ませる
    static func load(repo: String, file: String, offline: Bool, progress: @escaping @Sendable (Double) -> Void) async throws -> SpeechCppModel {
        let dir = try HuggingFaceDownloader.getCacheDirectory(for: repo)
        try await HuggingFaceDownloader.downloadFiles(modelId: repo, to: dir, files: [file], offlineMode: offline) { progress($0 * 0.9) }
        try Task.checkCancellation()
        guard let executable = SpeechCpp.executable else { throw SpeechCppError.missingExecutable }
        let modelFile = dir.appendingPathComponent(file)
        // ready が届くまで数秒かかる。並行処理用のスレッドを塞がないよう、別のスレッドで待つ
        let model = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<SpeechCppModel, Error>) in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(with: Result { try SpeechCppModel(executable: executable, modelFile: modelFile) })
            }
        }
        progress(1)
        return model
    }

    init(executable: URL, modelFile: URL) throws {
        self.modelFile = modelFile
        process = Process()
        process.executableURL = executable
        process.arguments = ["worker", modelFile.path]
        let stdin = Pipe(), stdout = Pipe(), stderr = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = stderr
        input = stdin.fileHandleForWriting
        output = LineReader(stdout.fileHandleForReading)
        // ワーカーが止まった後に書き込んでも、アプリごと終わらない（SIGPIPE を受けない）
        _ = fcntl(input.fileDescriptor, F_SETNOSIGPIPE, 1)
        // 標準エラーは読み続ける（読まないとパイプが詰まってワーカーが止まる）。最後の数行だけ、失敗の理由に使う
        let log = log
        stderr.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil } else { log.append(data) }
        }
        try process.run()
        do {
            let ready = try withTimeout(Self.readyTimeout) { try self.readMessage() }
            switch ready["type"] as? String {
            case "ready":
                break
            case "fatal":
                throw SpeechCppError.workerFailed(Self.message(of: ready))
            default:
                throw SpeechCppError.workerFailed("unexpected message: \(ready["type"] as? String ?? "?")")
            }
        } catch {
            stop()
            throw error
        }
    }

    deinit { stop() }

    var isLoaded: Bool { lock.withLock { loaded } && process.isRunning }

    var memoryFootprint: Int {
        guard isLoaded else { return 0 }
        return ((try? modelFile.resourceValues(forKeys: [.fileSizeKey]))?.fileSize) ?? 0
    }

    /// ワーカーを終わらせて、モデルのメモリを OS に返す
    func unload() { stop() }

    private func stop() {
        lock.withLock { loaded = false }
        // 標準入力を閉じると、ワーカーは受けた依頼に答えてから終わる
        try? input.close()
        let process = process
        DispatchQueue.global().asyncAfter(deadline: .now() + 2) {
            if process.isRunning { process.terminate() }
        }
    }

    func transcribe(audio: [Float], sampleRate: Int, language: String?) -> String {
        (try? transcribeAudio(audio, sampleRate: sampleRate)) ?? ""
    }

    /// 音声を書き起こす。keywords は Haas のカスタム語彙で、keywordLines が作った行（「表記」か「表記=読み,読み」）。
    /// options は依頼に添える設定（transcript_mode など）。モデルが受け取らない設定を渡すとエラーになる
    func transcribeAudio(_ audio: [Float], sampleRate: Int, keywords: [String] = [], options: [String: String] = [:]) throws -> String {
        guard !audio.isEmpty else { return "" }
        do {
            return try request(audio, sampleRate: sampleRate, keywords: keywords, options: options)
        } catch SpeechCppError.workerFailed(let message) where !keywords.isEmpty && message.contains("keywords") {
            // 語彙を受け付けなかったときは、語彙なしで認識し直す（辞書の語のせいで書き起こせなくしない）
            NSLog("Koebumi: speech.cpp refused the keywords; retrying without them")
            return try request(audio, sampleRate: sampleRate, keywords: [], options: options)
        }
    }

    private func request(_ audio: [Float], sampleRate: Int, keywords: [String], options: [String: String]) throws -> String {
        guard isLoaded else { throw SpeechCppError.workerExited("") }
        nextID += 1
        let id = String(nextID)
        let duration = Double(audio.count) / Double(sampleRate)
        return try withTimeout(60 + duration) {
            for (seq, start) in stride(from: 0, to: audio.count, by: Self.chunkSamples).enumerated() {
                let chunk = audio[start..<min(start + Self.chunkSamples, audio.count)]
                try send(["type": "chunk", "id": id, "seq": seq, "pcm": Self.pcm16Base64(chunk)])
            }
            var transcribe: [String: Any] = ["type": "transcribe", "id": id, "sample_rate": sampleRate]
            transcribe.merge(options) { required, _ in required }
            if !keywords.isEmpty { transcribe["keywords"] = keywords.joined(separator: "\n") }
            try send(transcribe)
            while true {
                let message = try readMessage()
                let type = message["type"] as? String
                if type == "progress" { continue }
                // 依頼の id がない error は、こちらの書いた行が読めなかったということ
                guard let replyID = message["id"] as? String else {
                    throw SpeechCppError.workerFailed(Self.reason(of: message, sentKeywords: !keywords.isEmpty))
                }
                guard replyID == id else { continue }
                switch type {
                case "end": return message["text"] as? String ?? ""
                case "error": throw SpeechCppError.workerFailed(Self.reason(of: message, sentKeywords: !keywords.isEmpty))
                default: throw SpeechCppError.workerFailed("unexpected message: \(type ?? "?")")
                }
            }
        }
    }

    private func send(_ message: [String: Any]) throws {
        var line = try JSONSerialization.data(withJSONObject: message)
        line.append(0x0A)
        do {
            try input.write(contentsOf: line)
        } catch {
            throw SpeechCppError.workerExited(log.text)
        }
    }

    private func readMessage() throws -> [String: Any] {
        guard let line = output.next() else { throw SpeechCppError.workerExited(log.text) }
        guard let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else {
            throw SpeechCppError.workerFailed("a reply is not a JSON object")
        }
        return object
    }

    /// 返事が来なければワーカーを止める。止めると読み込み中の行が終わり、workerExited になる
    private func withTimeout<T>(_ seconds: TimeInterval, _ body: () throws -> T) throws -> T {
        let process = process
        var timedOut = false
        let lock = NSLock()
        let watchdog = DispatchWorkItem {
            lock.withLock { timedOut = true }
            if process.isRunning { process.terminate() }
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + seconds, execute: watchdog)
        defer { watchdog.cancel() }
        do {
            return try body()
        } catch {
            if lock.withLock({ timedOut }) {
                stop()
                throw SpeechCppError.timedOut
            }
            throw error
        }
    }

    /// モデルを読み込めなかった理由
    private static func message(of reply: [String: Any]) -> String { reason(of: reply, sentKeywords: false) }

    /// 失敗した理由。辞書の語を渡したときは、message に語がそのまま入ることがあり、エラーはログにも出るので、種類と項目の名前だけを使う
    static func reason(of reply: [String: Any], sentKeywords: Bool) -> String {
        let error = reply["error"] as? [String: Any]
        if !sentKeywords, let message = error?["message"] as? String { return message }
        let option = (error?["option"] as? String).map { " (\($0))" } ?? ""
        return (error?["code"] as? String ?? "error") + option
    }
}

extension SpeechCppModel {
    /// 16 ビットのリトルエンディアンにして base64 にする（ワーカーは x / 32768 として読む）
    static func pcm16Base64(_ samples: ArraySlice<Float>) -> String {
        var data = Data(capacity: samples.count * 2)
        for sample in samples {
            let value = Int16((max(-1, min(1, sample)) * 32767).rounded())
            withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
        }
        return data.base64EncodedString()
    }

    /// Haas に渡す語の数の上限。20 語では読み上げ 100 文の結果が 1 つも変わらず、60 語では言っていない語が入った
    /// （docs/research/2026-12-models/README.md）
    static let maxKeywords = 20

    /// 辞書の語を Haas の語彙の行にする。1 行に 1 語で、「=」の後に読みを「,」で区切って並べる（「ChatGPT=チャットジーピーティー」）。
    /// 区切りの文字を含む語は、表記と読みを取り違えるので渡さない。先頭から maxKeywords 語まで
    static func keywordLines(_ terms: [DictionaryTerm]) -> [String] {
        var seen = Set<String>()
        let separators = CharacterSet(charactersIn: "=＝,，、").union(.newlines)
        let lines: [String] = terms.compactMap { entry in
            let term = entry.term.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !term.isEmpty, term.rangeOfCharacter(from: separators) == nil, seen.insert(term).inserted else { return nil }
            let readings = entry.readings
            return readings.isEmpty ? term : term + "=" + readings.joined(separator: ",")
        }
        return Array(lines.prefix(maxKeywords))
    }
}

/// パイプから 1 行ずつ読む。行が届くまで待つ
final class LineReader: @unchecked Sendable {
    private let handle: FileHandle
    private var buffer = Data()

    init(_ handle: FileHandle) { self.handle = handle }

    /// 次の行。パイプが閉じたら nil
    func next() -> String? {
        while true {
            if let newline = buffer.firstIndex(of: 0x0A) {
                let line = buffer[buffer.startIndex..<newline]
                buffer.removeSubrange(buffer.startIndex...newline)
                return String(decoding: line, as: UTF8.self)
            }
            let chunk = handle.availableData
            if chunk.isEmpty { return nil }
            buffer.append(chunk)
        }
    }
}

/// 標準エラーの最後の数行
final class StderrTail: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()

    func append(_ chunk: Data) {
        lock.withLock {
            data.append(chunk)
            if data.count > 4096 { data = data.suffix(4096) }
        }
    }

    var text: String {
        let lines = lock.withLock { String(decoding: data, as: UTF8.self) }.split(separator: "\n")
        return lines.suffix(3).joined(separator: " / ")
    }
}
