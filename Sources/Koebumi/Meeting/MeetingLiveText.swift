import Foundation

/// 録音中に、話している途中の文（仮の文）を作る。確定の文は MeetingTranscription が今までどおり作り、届いたら置き換える。
/// 仮の文が作れなくても、録音・確定の文・自動停止には関わらない
@MainActor
final class MeetingLiveText {
    /// 仮の文を作る認識
    enum Engine: Equatable, Sendable {
        /// この Mac のモデルで、まだ確定していない区間を認識し直す
        case local(LocalSpeechModel, languages: [String], removesFillers: Bool)
        /// Apple の音声認識に流し続ける
        case stream(language: String)

        /// 設定で選んでいるモデルが、録音しながら認識し直せるなら、それを使う。クラウドなどを選んでいるときは Apple の音声認識にする。
        /// クラウドには送らない。同じ音声を何度も送ることになり、料金も、Mac の外へ出る音声も増える
        init(_ settings: AppSettings, isDownloaded: (LocalSpeechModel) -> Bool) {
            let current = settings.currentDictationLanguage, languages = settings.sttLanguages(current: current), model = settings.localSpeechModel
            if settings.sttProvider == .local, model.transcribesWhileRecording, model.unsupportedLanguage(in: languages) == nil, isDownloaded(model) {
                self = .local(model, languages: languages, removesFillers: settings.removeFillersInTranscript)
            } else {
                self = .stream(language: current)
            }
        }
    }

    /// 認識と、間隔。テストで差し替える
    struct Dependencies {
        var engine: @MainActor (AppSettings) -> Engine
        /// この Mac のモデルを、初めの声を待たずに読み込む。待つと、初めの文が約 1.5 秒遅れる
        var prepare: @MainActor (AppSettings) -> Void = { _ in }
        /// この Mac のモデルでの認識
        var recognize: @MainActor (AppSettings) -> @Sendable (RecordedAudio) async throws -> String
        var stream: @MainActor (_ language: String) -> StreamDraftTrack.Make
        /// 確定の文と同じく、表記と辞書の語をそろえる
        var tidy: @MainActor (String) -> String
        var isLowPower: @Sendable () -> Bool = { ProcessInfo.processInfo.isLowPowerModeEnabled }
        /// 音声を読みに行く間隔
        var tick: Duration = .milliseconds(100)

        /// 使う辞書は、呼ばれたときのもの
        @MainActor
        static func app(words: @escaping @MainActor () -> (vocabulary: [String], dictionary: [DictionaryTerm], aliases: [String: String]) = {
            let words = DictionaryStore.shared
            return (words.terms, words.entries.map(DictionaryTerm.init), words.aliases)
        }) -> Dependencies {
            Dependencies(engine: { Engine($0) { $0.isDownloaded } }, prepare: { LocalSpeechRuntime.shared.prewarm($0.localSpeechModel) }, recognize: { settings in
                let words = words()
                let request = TranscriptionRequest(languages: settings.sttLanguages(current: settings.currentDictationLanguage), vocabulary: words.vocabulary, dictionary: words.dictionary)
                let transcriber = LocalModelTranscriber(model: settings.localSpeechModel, removeFillers: settings.removeFillersInTranscript)
                return { try await transcriber.transcribe($0, request) }
            }, stream: { language in
                let vocabulary = words().vocabulary
                return { try await AppleLiveStream.make(language, vocabulary: vocabulary, onResult: $0, onEnd: $1) }
            }, tidy: { FileTranscriber.tidy($0, aliases: words().aliases) })
        }
    }

    /// 認識に使ってよい時間の割合。残りは、確定の文と音声入力のために空けておく。
    /// 0.7 秒ごとに認識し直すと、2 人が話し続けたときに 4 割を使った
    private static let share = 0.3, lowPowerShare = 0.12
    /// 同じ人の文を認識し直す間隔の下限（秒）
    private static let interval: TimeInterval = 0.5, lowPowerInterval: TimeInterval = 1.5
    /// まだ字が出ていない人は、早めに認識し直す（秒）
    private static let firstInterval: TimeInterval = 0.25
    /// 流す認識に渡すのを待つ長さの上限（サンプル数）
    private static let maxHeld = 10 * AudioFileReader.sampleRate
    /// 認識に続けて失敗したら、あきらめる回数。エンジンを変えるか、確定の文が届いたら、また始める
    private static let maxFailures = 5
    /// これより小さい音しかない区間は、認識に渡す前に大きくする（FileTranscriber と同じ）
    private static let quietPeak: Float = 0.05

