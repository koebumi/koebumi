// モデルは Sendable ではないが、認識は専用のキューの上でしか呼ばないので、キューに渡すときの警告は出さない
@preconcurrency import AudioCommon
import AVFoundation
import Combine
import CohereTranscribeASR
import Foundation
import MLX
import MossTranscribe
@preconcurrency import NemotronStreamingASR
import Qwen3ASR
import Synchronization
import WhisperASR

// MARK: - モデルのファイル

extension LocalSpeechModel {
    /// モデルのファイルを置くフォルダ（~/Library/Application Support/Koebumi/qwen3-speech/models/<repo>）。
    /// speech-swift の置き場所を、起動したときに LocalModelLocation.activate で Application Support に変えている
    var cacheDirectory: URL? {
        try? HuggingFaceDownloader.getCacheDirectory(for: repo)
    }

    /// ダウンロードと読み込みが一度でも終わったら置く印。名前は Speak だったころのまま（変えると、ダウンロード済みのモデルを取り直すことになる）
    static let readyMarkerName = ".speak-ready"

    private var readyMarker: URL? {
        cacheDirectory?.appendingPathComponent(Self.readyMarkerName)
    }

    var isDownloaded: Bool {
        cacheDirectory.map(isReady) ?? false
    }

    /// 印と重みの両方で判定する。重みがあるだけでは、途中で止まったダウンロード（トークナイザーや CoreML の残りのファイルがない）と見分けられない。
    /// 印だけが残って重みが 1 つでも消えていたら、読み込めないので「ない」とする。録音の開始時に呼ぶので、ファイルがあるかだけを見る
    func isReady(in directory: URL) -> Bool {
        let fm = FileManager.default
        let exists = { (name: String) in fm.fileExists(atPath: directory.appendingPathComponent(name).path) }
        guard exists(Self.readyMarkerName) else { return false }
        if let requiredWeights { return requiredWeights.allSatisfy(exists) }
        // 今の重みは 1 つなので、索引を読まずに済ませる
        return exists("model.safetensors") || HuggingFaceDownloader.weightsExist(in: directory)
    }

    /// 読み込みに要る重み。1 つでも欠けると読み込めない。nil なら、公開されている重みが 1 つか、索引に書かれた分割のもの
    var requiredWeights: [String]? {
        switch self {
        case .whisperTurbo:
            return ["MelSpectrogram", "AudioEncoder", "TextDecoder", "TextDecoderContextPrefill"].map { "\($0).mlmodelc/weights/weight.bin" }
        case .nemotron: return ["encoder", "decoder", "joint"].map { "\($0).mlmodelc/weights/weight.bin" }
        case .moss: return ["audio_encoder.safetensors", "decoder.safetensors"]
        case .granite: return ["model.safetensors"]
        case .haas, .haas15, .kanaria: return speechCppFile.map { [$0] }
        case .qwen3Small, .qwen3Large, .cohere: return nil
        }
    }

    func markReady() {
        guard let marker = readyMarker else { return }
        FileManager.default.createFile(atPath: marker.path, contents: nil)
    }

    /// 途中まで取ってきたファイルが残っているか。フォルダは置き場所を調べるだけでも作られるので、中のファイルを見る
    var hasPartialFiles: Bool {
        guard !isDownloaded, let dir = cacheDirectory else { return false }
        return Self.containsFile(dir)
    }

    static func containsFile(_ dir: URL) -> Bool {
        guard let files = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: [.isRegularFileKey]) else { return false }
        return files.contains { file in
            guard let url = file as? URL, url.lastPathComponent != ".DS_Store" else { return false }
            return (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true
        }
    }

    func deleteFiles() throws {
        guard let dir = cacheDirectory, FileManager.default.fileExists(atPath: dir.path) else { return }
        try FileManager.default.removeItem(at: dir)
    }

    /// 重みを読み込む。offline が false なら、無いファイルを Hugging Face から取ってくる。
    fileprivate func load(offline: Bool, progress: @escaping @Sendable (Double) -> Void) async throws -> SpeechRecognitionModel {
        switch self {
        case .qwen3Small, .qwen3Large:
            return try await Qwen3ASRModel.fromPretrained(modelId: repo, offlineMode: offline) { p, _ in progress(p) }
        case .moss:
            return try await MossMLXModel.fromPretrained(modelId: repo, offlineMode: offline) { p, _ in progress(p) }
        case .whisperTurbo:
            return try await WhisperASRModel.fromPretrained(modelId: repo, offlineMode: offline) { p, _ in progress(p) }
        case .cohere:
            return try await CohereTranscribeModel.fromPretrained(repo, offlineMode: offline) { progress($0) }
        case .nemotron:
            // Nemotron の fromPretrained はオフラインの指定を受け取らないので、ダウンロード済みなら手元のファイルだけで読み込む
            if offline, let dir = cacheDirectory {
                return try await NemotronStreamingASRModel.fromLocal(bundleDir: dir) { p, _ in progress(p) }
            }
            return try await NemotronStreamingASRModel.fromPretrained(modelId: repo) { p, _ in progress(p) }
        case .haas, .haas15, .kanaria:
            return try await SpeechCppModel.load(repo: repo, file: speechCppFile!, offline: offline, progress: progress)
        case .granite:
            return try await GraniteSpeechCTCModel.fromPretrained(modelId: repo, offlineMode: offline, progress: progress)
        }
    }
}

// MARK: - 読み込んだモデル

