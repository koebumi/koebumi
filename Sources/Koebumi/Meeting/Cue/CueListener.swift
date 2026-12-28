import Foundation

/// 録音しているファイルから、話し終わった発言を 1 つずつ取り出し、この Mac の中で文にして MeetingCues に渡す。
/// 1 つの会議で、「会議で出た質問に答える」がオンの間だけ作る。仮の文（MeetingLiveText）とは別に動き、止まっても、録音・確定の文・自動停止には関わらない
@MainActor
final class CueListener {
    /// 話し終わった 1 つの発言。時刻は会議の始まりからの秒数
    struct Spoken: Sendable {
        var id = 0
        var speaker: Utterance.Speaker
        /// 声の始まりと終わり
        var start: TimeInterval
        var end: TimeInterval
        /// 話し終わったと決めた音の位置
        var decided: TimeInterval
        /// 話し終わったと分かった時刻
        var detected: TimeInterval = 0
        var samples: [Float]
    }

    /// 認識と、声の見分け方。テストで差し替える
    struct Dependencies {
        var cues: @MainActor () -> MeetingCues
        var engine: @MainActor (AppSettings) -> MeetingLiveText.Engine
        /// この Mac のモデルを、初めの声を待たずに読み込む
        var prepare: @MainActor (AppSettings) -> Void = { _ in }
        var transcriber: @MainActor (AppSettings, MeetingLiveText.Engine) -> FileTranscriber
        /// 話し手ごとに 1 つ作る
        var makeGate: @Sendable () async -> VoiceGate = { await VoiceGates.make() }
        /// 音声を読みに行く間隔
        var tick: Duration = .milliseconds(100)
        /// 1 つの認識を待つ長さの上限（秒）。普段は、25 秒の発言でも数秒で返る
        var recognizesWithin: TimeInterval = 30
        /// 認識が 1 つ済んだ（CLI で測るため）。聞き取れなかった発言では、文が空になる
        var onRecognized: @MainActor (Spoken, String) -> Void = { _, _ in }

        /// 使う辞書は、呼ばれたときのもの
        @MainActor
        static func app(cues: @escaping @MainActor () -> MeetingCues = { .shared },
                        words: @escaping @MainActor () -> (vocabulary: [String], dictionary: [DictionaryTerm], aliases: [String: String]) = {
            let words = DictionaryStore.shared
            return (words.terms, words.entries.map(DictionaryTerm.init), words.aliases)
        }) -> Dependencies {
            Dependencies(cues: cues, engine: { .init($0) { $0.isDownloaded } }, prepare: { LocalSpeechRuntime.shared.prewarm($0.localSpeechModel) }, transcriber: { settings, engine in
                let words = words(), settings = CueListener.onDevice(settings, engine)
                var transcriber = FileTranscriber(settings: settings, language: settings.currentDictationLanguage, vocabulary: words.vocabulary, dictionary: words.dictionary, aliases: words.aliases)
                if case .stream(let language) = engine {
                    let recognize = transcriber.recognize
                    transcriber.recognize = {
                        try await AppleParts.check(language)
                        return try await recognize($0)
                    }
                }
                return transcriber
            })
        }
    }

    /// 音は外へ送らない。クラウドを選んでいるときは、Apple の音声認識に替える
    static func onDevice(_ settings: AppSettings, _ engine: MeetingLiveText.Engine) -> AppSettings {
        guard case .stream = engine else { return settings }
        var settings = settings
        settings.sttProvider = .apple
        return settings
    }

    /// 話し終わってからこれだけたった発言には、答えない（秒）。会話としては残す
    static let answersWithin: TimeInterval = 8
    /// 認識を待たせる発言の数（話し手ごと）。超えたら、古いものから捨てる
    static let waitingLimit = 3
    /// 続けてこれだけ失敗したら、理由を出す。その後も、次の発言で試し続ける
    static let maxFailures = 3

    /// 相手の音が止まってから、自分の声を聞き始めるまで（秒）。仮の文（0.4）より短くできるのは、無音の端で始まる発言を丸ごと捨てるので、
    /// 遅れて届いた相手の声が残っても使わないため。回り込みのある会話 6 通りで、相手が話し終えて 0〜0.6 秒で始めた 216 の返事のうち、
    /// 0.4 では 48、0.3 では 80 が届いた。0.2 では 91 届くが、0.3 秒遅れて回り込むときに 8 から 4 に減る
    private static let after: TimeInterval = 0.3

    /// ここから聞く（会議の始まりからの秒数）
    let start: TimeInterval
    private let speakers: [Utterance.Speaker]
    private let dependencies: Dependencies
    private let settings: () -> AppSettings
    private let turn: SectionTurn
    private let isDictating: () -> Bool
    private let now: () -> TimeInterval
    private let onHeard: (CueHeard) -> Void
    /// 続けて文にできない理由。直ったら nil
    private let onProblem: (String?) -> Void