    @MainActor
    private struct Side {
        var speaker: Utterance.Speaker
        var position = 0
        /// 前のエンジンで作った文。確定の文が届くまで残す
        var old = DraftList()
        var local: LocalDraftTrack?
        var stream: StreamDraftTrack?
        var recognizedAt: ContinuousClock.Instant?
        /// 流す認識に、まだ渡していない音声
        var held: [Float] = []

        var spans: [DraftSpan] { old.spans + (local?.list.spans ?? []) + (stream?.list.spans ?? []) }
    }

    private let drafts: MeetingDrafts
    private let dependencies: Dependencies
    private let settings: () -> AppSettings
    private let turn: SectionTurn
    private let isDictating: () -> Bool
    private let reader: LiveAudioReader
    private var sides: [Side]
    private var engine: Engine?
    /// 仮の文を必要とする所があるか。ない間は、音声だけをためておく
    private var isNeeded = false
    private var lastID = 0
    private var loop: Task<Void, Never>?
    private var isStopped = false

    // この Mac のモデルでの認識
    private var isRecognizing = false
    private var nextAllowed = ContinuousClock.now
    private var failures = 0
    /// 次に認識する人。2 人の番を交互にする
    private var next = 0

    init(microphone: MeetingTrack, system: MeetingTrack?, drafts: MeetingDrafts, dependencies: Dependencies, settings: @escaping () -> AppSettings,
         turn: SectionTurn, presence: EchoPresence? = nil, isDictating: @escaping () -> Bool) throws {
        self.drafts = drafts
        self.dependencies = dependencies
        self.settings = settings
        self.turn = turn
        self.isDictating = isDictating
        reader = try LiveAudioReader(microphone: microphone, system: system, presence: presence)
        sides = system == nil ? [Side(speaker: .room)] : [Side(speaker: .others), Side(speaker: .me)]
        loop = Task { [weak self, reader, tick = dependencies.tick] in
            var ticks = 0
            while !Task.isCancelled {
                let chunk: LiveAudioReader.Chunk
                do { chunk = try await reader.read() } catch {
                    NSLog("Koebumi: live meeting text cannot read the recording: \((error as NSError).domain) \((error as NSError).code)")
                    self?.fail()
                    return
                }
                guard let self, !isStopped else { return }
                // モデルのファイルがあるかも見るので、毎回は確かめない
                if ticks % 10 == 0 { chooseEngine() }
                ticks += 1
                checkNeeds()
                receive(chunk)
                recognizeNext()
                if !chunk.hasMore { try? await Task.sleep(for: tick) }
            }
        }
    }

    /// 録音は続いているのに、読めなくなった。出ている文は確定しても消せないので、今消す
    private func fail() {
        guard !isStopped else { return }
        let speakers = sides.map(\.speaker)
        stop()
        for speaker in speakers { drafts.show([], for: speaker) }
    }

    /// 録音を止めた。出ている文は、呼んだ側が MeetingDrafts から消す
    func stop() {
        guard !isStopped else { return }
        isStopped = true
        loop?.cancel()
        for side in sides { side.stream?.stop() }
        sides = []
    }

    private func makeID() -> Int {
        lastID += 1
        return lastID
    }

    /// 録音中にエンジンを変えたら、届いた文は残し、続きから新しいほうを使う。
    /// 変えたら true を返す
    @discardableResult
    private func chooseEngine() -> Bool {
        let settings = settings(), new = dependencies.engine(settings)
        guard new != engine else { return false }
        engine = new
        if isNeeded, case .local = new { dependencies.prepare(settings) }
        failures = 0
        for i in sides.indices {
            sides[i].old.set(sides[i].spans)
            sides[i].stream?.stop()
            (sides[i].local, sides[i].stream, sides[i].held) = (nil, nil, [])
            let makeID: () -> Int = { [weak self] in self?.makeID() ?? 0 }
            switch new {
            case .local: sides[i].local = LocalDraftTrack(from: sides[i].position, makeID: makeID)
            case .stream(let language):
                let stream = StreamDraftTrack(from: Double(sides[i].position) / MeetingTimeline.rate, isUnspaced: Languages.isUnspaced(language), makeID: makeID,
                                              make: dependencies.stream(language))
                stream.onChange = { [weak self] in self?.show(i) }
                stream.canFeed = { [weak self] in self?.holdsStream == false }
                stream.isNeeded = isNeeded
                sides[i].stream = stream
            }
        }
        return true
    }