/// モデルのファイルの扱い。テストでは本物のファイルに触らないものに差し替える。
struct LocalModelFiles: Sendable {
    var isDownloaded: @Sendable (LocalSpeechModel) -> Bool
    /// 途中まで取ってきたファイルが残っているか
    var hasPartialFiles: @Sendable (LocalSpeechModel) -> Bool
    /// offline が false なら、無いファイルを Hugging Face から取ってくる
    var load: @Sendable (LocalSpeechModel, _ offline: Bool, _ progress: @escaping @Sendable (Double) -> Void) async throws -> SpeechRecognitionModel
    var markReady: @Sendable (LocalSpeechModel) -> Void
    var delete: @Sendable (LocalSpeechModel) throws -> Void
    /// 読み込んだモデルを手放して、メモリを OS に返す
    var unload: @Sendable (SpeechRecognitionModel) -> Void

    static let live = LocalModelFiles(
        isDownloaded: { $0.isDownloaded },
        hasPartialFiles: { $0.hasPartialFiles },
        load: { try await $0.load(offline: $1, progress: $2) },
        markReady: { $0.markReady() },
        delete: { try $0.deleteFiles() },
        unload: { LocalSpeechRuntime.unload($0) }
    )
}

/// 読み込んだモデルを 1 つだけ持つ。別のモデルに切り替えたら前のモデルを手放してメモリを空ける。
actor LocalSpeechRuntime {
    static let shared = LocalSpeechRuntime()

    /// 認識は数百ミリ秒〜数秒かかり、Whisper は中で別のタスクの完了を待つ。並行処理用のスレッドを塞がないよう専用のキューで動かす。
    private static let inferenceQueue = DispatchQueue(label: "io.github.koebumi.local-speech", qos: .userInitiated)

    private let files: LocalModelFiles
    private var loaded: (id: LocalSpeechModel, model: SpeechRecognitionModel)?
    private var loading: (id: LocalSpeechModel, task: Task<SpeechRecognitionModel, Error>)?
    /// ダウンロード中のモデル。読み込み中のモデルとは別に持ち、ほかのモデルを読み込んでもダウンロード中だと分かるようにする。
    private var downloading: Set<LocalSpeechModel> = []
    /// 設定で選んでいるモデル。ダウンロードが終わったモデルは、これと同じときだけ読み込んだままにする。
    private var selected: LocalSpeechModel?

    init(files: LocalModelFiles = .live) {
        self.files = files
    }

    /// ダウンロード済みのモデルを読み込む
    func model(_ id: LocalSpeechModel) async throws -> SpeechRecognitionModel {
        if let loaded, loaded.id == id {
            if Self.isUsable(loaded.model) { return loaded.model }
            // 認識のプロセスが止まっていたら読み込み直す
            unloadCurrent()
        }
        // ダウンロードが終わるまで録音の結果を待たせない
        if downloading.contains(id) { throw TranscriptionError.modelDownloading(id.title) }
        if let loading, loading.id == id { return try checked(await loading.task.result, id) }
        guard files.isDownloaded(id) else { throw TranscriptionError.modelNotDownloaded(id.title) }
        unloadCurrent()
        let task = Task { [files] in try await files.load(id, true) { _ in } }
        loading = (id, task)
        defer { if loading?.id == id { loading = nil } }
        let result = await task.result
        do {
            let model = try checked(result, id)
            loaded = (id, model)
            return model
        } catch {
            // 読み込んでいる間に削除されていたら、使わずに手放す
            if case .success(let model) = result { files.unload(model) }
            throw error
        }
    }

    /// 読み込んでいる間にファイルが消えていたら、読み込めていても失敗していても「ない」と伝える。
    /// 録音の開始時に始めた読み込みに、話し終えた後の認識が相乗りしたときも、同じ理由を受け取れるようにする
    private func checked(_ result: Result<SpeechRecognitionModel, Error>, _ id: LocalSpeechModel) throws -> SpeechRecognitionModel {
        guard files.isDownloaded(id) else { throw TranscriptionError.modelNotDownloaded(id.title) }
        return try result.get()
    }

    /// Hugging Face から取ってきて、読み込めることを確かめる。選んでいるモデルなら、そのまま認識に使う。
    /// 使っているモデルは読み込んだまま残すので、ダウンロード中に話しても読み込み直しを待たせない。
    /// 呼び出したタスクを取り消すと止まる。途中のファイルは残り、次に呼んだときに続きから取ってくる。
    func download(_ id: LocalSpeechModel, progress: @escaping @Sendable (Double) -> Void) async throws {
        guard downloading.insert(id).inserted else { throw TranscriptionError.modelDownloading(id.title) }
        defer { downloading.remove(id) }
        let model = try await files.load(id, false, progress)
        // 読み込みは取り消しを見ないので、終わってから確かめる。取り消されていたら、ダウンロード済みの印を付けない
        if Task.isCancelled {
            files.unload(model)
            throw CancellationError()
        }
        files.markReady(id)
        if selected == id {
            unloadCurrent()
            loaded = (id, model)
        } else {
            // 読み込めることを確かめただけなので手放す
            files.unload(model)
        }
    }

    /// 録音を始めたときに読み込んでおく（話し終えてから読み込むと、その分だけ待たせる）
    nonisolated func prewarm(_ id: LocalSpeechModel) {
        guard files.isDownloaded(id) else { return }
        Task { _ = try? await model(id) }
    }

    /// 削除したモデルを手放す
    func release(_ id: LocalSpeechModel) {
        if loaded?.id == id { unloadCurrent() }
    }

    /// モデルを手放してファイルを消す。途中でほかの処理に移らないので、手放してから消すまでの間に、ファイルの書き起こしが読み込み直すことはない
    func delete(_ id: LocalSpeechModel) throws {
        release(id)
        try files.delete(id)
    }

    /// 読み込んだモデルを手放す
    private func unloadCurrent() {
        guard let model = loaded?.model else { return }
        loaded = nil
        files.unload(model)
    }

    /// 設定で選んでいるモデルだけを読み込んだままにする。nil ならすべて手放す（別のエンジンを選んだとき）。
    nonisolated func keepLoaded(_ id: LocalSpeechModel?) {
        Task { await retain(id) }
    }

    func retain(_ id: LocalSpeechModel?) async {
        selected = id
        // まだダウンロードしていないモデルを選んだときも、前のモデルは手放す
        if loaded?.id != id { unloadCurrent() }
        guard let id, loading?.id != id, files.isDownloaded(id) else { return }
        _ = try? await model(id)
    }

    /// Nemotron で録音しながら書き起こすセッションを作る。モデルとセッションは認識用のキューの上でだけ触る
    func nemotronSession(_ id: LocalSpeechModel, languages: [String], vocabulary: [String],
                         onLive: (@Sendable (LiveTranscriptEvent) -> Void)?) async throws -> NemotronLiveSession {
        guard let nemotron = try await model(id) as? NemotronStreamingASRModel else {
            throw TranscriptionError.modelFailed(id.title, "not a streaming model")
        }
        let language = id.languageHint(for: languages)
        let boosting = Self.wordBoosting(Array(vocabulary.prefix(60)))
        let queue = Self.inferenceQueue
        let session = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<UncheckedBox<StreamingSession>, Error>) in
            queue.async {
                continuation.resume(with: Result { UncheckedBox(try nemotron.createSession(language: language, wordBoosting: boosting)) })
            }
        }
        return NemotronLiveSession(session: session.value, title: id.title, queue: queue, onLive: onLive)
    }

    func transcribe(_ audio: RecordedAudio, with id: LocalSpeechModel, request: TranscriptionRequest, removeFillers: Bool) async throws -> String {
        let languages = request.languages
        if let lang = id.unsupportedLanguage(in: languages) { throw TranscriptionError.unsupportedModelLanguage(id.title, lang) }
        let model = try await model(id)
        let samples = audio.samples
        let sampleRate = Int(audio.sampleRate)
        let language = id.languageHint(for: languages)
        // 辞書の単語を渡すと、その表記で書き起こしやすくなる。Qwen3-ASR は文脈として、MOSS は指示文の末尾のホットワードとして渡す。
        // Nemotron は、デコードのときにその語を出やすくする（語彙のブースト）。
        // Haas v1.5 には、辞書に登録した語だけを読みと一緒に 20 語まで渡す（speechCppKeywords）。60 語渡すと、言っていない語を書くことがあった
        let terms = Array(request.vocabulary.prefix(60))
        let keywords = id.speechCppKeywords(request)
        let options = id.speechCppOptions(removeFillers: removeFillers)
        let context = terms.isEmpty ? nil : terms.joined(separator: ", ")
        // 短い発話や無音のとき、モデルが文脈の語の並びをそのまま書き出すことがある（続けて同じ語を繰り返すこともある）。
        // 先頭を削るだけでは繰り返しが残るので、文脈なしで認識し直す。
        // Qwen3-ASR 0.6B は、話した名前の代わりに文脈の名前を書くことがある（わたなべさん → 矢野さん。1.7B では起きなかった）。
        // 敬称の前に文脈の語があれば文脈なしでも認識し、そこにその語の読みがなければ、文脈なしの結果を使う
        let checksNames = id == .qwen3Small
        func withContext(_ run: (String?) throws -> String) rethrows -> String {
            let text = try run(context)
            if Self.echoesContext(text, terms: terms) { return try run(nil) }
            let names = checksNames ? Self.namesFromContext(in: text, terms: terms) : []
            guard !names.isEmpty else { return text }
            let plain = try run(nil)
            return plain.isEmpty || names.allSatisfy({ Self.heard($0, in: plain) }) ? text : plain
        }
        let cancelled = Mutex(false)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                Self.inferenceQueue.async {
                    do {
                        // 順番を待っている間に取り消された仕事は、認識せずに抜ける
                        if cancelled.withLock({ $0 }) { throw CancellationError() }
                        // 順番を待っている間に手放されたモデルでは認識しない（Qwen3-ASR は、エラーではなく空の文を返す）
                        guard Self.isUsable(model) else { throw TranscriptionError.modelUnloaded(id.title) }
                        let text: String
                        if let qwen = model as? Qwen3ASRModel {
                            // ライブラリは録音全体を一度に書き起こし、448 トークンで切る。15 秒を超えると同じ 3 トークンの並びも禁じるので、
                            // 言い回しが繰り返されると 2 回目から崩れる。この制限は外し、30 秒以内に区切って順に書き起こす。
                            // 15 秒で区切ると、文の途中の区切りに「。」が入ることが増えた。
                            let parts = audio.split(maxDuration: 30).filter { !$0.isSilent }.map { part in
                                withContext {
                                    qwen.transcribe(audio: part.samples, sampleRate: sampleRate, options: Qwen3DecodingOptions(
                                        maxTokens: Self.maxTokens(for: part.duration), language: language, context: $0,
                                        longInputThresholdSeconds: .infinity))
                                }
                            }
                            text = Self.joinTranscripts(parts)
                        } else if let moss = model as? MossMLXModel {
                            // MOSS の transcribe は失敗を空の文字列にして返すので、エラーを投げる transcribeDetailed を使う
                            text = try withContext { context in
                                let instruction = MossMLXModel.defaultInstruction + (context.map { "热词提示：" + $0 } ?? "")
                                return try moss.transcribeDetailed(audio: samples, sampleRate: sampleRate, instruction: instruction).text
                            }
                        } else if let whisper = model as? WhisperASRModel {
                            // Whisper の transcribe も失敗を空の文字列にして返すので、エラーを投げる transcribeAudio を待つ
                            text = try Self.wait { try await whisper.transcribeAudio(samples, sampleRate: sampleRate, language: language) }
                        } else if let nemotron = model as? NemotronStreamingASRModel {
                            text = Self.tidySpaces(try nemotron.transcribeAudio(samples, sampleRate: sampleRate, language: language,
                                                                                wordBoosting: Self.wordBoosting(terms)))
                        } else if let cpp = model as? SpeechCppModel {
                            // Haas などの FastConformer は、いくつもの文を含む長い区間をまとめて渡すと、文が丸ごと抜けることがある（speech.cpp の docs/models/fastconformer.md）。
                            // Qwen3-ASR と同じく、30 秒以内に区切って順に書き起こす
                            let parts = try audio.split(maxDuration: 30).filter { !$0.isSilent }.map { part in
                                try cpp.transcribeAudio(part.samples, sampleRate: sampleRate, keywords: keywords, options: options)
                            }
                            text = Self.joinTranscripts(parts)
                        } else if let granite = model as? GraniteSpeechCTCModel {
                            text = try granite.transcribeAudio(samples, sampleRate: sampleRate)
                        } else {
                            text = model.transcribe(audio: samples, sampleRate: sampleRate, language: language)
                        }
                        continuation.resume(returning: text.trimmingCharacters(in: .whitespacesAndNewlines))
                    } catch let error where error is TranscriptionError || error is CancellationError {
                        continuation.resume(throwing: error)
                    } catch {
                        continuation.resume(throwing: TranscriptionError.modelFailed(id.title, error.localizedDescription))
                    }
                }
            }
        } onCancel: {
            cancelled.withLock { $0 = true }
        }
    }
}

