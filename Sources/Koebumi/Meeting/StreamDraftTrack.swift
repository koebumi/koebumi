import AVFoundation
import Foundation
import Speech

/// 流した音声の結果を、話している間に何度も返す認識。時刻は、流し始めからの秒数
struct LiveSpeechResult: Sendable {
    var start: TimeInterval
    var end: TimeInterval
    var words: [TimedText]
    /// もう書き直されない
    var isFinal: Bool
}

protocol LiveSpeechStream: AnyObject, Sendable {
    func append(_ samples: [Float])
    func stop()
}

enum LiveSpeechError: Error {
    /// 話す言語に対応していない。待っても使えない
    case unsupported
    /// 部品がまだこの Mac にない。裏で取ってきている
    case notInstalled
}

/// 流しながら認識するエンジン（Apple の音声認識）で仮の文を作るときの、1 人分の音声と文。
/// 途中で止まったら作り直す。使えなければ、何も出さない
@MainActor
final class StreamDraftTrack {
    /// onResult は届くたび、onEnd は止まったときに呼ばれる（どのスレッドからでもよい）
    typealias Make = @Sendable (_ onResult: @escaping @Sendable (LiveSpeechResult) -> Void, _ onEnd: @escaping @Sendable () -> Void) async throws -> any LiveSpeechStream

    /// 続けてこれだけ失敗したら、あきらめる
    static let maxFailures = 5
    /// 準備の間にためておく音声の長さの上限（秒）
    private static let maxWaiting: TimeInterval = 20
    /// 声を流しているのに、これだけ結果が届かなければ、止まったとみなす（秒）
    private static let stall: TimeInterval = 20
    /// これだけ続けて動いたら、前の失敗を忘れる（秒）
    private static let settled: TimeInterval = 60
    /// 長く使ったら、黙っているところで作り直す（秒）
    var renewal: TimeInterval = 30 * 60
    private static let quiet: TimeInterval = 3
    /// 作り直すまで空ける秒数。渡すのは、続けて失敗した回数（1 から）
    var retryDelay: (Int) -> TimeInterval = { min(60, 2 * pow(2, Double($0))) }

    private enum State {
        /// 次の音声から準備を始める
        case idle
        case preparing
        case running(any LiveSpeechStream)
        /// この位置（秒）まで、作り直さない
        case waiting(TimeInterval)
        case off
    }

    private(set) var list = DraftList()
    var onChange: () -> Void = {}
    private let make: Make
    private let makeID: () -> Int
    private let isUnspaced: Bool
    private var state = State.idle
    /// 今の認識。前の認識から遅れて届いた結果を使わない
    private var token = UUID()
    private var waiting: [Float] = []
    /// 今の認識に流し始めた位置と、これまでに受け取った位置（秒）
    private var offset: TimeInterval = 0
    private(set) var position: TimeInterval
    private var failures = 0, stalls = 0
    private var voice: LiveVoice
    private var lastVoice: TimeInterval?
    /// まだ確定していない、声の続いた範囲（秒）
    private var voices: [ClosedRange<TimeInterval>] = []
    /// これより短い間は、声が続いているとみなす（秒）
    private static let gap: TimeInterval = 0.3
    /// 最後の結果より後に、初めて声が出たところ
    private var unanswered: TimeInterval?
    /// 確定の文が届いていない結果
    private var pieces: [LiveSpeechResult] = []
    private var confirmed: TimeInterval = 0

    var isOff: Bool { if case .off = state { true } else { false } }

    init(from position: TimeInterval, isUnspaced: Bool, makeID: @escaping () -> Int, make: @escaping Make) {
        self.position = position
        self.isUnspaced = isUnspaced
        self.makeID = makeID
        self.make = make
        voice = LiveVoice(from: Int(position * MeetingTimeline.rate))
    }

    func append(_ samples: [Float]) {
        guard !samples.isEmpty else { return }
        let start = position
        position += Double(samples.count) / MeetingTimeline.rate
        for frame in voice.append(samples) {
            let time = Double(frame) / MeetingTimeline.rate
            if let last = voices.last, time - last.upperBound < Self.gap { voices[voices.count - 1] = last.lowerBound...time } else { voices.append(time...time) }
            lastVoice = time
            if unanswered == nil { unanswered = time }
        }
        if case .waiting(let until) = state, start >= until { state = .idle }
        switch state {
        case .idle:
            offset = start
            waiting = samples
            prepare()
        case .preparing:
            waiting += samples
            if Double(waiting.count) / MeetingTimeline.rate > Self.maxWaiting { fail() }
        case .running(let stream):
            stream.append(samples)
            if let unanswered, position - unanswered > Self.stall {
                // 声と取り違えた雑音かもしれないので、あきらめるまでの回数には数えない
                stalls += 1
                return end(.waiting(position + retryDelay(stalls)))
            }
            // 黙っているところで作り直すので、文は途切れない
            if start - offset > renewal, position - (lastVoice ?? 0) > Self.quiet { end(.idle) }
        case .waiting, .off: break
        }
    }