    /// 相手の話を聞いているか、文にしているところか。替わったときに呼ぶ
    var onHearing: (Bool) -> Void = { _ in }
    private var isHearing = false {
        didSet { if isHearing != oldValue { onHearing(isHearing) } }
    }

    private var loop: Task<Void, Never>?
    /// 声を見分ける用意ができるまでは nil
    private var detector: Detector?
    private var isStopped = false
    /// 認識を待っている発言。話し終わった順
    private(set) var waiting: [Spoken] = []
    private var lastID = 0
    private var recognizing: Task<Void, Never>?
    private var isWaitingForTurn = false
    private var engine: MeetingLiveText.Engine?
    private var failures = 0
    /// 続けて失敗している理由
    private var failure: String?
    /// 画面に出している理由
    private var problem: String?
    /// 「今の話から答える」が待っている。spoken は、待っている発言
    private var asked: (token: UUID, spoken: Int?, done: CheckedContinuation<Void, Never>)?

    init(microphone: MeetingTrack, system: MeetingTrack?, dependencies: Dependencies, settings: @escaping () -> AppSettings, turn: SectionTurn,
         presence: EchoPresence? = nil, isDictating: @escaping () -> Bool, now: @escaping () -> TimeInterval, onHeard: @escaping (CueHeard) -> Void, onProblem: @escaping (String?) -> Void) throws {
        self.dependencies = dependencies
        self.settings = settings
        self.turn = turn
        self.isDictating = isDictating
        self.now = now
        self.onHeard = onHeard
        self.onProblem = onProblem
        // 前に話したことは、確定の文から分かる
        let position = microphone.count
        start = Double(position) / MeetingTimeline.rate
        speakers = system == nil ? [.room] : [.others, .me]
        let reader = try LiveAudioReader(microphone: microphone, system: system, from: position, presence: presence, after: Self.after)
        loop = Task { [weak self, start, speakers, makeGate = dependencies.makeGate, tick = dependencies.tick] in
            // モデルを読み込む間に話したことも、ファイルに残っているので、後から聞ける
            let detector = await withTaskGroup(of: (Utterance.Speaker, UncheckedBox<VoiceGate>).self) { group in
                for speaker in speakers { group.addTask { (speaker, UncheckedBox(await makeGate())) } }
                return Detector(await group.reduce(into: [:]) { $0[$1.0] = $1.1 }, from: start)
            }
            self?.detector = detector
            var ticks = 0
            while !Task.isCancelled {
                do {
                    if ticks % 10 == 0 { self?.chooseEngine() }
                    self?.report()
                    ticks += 1
                    let chunk = try await reader.read()
                    let isSpeaking = await detector.append(chunk)
                    guard let self, !isStopped else { return }
                    receive(detector.take())
                    recognizeNext()
                    isHearing = isSpeaking || current.map { $0.speaker != .me } ?? false || waiting.contains { $0.speaker != .me }
                    if !chunk.hasMore { try? await Task.sleep(for: tick) }
                } catch {
                    NSLog("Koebumi: the meeting question listener cannot read the recording: \((error as NSError).domain) \((error as NSError).code)")
                    guard let self, !isStopped else { return }
                    stop()
                    onProblem(error.localizedDescription)
                }
            }
        }
    }

    /// 録音を止めたか、オフにした。この後は、何も渡さない
    func stop() {
        guard !isStopped else { return }
        isStopped = true
        loop?.cancel()
        // 始めた認識は取り消さない。順番は、終わったときに返す
        if isWaitingForTurn { recognizing?.cancel() }
        (waiting, isHearing) = ([], false)
        stopAsking()
    }

    /// 相手がまだ話していれば、ここまでを 1 つの発言として区切る。いちばん新しい相手の発言が文になるか、文にならないと分かるか、limit 秒が過ぎるまで待つ。
    /// 待った発言は、頼んだ側が送るので、自動では答えない。間に合わなければ、自動で答えてよいものに戻す
    func catchUp(within limit: TimeInterval) async {
        guard !isStopped, asked == nil else { return }
        let token = UUID()
        await withCheckedContinuation { done in
            asked = (token, nil, done)
            Task {
                try? await Task.sleep(for: .seconds(limit))
                if asked?.token == token { stopAsking() }
            }
            Task {
                await detector?.cut(speakers[0])
                guard asked?.token == token else { return }
                receive(detector?.take() ?? [])
                let last = waiting.last { $0.speaker != .me } ?? current.flatMap { $0.speaker == .me ? nil : $0 }
                guard let last else { return stopAsking() }
                asked?.spoken = last.id
                recognizeNext()
            }
        }
    }

    private func stopAsking() {
        let done = asked?.done
        asked = nil
        done?.resume()
    }

