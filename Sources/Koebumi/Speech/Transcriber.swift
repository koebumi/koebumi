import AVFoundation
import CoreMedia
import Foundation
import Speech

struct TranscriptionRequest {
    /// 話す言語（BCP-47）。先頭が主言語。
    var languages: [String]
    /// 辞書の単語（固有名詞・専門用語）
    var vocabulary: [String]
    /// 辞書に登録した語（新しく足した順）と、その聞き取られ方。読みを受け取るモデルや、画面から拾った語より辞書を優先するエンジンで使う
    var dictionary: [DictionaryTerm] = []
    /// 録音中の書き起こしの進み具合を受け取る（音声バーに出す）。録音中に書き起こすエンジンだけが呼ぶ
    var onLive: (@Sendable (LiveTranscriptEvent) -> Void)? = nil
}

/// 録音しながら書き起こすエンジンが知らせること
enum LiveTranscriptEvent: Equatable, Sendable {
    /// 書き起こしを始めた（届くまで、音声バーで末尾を光らせる）
    case transcribing
    /// ここまでに話した内容の書き起こし
    case partial(String)
    /// 確定した文と、その続きのまだ確定していない部分（Apple の音声認識）。続きは、この後の結果で書き換わることがある
    case progress(confirmed: String, tentative: String)
    /// 話し終えた後、残りまで書き起こした最後の文
    case final(String)
}

enum TranscriptionError: LocalizedError {
    case unsupportedLocale(String)
    case unsupportedModelLanguage(String, String)
    case modelNotDownloaded(String)
    case modelDownloading(String)
    case modelFailed(String, String)
    case modelUnloaded(String)
    /// モデルがないので代わりに使った Apple の音声認識も、失敗した
    case fallbackFailed(String, String)
    case missingKey(String)
    /// retryAfter は、サービスが返した「この秒数だけ待つように」という指示
    case http(Int, String, retryAfter: TimeInterval? = nil)
    case empty

    /// 手元にないので使えなかった、この Mac のモデルの名前
    var missingModel: String? {
        switch self {
        case .modelNotDownloaded(let model), .modelDownloading(let model): return model
        default: return nil
        }
    }

    var errorDescription: String? {
        switch self {
        case .unsupportedLocale(let l):
            return t("Apple の音声認識は \(Languages.name(l)) に対応していません。設定で別の言語かクラウドの音声認識を選んでください。",
                     "Apple speech recognition does not support \(Languages.name(l)). Choose another language or a cloud engine in Settings.")
        case .unsupportedModelLanguage(let model, let l):
            return t("\(model) は \(Languages.name(l)) に対応していません。設定 > AI エンジン で別のモデルを選んでください。",
                     "\(model) does not support \(Languages.name(l)). Choose another model in Settings > AI engines.")
        case .modelNotDownloaded(let model):
            return t("\(model) がまだダウンロードされていません（設定 > AI エンジン）", "\(model) is not downloaded yet (Settings > AI engines)")
        case .modelDownloading(let model):
            return t("\(model) をダウンロードしています。終わってからもう一度話してください", "\(model) is still downloading. Try again when it finishes")
        case .modelFailed(let model, let detail):
            return t("\(model) で認識できませんでした: ", "\(model) could not transcribe: ") + detail.prefix(200)
        case .modelUnloaded(let model):
            return t("\(model) が削除されたか、ほかのエンジンに切り替わったので、認識を止めました", "Stopped because \(model) was deleted or another engine was selected")
        case .fallbackFailed(let model, let detail):
            return t("\(model) のファイルがないので Apple の音声認識を使いましたが、認識できませんでした: ",
                     "The files for \(model) are missing, and Apple speech recognition could not transcribe either: ") + detail.prefix(200)
        case .missingKey(let name):
            return t("\(name) の API キーが未設定です（設定 > AI エンジン）", "\(name) API key is not set (Settings > AI engines)")
        case .http(let code, let body, _):
            return t("音声認識エラー (\(code)): ", "Transcription error (\(code)): ") + body.prefix(200)
        case .empty:
            return t("音声を認識できませんでした", "No speech was recognized")
        }
    }
}

