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
    /// 準備の間に待つ長さと、必要になったときに戻って認識する長さの上限（秒）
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
    /// 部品を取れないとき、次に試すまで空ける秒数（10 秒から 5 分まで）。途中でネットワークが戻れば使えるように、回数では止めない
    private static func missingDelay(_ count: Int) -> TimeInterval { min(300, 10 * pow(2, Double(count - 1))) }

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
    /// ためた音声を、準備ができたらすぐに渡してよいか。だめなら、次の append で渡す
    var canFeed: () -> Bool = { true }
    /// 仮の文を必要とする所があるか。ない間は認識を止め、音声だけを覚えておく
    var isNeeded = true {
        didSet { if isNeeded != oldValue { if isNeeded { resume() } else { pause() } } }
    }
    private let make: Make
    private let makeID: () -> Int
    private let isUnspaced: Bool
    private var state = State.idle
    /// 今の認識。前の認識から遅れて届いた結果を使わない
    private var token = UUID()
    /// まだ認識に渡していない音声。position で終わる
    private var waiting: [Float] = []
    /// 最近の音声。position で終わる。認識を止めていても覚えておく
    private var recent: [Float] = []
    /// 今の認識に流し始めた位置と、準備を始めた位置、これまでに受け取った位置（秒）
    private var offset: TimeInterval = 0, preparedAt: TimeInterval = 0
    private(set) var position: TimeInterval
    private var failures = 0, stalls = 0, missing = 0
    /// 認識し直しているところの始まり。初めの結果が届いたら、ここから後の前の結果を捨てる
    private var replaced: TimeInterval?
    private var voice: LiveVoice
    private var lastVoice: TimeInterval?
    /// まだ確定していない、声の続いた範囲（秒）
    private var voices: [ClosedRange<TimeInterval>] = []
    /// これより短い間は、声が続いているとみなす（秒）
    private static let gap: TimeInterval = 0.3
    /// 最後の結果より後に、初めて声が出たところ
    private var unanswered: TimeInterval?
    /// 確定の文が届いていない結果。語は届いたままで、確定した部分は出すときに除く。
    /// 前の認識の結果は、もう書き直されないので、isFinal にして残す
    private var pieces: [LiveSpeechResult] = []
    private var confirmed: TimeInterval = 0
    /// 確定した声のうち、最後の声の終わり。声の途中で確定したら、その位置
    private var confirmedVoice: TimeInterval = 0
    /// Apple が、もう書き直さないと決めた最後の位置
    private var settled: TimeInterval = 0
    /// 上限を超えて捨てた行の終わり。ここより前は、もう出さない
    private var dropped: TimeInterval = 0
    /// 届いた確定の文と、その書き起こしが済んだ位置
    private var finals: [(position: TimeInterval, text: String)] = []
    /// 声の範囲と確定の文を覚えておく長さ（秒）。これより前の結果は届かない
    private static let memory: TimeInterval = 600
    /// 持っている結果と、声の範囲の数（テスト用）
    var kept: (pieces: Int, voices: Int) { (pieces.count, voices.count) }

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
        if let first = voices.first, position - first.upperBound > Self.memory { voices.removeAll { position - $0.upperBound > Self.memory } }
        if !isOff { keep(samples) }
        guard isNeeded else { return }
        if case .waiting(let until) = state, start >= until { state = .idle }
        switch state {
        case .idle:
            waiting += samples
            prepare()
        case .preparing:
            waiting += samples
            if position - preparedAt > Self.maxWaiting { fail() }
        case .running(let stream):
            stream.append(waiting + samples)
            waiting = []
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

    private func keep(_ samples: [Float]) {
        recent += samples
        // 毎回詰めずに、1 秒分たまってから捨てる
        let excess = recent.count - Int(Self.maxWaiting * MeetingTimeline.rate)
        if excess > AudioFileReader.sampleRate { recent.removeFirst(excess) }
    }

    private func pause() {
        switch state {
        // 失敗した後の待ちは、必要になってからも続ける
        case .waiting, .off: break
        case .idle, .preparing, .running: end(.idle)
        }
    }

    /// まだ確定していないところ（もう書き直されない仮の文があれば、その後）から、認識を始める
    private func resume() {
        switch state {
        case .waiting(let until) where position < until: break
        case .idle, .waiting:
            let start = max(confirmed, settled)
            waiting = recent.suffix(max(0, Int((position - start) * MeetingTimeline.rate)))
            guard !waiting.isEmpty else { return state = .idle }
            replaced = position - Double(waiting.count) / MeetingTimeline.rate
            prepare()
        case .preparing, .running, .off: break
        }
    }

    /// waiting の始まりから認識する
    private func prepare() {
        let token = UUID()
        self.token = token
        offset = position - Double(waiting.count) / MeetingTimeline.rate
        preparedAt = position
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
                missing = 0
                guard canFeed() else { return }
                stream.append(waiting)
                waiting = []
            case .failure(LiveSpeechError.unsupported): end(.off)
            // 取ってきている間は、失敗に数えない
            case .failure(LiveSpeechError.notInstalled):
                missing += 1
                end(.waiting(position + Self.missingDelay(missing)))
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
        for i in pieces.indices { pieces[i].isFinal = true }
        waiting = []
        replaced = nil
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
        let done = max(confirmed, dropped)
        var words: [TimedText] = [], next = TimeInterval.infinity
        for word in result.words.reversed() {
            let start = word.start + offset
            // 声の始まりより早い終わりの時刻は、直してから比べる。直さないと、確定が進んだときに文の初めの字が消える
            let end = max(word.end + offset, voiceStart(of: word.text, from: start, to: word.end + offset))
            // 声のないところから、「あ」のような字を返すことがある。黙っている人の文にしない
            if !voices.contains(where: { $0.upperBound > start - Self.gap && $0.lowerBound < end + Self.gap }) {
                // 書き直されなくなった語は、文の初めの 1、2 字だけが、声より 0.6 秒ほど早いことがある。続いている次の語と一緒に出す
                guard next - end < Self.gap, (start + end) / 2 >= confirmedVoice else { continue }
                words[words.count - 1].text = word.text + words[words.count - 1].text
            } else {
                // 確定の文が先に届いたところと、上限を超えて捨てたところは、出さない
                guard end > done else { continue }
                words.append(TimedText(text: word.text, start: start, end: end))
            }
            next = start
        }
        result.words = words.reversed()
        if !isUnspaced, let first = result.words.first?.text.first, !first.isWhitespace { result.words[0].text = " " + result.words[0].text }
        if let replaced {
            self.replaced = nil
            for i in pieces.indices { pieces[i].words = pieces[i].words.compactMap { $0.start >= replaced ? nil : $0.end <= replaced ? $0 : cut($0, at: replaced).before } }
            pieces.removeAll { $0.words.isEmpty }
        }
        if result.isFinal { settled = max(settled, result.end) }
        // 同じところの前の結果を置き換える（ProgressiveTranscript と同じ決め方）
        pieces.removeAll { !$0.isFinal && ($0.end > result.start && (!result.isFinal || $0.start < result.end) || result.isFinal && $0.end <= result.end) }
        if !result.words.isEmpty { pieces.append(result) }
        show()
    }

    /// 1 字を話すのにかかる長さの下限（秒）
    private static let letter: TimeInterval = 0.08

    /// 語の時刻には、その前に黙っていた時間も、聞き落とした前の文の時間も含まれることがある。終わる前に始まった最後の声まで縮める。
    /// 終わりの時刻は、声の始まりより少し早いこともある（0.3 秒まで）。近くで終わった声がなければ、すぐ後の声とみなす。
    /// 初めの結果は、長い文が 1 語として届くこともある。短い間の前の声と、字の数に足りるまでの声は、同じ文とみなす
    private func voiceStart(of text: String, from start: TimeInterval, to end: TimeInterval) -> TimeInterval {
        guard var last = voices.lastIndex(where: { $0.lowerBound < end + Self.gap }) else { return start }
        if voices[last].lowerBound >= end, last > 0, end - voices[last - 1].upperBound < AudioSectioner.longPause { last -= 1 }
        guard voices[last].upperBound >= start else { return start }
        let needed = Double(DraftText.letterCount(text)) * Self.letter
        var first = last, spoken = voices[last].upperBound - voices[last].lowerBound
        while first > 0, voices[first - 1].upperBound >= start,
              voices[first].lowerBound - voices[first - 1].upperBound < AudioSectioner.longPause || spoken < needed {
            first -= 1
            spoken += voices[first].upperBound - voices[first].lowerBound
        }
        return max(start, voices[first].lowerBound)
    }

    /// 届いている語の、まだ確定していない続き。
    /// 書き直される間は、何文もつながった長い文が 1 語として届き、時刻だけでは、確定した文の終わりが分からない。
    /// 確定の文の終わりを字の並びで探し、見つからないときだけ時刻で決める
    private func unconfirmed() -> [TimedText] {
        let words = pieces.flatMap(\.words), done = max(confirmed, dropped)
        guard let first = words.first else { return [] }
        let head = finals.filter { $0.position > first.start + DraftList.slack }.map(\.text).joined()
        var left: [TimedText]
        if first.start >= max(confirmedVoice - Self.gap, dropped) {
            // 確定した声が終わった後の語は、次の文。「次の項目は〜です」のように字が似ていても、合わせない。
            // 短い語は、確定した文の最後の 1 字のこともあるので、時刻で決める
            left = words.compactMap { DraftText.letterCount($0.text) > Self.longWord ? trimmed($0, after: done) : rest(of: $0, after: done) }
        } else if var count = DraftText.reach(of: head, in: words.map(\.text).joined()) {
            left = words.compactMap { word in
                let letters = DraftText.letterCount(word.text)
                defer { count = max(0, count - letters) }
                guard count < letters else { return nil }
                let text = DraftText.split(word.text, after: count).rest, word = TimedText(text: text, start: word.start, end: word.end)
                return dropped > confirmed ? rest(of: word, after: dropped) : trimmed(word, after: done)
            }
        } else {
            left = words.compactMap { rest(of: $0, after: done) }
        }
        // 切ったところの句読点は、確定した文のもの
        if !left.isEmpty { left[0].text = String(left[0].text.drop { "、。，．,.？！?! ".contains($0) }) }
        return left.filter { !$0.text.isEmpty }
    }

    private func trimmed(_ word: TimedText, after done: TimeInterval) -> TimedText {
        let start = voiceStart(of: word.text, from: max(done, word.start), to: word.end)
        return TimedText(text: word.text, start: start, end: max(start, word.end))
    }

    /// 時刻だけで決めた、done の後ろ
    private func rest(of word: TimedText, after done: TimeInterval) -> TimedText? {
        let start = voiceStart(of: word.text, from: word.start, to: word.end), letters = DraftText.letterCount(word.text)
        guard start < done else { return trimmed(word, after: done) }
        // 語の終わりには、後ろの黙っていた時間も含まれる
        guard voices.contains(where: { $0.upperBound > done && $0.lowerBound < word.end + Self.gap }) else { return nil }
        guard letters > Self.longWord else { return (start + word.end) / 2 < done ? nil : trimmed(word, after: done) }
        // 長い文は、後ろの声だけで話しきれるなら、全部が続き
        if voices.reduce(0, { $0 + max(0, min($1.upperBound, word.end) - max($1.lowerBound, done)) }) >= Double(letters) * Self.letter { return trimmed(word, after: done) }
        return cut(TimedText(text: word.text, start: start, end: word.end), at: done).after.map { trimmed($0, after: done) }
    }

    /// 語を、時間の割合で 2 つに分ける
    private func cut(_ word: TimedText, at time: TimeInterval) -> (before: TimedText?, after: TimedText?) {
        let letters = Double(DraftText.letterCount(word.text)), parts = DraftText.split(word.text, after: Int(letters * (time - word.start) / (word.end - word.start)))
        func part(_ text: String, _ start: TimeInterval, _ end: TimeInterval) -> TimedText? { DraftText.letterCount(text) > 0 ? TimedText(text: text, start: start, end: end) : nil }
        return (part(parts.head, word.start, time), part(parts.rest, time, word.end))
    }

    /// 字の数がこれを超える語は、長い文かもしれない
    private static let longWord = 4

    /// 届いている結果を、行に分ける。長い間か、長くなった文の切れ目で分ける
    private func show() {
        var rows: [[TimedText]] = []
        for word in unconfirmed() {
            if let row = rows.last, let first = row.first, let last = row.last {
                let length = last.end - first.start
                if word.start - last.end < AudioSectioner.longPause, length < AudioSectioner.defaultMaxDuration,
                   !(length > AudioSectioner.defaultMaxDuration / 2 && last.text.last.map { "。．.?？!！".contains($0) } == true) {
                    rows[rows.count - 1].append(word)
                    continue
                }
            }
            rows.append([word])
        }
        // 確定の文が届かないまま上限を超えたら、行の元の結果も捨てる。残すと、結果が届くたびに並べ直す量が増え続ける
        let excess = DraftList.excess(rows.map { $0.reduce(0) { $0 + $1.text.count } })
        if excess > 0 {
            rows.removeFirst(excess)
            dropped = rows[0][0].start
            forget(before: dropped)
            voices.removeAll { $0.upperBound < dropped }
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
        confirmedVoice = voices.last { $0.lowerBound < position }.map { min($0.upperBound, position) } ?? confirmedVoice
        voices.removeAll { $0.upperBound < position }
        finals.removeAll { position - $0.position > Self.memory }
        if let text { finals.append((position, text)) }
        forget(before: position)
        show()
    }

    private func forget(before position: TimeInterval) {
        for i in pieces.indices { pieces[i].words.removeAll { $0.end <= position } }
        pieces.removeAll { $0.words.isEmpty }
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

    /// 裏で取ってきている言語と、取れなかったと記録に書いた言語。同じものを 2 回頼まず、つながらない間に何度も書かない
    private static let downloads = Locked<(running: Set<String>, failed: Set<String>)>(([], []))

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
        guard downloads.withLock({ $0.running.insert(language).inserted }) else { return }
        Task.detached(priority: .utility) {
            defer { _ = downloads.withLock { $0.running.remove(language) } }
            do {
                try await AssetInventory.assetInstallationRequest(supporting: [transcriber])?.downloadAndInstall()
                _ = downloads.withLock { $0.failed.remove(language) }
                NSLog("Koebumi: downloaded the speech model for live meeting text")
            } catch {
                guard downloads.withLock({ $0.failed.insert(language).inserted }) else { return }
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