    // MARK: 認識

    /// 返事を待っている発言。音は、認識に渡したので持たない。待つのを諦めたら nil
    private var current: Spoken?

    private func receive(_ spoken: [Spoken]) {
        for var spoken in spoken {
            lastID += 1
            (spoken.id, spoken.detected) = (lastID, now())
            // 2 人の音は、少しずれて読める
            waiting.insert(spoken, at: waiting.lastIndex { $0.decided <= spoken.decided }.map { $0 + 1 } ?? 0)
            let same = waiting.filter { $0.speaker == spoken.speaker }
            guard same.count > Self.waitingLimit else { continue }
            waiting.removeAll { $0.id == same[0].id }
            if asked?.spoken == same[0].id { stopAsking() }
        }
    }

    /// 替わっていたら true
    @discardableResult
    private func chooseEngine() -> Bool {
        guard !isStopped else { return false }
        let settings = settings(), new = dependencies.engine(settings)
        guard new != engine else { return false }
        engine = new
        if case .local = new { dependencies.prepare(settings) }
        (failures, failure) = (0, nil)
        report()
        return true
    }

    /// 文にできない理由が替わっていたら知らせる。返事のない認識が残っていれば、それが前の CueListener のものでも、返るまで出しておく
    private func report() {
        let new = turn.cueRecognition == .overdue ? t("音声認識から返事がありません", "Speech recognition isn’t responding") : failure
        guard !isStopped, new != problem else { return }
        problem = new
        onProblem(new)
    }

    /// 確定の文と同じ認識を使うなら、順番を待つ。確定の文がクラウドの返事を待っている間は、待たない
    ///
    /// Apple の音声認識は、順番を守っても、同じアプリの中で前に認識した話によって、後の結果がわずかに変わる。
    /// 3 組の録音（75・75・66 秒）では、確定の文 1,236 字のうち誤りが 131 字から 134 字になった（文の数・時刻・順番は同じ）。
    /// モデルの保持・優先度・返す結果の種類を替えても変わらず、雑音だけを認識したときは変わらなかった。Haas では 1 字も変わらない
    private var needsTurn: Bool {
        if case .local = engine { true } else { settings().sttProvider == .apple }
    }

    private func recognizeNext() {
        guard !isStopped, recognizing == nil, turn.cueRecognition == nil, !waiting.isEmpty, !isDictating() else { return }
        recognizing = Task {
            await recognizeFirst()
            recognizing = nil
            recognizeNext()
        }
    }

    private func recognizeFirst() async {
        guard !isStopped else { return }
        chooseEngine()
        let holdsTurn = needsTurn
        if holdsTurn {
            isWaitingForTurn = true
            defer { isWaitingForTurn = false }
            guard (try? await turn.take()) != nil else { return }
        }
        // 順番を待っている間に、止めたか、音声入力が始まったか、エンジンが替わったことがある
        guard !isStopped, !waiting.isEmpty, !isDictating() else { return holdsTurn ? turn.give() : () }
        chooseEngine()
        guard let engine, holdsTurn || !needsTurn else { return }
        var spoken = waiting.removeFirst()
        let rate = MeetingTimeline.rate, voice = Int(spoken.start * rate)..<Int(spoken.end * rate)
        let section = AudioSection(samples: spoken.samples, offset: voice.lowerBound, voice: voice, resume: voice.upperBound)
        spoken.samples = []
        current = spoken
        turn.cueRecognition = .running
        // 返ってこない認識が、確定の文の順番をふさぎ続けないようにする。次の認識は、これが本当に返るまで始めない
        let limit = Task { [spoken] in
            try await Task.sleep(for: .seconds(dependencies.recognizesWithin))
            finish(spoken, nil, holdsTurn: holdsTurn)
        }
        let result: Result<String, Error>
        do { result = .success(try await dependencies.transcriber(settings(), engine).transcribe(section)?.text ?? "") } catch { result = .failure(error) }
        limit.cancel()
        turn.cueRecognition = nil
        report()
        finish(spoken, result, holdsTurn: holdsTurn)
    }

    /// 1 つの発言で、返事か時間切れ（result が nil）の、先に来たほうだけを使う
    private func finish(_ spoken: Spoken, _ result: Result<String, Error>?, holdsTurn: Bool) {
        guard current?.id == spoken.id else { return }
        current = nil
        if result == nil { turn.cueRecognition = .overdue }
        if holdsTurn { turn.give() }
        guard !isStopped else { return }
        let isAsked = asked?.spoken == spoken.id
        defer { if isAsked { stopAsking() } }
        switch result {
        case nil: report()
        case .success(let text):
            (failures, failure) = (0, nil)
            report()
            dependencies.onRecognized(spoken, text)
            guard !text.isEmpty else { return }
            onHeard(CueHeard(speaker: spoken.speaker, text: text, start: spoken.start, end: spoken.end, isAnswerable: !isAsked && now() - spoken.end <= Self.answersWithin))
        case .failure(let error):
            NSLog("Koebumi: a meeting utterance could not be recognized: \((error as NSError).domain) \((error as NSError).code)")
            // 替える前のエンジンの失敗は数えない
            guard !chooseEngine() else { return }
            failures += 1
            if failures >= Self.maxFailures { failure = failure ?? error.localizedDescription }
            report()
        }
    }
}