/// 録音しながら逐次認識するセッション。append はオーディオスレッドから呼ばれる。
protocol TranscriptionSession: AnyObject, Sendable {
    func append(_ buffer: AVAudioPCMBuffer)
    func finish() async throws -> String
    func cancel()
}

protocol Transcriber: Sendable {
    /// 逐次認識に対応するエンジンはセッションを返す。非対応なら nil（録音後にまとめて認識）。
    func makeSession(_ request: TranscriptionRequest) async throws -> TranscriptionSession?
    func transcribe(_ audio: RecordedAudio, _ request: TranscriptionRequest) async throws -> String
}

enum TranscriberFactory {
    @MainActor
    static func make(settings: AppSettings, language: String) -> Transcriber {
        switch settings.sttProvider {
        case .apple:
            return AppleTranscriber(locale: language)
        case .local:
            return LocalModelTranscriber(model: settings.localSpeechModel, removeFillers: settings.removeFillersInTranscript)
        case .elevenLabs:
            return ElevenLabsTranscriber(baseURL: settings.sttBaseURL(.elevenLabs), model: settings.sttModel(.elevenLabs),
                                         apiKey: STTProvider.elevenLabs.keyAccount.flatMap { Keychain.get($0) },
                                         removeFillers: settings.removeFillersInTranscript)
        case .openai, .groq, .custom:
            let p = settings.sttProvider
            return OpenAICompatibleTranscriber(
                name: p.title,
                baseURL: settings.sttBaseURL(p),
                model: settings.sttModel(p),
                apiKey: p.keyAccount.flatMap { Keychain.get($0) },
                requiresKey: p != .custom,
                isOpenAI: p == .openai && settings.usesDefaultBaseURL(STTProvider.openai)
            )
        }
    }
}

// MARK: - Apple SpeechAnalyzer（オンデバイス）

struct AppleTranscriber: Transcriber {
    let locale: String

    func makeSession(_ request: TranscriptionRequest) async throws -> TranscriptionSession? {
        try await AppleSpeechSession.make(locale: locale, vocabulary: request.vocabulary, onLive: request.onLive)
    }

    func transcribe(_ audio: RecordedAudio, _ request: TranscriptionRequest) async throws -> String {
        let session = try await AppleSpeechSession.make(locale: locale, vocabulary: request.vocabulary)
        Self.feed(audio, to: session)
        return try await session.finish()
    }

    /// 語ごとの時刻を付けて書き起こす（ファイルの書き起こし）。話した「改行」は改行にしない
    func transcribeTimed(_ audio: RecordedAudio, _ request: TranscriptionRequest) async throws -> [TimedText] {
        let session = try await AppleSpeechSession.make(locale: locale, vocabulary: request.vocabulary, detectsLineBreaks: false)
        Self.feed(audio, to: session)
        return try await session.finishTimed()
    }

    private static func feed(_ audio: RecordedAudio, to session: AppleSpeechSession) {
        let chunk = 16000  // 1 秒ずつ流す
        var i = 0
        while i < audio.samples.count {
            let end = min(i + chunk, audio.samples.count)
            if let buf = AppleSpeechSession.buffer(from: Array(audio.samples[i..<end])) {
                session.append(buf)
            }
            i = end
        }
    }

    /// 言語の音声モデルがなければダウンロードする（設定画面から呼ぶ）
    static func ensureAssets(locale: String) async throws -> Bool {
        guard let supported = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: locale)) else { return false }
        let transcriber = SpeechTranscriber(locale: supported, preset: .transcription)
        if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
            try await request.downloadAndInstall()
        }
        return true
    }

    static func assetStatus(locale: String) async -> AssetInventory.Status {
        guard let supported = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: locale)) else { return .unsupported }
        return await AssetInventory.status(forModules: [SpeechTranscriber(locale: supported, preset: .transcription)])
    }
}