extension LocalSpeechRuntime {
    /// 手放したモデルや、認識のプロセスが止まったモデルではないか
    static func isUsable(_ model: SpeechRecognitionModel) -> Bool {
        (model as? ModelMemoryManageable)?.isLoaded ?? true
    }

    /// 認識結果が、文脈として渡した語の並び（"語1, 語2, …"）の書き出しで始まっているか。
    /// 先頭の語の直後が "," "." "。" か文の終わりのときだけ数え、「Claudeに聞いて」のように語から話し始めた文は数えない。
    /// 途中の語から書き出すこともある（画面の語を飛ばして、辞書の語から「新版, 音声入力時, …」）ので、
    /// 「,」で区切った先頭の 3 つのうち 2 つが文脈の語なら、どの語から始まっても書き出しとみなす。
    /// 書き出すときに語を崩すこともある（Codex → Code）ので、3 つすべての一致は求めない
    static func echoesContext(_ text: String, terms: [String]) -> Bool {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let first = terms.first, !first.isEmpty else { return false }
        if text.hasPrefix(first) {
            guard let next = text.dropFirst(first.count).first else { return true }
            if next == "," || next == "." || next == "。" { return true }
        }
        let pieces = text.split(separator: ",", maxSplits: 3).prefix(3).map { $0.trimmingCharacters(in: .whitespaces) }
        return pieces.count == 3 && pieces.filter(terms.contains).count >= 2
    }