    private func prepare() {
        let token = UUID()
        self.token = token
        unanswered = nil
        state = .preparing
        Task { [weak self, make] in
            let made: Result<any LiveSpeechStream, Error>
            do {
                made = .success(try await make({ result in Task { @MainActor in self?.receive(result, token) } },
                                               { Task { @MainActor in if self?.token == token { self?.fail() } } }))
            } catch { made = .failure(error) }
            guard let self, self.token == token, case .preparing = self.state else {
                if case .success(let stream) = made { stream.stop() }
                return
            }
            switch made {
            case .success(let stream):
                state = .running(stream)
                stream.append(waiting)
                waiting = []
            case .failure(LiveSpeechError.unsupported): end(.off)
            // 取ってきている間は、失敗に数えない
            case .failure(LiveSpeechError.notInstalled): end(.waiting(position + 10))
            case .failure: fail()
            }
        }
    }

    private func fail() {
        failures += 1
        NSLog("Koebumi: live meeting text stopped (\(failures))")
        end(failures >= Self.maxFailures ? .off : .waiting(position + retryDelay(failures)))
    }

    /// 今の認識を止める。届いた文は、確定の文が届くまで残す
    private func end(_ next: State) {
        if case .running(let stream) = state { stream.stop() }
        token = UUID()
        waiting = []
        unanswered = nil
        state = next
    }

    func stop() { end(.off) }

    private func receive(_ result: LiveSpeechResult, _ token: UUID) {
        guard token == self.token else { return }
        // 始めてすぐ止まるのを、いつまでも繰り返さない
        if position - offset > Self.settled { failures = 0 }
        stalls = 0
        unanswered = nil
        var result = result
        result.start += offset
        result.end += offset
        result.words = result.words.compactMap { word in
            let start = word.start + offset, end = word.end + offset
            // 声のないところから、「あ」のような字を返すことがある。黙っている人の文にしない
            guard voices.contains(where: { $0.upperBound > start - Self.gap && $0.lowerBound < end + Self.gap }) else { return nil }
            return TimedText(text: word.text, start: voiceStart(from: start, to: end), end: end)
        }
        // 同じところの前の結果を置き換える（ProgressiveTranscript と同じ決め方）
        pieces.removeAll { !$0.isFinal && ($0.end > result.start && (!result.isFinal || $0.start < result.end) || result.isFinal && $0.end <= result.end) }
        // 確定の文が先に届いたところは、出さない
        result.words.removeAll { ($0.start + $0.end) / 2 < confirmed }
        if !result.words.isEmpty { pieces.append(result) }
        show()
    }

    /// 黙った後の初めの語は、黙っていた時間も含めた時刻で届く。声が始まったところまで縮める
    private func voiceStart(from start: TimeInterval, to end: TimeInterval) -> TimeInterval {
        guard let voice = voices.first(where: { $0.upperBound >= start }), voice.lowerBound < end else { return start }
        return max(start, voice.lowerBound)
    }

    /// 届いている結果を、行に分ける。長い間か、長くなった文の切れ目で分ける
    private func show() {
        var rows: [[TimedText]] = []
        for piece in pieces {
            for (i, word) in piece.words.enumerated() {
                var word = word
                if let row = rows.last, let first = row.first, let last = row.last {
                    let length = last.end - first.start
                    if word.start - last.end < AudioSectioner.longPause, length < AudioSectioner.defaultMaxDuration,
                       !(length > AudioSectioner.defaultMaxDuration / 2 && last.text.last.map { "。．.?？!！".contains($0) } == true) {
                        if i == 0, !isUnspaced, word.text.first?.isWhitespace == false { word.text = " " + word.text }
                        rows[rows.count - 1].append(word)
                        continue
                    }
                }
                rows.append([word])
            }
        }
        // 書き直されて始まりの時刻が少し変わっても、同じ行とみなす
        var old = list.spans
        list.set(rows.map { words in
            let start = words[0].start, end = words[words.count - 1].end
            let same = old.firstIndex { $0.start < end && start < $0.end || abs($0.start - start) < DraftList.slack }
            return DraftSpan(id: same.map { old.remove(at: $0).id } ?? makeID(), start: start, end: end,
                             text: words.map(\.text).joined().trimmingCharacters(in: .whitespacesAndNewlines), words: words)
        })
        onChange()
    }

    /// position 秒までの書き起こしが済んだ
    func confirm(until position: TimeInterval, text: String?) {
        guard position > confirmed else { return }
        confirmed = position
        voices.removeAll { $0.upperBound < position }
        for i in pieces.indices { pieces[i].words.removeAll { ($0.start + $0.end) / 2 < position } }
        pieces.removeAll { $0.words.isEmpty }
        // 上限を超えて行を捨てたら、元の結果も捨てる
        if let first = list.spans.first { pieces.removeAll { $0.end < first.start } }
        show()
    }
}