/// 時刻つきの認識結果の断片（秒）
struct TimedText: Equatable {
    var text: String
    var start: Double
    var end: Double
}

final class AppleSpeechSession: TranscriptionSession, @unchecked Sendable {
    private let analyzer: SpeechAnalyzer
    private let continuation: AsyncStream<AnalyzerInput>.Continuation
    private let analyzerFormat: AVAudioFormat
    private let converter: AVAudioConverter?
    private let resultTask: Task<[[TimedText]], Error>
    private let lineBreakTask: Task<[TimedText], Never>?
    private let unspaced: Bool
    private let onLive: (@Sendable (LiveTranscriptEvent) -> Void)?
    private let lock = NSLock()
    private var finished = false
    /// 録音中の表示。このセッションが手放されると一緒に手放され、表示用の認識を止める
    private let preview = LivePreviewFeed()

    private init(analyzer: SpeechAnalyzer, continuation: AsyncStream<AnalyzerInput>.Continuation, analyzerFormat: AVAudioFormat,
                 resultTask: Task<[[TimedText]], Error>, lineBreakTask: Task<[TimedText], Never>?, unspaced: Bool,
                 onLive: (@Sendable (LiveTranscriptEvent) -> Void)?) {
        self.analyzer = analyzer
        self.continuation = continuation
        self.analyzerFormat = analyzerFormat
        self.resultTask = resultTask
        self.lineBreakTask = lineBreakTask
        self.unspaced = unspaced
        self.onLive = onLive
        converter = AVAudioConverter(from: AudioRecorder.format, to: analyzerFormat)
    }

    /// finish も cancel もされずに手放されたら、認識を止める（止めないと裏で動き続ける）
    deinit {
        if !finished { cancel() }
    }