    /// 認識結果で、敬称の直前にある文脈の語（「矢野さん」の「矢野」）
    static func namesFromContext(in text: String, terms: [String]) -> [String] {
        terms.filter { term in
            guard !term.isEmpty else { return false }
            var rest = text[...]
            while let r = rest.range(of: term) {
                rest = rest[r.upperBound...]
                if ScreenNameFixer.honorifics.contains(where: { rest.hasPrefix($0) }) { return true }
            }
            return false
        }
    }

    /// 文脈なしで認識した文に、名前の読みがあるか。聞き取りの揺れ（わたなべ → わたべ）は、読みの 4 分の 1 までの違いを許す
    static func heard(_ name: String, in text: String) -> Bool {
        let target = reading(name)
        guard !target.isEmpty else { return true }
        return distance(target, within: reading(text)) <= target.count / 4
    }

    private static func reading(_ s: String) -> [Character] {
        Array(ScreenNameFixer.tokens(s).map { $0.reading.isEmpty ? $0.surface : $0.reading }.joined().lowercased().filter(\.isLetter))
    }

    /// target と、text のどこかの部分との編集距離のうち、いちばん小さいもの
    private static func distance(_ target: [Character], within text: [Character]) -> Int {
        var column = Array(0...target.count)
        var best = target.count
        for c in text {
            var next = [0]
            for i in 1...target.count {
                next.append(min(column[i - 1] + (target[i - 1] == c ? 0 : 1), column[i] + 1, next[i - 1] + 1))
            }
            column = next
            best = min(best, column[target.count])
        }
        return best
    }

    /// Nemotron は日本語の文の間にも空白を入れる（「あります。  参加者は」）。英数字どうしの間の空白だけを 1 つ残し、日本語の字の隣の空白は消す
    static func tidySpaces(_ text: String) -> String {
        var out = ""
        var pendingSpace = false
        for c in text {
            if c.isWhitespace {
                pendingSpace = true
                continue
            }
            if pendingSpace, let last = out.last, last.isASCII, c.isASCII { out.append(" ") }
            pendingSpace = false
            out.append(c)
        }
        return out
    }

    /// Nemotron に渡す辞書の語。語がなければブーストしない
    static func wordBoosting(_ terms: [String]) -> WordBoostingConfig? {
        terms.isEmpty ? nil : WordBoostingConfig(phrases: terms)
    }

    /// 書き起こしのトークン数の上限。速い発話でも 1 秒あたり 9 トークンほどなので、15 トークンあれば切れない。
    /// 繰り返しで崩れたときに、既定の 448 トークンまで書き続けて待たせないよう、音声の長さに合わせる。
    static func maxTokens(for duration: TimeInterval) -> Int {
        24 + Int(duration * 15)
    }