    private func checkNeeds() {
        guard drafts.isNeeded != isNeeded else { return }
        isNeeded = drafts.isNeeded
        if isNeeded, case .local = engine { dependencies.prepare(settings()) }
        // 再び始めるのは、receive で音声を渡すとき
        if !isNeeded { for side in sides { side.stream?.isNeeded = false } }
    }

    /// Apple の音声認識は、同じ音声でも 1〜2 字違う結果を返すことがある。同時に 2 つ動かすと、1 つのときには出ない違いも出た。
    /// 確定の文を Apple で認識している間は、仮の文の音声をためておき、終わってから渡す
    private var holdsStream: Bool { turn.isBusy && settings().sttProvider == .apple }

    private func receive(_ chunk: LiveAudioReader.Chunk) {
        let holds = holdsStream
        for i in sides.indices {
            let samples = sides[i].speaker == .others ? chunk.system : chunk.microphone
            sides[i].position += samples.count
            sides[i].local?.append(samples)
            guard let stream = sides[i].stream else { continue }
            sides[i].held += samples
            if holds, sides[i].held.count < Self.maxHeld { continue }
            stream.isNeeded = isNeeded
            stream.append(sides[i].held)
            sides[i].held = []
        }
    }

    private func show(_ i: Int) {
        guard !isStopped else { return }
        drafts.show(sides[i].spans.map { span in
            var span = span
            // 流す認識の文は、ここで表記をそろえる。語の時刻と対応させるために、元の文はそのまま持っておく
            if !span.words.isEmpty { span.text = dependencies.tidy(span.text) }
            return span
        }, for: sides[i].speaker)
    }

    /// 確定の側が、position 秒まで済ませた。section は確定の文で、声ではなかったところなら nil
    func confirm(_ speaker: Utterance.Speaker, until position: TimeInterval, _ section: TranscribedSection?) {
        guard !isStopped, let i = sides.firstIndex(where: { $0.speaker == speaker }) else { return }
        // 確定の側で認識できているなら、また試してよい
        if section != nil { failures = 0 }
        sides[i].old.confirm(until: position, text: section?.text)
        sides[i].local?.confirm(until: position, text: section?.text)
        sides[i].stream?.confirm(until: position, text: section?.text)
        show(i)
    }

    // MARK: - この Mac のモデル

    /// 確定の文が認識を待っていないときだけ、次の人の区間を認識する
    private func recognizeNext() {
        guard isNeeded, case .local = engine, !isRecognizing, failures < Self.maxFailures, .now >= nextAllowed, !isDictating() else { return }
        let isLowPower = dependencies.isLowPower()
        for k in sides.indices {
            let i = (next + k) % sides.count
            let interval = isLowPower ? Self.lowPowerInterval : sides[i].local?.isUnheard == true ? Self.firstInterval : Self.interval
            if let last = sides[i].recognizedAt, .now - last < .seconds(interval) { continue }
            guard let request = sides[i].local?.request() else { continue }
            // 使うエンジンを替えた直後に、手放したモデルを読み直さない
            guard !chooseEngine(), turn.tryTake() else { return }
            next = i + 1
            recognize(request, i, share: isLowPower ? Self.lowPowerShare : Self.share)
            return
        }
    }

    private func recognize(_ request: LocalDraftTrack.Request, _ i: Int, share: Double) {
        isRecognizing = true
        let recognize = dependencies.recognize(settings()), engine = engine, started = ContinuousClock.now
        sides[i].recognizedAt = started
        var audio = RecordedAudio(samples: request.samples)
        if audio.peak < Self.quietPeak { audio = audio.normalized() }
        // 途中で録音を止めても取り消さない。順番を必ず返す
        Task {
            let result: Result<String, Error>
            do { result = .success(try await recognize(audio)) } catch { result = .failure(error) }
            turn.give()
            isRecognizing = false
            let took = (ContinuousClock.now - started) / .seconds(1)
            // 初めの 1 回はモデルの読み込みを含むので、長くは空けない
            nextAllowed = .now + .seconds(min(took * (1 / share - 1), 5))
            guard !isStopped, engine == self.engine else { return }
            switch result {
            case .success(let text):
                failures = 0
                sides[i].local?.receive(dependencies.tidy(text), for: request)
                show(i)
            case .failure(let error):
                failures += 1
                nextAllowed = .now + .seconds(2 * Double(failures))
                NSLog("Koebumi: live meeting text could not be recognized: \((error as NSError).domain) \((error as NSError).code)")
            }
        }
    }
}