    /// onLive を渡すと、話している内容を録音中に知らせる（AppleLivePreview）。finish が返す文の認識は、渡しても渡さなくても変わらない
    static func make(locale identifier: String, vocabulary: [String], detectsLineBreaks: Bool = true,
                     onLive: (@Sendable (LiveTranscriptEvent) -> Void)? = nil) async throws -> AppleSpeechSession {
        guard let locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: identifier)) else {
            throw TranscriptionError.unsupportedLocale(identifier)
        }
        // .transcription と同じ設定に、改行の位置合わせ用の時刻を足したもの
        let transcriber = SpeechTranscriber(locale: locale, transcriptionOptions: [], reportingOptions: [], attributeOptions: [.audioTimeRange])
        if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
            try await request.downloadAndInstall()
        }
        var modules: [any SpeechModule] = [transcriber]
        let lineBreakDetector = detectsLineBreaks ? await makeLineBreakDetector(locale: locale, identifier: identifier) : nil
        if let lineBreakDetector { modules.append(lineBreakDetector) }

        let analyzer = SpeechAnalyzer(
            modules: modules,
            options: SpeechAnalyzer.Options(priority: .userInitiated, modelRetention: .processLifetime)
        )
        if !vocabulary.isEmpty {
            let context = AnalysisContext()
            context.contextualStrings[.general] = Array(vocabulary.prefix(100))
            try await analyzer.setContext(context)
        }
        let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: modules) ?? AudioRecorder.format
        let resultTask = Task<[[TimedText]], Error> {
            var segments: [[TimedText]] = []
            for try await result in transcriber.results {
                segments.append(Self.timedRuns(result.text, fallback: result.range))
            }
            return segments
        }
        let lineBreakTask = lineBreakDetector.map { detector in
            Task<[TimedText], Never> {
                var breaks: [TimedText] = []
                do {
                    for try await result in detector.results {
                        breaks += Self.timedRuns(result.text, fallback: result.range).filter { $0.text.contains("\n") }
                    }
                } catch {
                    NSLog("Koebumi: line break detection failed: \(error)")
                }
                return breaks
            }
        }
        let (stream, continuation) = AsyncStream<AnalyzerInput>.makeStream()
        do {
            try await analyzer.start(inputSequence: stream)
        } catch {
            continuation.finish()
            resultTask.cancel()
            lineBreakTask?.cancel()
            throw error
        }
        let session = AppleSpeechSession(analyzer: analyzer, continuation: continuation, analyzerFormat: format,
                                         resultTask: resultTask, lineBreakTask: lineBreakTask,
                                         unspaced: Languages.isUnspaced(identifier), onLive: onLive)
        if let onLive {
            session.startPreview(locale: locale, vocabulary: vocabulary, onLive: onLive)
        }
        return session
    }

    /// 録音中の表示のための認識を始める。入力する文を待たせないよう、準備を待たずに戻る。使えなければ、録音中の表示を出さないだけにする
    private func startPreview(locale: Locale, vocabulary: [String], onLive: @escaping @Sendable (LiveTranscriptEvent) -> Void) {
        preview.open()
        let format = analyzerFormat
        Task { [weak preview] in
            let made: AppleLivePreview?
            do {
                made = try await AppleLivePreview.make(locale: locale, vocabulary: vocabulary, format: format, onLive: onLive)
            } catch {
                NSLog("Koebumi: live preview unavailable: \(error)")
                made = nil
            }
            if let preview { preview.attach(made) } else { made?.stop() }
        }
    }

    /// SpeechTranscriber は日本語の「改行」と話した語を黙って捨てるので、改行の位置だけを DictationTranscriber で拾う。
    /// モデルが入っていなければ今回は使わず、次回のために裏でダウンロードしておく。
    private static func makeLineBreakDetector(locale: Locale, identifier: String) async -> DictationTranscriber? {
        guard Languages.isoCode(identifier) == "ja",
              let dictationLocale = await DictationTranscriber.supportedLocale(equivalentTo: locale) else { return nil }
        let detector = DictationTranscriber(locale: dictationLocale, contentHints: [], transcriptionOptions: [.punctuation],
                                            reportingOptions: [], attributeOptions: [.audioTimeRange])
        guard await AssetInventory.status(forModules: [detector]) == .installed else {
            Task.detached(priority: .utility) {
                if let request = try? await AssetInventory.assetInstallationRequest(supporting: [detector]) {
                    try? await request.downloadAndInstall()
                }
            }
            return nil
        }
        return detector
    }

    private static func timedRuns(_ text: AttributedString, fallback: CMTimeRange) -> [TimedText] {
        text.runs.map { run in
            let range = run.audioTimeRange ?? fallback
            return TimedText(text: String(text[run.range].characters), start: range.start.seconds, end: range.end.seconds)
        }
    }

    /// 認識結果をつなぎ、話した「改行」の位置に改行を入れる。
    /// 改行は、その時刻より後で終わる最初の語の前に入れる（SpeechTranscriber は捨てた語の時間を次の語に含めるため）。
    static func compose(_ segments: [[TimedText]], lineBreaks: [TimedText], unspaced: Bool) -> String {
        var breaks = lineBreaks.sorted { $0.start < $1.start }
        let all = segments.flatMap { $0 }
        var text = ""
        for (index, segment) in segments.enumerated() {
            var piece = ""
            for run in segment {
                while let b = breaks.first, run.end > b.start + 0.3 {
                    breaks.removeFirst()
                    // 認識結果にも「改行」が残っていれば、それを改行にする処理に任せる
                    let spokenWord = all.contains { $0.text.contains("改行") && $0.end > b.start - 0.5 && $0.start < b.end + 0.5 }
                    guard !spokenWord, !(text + piece).trimmingCharacters(in: .whitespaces).isEmpty else { continue }
                    let newline = b.text.filter(\.isNewline)
                    if piece.isEmpty {
                        text = text.trimmingCharacters(in: .whitespaces) + newline
                    } else {
                        piece = piece.trimmingCharacters(in: .whitespaces) + newline
                    }
                }
                piece += run.text
            }
            text = index == 0 ? piece.trimmingCharacters(in: .whitespaces) : join(text, piece, unspaced: unspaced)
        }
        return text
    }

    static func join(_ a: String, _ b: String, unspaced: Bool) -> String {
        let b = b.trimmingCharacters(in: .whitespaces)
        if a.isEmpty { return b }
        if b.isEmpty { return a }
        if unspaced || a.last?.isWhitespace == true || a.last?.isNewline == true { return a + b }
        return a + " " + b
    }

    static func buffer(from samples: [Float]) -> AVAudioPCMBuffer? {
        guard let buf = AVAudioPCMBuffer(pcmFormat: AudioRecorder.format, frameCapacity: AVAudioFrameCount(samples.count)) else { return nil }
        buf.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { src in
            buf.floatChannelData![0].update(from: src.baseAddress!, count: samples.count)
        }
        return buf
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        lock.withLock {
            guard !finished else { return }
            feed(buffer)
        }
    }

    /// lock を持った状態で呼ぶ
    private func feed(_ buffer: AVAudioPCMBuffer) {
        if analyzerFormat == AudioRecorder.format {
            send(buffer)
            return
        }
        guard let converter else { return }
        let ratio = analyzerFormat.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 32
        guard let out = AVAudioPCMBuffer(pcmFormat: analyzerFormat, frameCapacity: capacity) else { return }
        var consumed = false
        var error: NSError?
        converter.convert(to: out, error: &error) { _, status in
            if consumed {
                status.pointee = .noDataNow
                return nil
            }
            consumed = true
            status.pointee = .haveData
            return buffer
        }
        if error == nil, out.frameLength > 0 {
            send(out)
        }
    }

    private func send(_ buffer: AVAudioPCMBuffer) {
        continuation.yield(AnalyzerInput(buffer: buffer))
        preview.append(buffer)
    }

    /// 話し終わりに足す無音。キーを離した直後で音声が途切れても、最後の語と句点まで確定させる。
    static let trailingSilence: TimeInterval = 0.5

    func finish() async throws -> String {
        let segments = try await finishSegments()
        let lineBreaks = await lineBreakTask?.value ?? []
        let text = Self.compose(segments, lineBreaks: lineBreaks, unspaced: unspaced).trimmingCharacters(in: .whitespacesAndNewlines)
        // AI で整えている間、音声バーに最後まで書き起こした文を出す
        onLive?(.final(text))
        return text
    }

    /// finish と同じ認識の結果を、語ごとの時刻を付けたまま返す
    func finishTimed() async throws -> [TimedText] {
        let segments = try await finishSegments()
        guard !unspaced else { return segments.flatMap { $0 } }
        // 空白で区切る言語では、確定した部分どうしの間に空白を入れる
        return segments.enumerated().flatMap { i, segment in
            i > 0 && segment.first?.text.first?.isWhitespace == false
                ? [TimedText(text: " " + segment[0].text, start: segment[0].start, end: segment[0].end)] + segment.dropFirst() : segment
        }
    }

    private func finishSegments() async throws -> [[TimedText]] {
        lock.withLock {
            guard !finished else { return }
            finished = true
            if let silence = Self.buffer(from: [Float](repeating: 0, count: Int(Self.trailingSilence * AudioRecorder.format.sampleRate))) {
                feed(silence)
            }
        }
        // 話し終えた後の認識と取り合わないよう、録音中の表示をやめる
        preview.stop()
        continuation.finish()
        try await analyzer.finalizeAndFinishThroughEndOfInput()
        return try await resultTask.value
    }

    func cancel() {
        lock.withLock { finished = true }
        preview.stop()
        continuation.finish()
        resultTask.cancel()
        lineBreakTask?.cancel()
        let analyzer = analyzer
        Task { await analyzer.cancelAndFinishNow() }
    }
}