    /// 区切って書き起こした文をつなぐ。英数字や記号どうしの間にだけ空白を入れる。
    static func joinTranscripts(_ parts: [String]) -> String {
        parts.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }.reduce("") { text, part in
            guard let last = text.last, let first = part.first else { return text + part }
            return text + (last.isASCII && first.isASCII ? " " : "") + part
        }
    }

    /// モデルの重みを消して、メモリを OS に返す。参照を外すだけでは、重みのメモリが MLX のキャッシュに残る。
    /// 認識中のモデルを壊さないよう、認識と同じキューで、前の認識が終わってから消す。
    static func unload(_ model: SpeechRecognitionModel) {
        inferenceQueue.async {
            // 重みを消す unload を持つのは Qwen3-ASR だけ。ほかのモデルは、このブロックが手放されたときに解放される。
            (model as? ModelMemoryManageable)?.unload()
        }
        // モデルが解放されてから、キャッシュに残った重みを OS に返す
        inferenceQueue.async { Memory.clearCache() }
    }

    /// async の認識を、認識用のキューの上で止めて待つ。キューは並行処理用のスレッドではないので、止めても他のタスクを塞がない。
    fileprivate static func wait(_ operation: @escaping @Sendable () async throws -> String) throws -> String {
        final class Box: @unchecked Sendable { var result: Result<String, Error>? }
        let box = Box()
        let semaphore = DispatchSemaphore(value: 0)
        Task {
            do { box.result = .success(try await operation()) } catch { box.result = .failure(error) }
            semaphore.signal()
        }
        semaphore.wait()
        return try box.result!.get()
    }
}

struct LocalModelTranscriber: Transcriber {
    let model: LocalSpeechModel
    /// 「えーと」などのフィラーと言い直しを除いて書き起こす（Haas v1.5 だけ）
    var removeFillers = true

    /// Qwen3-ASR・Haas・Kanaria・Granite は録音しながら書き起こし直し、Nemotron は録音の音声をそのまま流して書き起こす。
    /// ほかのモデルは 1 回の認識に時間がかかるので（Whisper は 1〜2 秒）、録音が終わってからまとめて認識する
    func makeSession(_ request: TranscriptionRequest) async throws -> TranscriptionSession? {
        guard model.isDownloaded else { return nil }
        if model == .nemotron {
            if let lang = request.languages.first, !model.supports(lang) { return nil }
            do {
                return try await LocalSpeechRuntime.shared.nemotronSession(model, languages: request.languages,
                                                                          vocabulary: request.vocabulary, onLive: request.onLive)
            } catch {
                // セッションを作れなければ、録音が終わってからまとめて認識する
                if error is CancellationError { throw error }
                NSLog("Koebumi: could not start streaming transcription: \(error)")
                return nil
            }
        }
        guard model.transcribesWhileRecording else { return nil }
        return LocalModelSession(onLive: request.onLive) { [self] audio in
            try await transcribe(audio, request)
        }
    }

    func transcribe(_ audio: RecordedAudio, _ request: TranscriptionRequest) async throws -> String {
        try await LocalSpeechRuntime.shared.transcribe(audio, with: model, request: request, removeFillers: removeFillers)
    }
}

extension LocalSpeechModel {
    /// 録音しながら書き起こし直すか（LocalModelSession）。1 回の認識が速く、30 秒以内に区切って書き起こすモデル。
    /// Nemotron は書き起こし直さず、ストリーミングのセッション（NemotronLiveSession）で書き起こす
    var transcribesWhileRecording: Bool {
        switch self {
        case .qwen3Small, .qwen3Large, .haas, .haas15, .kanaria, .granite: return true
        case .moss, .whisperTurbo, .cohere, .nemotron: return false
        }
    }
}

/// Sendable でない値を、キューの間で受け渡す。受け取った側も、同じキューの上でだけ触る
struct UncheckedBox<Value>: @unchecked Sendable {
    let value: Value
    init(_ value: Value) { self.value = value }
}

/// Nemotron で、録音しながら書き起こすセッション。録音の音声を届いた順にモデルへ流し（0.32 秒分たまるごとに認識が進む）、
/// ここまでの書き起こしを音声バーに出す。書き起こし直さないので、出した字は変わらず、末尾に足されていく。
/// 途中で失敗したら、話し終えたときに finish が失敗を返し、録音の音声からまとめて認識し直す（DictationController）
final class NemotronLiveSession: TranscriptionSession, @unchecked Sendable {
    private let session: StreamingSession
    private let title: String
    private let queue: DispatchQueue
    private let onLive: (@Sendable (LiveTranscriptEvent) -> Void)?
    private let lock = NSLock()
    private var finished = false
    private var cancelled = false
    // ここから下は queue の上でだけ触る
    private var text = ""
    private var failure: Error?

    init(session: StreamingSession, title: String, queue: DispatchQueue, onLive: (@Sendable (LiveTranscriptEvent) -> Void)?) {
        self.session = session
        self.title = title
        self.queue = queue
        self.onLive = onLive
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        guard let channel = buffer.floatChannelData?[0] else { return }
        let chunk = Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
        guard lock.withLock({ !finished }) else { return }
        queue.async { [self] in
            guard failure == nil, !lock.withLock({ cancelled }) else { return }
            do {
                let partials = try session.pushAudio(chunk)
                if let latest = partials.last?.text, latest != text {
                    text = latest
                    onLive?(.partial(Self.cleaned(latest)))
                }
            } catch {
                failure = error
                NSLog("Koebumi: live transcription stopped: \(error)")
            }
        }
    }

    func finish() async throws -> String {
        lock.withLock { finished = true }
        onLive?(.transcribing)
        return try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                do {
                    if let failure { throw failure }
                    // 残りの音声を流しきって、最後の書き起こしを受け取る
                    let result = Self.cleaned(try session.finalize().last?.text ?? text)
                    onLive?(.final(result))
                    continuation.resume(returning: result)
                } catch {
                    continuation.resume(throwing: TranscriptionError.modelFailed(title, error.localizedDescription))
                }
            }
        }
    }

    func cancel() {
        lock.withLock {
            finished = true
            cancelled = true
        }
    }

    static func cleaned(_ text: String) -> String {
        LocalSpeechRuntime.tidySpaces(text)
    }
}