/// 話し手ごとに声を見分け、発言に区切る。会議の間ずっと動くので、メインスレッドの外の、自分のキューで行う
private final class Detector: @unchecked Sendable {
    private let queue = DispatchQueue(label: "Koebumi.CueListener", qos: .userInitiated)
    private let endpointers: [Utterance.Speaker: SpeechEndpointer]
    private let start: TimeInterval
    /// 自分の声のうち、無音にした範囲。queue でだけ使う
    private var muted = IndexSet()
    /// 区切ったが、まだ受け取られていない発言
    private let segmented = Locked<[CueListener.Spoken]>([])

    init(_ gates: [Utterance.Speaker: UncheckedBox<VoiceGate>], from start: TimeInterval) {
        endpointers = gates.mapValues { SpeechEndpointer(gate: $0.value) }
        self.start = start
    }

    /// 相手の声が続いているかを返す。区切った発言は take で受け取る
    func append(_ chunk: LiveAudioReader.Chunk) async -> Bool {
        await run { detector in
            detector.muted.formUnion(chunk.muted)
            // 1 つの発言は、25 秒より長くならない
            if let last = detector.muted.last { detector.muted.remove(integersIn: 0..<max(0, last - 40 * AudioFileReader.sampleRate)) }
            for (speaker, endpointer) in detector.endpointers {
                detector.keep(endpointer.append(speaker == .others ? chunk.system : chunk.microphone), speaker)
            }
            return detector.endpointers.contains { $0.key != .me && $0.value.isSpeaking }
        }
    }

    func cut(_ speaker: Utterance.Speaker) async {
        await run { detector in detector.keep([detector.endpointers[speaker]?.cut()].compactMap { $0 }, speaker) }
    }

    /// 区切った発言を、残らず受け取る。append と cut のどちらが先に戻っても、話し終わっている発言を見落とさない
    func take() -> [CueListener.Spoken] {
        segmented.withLock { spoken in
            defer { spoken = [] }
            return spoken.sorted { $0.decided < $1.decided }
        }
    }

    private func keep(_ segments: [SpokenSegment], _ speaker: Utterance.Speaker) {
        let spoken = segments.map {
            CueListener.Spoken(speaker: speaker, start: start + $0.start, end: start + $0.voiceEnd, decided: start + $0.decidedAt, samples: $0.samples)
        }.filter { speaker != .me || !isMuted($0) }
        segmented.withLock { $0 += spoken }
    }

    /// 一部を無音にした発言は、言葉が抜けて逆の意味になることがあるので使わない。確定の文は、音を消さずに作るので全文が届く。
    /// 無音の端で始まるか終わる発言も、頭か終わりが欠けている。声の始まりと終わりの見分けは、数枠ずれる
    private func isMuted(_ spoken: CueListener.Spoken) -> Bool {
        let rate = MeetingTimeline.rate, margin = 0.1
        return muted.intersects(integersIn: max(0, Int((spoken.start - margin) * rate))..<Int((spoken.end + margin) * rate))
    }

    private func run<T: Sendable>(_ work: @escaping @Sendable (Detector) -> T) async -> T {
        await withCheckedContinuation { done in queue.async { done.resume(returning: work(self)) } }
    }
}

/// Apple の音声認識の部品
private enum AppleParts {
    private struct Missing: LocalizedError {
        var errorDescription: String? {
            t("Apple の音声認識の部品がまだこの Mac にありません。いま取ってきています。", "The parts for Apple speech recognition aren’t on this Mac yet. They’re being downloaded.")
        }
    }

    private static let downloads = Locked<Set<String>>([])

    /// 部品がなければ、裏で取り始めて失敗にする。取り終わるのを待つと、その間、確定の文の順番もふさぐ
    static func check(_ language: String) async throws {
        switch await AppleTranscriber.assetStatus(locale: language) {
        case .installed: return
        case .unsupported: throw TranscriptionError.unsupportedLocale(language)
        default:
            if downloads.withLock({ $0.insert(language).inserted }) {
                Task.detached(priority: .utility) {
                    _ = try? await AppleTranscriber.ensureAssets(locale: language)
                    _ = downloads.withLock { $0.remove(language) }
                }
            }
            throw Missing()
        }
    }
}