/// 録音中の表示のためだけの認識
protocol LivePreview: Sendable {
    func append(_ buffer: AVAudioPCMBuffer)
    func stop()
}

/// 録音中の表示のための認識に音声を渡す。認識の準備ができるまでは溜めておく。
/// 止めるか、これ自体が手放されると、認識も止める。止めた後に準備ができた認識は、使わずに止める
final class LivePreviewFeed: @unchecked Sendable {
    private enum State {
        case off
        case waiting([AVAudioPCMBuffer])
        case running(LivePreview)
    }

    private let lock = NSLock()
    private var state = State.off

    deinit { stop() }

    /// 認識の準備を始めた。attach までの音声を溜める
    func open() {
        lock.withLock { state = .waiting([]) }
    }

    /// 準備ができた認識を取り付ける。nil なら（使えなかったら）、溜めるのをやめる
    func attach(_ preview: LivePreview?) {
        let attached = lock.withLock {
            guard case .waiting(let buffers) = state else { return false }
            if let preview {
                buffers.forEach(preview.append)
                state = .running(preview)
            } else {
                state = .off
            }
            return true
        }
        if !attached { preview?.stop() }
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        lock.withLock {
            switch state {
            case .off: break
            case .waiting(var buffers):
                state = .off
                buffers.append(buffer)
                state = .waiting(buffers)
            case .running(let preview): preview.append(buffer)
            }
        }
    }