/// この Mac のモデルで、録音しながら書き起こすセッション。
/// 少しずつ録音の終わりまでを書き起こし直して、音声バーに出す。30 秒を超えた分は、録音が終わってからまとめて認識するときと同じ位置で区切って確定し、
/// 話し終えたときには、まだ確定していない残りだけを書き起こす。
/// 最後に書き起こした後の音声が無音なら、その書き起こしをそのまま使う（キーを離す前に黙っていた分を待たせない）。
final class LocalModelSession: TranscriptionSession, @unchecked Sendable {
    typealias Transcribe = @Sendable (RecordedAudio) async throws -> String

    /// 確定する区間の長さ。LocalSpeechRuntime.transcribe が録音全体を区切る長さと同じにして、確定した区間をそのまま使えるようにする
    static let partDuration: TimeInterval = 30
    /// 書き起こし直す間隔の下限。書き起こしに時間がかかったときは、同じだけ空けてモデルを占有しない
    static let interval: TimeInterval = 0.7
    /// これだけ新しい音声がたまるまでは書き起こし直さない
    static let minNewAudio: TimeInterval = 0.5
    /// まだ何も書き起こしていないときに、声が出始めたかを確かめる間隔と、初めて書き起こすのに要る声の長さ（日本語で 2〜3 字）
    static let firstPoll: TimeInterval = 0.1
    static let firstVoice: TimeInterval = 0.4
    /// 声が小さくて出始めが分からないときは、録音を始めてからこれだけたったら書き起こす
    static let firstWithoutVoice: TimeInterval = 1.5
    /// これより小さい音しかない区間は、声がないとみなす（キーを離す前の沈黙）。部屋の雑音より大きく、ささやき声より小さい。
    /// マイクの音量が小さく声も小さいときは、それまでの声の大きさの 15% を上限にする（小さく話した最後の語を落とさない）
    static let quietPeak: Float = 0.02

    private let transcribe: Transcribe
    private let onLive: (@Sendable (LiveTranscriptEvent) -> Void)?
    private let interval: TimeInterval
    private let sampleRate = AudioRecorder.format.sampleRate
    private let lock = NSLock()
    private var samples: [Float] = []
    private var finished = false
    private var loop: Task<Void, Never>?

    // ここから下はループだけが書き換える。finish と cancel はループが終わってから読む
    /// 確定した区間の書き起こし
    private var committed: [String] = []
    /// 確定した区間の終わり（サンプル数）
    private var committedCount = 0
    /// 確定していない区間を最後に書き起こした結果と、そのときの音声の終わり
    private var latest: (end: Int, text: String)?
    /// 最後に知らせた、ここまでの書き起こし
    private var shownText = ""

    /// interval はテストで短くする
    init(onLive: (@Sendable (LiveTranscriptEvent) -> Void)?, interval: TimeInterval = LocalModelSession.interval, transcribe: @escaping Transcribe) {
        self.onLive = onLive
        self.interval = interval
        self.transcribe = transcribe
        loop = Task.detached(priority: .userInitiated) { [weak self] in await self?.run() }
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        guard let channel = buffer.floatChannelData?[0] else { return }
        let chunk = UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength))
        lock.withLock {
            guard !finished else { return }
            samples.append(contentsOf: chunk)
        }
    }

    private func samples(from start: Int) -> [Float] {
        lock.withLock { start < samples.count ? Array(samples[start...]) : [] }
    }

    private func run() async {
        while !Task.isCancelled {
            let started = Date()
            let transcribed: Bool
            do {
                transcribed = try await step()
            } catch {
                // 書き起こせなければ（モデルがない・対応していない言語など）、録音中は出さない。理由は話し終えたときに伝える
                if !(error is CancellationError) {
                    NSLog("Koebumi: live transcription stopped: \(error)")
                    // 書き起こし中の印を消す。消さないと、録音が終わるまで札の末尾が薄いままになる
                    onLive?(.partial(shownText))
                }
                return
            }
            // まだ何も書き起こしていなければ、声が出たらすぐ書き起こせるよう短い間隔で確かめる
            let pause = !transcribed && latest == nil && committed.isEmpty
                ? min(interval, Self.firstPoll)
                : max(interval, Date().timeIntervalSince(started))
            try? await Task.sleep(for: .seconds(pause))
        }
    }

    /// 30 秒を超えた分を確定してから、確定していない区間を書き起こして知らせる。書き起こさなかったら false を返す
    private func step() async throws -> Bool {
        var tail = RecordedAudio(samples: samples(from: committedCount))
        let shown = (latest?.end ?? committedCount) - committedCount
        // 初めて書き起こすときは、声が出始めてから firstVoice たまったらすぐ書き起こす。
        // 録音を始めてから決まった時間で書き起こすと、話し始める前の無音で 1 回分を無駄にし、最初の字が 1 秒ほど遅れていた
        let needed = latest == nil && committed.isEmpty
            ? Self.voiceStart(tail.samples).map { $0 + Int(Self.firstVoice * sampleRate) } ?? Int(Self.firstWithoutVoice * sampleRate)
            : shown + Int(Self.minNewAudio * sampleRate)
        // 前に書き起こした後に声がなければ、書き起こし直さない
        guard tail.samples.count >= needed,
              !Self.isQuiet(tail.samples[shown...], after: tail.samples[..<shown]) else { return false }
        onLive?(.transcribing)
        while tail.duration > Self.partDuration {
            try Task.checkCancellation()
            let head = tail.split(maxDuration: Self.partDuration)[0]
            committed.append(try await transcribe(head))
            committedCount += head.samples.count
            latest = nil
            tail = RecordedAudio(samples: Array(tail.samples[head.samples.count...]))
        }
        try Task.checkCancellation()
        let text = try await transcribe(tail)
        latest = (committedCount + tail.samples.count, text)
        shownText = LocalSpeechRuntime.joinTranscripts(committed + [text])
        onLive?(.partial(shownText))
        return true
    }

    /// 声が出始めたところ（quietPeak を超えた最初のサンプル）
    static func voiceStart(_ samples: [Float]) -> Int? {
        samples.firstIndex { abs($0) >= quietPeak }
    }

    func finish() async throws -> String {
        lock.withLock { finished = true }
        loop?.cancel()
        await loop?.value
        let rest = samples(from: committedCount)
        let text: String
        if let latest, case let heard = latest.end - committedCount, Self.isQuiet(rest[heard...], after: rest[..<heard]) {
            text = latest.text
        } else {
            onLive?(.transcribing)
            text = try await transcribe(RecordedAudio(samples: rest))
        }
        let joined = LocalSpeechRuntime.joinTranscripts(committed + [text])
        // AI で整えている間、音声バーに最後まで書き起こした文を出す
        onLive?(.final(joined))
        return joined
    }

    /// heard（書き起こした音声）の後に続く extra に、声がないか
    static func isQuiet(_ extra: ArraySlice<Float>, after heard: ArraySlice<Float>) -> Bool {
        func peak(_ s: ArraySlice<Float>) -> Float { s.reduce(0) { max($0, abs($1)) } }
        return peak(extra) < min(quietPeak, peak(heard) * 0.15)
    }

    func cancel() {
        lock.withLock { finished = true }
        loop?.cancel()
    }
}