/// Apple の音声認識で、話している間に文を返す。音声入力の AppleLivePreview と同じ設定に、語ごとの時刻を足したもの
final class AppleLiveStream: LiveSpeechStream, @unchecked Sendable {
    private let analyzer: SpeechAnalyzer
    private let continuation: AsyncStream<AnalyzerInput>.Continuation
    private let format: AVAudioFormat
    private let converter: AVAudioConverter?
    private let results: Task<Void, Never>
    private let lock = NSLock()
    private var isStopped = false

    private init(analyzer: SpeechAnalyzer, continuation: AsyncStream<AnalyzerInput>.Continuation, format: AVAudioFormat, results: Task<Void, Never>) {
        self.analyzer = analyzer
        self.continuation = continuation
        self.format = format
        self.results = results
        converter = format == AudioRecorder.format ? nil : AVAudioConverter(from: AudioRecorder.format, to: format)
    }

    deinit { stop() }

    /// 裏で取ってきている言語。同じものを 2 回頼まない
    private static let downloading = Locked<Set<String>>([])

    static func make(_ language: String, vocabulary: [String], onResult: @escaping @Sendable (LiveSpeechResult) -> Void,
                     onEnd: @escaping @Sendable () -> Void) async throws -> AppleLiveStream {
        guard let locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: language)) else { throw LiveSpeechError.unsupported }
        let transcriber = SpeechTranscriber(locale: locale, transcriptionOptions: [], reportingOptions: [.volatileResults, .fastResults], attributeOptions: [.audioTimeRange])
        guard await AssetInventory.status(forModules: [transcriber]) == .installed else {
            download(transcriber, language)
            throw LiveSpeechError.notInstalled
        }
        let analyzer = SpeechAnalyzer(modules: [transcriber], options: SpeechAnalyzer.Options(priority: .utility, modelRetention: .processLifetime))
        if !vocabulary.isEmpty {
            let context = AnalysisContext()
            context.contextualStrings[.general] = Array(vocabulary.prefix(100))
            try await analyzer.setContext(context)
        }
        // Float32 を受け取るとは限らない。いちばんよい形式（Int16 の 16 kHz）に変換して渡す
        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber]) else { throw LiveSpeechError.unsupported }
        let results = Task {
            do {
                for try await result in transcriber.results {
                    guard !Task.isCancelled else { return }
                    let words = result.text.runs.map { run in
                        let range = run.audioTimeRange ?? result.range
                        return TimedText(text: String(result.text[run.range].characters), start: range.start.seconds, end: range.end.seconds)
                    }
                    onResult(LiveSpeechResult(start: result.range.start.seconds, end: result.range.end.seconds, words: words, isFinal: result.isFinal))
                }
            } catch {
                if !Task.isCancelled { NSLog("Koebumi: live meeting text failed: \((error as NSError).domain) \((error as NSError).code)") }
            }
            if !Task.isCancelled { onEnd() }
        }
        let (stream, continuation) = AsyncStream<AnalyzerInput>.makeStream()
        do { try await analyzer.start(inputSequence: stream) } catch {
            continuation.finish()
            results.cancel()
            throw error
        }
        return AppleLiveStream(analyzer: analyzer, continuation: continuation, format: format, results: results)
    }

    /// 録音を始めるのを待たせずに、裏で取ってくる
    private static func download(_ transcriber: SpeechTranscriber, _ language: String) {
        guard downloading.withLock({ $0.insert(language).inserted }) else { return }
        Task.detached(priority: .utility) {
            defer { _ = downloading.withLock { $0.remove(language) } }
            do { try await AssetInventory.assetInstallationRequest(supporting: [transcriber])?.downloadAndInstall() } catch {
                NSLog("Koebumi: could not download the speech model for live meeting text: \((error as NSError).domain) \((error as NSError).code)")
            }
        }
    }

    func append(_ samples: [Float]) {
        lock.withLock {
            guard !isStopped, !samples.isEmpty, let buffer = AppleSpeechSession.buffer(from: samples) else { return }
            guard let converter else {
                continuation.yield(AnalyzerInput(buffer: buffer))
                return
            }
            let capacity = AVAudioFrameCount(Double(buffer.frameLength) * format.sampleRate / buffer.format.sampleRate) + 32
            guard let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { return }
            var isConsumed = false, error: NSError?
            converter.convert(to: out, error: &error) { _, status in
                status.pointee = isConsumed ? .noDataNow : .haveData
                defer { isConsumed = true }
                return isConsumed ? nil : buffer
            }
            if error == nil, out.frameLength > 0 { continuation.yield(AnalyzerInput(buffer: out)) }
        }
    }

    func stop() {
        let isFirst = lock.withLock {
            defer { isStopped = true }
            return !isStopped
        }
        guard isFirst else { return }
        results.cancel()
        continuation.finish()
        let analyzer = analyzer
        Task { await analyzer.cancelAndFinishNow() }
    }
}