    func stop() {
        let running: LivePreview? = lock.withLock {
            defer { state = .off }
            if case .running(let preview) = state { return preview }
            return nil
        }
        running?.stop()
    }
}

/// Apple の音声認識で、話している内容を録音中に出すためだけの認識。
///
/// 入力する文の認識（AppleSpeechSession）とは別の SpeechAnalyzer で動かす。確定前の結果を早く受け取る fastResults は精度と引き換えで、
/// 入力する文にも使うと、日本語の 52 発話で字の誤りが 14.9% から 17.6% に増えた。fastResults を付けないと、続けて話したときに
/// 最初の字が出るまで 10 秒以上かかる。同じ SpeechAnalyzer に 2 つ目として足すと、入力する文まで変わった。
private final class AppleLivePreview: LivePreview, @unchecked Sendable {
    private let analyzer: SpeechAnalyzer
    private let continuation: AsyncStream<AnalyzerInput>.Continuation
    private let resultTask: Task<Void, Never>

    private init(analyzer: SpeechAnalyzer, continuation: AsyncStream<AnalyzerInput>.Continuation, resultTask: Task<Void, Never>) {
        self.analyzer = analyzer
        self.continuation = continuation
        self.resultTask = resultTask
    }

    /// 渡す音声の形式（format）を受け取れなければ nil
    static func make(locale: Locale, vocabulary: [String], format: AVAudioFormat,
                     onLive: @escaping @Sendable (LiveTranscriptEvent) -> Void) async throws -> AppleLivePreview? {
        let transcriber = SpeechTranscriber(locale: locale, transcriptionOptions: [], reportingOptions: [.volatileResults, .fastResults],
                                            attributeOptions: [])
        guard await transcriber.availableCompatibleAudioFormats.contains(format) else { return nil }
        let analyzer = SpeechAnalyzer(modules: [transcriber], options: SpeechAnalyzer.Options(priority: .utility, modelRetention: .processLifetime))
        if !vocabulary.isEmpty {
            let context = AnalysisContext()
            context.contextualStrings[.general] = Array(vocabulary.prefix(100))
            try await analyzer.setContext(context)
        }
        let unspaced = Languages.isUnspaced(locale.identifier(.bcp47))
        let resultTask = Task {
            var transcript = ProgressiveTranscript(unspaced: unspaced)
            do {
                for try await result in transcriber.results {
                    guard !Task.isCancelled else { return }
                    transcript.receive(String(result.text.characters), start: result.range.start.seconds, end: result.range.end.seconds,
                                       isFinal: result.isFinal)
                    onLive(.progress(confirmed: transcript.confirmed, tentative: transcript.tentative))
                }
            } catch {
                if !Task.isCancelled { NSLog("Koebumi: live preview stopped: \(error)") }
            }
        }
        let (stream, continuation) = AsyncStream<AnalyzerInput>.makeStream()
        do {
            try await analyzer.start(inputSequence: stream)
        } catch {
            continuation.finish()
            resultTask.cancel()
            throw error
        }
        return AppleLivePreview(analyzer: analyzer, continuation: continuation, resultTask: resultTask)
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        continuation.yield(AnalyzerInput(buffer: buffer))
    }