// MARK: - ダウンロードの状態（設定画面）

@MainActor
final class LocalModelStore: ObservableObject {
    static let shared = LocalModelStore()

    enum State: Equatable {
        case notDownloaded
        case downloading(Double)
        case ready
        case failed(String)
    }

    @Published private(set) var states: [LocalSpeechModel: State] = [:]
    /// 途中まで取ってきたファイルが残っているモデル
    @Published private(set) var partial: Set<LocalSpeechModel> = []
    /// ダウンロードが終わったら切り替えるモデル。それまでは今のエンジンのまま録音できる
    @Published private(set) var waiting: LocalSpeechModel?
    /// 録音と、その後の処理の間は切り替えない（話した言語を、切り替えた先のモデルが認識できるとは限らない）
    private(set) var isDictating = false {
        didSet { if !isDictating { switchIfReady() } }
    }
    private var phaseChange: AnyCancellable?

    private let files: LocalModelFiles
    private let runtime: LocalSpeechRuntime
    /// 進んでいるダウンロードか削除。token は、取り消した後に届く前のダウンロードの進み具合や結果を見分けるのに使う
    private var jobs: [LocalSpeechModel: (token: UUID, task: Task<Void, Never>)] = [:]
    /// 切り替える先の設定と、待っている間に別のエンジンが選ばれたことの監視
    private var switchTarget: SettingsStore?
    private var engineChange: AnyCancellable?
    /// 利用者がダウンロードを取り消したモデル。録音の裏で取り直さない。もう一度ダウンロードするか、ファイルが戻ったら忘れる
    private var cancelled: Set<LocalSpeechModel> = []
    private var isPreview = false

    init(files: LocalModelFiles = .live, runtime: LocalSpeechRuntime = .shared) {
        self.files = files
        self.runtime = runtime
        refresh()
    }

    /// `--snapshot` で決まった状態の画面を描くためのもの。本物のファイルは見ない
    init(preview states: [LocalSpeechModel: State], partial: Set<LocalSpeechModel> = [], waiting: LocalSpeechModel? = nil) {
        files = LocalModelFiles(isDownloaded: { states[$0] == .ready }, hasPartialFiles: { partial.contains($0) },
                                load: { id, _, _ in throw TranscriptionError.modelNotDownloaded(id.title) },
                                markReady: { _ in }, delete: { _ in }, unload: { _ in })
        runtime = .shared
        isPreview = true
        self.states = states
        self.partial = partial
        self.waiting = waiting
    }

    func state(_ id: LocalSpeechModel) -> State { states[id] ?? .notDownloaded }

    /// ファイルがあるか、取ってきている途中のモデル
    var present: Set<LocalSpeechModel> {
        partial.union(LocalSpeechModel.allCases.filter { state($0) != .notDownloaded })
    }

    func refresh() {
        guard !isPreview else { return }
        for id in LocalSpeechModel.allCases where !isBusy(id) {
            // 失敗した理由と「再試行」は、画面を開き直しても残す（録音の裏で取り直して失敗したことを、後から確かめられるように）
            if case .failed = state(id), !files.isDownloaded(id) { updatePartial(id) } else { settle(id) }
        }
    }

    /// 今ファイルを見て、モデルがないか。states は最後に調べたときの状態なので、途中で消えても変わらない
    func isMissing(_ id: LocalSpeechModel) -> Bool { !files.isDownloaded(id) }

    func wasCancelled(_ id: LocalSpeechModel) -> Bool { cancelled.contains(id) }
    func forgetCancellation(_ id: LocalSpeechModel) { cancelled.remove(id) }

    /// ファイルを見て、状態を決め直す
    private func settle(_ id: LocalSpeechModel) {
        states[id] = files.isDownloaded(id) ? .ready : .notDownloaded
        updatePartial(id)
    }

    private func updatePartial(_ id: LocalSpeechModel) {
        if files.hasPartialFiles(id) { partial.insert(id) } else { partial.remove(id) }
    }

    private func isBusy(_ id: LocalSpeechModel) -> Bool {
        if case .downloading = states[id] { return true }
        return false
    }

    /// 録音の状態に合わせて isDictating を変える。receive(on: RunLoop.main) を挟むと、メニューを開いている間は届かず、
    /// 録音の途中で切り替わることがあるので、変わったその場で受け取る
    func follow(_ phase: Published<DictationController.Phase>.Publisher) {
        phaseChange = phase.map { $0 == .recording || $0 == .processing }.removeDuplicates()
            .sink { [weak self] in self?.isDictating = $0 }
    }