    func stop() {
        resultTask.cancel()
        continuation.finish()
        let analyzer = analyzer
        Task { await analyzer.cancelAndFinishNow() }
    }
}

// MARK: - OpenAI 互換の音声認識 API（OpenAI / Groq / ローカルの Whisper サーバー）

struct OpenAICompatibleTranscriber: Transcriber {
    let name: String
    let baseURL: String
    let model: String
    let apiKey: String?
    let requiresKey: Bool
    /// OpenAI の API に直接つないでいるか。keywords[] と languages[] は、互換サーバーが受け取るとは限らない
    let isOpenAI: Bool

    func makeSession(_ request: TranscriptionRequest) async throws -> TranscriptionSession? { nil }

    func transcribe(_ audio: RecordedAudio, _ request: TranscriptionRequest) async throws -> String {
        if requiresKey && (apiKey ?? "").isEmpty { throw TranscriptionError.missingKey(name) }
        guard let url = URL(string: baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/audio/transcriptions") else {
            throw TranscriptionError.http(0, "invalid URL")
        }
        let wav = WAV.encode(audio.normalized())
        var headers: [String: String] = [:]
        if let apiKey, !apiKey.isEmpty { headers["Authorization"] = "Bearer \(apiKey)" }
        let (status, data, retryAfter) = try await Self.form(model: model, request: request, isOpenAI: isOpenAI).post(to: url, headers: headers, wav: wav)
        return try MultipartForm.transcript(status: status, data: data, retryAfter: retryAfter)
    }

    /// 送る項目を組み立てる
    static func form(model: String, request: TranscriptionRequest, isOpenAI: Bool) -> MultipartForm {
        var form = MultipartForm(fields: [.init("model", model), .init("response_format", "json")])
        if isOpenAI, takesKeywords(model) {
            // gpt-transcribe は、辞書を keywords、話す言語を languages で受け取る。languages は language の代わりなので、両方は送らない
            form.fields += keywords(request).map { .init("keywords[]", $0) }
            form.fields += expectedLanguages(request.languages).map { .init("languages[]", $0) }
            return form
        }
        form.fields.append(.init("temperature", "0"))
        // 話す言語が 1 つだけなら指定する。複数なら自動判定に任せる（混在した発話にも対応）。
        if request.languages.count == 1, let lang = request.languages.first {
            form.fields.append(.init("language", Languages.isoCode(lang)))
        }
        if !request.vocabulary.isEmpty {
            form.fields.append(.init("prompt", request.vocabulary.prefix(60).joined(separator: ", ")))
        }
        return form
    }

    /// macOS の言語コードのうち、ISO 639-1 では別の書き方をするもの（nb は Whisper の一覧に合わせて no にする）
    private static let isoCodes639_1 = ["fil": "tl", "nb": "no"]
    /// OpenAI の説明に名前が出ている 3 文字のコード（https://developers.openai.com/api/docs/guides/speech-to-text の Supported languages）
    private static let namedISO639_3: Set<String> = ["eng", "spa", "yue", "cmn"]