    // MARK: 選ぶ

    /// エンジンを選ぶ。まだ手元にないモデルなら、ダウンロードして、読み込めることを確かめてから切り替える
    func select(_ choice: SpeechEngineChoice, in settings: SettingsStore) {
        stopWaiting()
        if case .local(let id) = choice { checkFiles(id) }
        guard case .local(let id) = choice, state(id) != .ready else {
            choice.apply(to: &settings.settings)
            return
        }
        // 使っているモデルを消した後に、もう一度取ってくるときは、切り替えることがない
        if SpeechEngineChoice(settings.settings) != choice {
            waiting = id
            switchTarget = settings
            watchEngine(of: settings)
        }
        download(id)
    }

    /// 待っている間に別のエンジンが選ばれたら、切り替えの予約をやめる
    private func watchEngine(of settings: SettingsStore) {
        engineChange = settings.$settings.map(SpeechEngineChoice.init).removeDuplicates().dropFirst()
            .sink { [weak self] _ in self?.stopWaiting() }
    }

    private func stopWaiting() {
        waiting = nil
        switchTarget = nil
        engineChange = nil
    }

    /// 取ってきたファイルが、Finder などで消されていないかを確かめる
    private func checkFiles(_ id: LocalSpeechModel) {
        if state(id) == .ready, !files.isDownloaded(id) { settle(id) }
    }

    private func switchIfReady() {
        guard !isDictating, let id = waiting, state(id) == .ready, let settings = switchTarget else { return }
        stopWaiting()
        checkFiles(id)
        guard state(id) == .ready else { return }
        SpeechEngineChoice.local(id).apply(to: &settings.settings)
    }

    // MARK: ダウンロード

    /// ダウンロードして、読み込めることを確かめる
    func download(_ id: LocalSpeechModel) {
        guard !isBusy(id) else { return }
        cancelled.remove(id)
        states[id] = .downloading(0)
        start(id) { [self] token in
            do {
                try Task.checkCancellation()
                try await runtime.download(id) { p in
                    Task { @MainActor [weak self] in self?.advance(id, to: p, token: token) }
                }
                // 空きがないなどで印を付けられなければ、次に使うときも「ない」になる
                guard files.isDownloaded(id) else { return .failed(TranscriptionError.modelNotDownloaded(id.title).localizedDescription) }
                return .ready
            } catch {
                // 取り消しは、通信のエラーとして届くこともある
                return Task.isCancelled ? nil : .failed(error.localizedDescription)
            }
        }
    }

    /// 消えたモデルを取り直す
    func refetch(_ id: LocalSpeechModel) {
        checkFiles(id)
        download(id)
    }

    /// ダウンロードが終わるのを待って、そのときの状態を返す（.notDownloaded は、利用者が取り消したとき）
    func finishedState(_ id: LocalSpeechModel) async -> State {
        while let job = jobs[id] { await job.task.value }
        return state(id)
    }

    /// 同じモデルのファイルに触る仕事を 1 つずつ行う。取り消したばかりのダウンロードや削除が片付いていなければ、終わるのを待ってから始める。
    /// work が nil を返したら、残っているファイルから状態を決める
    private func start(_ id: LocalSpeechModel, _ work: @escaping @MainActor (UUID) async -> State?) {
        let token = UUID()
        let previous = jobs[id]?.task
        let task = Task {
            await previous?.value
            let result = await work(token)
            guard jobs[id]?.token == token else { return }
            jobs[id] = nil
            settle(id)
            if let result { states[id] = result }
            // 失敗しても、切り替える先は覚えておく（「再試行」で取り終えたら切り替える）
            switchIfReady()
        }
        jobs[id] = (token, task)
    }

    /// 進んでいるダウンロードと削除が終わるのを待つ（テスト用）
    func finishJobs() async {
        while let job = jobs.values.first { await job.task.value }
    }

    /// 読み込みの最後に 0 から数え直すことがあるので、進み具合は戻さない
    private func advance(_ id: LocalSpeechModel, to progress: Double, token: UUID) {
        guard jobs[id]?.token == token, case .downloading(let old) = states[id], progress > old else { return }
        states[id] = .downloading(min(progress, 1))
    }

    /// ダウンロードを取り消す。途中まで取ってきたファイルは残し、次は続きから始める
    func cancelDownload(_ id: LocalSpeechModel) {
        guard isBusy(id), let job = jobs[id] else { return }
        if waiting == id { stopWaiting() }
        job.task.cancel()
        cancelled.insert(id)
        states[id] = .notDownloaded
        updatePartial(id)
    }

    /// 利用者が設定の画面で消したとき。使っているモデルなら Apple の音声認識に切り替える。
    /// 選んだままにすると、次の録音で「ファイルが消えた」とみなして取り直してしまう
    func delete(_ id: LocalSpeechModel, in settings: SettingsStore) {
        guard !isBusy(id) else { return }
        if SpeechEngineChoice(settings.settings) == .local(id) {
            // 利用者が別のエンジンを選んだのではないので、ダウンロードを待っているモデルへの切り替えの予約は残す
            engineChange = nil
            SpeechEngineChoice.apple.apply(to: &settings.settings)
            if let switchTarget { watchEngine(of: switchTarget) }
        }
        delete(id)
    }

    /// ダウンロードしたファイルか、途中まで取ってきたファイルを消す
    func delete(_ id: LocalSpeechModel) {
        guard !isBusy(id) else { return }
        if waiting == id { stopWaiting() }
        partial.remove(id)
        start(id) { [self] _ in
            do {
                try await runtime.delete(id)
                return nil
            } catch {
                return .failed(error.localizedDescription)
            }
        }
    }
}