    /// languages[] に送るコード。対応していないコードが 1 つでもあると依頼全体が断られるので、
    /// 2 文字に直せず、OpenAI の説明にもない言語が混ざっていたら、何も送らずに自動判定に任せる
    static func expectedLanguages(_ languages: [String]) -> [String] {
        var codes: [String] = []
        for code in languageCodes(languages) {
            let code = isoCodes639_1[code] ?? code
            guard code.count == 2 || namedISO639_3.contains(code) else { return [] }
            if !codes.contains(code) { codes.append(code) }
        }
        return codes
    }

    static func takesKeywords(_ model: String) -> Bool { model == "gpt-transcribe" || model.hasPrefix("gpt-transcribe-") }

    /// 「<」「>」と改行を含む語が 1 つでもあると、依頼全体が断られるので除く
    private static func keywords(_ request: TranscriptionRequest) -> [String] {
        Array(request.dictionaryFirst.map(\.term)
            .filter { $0.rangeOfCharacter(from: CharacterSet(charactersIn: "<>").union(.newlines)) == nil }
            .prefix(100))
    }

    /// 同じ言語の地域違い（en-US と en-GB）は 1 つにまとめる
    static func languageCodes(_ languages: [String]) -> [String] {
        var seen = Set<String>()
        return languages.map(Languages.isoCode).filter { seen.insert($0).inserted }
    }
}

// MARK: - ElevenLabs（Scribe）

/// ElevenLabs の音声認識。OpenAI 互換ではないので、専用の形で送る（https://elevenlabs.io/docs/api-reference/speech-to-text/convert）
struct ElevenLabsTranscriber: Transcriber {
    let baseURL: String
    let model: String
    let apiKey: String?
    /// 「えーと」などのフィラーと言い直しを除いて書き起こす
    let removeFillers: Bool

    func makeSession(_ request: TranscriptionRequest) async throws -> TranscriptionSession? { nil }

    func transcribe(_ audio: RecordedAudio, _ request: TranscriptionRequest) async throws -> String {
        guard let apiKey, !apiKey.isEmpty else { throw TranscriptionError.missingKey(STTProvider.elevenLabs.title) }
        guard let url = URL(string: baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/speech-to-text") else {
            throw TranscriptionError.http(0, "invalid URL")
        }
        let form = Self.form(model: model, request: request, removeFillers: removeFillers)
        let (status, data, retryAfter) = try await form.post(to: url, headers: ["xi-api-key": apiKey], wav: WAV.encode(audio.normalized()))
        return try MultipartForm.transcript(status: status, data: data, retryAfter: retryAfter)
    }

    static func form(model: String, request: TranscriptionRequest, removeFillers: Bool) -> MultipartForm {
        var form = MultipartForm(fields: [
            .init("model_id", model),
            // 「（笑い）」のような音の説明を文に入れない
            .init("tag_audio_events", "false"),
            .init("no_verbatim", removeFillers ? "true" : "false"),
        ])
        let languages = OpenAICompatibleTranscriber.languageCodes(request.languages)
        // 2 つ目からの言語を受け取るのは Scribe v3 だけ。ほかのモデルで複数の言語を話すなら、先頭の言語に固定せず自動判定に任せる
        if let first = languages.first, languages.count == 1 || model.hasPrefix("scribe_v3") {
            form.fields.append(.init("language_code", first))
            form.fields += languages.dropFirst().map { .init("secondary_language_codes", $0) }
        }
        form.fields += keyterms(request).map { .init("keyterms", $0) }
        return form
    }

    /// 1 語は 50 文字・5 単語まで。使えない記号を含む語は除く。
    /// 100 語を超えると短い音声でも 20 秒分の料金がかかるので、100 語までにする
    private static func keyterms(_ request: TranscriptionRequest) -> [String] {
        Array(request.dictionaryFirst.map(\.term)
            .filter {
                $0.count <= 50 && $0.split(whereSeparator: \.isWhitespace).count <= 5
                    && $0.rangeOfCharacter(from: CharacterSet(charactersIn: "<>{}[]\\").union(.newlines)) == nil
            }
            .prefix(100))
    }
}
