import AVFoundation
import AppKit
import Combine

/// 録音中の音声をストリーミング認識セッションへ渡す。セッションの準備ができるまでは溜めておく。
final class StreamFeeder: @unchecked Sendable {
    private let lock = NSLock()
    private var pending: [AVAudioPCMBuffer] = []
    private var session: TranscriptionSession?
    private var closed = false
    private var receivedSamples = 0
    /// reset / restart のたびに増える。遅れて準備できた古いセッションを取り付けないために使う。
    private(set) var epoch = 0

    func reset() {
        lock.withLock {
            pending = []
            session = nil
            closed = false
            receivedSamples = 0
            epoch += 1
        }
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        lock.withLock {
            guard !closed else { return }
            receivedSamples += Int(buffer.frameLength)
            if let session { session.append(buffer) } else { pending.append(buffer) }
        }
    }

    /// セッションを取り付ける。古い epoch のものなら取り付けずに false を返す。
    func attach(_ s: TranscriptionSession, epoch expected: Int) -> Bool {
        lock.withLock {
            guard !closed, epoch == expected else { return false }
            session = s
            for b in pending { s.append(b) }
            pending = []
            return true
        }
    }

    var currentEpoch: Int { lock.withLock { epoch } }

    /// 認識言語を途中で変えたとき、ここまでの音声を新しいセッションに渡し直す
    func restart(with recorder: AudioRecorder) {
        lock.withLock {
            session = nil
            epoch += 1
            let snapshot = recorder.snapshot().samples
            let upTo = min(receivedSamples, snapshot.count)
            pending = AppleSpeechSession.buffer(from: Array(snapshot[0..<upTo])).map { [$0] } ?? []
        }
    }

    func close() {
        lock.withLock {
            closed = true
            pending = []
        }
    }
}

@MainActor
final class DictationController: ObservableObject {
    enum Phase: Equatable {
        case idle
        case recording
        case processing
        /// 入力し終えた。短いチェックを見せて消えるまでの間で、待機中と同じく次の録音を始められる
        case done
        case message(String, isError: Bool)
    }

    @Published private(set) var phase: Phase = .idle {
        didSet {
            hotkeys.refreshState()
            if phase != .recording && phase != .processing { live = LiveTranscript() }
            if phase != .recording { notice = .none }
            // didSet の中で phase を変えると画面に届かないので、終わってから出す
            if phase == .idle, !waitingNotices.isEmpty { Task { showWaitingNotice() } }
        }
    }
    @Published private(set) var mode: Mode = .dictate {
        didSet { hotkeys.refreshState() }
    }
    /// 今の声の大きさ（0〜1）。音声バーの線の高さに使う
    let voiceLevel = VoiceLevel()
    /// 録音中のバーに出す知らせ（経過時間・残り時間・声が聞こえない）
    @Published private(set) var notice = RecordingNotice.none
    /// 録音中に書き起こした、ここまでに話した内容（音声バーに出す）。録音中に書き起こすエンジンでだけ入る
    @Published private(set) var live = LiveTranscript()
    let answerCard = AnswerCardModel()
    /// 回答カードの中身。出ている間に Ask anything で話すと、続きの質問になる
    var answer: AnswerCardContent? {
        get { answerCard.content }
        set {
            let changesVisibility = (answerCard.content == nil) != (newValue == nil)
            answerCard.content = newValue
            // Esc の行き先だけに関わるので、回答が伸びるたびには呼ばない
            if changesVisibility { hotkeys.refreshState() }
        }
    }
    /// 整形のための録音を始めて、いったん隠したカード。Fn + Space のように押すと整形の録音から始まって Ask anything に切り替わるので、
    /// 切り替わったら元に戻す
    private var parkedAnswer: AnswerCardContent?
    private var parkingTask: Task<Void, Never>?
    @Published private(set) var retrying: Set<UUID> = [] {
        didSet { if !retrying.isEmpty { styleTrials.cancel() } }
    }
    /// 再処理の前に、前のやり取りを別の AI に送ってよいかを確かめているところ
    @Published var retryConsent: RetryConsent?

    struct RetryConsent: Equatable {
        var item: HistoryItem
        /// これから送る AI
        var engine: String
        var destination: AskDestination
    }

    /// テストでは、ファイルに書かないものに差し替える
    var settingsStore: SettingsStore
    var history = HistoryStore.shared
    var dictionary = DictionaryStore.shared
    var personalization = PersonalizationStore.shared
    var stats = StatsStore.shared
    let recorder = AudioRecorder()
    let hotkeys = HotkeyManager()
    let watcher = CorrectionWatcher()
    /// ディクテーションの録音中に、画面に線を描く
    let pen = PenSession()

    private let feeder = StreamFeeder()
    private var sessionTask: Task<TranscriptionSession?, Error>?
    /// 認識・整形・入力をしている処理。cancel() で取り消す
    var processingTask: Task<Void, Never>?
    private var selectionTask: Task<SelectionInfo?, Never>?
    private var surroundingTask: Task<SurroundingText?, Never>?
    private var agentTask: Task<AgentTarget, Never>?
    private var context = AppContextInfo.unknown
    private var muteToken: AudioDevices.MuteToken?
    /// 開始の音が鳴り終わるのを待ってからミュートする予約。録音が終わったら取り消す
    private var muteTask: Task<Void, Never>?
    private var recordStart = Date()
    private var voice = VoicePresence()
    private var tick: Timer?
    private var messageTask: Task<Void, Never>?
    /// 録音中・処理中・結果の表示中に届いた、今の録音と関係のない知らせ。待機中に戻ったら順に出す。出すときに意味がなくなっていれば nil を返す
    private var waitingNotices: [WaitingNotice] = []
    /// 今出している、1 回しか出さない知らせ
    private var shownOnce: (notice: WaitingNotice, at: ContinuousClock.Instant)?
    /// 知らせを待たせる上限。過ぎたら、何のことか分からなくなるので出さない（再処理の結果と失敗は、履歴で確かめられる）
    var noticeLifetime: Duration = .seconds(60)
    /// 1 回しか出さない知らせを、読めたとみなすまでの時間。これより早く次の録音で消えたら、後で 1 回だけ出し直す
    var noticeReadTime: Duration = .seconds(2)
    /// 待機中に戻ってから出す知らせが残っているか（テスト用）
    var hasWaitingNotices: Bool { !waitingNotices.isEmpty }
    /// 入力先のアプリに書き込む処理（テストで差し替える）
    var insertText = TextInserter.insert
    var replaceSelection = TextInserter.replaceSelection
    var replaceInserted = TextInserter.replace
    var pasteImages: (PenDelivery) async -> (arrived: Bool, message: String?) = { await $0.paste() }
    var pressReturn: (Duration) async -> Void = { await TextInserter.pressReturn(after: $0) }
    /// 許可の確認を読み直して、選択肢を選び、続きを貼り付ける処理（テストで差し替える）
    var readPrompt: @Sendable (pid_t, String?, String?) -> PermissionPrompt? = { AgentWorkspace.permissionPrompt(pid: $0, windowTitle: $1, herdrPane: $2) }
    var chooseOption = TextInserter.choose
    var pasteText = TextInserter.paste
    var copyText = TextInserter.copyToClipboard
    /// 文を入力した場所にまだいるかを調べる処理（テストで差し替える）
    var probe = TargetProbe()
    /// T3 Code でフォーカス中の要素のクラスと、端末で動いているエージェントを調べる処理（テストで差し替える）
    var focusedClasses = T3Code.focusedClasses
    var locateAgents: @Sendable (pid_t, String?) -> AgentTarget = { AgentWorkspace.locate(pid: $0, windowTitle: $1) }
    /// 録音の開始に使う、この Mac の機能（テストで差し替える）
    var microphoneGranted = { Permissions.microphoneGranted }
    var currentContext = AppContext.current(overrides:)
    lazy var startRecorder: (String?) throws -> Void = { [recorder] in try recorder.start(deviceUID: $0) }
    lazy var stopRecorder: () -> RecordedAudio = { [recorder] in recorder.stop() }
    var selectedText = TextInserter.selectedText
    lazy var makeTranscriber: (String) -> Transcriber = { [settingsStore] in TranscriberFactory.make(settings: settingsStore.settings, language: $0) }
    var makeAppleTranscriber: (String) -> Transcriber = { AppleTranscriber(locale: $0) }
    /// 選んだこの Mac のモデルがないときに、取り直して知らせる。アプリの起動時に入れる（nil なら、モデルがなければ失敗として伝える）
    var missingModels: MissingModelRecovery? {
        didSet {
            missingModels?.onFailure = { [weak self] id in
                guard let self, let text = missingModels?.failureNotice(id) else { return }
                notify(text, isError: true, expires: false) { [weak self] in self?.missingModels?.failureNotice(id) }
            }
        }
    }
    /// この録音で、ファイルがなくて使えなかったモデル。代わりに Apple の音声認識を使う。途中で取り直しが終わっても、この録音の間は変えない
    @Published private(set) var missingModel: LocalSpeechModel?
    lazy var startEngines: (Mode) -> Void = { [unowned self] in prepareEngines(for: $0) }
    lazy var makeEngine: () -> LLMEngine? = { [settingsStore] in LLMFactory.make(settings: settingsStore.settings) }
    lazy var styleTrials = StyleTrialRunner(personalization: personalization)
    private var styleTrialEvents: AnyCancellable?
    /// 起動してから話しかけた種類のアプリとエージェント（新しい順）
    private var spokenPlaces: [StyleTrial.Place] = []
    var modifierFlags: () -> CGEventFlags = { CGEventSource.flagsState(.hidSystemState) }
    private var sessionLanguage = "ja-JP"
    /// 録音ごとに増える番号。キャンセル済みの古い処理が新しい録音の状態を書き換えないようにする。
    private var generation = 0
    /// 直前に入力した文。AI の整形を元に戻すとき（⌘⌥Z）に使う
    private var lastInsertion: LastInsertion?

    private struct LastInsertion {
        /// 入力した録音（履歴と同じ番号）
        var id: UUID
        var polished: String
        /// AI を通さずに整えた文
        var plain: String
        var showingPlain = false

        var current: String { showingPlain ? plain : polished }
        var other: String { showingPlain ? polished : plain }
    }

    /// 1 回の録音の処理に必要なものをまとめたもの
    private struct Job {
        var generation: Int
        var mode: Mode
        var context: AppContextInfo
        var language: String
        var targetLanguage: String?
        var session: Task<TranscriptionSession?, Error>?
        var missingModel: LocalSpeechModel?
        var selection: Task<SelectionInfo?, Never>?
        var surrounding: Task<SurroundingText?, Never>?
        var agent: Task<AgentTarget, Never>?
        /// ペンで描いた画像
        var drawings: Task<PenImages, Never>?
        /// 続けて質問したときの、話し終えたときに出ていたカード
        var conversation: AnswerCardContent?
    }

    static let maxDuration: TimeInterval = 10 * 60

    private var settings: AppSettings { settingsStore.settings }

    var engineState: EngineState {
        switch phase {
        case .recording: return .recording(mode)
        case .processing: return .busy
        case .idle, .done, .message: return .idle
        }
    }

    init(settingsStore: SettingsStore? = nil) {
        self.settingsStore = settingsStore ?? .shared
        hotkeys.stateProvider = { [unowned self] in engineState }
        hotkeys.onCommand = { [unowned self] command in handle(command) }
        hotkeys.escapeTargetProvider = { [unowned self] in answer != nil }
        hotkeys.penProvider = { [unowned self] in pen.isOut }
        pen.onToggle = { [unowned self] in hotkeys.refreshState() }
        hotkeys.onIdleEscape = { [unowned self] in closeAnswer() }
        recorder.onLevel = { [weak self] level in self?.pushLevel(level) }
        recorder.onBuffer = { [feeder] buffer in feeder.append(buffer) }
        watcher.onLearn = { [weak self] term, replaced in
            guard let self, settings.autoAddDictionary else { return false }
            return dictionary.learn(term, replaced: replaced)
        }
        watcher.onForget = { [weak self] term, replaced in
            self?.dictionary.forget(term, replaced: replaced)
        }
    }

    func handle(_ command: HotkeyCommand) {
        switch command {
        case .begin(let m): begin(m)
        case .switchMode(let m): switchMode(m)
        case .finish: finish()
        case .cancel: cancel()
        case .abort: abort()
        case .pasteLast: pasteLastResult()
        case .revertLast: revertLast()
        case .togglePen: togglePen()
        case .penEscape: pen.escape()
        }
    }

    // MARK: - 録音

    func begin(_ newMode: Mode) {
        if case .recording = phase { return }
        if phase == .processing { return }
        messageTask?.cancel()
        keepUnreadNotice()

        guard microphoneGranted() else {
            if Permissions.microphoneDenied {
                showMessage(t("マイクへのアクセスを許可してください", "Allow microphone access in System Settings"), isError: true)
                Permissions.openMicrophoneSettings()
            } else {
                Task { _ = await Permissions.requestMicrophone() }
            }
            return
        }

        watcher.stop()
        // 文体の学習が AI を使っていると、この録音の整形がその後ろで待たされる
        personalization.cancelAnalysis()
        styleTrials.cancel()
        generation += 1
        pen.discard()
        mode = newMode
        context = currentContext(settings.appCategoryOverrides)
        if let pid = context.pid, pid != ProcessInfo.processInfo.processIdentifier {
            TextInserter.enableAccessibility(for: pid)
        }
        selectionTask = newMode == .ask ? Task { await selectedText() } : nil
        surroundingTask = readSurrounding(mode: newMode)
        agentTask = detectAgents()

        feeder.reset()
        // 履歴の音声を聞いていたら、録音に入らないように先に止める（何も聞いていなければ何もしない）
        AudioPlayback.shared.close()
        // 開始の音は録音より先に鳴らす。Bluetooth のマイクで録ると、イヤホンが通話用の接続に切り替わる間は音を出せず、
        // 録音の後に鳴らすと 1.7 秒ほど遅れたり、鳴らなかったりした
        Sounds.start()
        do {
            try startRecorder(settings.microphoneUID)
        } catch {
            showMessage(error.localizedDescription, isError: true)
            return
        }

        live = LiveTranscript()
        missingModel = nil
        phase = .recording
        if newMode != .ask { parkAnswer() }
        recordStart = Date()
        voice = VoicePresence()
        voiceLevel.value = 0
        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.onTick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        tick = timer
        startEngines(newMode)
    }

    /// 録音を始めた直後に、ほかの音を止め、認識と整形の準備をする
    private func prepareEngines(for newMode: Mode) {
        if settings.muteWhileDictating {
            muteTask = Task {
                // 開始の音が鳴り終わってからミュートする（途中で消すと、上がる 2 音目が聞こえない）
                try? await Task.sleep(for: .seconds(Sounds.startLength + 0.05))
                // 待っている間にこの録音が終わっていたら消さない。Fn を素早く押すと、次の録音の開始の音を途中で消していた
                guard !Task.isCancelled, phase == .recording, muteToken == nil else { return }
                muteToken = AudioDevices.muteOutput()
            }
        }
        missingModel = missingModels?.missingModel()
        startSession(language: settings.currentDictationLanguage)
        if settings.sttProvider == .local, missingModel == nil {
            LocalSpeechRuntime.shared.prewarm(settings.localSpeechModel)
        }
        if settings.llmProvider == .appleOnDevice {
            AppleLLMEngine.prewarm(mode: newMode, language: settings.currentDictationLanguage)
        }
        // Codex は起動に 1 秒ほどかかるので、話している間に起動しておく
        if settings.llmProvider == .codex {
            Task { await CodexAppServer.shared.prewarm() }
        }
    }

    /// 入力欄とウィンドウの文字列を、録音と並行して読む（応答の遅いアプリでもメインスレッドを止めない）。
    /// Ask anything では、メールの返信先を読むためにメールでだけ読む
    private func readSurrounding(mode: Mode) -> Task<SurroundingText?, Never>? {
        let s = settings
        guard s.contextAwareness != .off, mode != .ask || context.category == .email,
              context.pid != ProcessInfo.processInfo.processIdentifier else { return nil }
        let includeScreen = s.shareSurroundingWithLLM || s.shareSurroundingWithSTT
        let pid = context.pid
        return Task.detached(priority: .userInitiated) { SurroundingTextReader.read(pid: pid, includeScreen: includeScreen) }
    }

    /// 端末なら、Claude Code・Codex が動いているかと、その作業フォルダを調べる（録音と並行して読む）。T3 Code は調べるまでもない。
    /// アプリの種類を指定したアプリでは、指定した種類のままにする
    private func detectAgents() -> Task<AgentTarget, Never>? {
        guard settings.detectCodingAgents, let pid = context.pid,
              CodingAgent.shouldLocate(context.bundleID, overrides: settings.appCategoryOverrides)
        else { return nil }
        if let app = CodingAgent.app(context.bundleID) {
            return Task { AgentTarget(agents: [app], commands: AgentWorkspace.builtInCommands(for: app)) }
        }
        let title = context.windowTitle
        return Task.detached(priority: .userInitiated) { [locateAgents] in locateAgents(pid, title) }
    }

    private func startSession(language: String) {
        sessionLanguage = language
        let usesApple = settings.sttProvider == .apple || missingModel != nil
        let transcriber = missingModel == nil ? makeTranscriber(language) : makeAppleTranscriber(language)
        var request = transcriptionRequest(language: language)
        let generation = generation
        let feeder = feeder
        let epoch = feeder.currentEpoch
        request.onLive = { [weak self] event in
            let now = Date()
            Task { @MainActor in
                // epoch が違うのは、話す言語を切り替える前のセッションから遅れて届いたもの
                guard let self, self.generation == generation, feeder.currentEpoch == epoch,
                      self.phase == .recording || self.phase == .processing else { return }
                let shown = self.live.text
                self.live.receive(event, at: now)
                if self.live.text != shown { self.voice.recognized(at: now.timeIntervalSince(self.recordStart)) }
            }
        }
        // Apple の音声認識は、録音中の表示のためだけに認識をもう 1 つ動かすので、札を出さない設定なら頼まない
        if usesApple, !settings.showLiveTranscript { request.onLive = nil }
        let surrounding = settings.shareSurroundingWithSTT ? surroundingTask : nil
        // この Mac のモデルは、話し終えたときの認識もこのセッションで行うので、録音の後にまとめて認識するときと同じく作業フォルダのファイル名も渡す
        let agent = settings.shareSurroundingWithSTT && settings.sttProvider == .local && !usesApple ? agentTask : nil
        sessionTask = Task {
            // 画面に出ている人名や用語を音声認識のヒントにする（読み取りは 0.3 秒ほどで終わる。その間の音声は溜めてある）
            var terms = await surrounding?.value?.terms ?? []
            if let files = await agent?.value.files { terms += FileNameFixer.hints(files) }
            guard let session = try await transcriber.makeSession(Self.addingTerms(terms, to: request)) else { return nil }
            guard feeder.attach(session, epoch: epoch) else {
                session.cancel()
                return nil
            }
            return session
        }
    }

    private func transcriptionRequest(language: String) -> TranscriptionRequest {
        TranscriptionRequest(languages: settings.sttLanguages(current: language), vocabulary: dictionary.terms,
                             dictionary: dictionary.entries.map(DictionaryTerm.init))
    }

    /// 画面から拾った語を辞書の前に足す（ヒントの数に上限があるため、その場の語を優先する）
    private static func addingTerms(_ terms: [String], to request: TranscriptionRequest) -> TranscriptionRequest {
        var r = request
        r.vocabulary = terms.filter { !request.vocabulary.contains($0) } + request.vocabulary
        return r
    }

    func switchMode(_ newMode: Mode) {
        guard phase == .recording, newMode != mode else { return }
        mode = newMode
        // ペンはディクテーションだけで使う
        if newMode != .dictate { pen.discard() }
        if newMode == .ask { unparkAnswer() } else { parkAnswer() }
        if settings.llmProvider == .appleOnDevice {
            AppleLLMEngine.prewarm(mode: newMode, language: sessionLanguage)
        }
        if newMode == .ask, selectionTask == nil {
            selectionTask = Task { await selectedText() }
        }
    }

    /// 録音中に話す言語を切り替える（Apple の音声認識は言語を自動判定しないため）
    func changeDictationLanguage(_ language: String) {
        settingsStore.settings.activeDictationLanguage = language
        guard phase == .recording, settings.sttProvider == .apple || missingModel != nil, language != sessionLanguage else { return }
        let old = sessionTask
        Task { (try? await old?.value)??.cancel() }
        feeder.restart(with: recorder)
        live = LiveTranscript()
        startSession(language: language)
    }

    func changeTranslationTarget(_ target: String) {
        settingsStore.settings.activeTranslationTarget = target
    }

    /// ペンを出し入れする。翻訳と Ask anything では使えない
    func togglePen() {
        guard phase == .recording, mode == .dictate else { return }
        pen.toggle()
    }

    func finish() {
        guard phase == .recording else { return }
        let drawings = pen.finish()
        forgetParkedAnswer()
        // 整形と翻訳を始めたら、前の会話は終わり
        if mode != .ask { answer = nil }
        phase = .processing
        let job = Job(
            generation: generation, mode: mode, context: context, language: sessionLanguage,
            targetLanguage: mode == .translate ? settings.currentTranslationTarget : nil,
            session: sessionTask, missingModel: missingModel, selection: selectionTask, surrounding: surroundingTask, agent: agentTask,
            drawings: drawings, conversation: answer
        )
        sessionTask = nil
        selectionTask = nil
        surroundingTask = nil
        agentTask = nil
        processingTask = Task {
            // キーを離した直後の語尾まで録れるよう、少し待ってから止める（止めた後に終了音を鳴らす）
            try? await Task.sleep(for: .milliseconds(150))
            // 待っている間に取り消されたら、録音しながら書き起こすセッションも止める（止めないと裏で動き続けていた）
            guard job.generation == generation else {
                Self.cancelSession(job.session)
                return
            }
            let audio = stopRecording()
            Sounds.stop()
            await process(audio: audio, job: job)
        }
    }

    func cancel() {
        switch phase {
        case .recording:
            pen.discard()
            _ = stopRecording()
            discardSession()
            forgetParkedAnswer()
            Sounds.cancel()
            // 続けて質問するのをやめただけなので、前の回答のカードは残す
            phase = .idle
        case .processing:
            processingTask?.cancel()
            processingTask = nil
            generation += 1
            if recorder.isRecording { _ = stopRecording() }
            Sounds.cancel()
            // 書いている途中なら、カードごと閉じる（カードの Esc の表示と同じ動き）。届いた分は履歴に残る。
            // まだ書き始めていなければ、続けて質問する前の回答を残す
            if answer?.isStreaming == true { answer = nil }
            phase = .idle
        default:
            answer = nil
        }
    }

    /// カードを閉じて、会話を終える。書いている途中や、続きの質問に答えている途中なら、それも止める
    func closeAnswer() {
        if phase == .processing, mode == .ask { cancel() }
        answer = nil
    }

    /// カードのボタンから、続きの質問を話し始める。もう一度押すと話し終える
    func followUp() {
        if phase == .recording, mode == .ask {
            finish()
        } else if answer?.isStreaming == false {
            begin(.ask)
        }
    }

    /// 整形や翻訳の録音が始まったので、カードを隠す。Ask anything に切り替わるかもしれない間は待つ
    private func parkAnswer() {
        parkingTask?.cancel()
        guard answer != nil else { return }
        parkingTask = Task {
            try? await Task.sleep(for: .seconds(0.4))
            guard !Task.isCancelled, phase == .recording, mode != .ask else { return }
            parkedAnswer = answer
            answer = nil
        }
    }

    private func unparkAnswer() {
        parkingTask?.cancel()
        if answer == nil { answer = parkedAnswer }
        parkedAnswer = nil
    }

    private func forgetParkedAnswer() {
        parkingTask?.cancel()
        parkedAnswer = nil
    }

    /// Fn + 矢印キーなど、ディクテーションのつもりではなかった操作。音を鳴らさず黙って止める。
    func abort() {
        guard phase == .recording else { return }
        pen.discard()
        _ = stopRecording()
        discardSession()
        // 話すつもりではなかったので、隠したカードを元に戻す
        unparkAnswer()
        phase = .idle
    }

    private func stopRecording() -> RecordedAudio {
        tick?.invalidate()
        tick = nil
        let audio = stopRecorder()
        muteTask?.cancel()
        muteTask = nil
        if let token = muteToken {
            AudioDevices.restoreOutput(token)
            muteToken = nil
        }
        return audio
    }

    private func discardSession() {
        feeder.close()
        Self.cancelSession(sessionTask)
        sessionTask = nil
        selectionTask = nil
        surroundingTask = nil
        agentTask = nil
    }

    private func onTick() {
        let elapsed = Date().timeIntervalSince(recordStart)
        if elapsed >= Self.maxDuration {
            finish()
            return
        }
        guard phase == .recording else { return }
        let next = RecordingNotice.at(elapsed: elapsed, limit: Self.maxDuration, voiceMissing: voice.isMissing(at: elapsed))
        if next != notice { notice = next }
    }

    private func pushLevel(_ level: Float) {
        guard phase == .recording else { return }
        voiceLevel.value = level
        voice.hear(level, at: Date().timeIntervalSince(recordStart))
    }

    // MARK: - 認識と整形

    private func process(audio: RecordedAudio, job: Job) async {
        let isCurrent = { [unowned self] in job.generation == generation && !Task.isCancelled }
        if audio.isSilent {
            Self.cancelSession(job.session)
            guard isCurrent() else { return }
            if await pasteOnlyDrawings(job, isCurrent: isCurrent) { return }
            showMessage(t("音声が検出されませんでした", "No speech detected"), isError: false)
            return
        }

        let s = settings
        let mode = job.mode
        let agent = await job.agent?.value ?? AgentTarget()
        let ctx = job.context.addressing(agent.agents)
        let id = UUID()
        var item = HistoryItem(id: id, mode: mode)
        item.appName = ctx.appName
        item.appBundleID = ctx.bundleID
        item.category = ctx.category
        item.duration = audio.duration
        item.language = job.language
        item.targetLanguage = job.targetLanguage
        if s.keepAudio, s.historyRetention != .never {
            item.audioFile = await Task.detached(priority: .utility) { HistoryStore.saveAudio(audio, id: id) }.value
        }
        // 履歴に載せなかった録音（「送信」だけ、画像だけ、取り消し）は、後から消す手段がないので残さない
        defer {
            if let url = item.audioURL, !history.items.contains(where: { $0.id == id }) { try? FileManager.default.removeItem(at: url) }
        }

        let surrounding = await job.surrounding?.value
        if let surrounding {
            NSLog("Koebumi: surrounding text before=\(surrounding.before.count) after=\(surrounding.after.count) screen=\(surrounding.screen.count) screenAfter=\(surrounding.screenAfter.count)")
        }
        // メールなら、画面の受信メールから返信先の名前と間柄を読む（この Mac の中だけで使う）
        let reply = ctx.category == .email && s.mailReplyStyle ? surrounding.flatMap(MailReply.context) : nil

        do {
            // 画面の語と、作業フォルダで変更中のファイルの名前を、音声認識のヒントにする
            let raw = try await transcribe(audio, session: job.session, language: job.language, missing: job.missingModel,
                                           terms: s.shareSurroundingWithSTT ? (surrounding?.terms ?? []) + FileNameFixer.hints(agent.files) : [])
            try Task.checkCancellation()
            guard !raw.isEmpty else { throw TranscriptionError.empty }
            item.rawTranscript = raw

            switch mode {
            case .dictate, .translate:
                // エージェントには「送信」で Enter を押し、「スラッシュ コンパクト」は /compact と入力する（AI で整形しない）
                let voiceCommands = mode == .dictate && !agent.agents.isEmpty && s.agentVoiceCommands
                if mode == .dictate { noteSpoken(StyleTrial.Place(category: ctx.category, appName: ctx.appName)) }
                let (spoken, submit) = voiceCommands ? AgentInput.splitSubmit(raw) : (raw, false)
                // Claude Code が許可の確認を出していたら、答える言葉だけを受け付ける（文を入力すると、文の中の数字で選択肢が決まってしまう）
                if voiceCommands, let prompt = agent.prompt {
                    item.output = try await answer(spoken, to: prompt, agent: agent, job: job, ctx: ctx, surrounding: surrounding)
                    history.add(item, retention: s.historyRetention)
                    if await !pasteOnlyDrawings(job, isCurrent: isCurrent), isCurrent() { showDone() }
                    return
                }
                var output = "", plain = "", warning: String?
                let command = voiceCommands ? AgentInput.slashCommand(spoken, commands: agent.commands) : nil
                // 「署名」のように呼び出す言葉だけを話した文は、登録した定型文にする（AI に通さない）
                let parts = mode == .dictate && command == nil
                    ? SnippetExpander.split(spoken, snippets: s.snippets) : SnippetExpander.Parts(body: spoken)
                if let command {
                    output = command
                } else if !parts.body.isEmpty || parts.hasSnippets {
                    var body = Polisher.Output(text: "")
                    if !parts.body.isEmpty {
                        // 話したファイル名を、作業フォルダにある表記に直す（エージェントインプット → AgentInput）
                        let named = FileNameFixer.fix(parts.body, files: agent.files)
                        body = try await polish(named.text, mode: mode, category: ctx.category, appName: ctx.appName,
                                                target: job.targetLanguage, language: job.language,
                                                surrounding: SnippetExpander.surrounding(surrounding, around: parts, reply: reply),
                                                terms: named.names, reply: reply)
                    }
                    warning = body.warning
                    let lead = ctx.category == .email ? SnippetExpander.leadingBreak(parts, before: surrounding?.before) : ""
                    output = lead + SnippetExpander.join(parts, body: body.text, reply: reply)
                    plain = lead + SnippetExpander.join(parts, body: body.plain.isEmpty ? body.text : body.plain, reply: reply)
                }
                try await readyToInsert()
                // 画像を待つ間に別の場所へ移ったら、そこに画像や Enter を送らない
                let target = submit || job.drawings != nil
                    ? await probe.capture(forImages: job.drawings != nil, startedIn: job.context.pid, with: agent) : nil
                try Task.checkCancellation()
                if output.isEmpty, submit {
                    // 「送信」だけを話した（入力欄にある文を送る）
                    let drawn = await deliver(job, agent: agent, target: target, submit: true, isCurrent: isCurrent)
                    let sending = drawn.arrived && isCurrent() ? await send(job, to: agent.agents, target: target, text: nil) : nil
                    if isCurrent() { show(drawn.message ?? sending?.problem?.notSentMessage) }
                    return
                }
                // 「えーと」だけなど、整形すると何も残らなかった
                guard !output.isEmpty else { throw TranscriptionError.empty }
                // T3 Code では、候補の一覧が開いたままだと Enter が送信にならないので、閉じる形で入力する
                let typed = voiceCommands && agent.agents == [.t3Code]
                    ? T3Code.textToInsert(output, isCommand: command != nil, submit: submit) : output
                let inserted = await insertText(typed, s.keepResultInClipboard)
                item.output = output
                if !plain.isEmpty, plain != output { item.plainOutput = plain }
                item.wordCount = StatsStore.wordCount(output)
                stats.record(words: item.wordCount, seconds: audio.duration)
                // 画像を渡すのに時間がかかることがあるので、文を入力した時点で履歴に載せる
                history.add(item, retention: s.historyRetention)
                // 画像を渡している間に取り消されると、終わる頃には次の録音が始まっていることがあるので、これも文を入力した時点で済ませる
                lastInsertion = inserted && command == nil ? LastInsertion(id: id, polished: output, plain: plain.isEmpty ? output : plain) : nil
                if mode == .dictate, s.personalizationEnabled, command == nil {
                    // 入力している間に次の録音が始まっていたら、学習を始めてその整形を待たせない
                    personalization.addSample(StyleSample(category: ctx.category, text: spoken), engine: isCurrent() ? makeEngine() : nil)
                }
                let drawn = await deliver(job, agent: agent, target: target, text: inserted ? output : nil, uninserted: inserted ? nil : output,
                                          submit: submit, isCurrent: isCurrent)
                let sending = submit && inserted && drawn.arrived && !Task.isCancelled
                    ? await send(job, to: agent.agents, target: target, text: output) : nil
                let note = drawn.message ?? sending?.problem?.notSentMessage
                // 送った文は、元に戻さない。次の録音が入力した文なら触らない
                if sending == .pressed, lastInsertion?.id == id { lastInsertion = nil }
                // 送った文はもう直せないので、辞書の自動追加の見張りはしない
                if mode == .dictate, s.autoAddDictionary, sending != .pressed, inserted, isCurrent() { watcher.start(inserted: output) }
                if isCurrent() {
                    if let warning {
                        showMessage([warning, note].compactMap { $0 }.joined(separator: "\n"), isError: true)
                    } else if let note {
                        showMessage(note, isError: false)
                    } else if !inserted {
                        showMessage(Self.copiedMessage, isError: false)
                    } else {
                        showDone()
                    }
                }

            case .ask:
                let selection = await job.selection?.value
                item.selectedText = selection?.text
                try await performAsk(raw, selection: selection, appName: ctx.appName, category: ctx.category, reply: reply,
                                     conversation: job.conversation, item: &item) { [unowned self] in job.generation == generation }
                history.add(item, retention: s.historyRetention)
            }
        } catch {
            // キャンセルされた（URLSession は URLError.cancelled を投げる）なら履歴に残さず黙って終える
            if error is CancellationError || Task.isCancelled || job.generation != generation {
                Self.cancelSession(job.session)
                // 途中で止めた回答は、読んだところまでを後から探せるように残す。まだ書き始めていなければ、ほかと同じく残さない
                if item.askAction == "answer", !item.output.isEmpty { history.add(item, retention: s.historyRetention) }
                return
            }
            // 話した言葉がなくても、描いた画像があれば貼り付ける
            if case TranscriptionError.empty = error, await pasteOnlyDrawings(job, isCurrent: isCurrent) { return }
            item.status = .failed
            item.errorMessage = error.localizedDescription
            history.add(item, retention: s.historyRetention)
            guard isCurrent() else { return }
            Sounds.error()
            // 描いた画像は履歴に残らないので、クリップボードに残す
            let drawn = await deliver(job, agent: nil, target: nil, problem: .textFailed, isCurrent: isCurrent).message
            guard isCurrent() else { return }
            showMessage([error.localizedDescription, drawn].compactMap { $0 }.joined(separator: "\n"), isError: true)
        }
    }

    // MARK: - ペンで描いた画像

    /// 描いた画像を貼り付ける。text は直前に入力した文、uninserted は、入力欄がなくて入力できなかった文（画像と一緒にクリップボードに残す）。
    /// arrived は、描いた画像がすべて届いたか（描いていなければ true）。届かなければ「送信」の Enter は押さない
    private func deliver(_ job: Job, agent: AgentTarget?, target: PasteTarget?, text: String? = nil, uninserted: String? = nil, submit: Bool = false,
                         problem: ImagePasteProblem? = nil, isCurrent: () -> Bool) async -> (arrived: Bool, message: String?) {
        guard let drawings = await job.drawings?.value, isCurrent() else { return (true, nil) }
        return await pasteImages(PenDelivery(drawings: drawings, target: target, pid: job.context.pid, agent: job.agent == nil ? nil : agent,
                                             text: text, uninserted: uninserted, submit: submit, problem: problem, probe: probe, locateAgents: locateAgents))
    }

    private enum Sending: Equatable {
        case pressed
        /// 理由があって押さなかった
        case held(ImagePasteProblem)
        /// 押す前に取り消された
        case cancelled

        var problem: ImagePasteProblem? { if case .held(let problem) = self { problem } else { nil } }
    }

    /// 「送信」の Enter を押す。押してよいかは、ここでまとめて決める。agents は録音を始めたときのエージェント、
    /// target は文を入力したときの入力先（「送信」だけなら、入力するはずだった所）
    private func send(_ job: Job, to agents: [CodingAgent], target: PasteTarget?, text: String?) async -> Sending {
        // 「送信」は録音を始めたときのエージェントに向けた言葉なので、話している間に移っていたら、文を入力した先でも押さない
        guard let target else { return .held(.unverified) }
        guard target.place.pid == job.context.pid else { return .held(.moved) }
        let isTerminal = target.place.isTerminal
        if isTerminal {
            let seen = target.agent?.agents ?? []
            guard agents.contains(where: seen.contains) else { return .held(seen.isEmpty ? .shell : .moved) }
        }
        // 確かめてから押すまでに別の場所へ移らないように、先に待ってから確かめ、すぐに押す
        try? await Task.sleep(for: TextInserter.pasteDelay)
        var problem: ImagePasteProblem?
        if isTerminal || job.drawings != nil {
            // シェルのタブへ移るか、許可の確認が出ているかもしれない
            problem = await probe.problem(since: target, inserted: text)
        } else if probe.place()?.pid != target.place.pid {
            problem = .moved
        }
        // T3 Code の中の端末やボタンで押さないように、メッセージの入力欄にいると確かめられたときだけ押す
        if problem == nil, agents == [.t3Code], !(await T3Code.isComposerFocused(reading: focusedClasses)) { problem = .notComposer }
        guard !Task.isCancelled else { return .cancelled }
        if let problem { return .held(problem) }
        await pressReturn(.zero)
        return .pressed
    }

    /// 話した言葉がないときに、画像だけを貼り付ける。画像がなければ何もせずに false を返す
    private func pasteOnlyDrawings(_ job: Job, isCurrent: () -> Bool) async -> Bool {
        guard job.drawings != nil else { return false }
        let agent = await job.agent?.value
        guard (try? await readyToInsert()) != nil else { return true }
        let target = await probe.capture(forImages: true, startedIn: job.context.pid, with: agent ?? AgentTarget())
        let message = await deliver(job, agent: agent, target: target, isCurrent: isCurrent).message
        if isCurrent() { show(message) }
        return true
    }

    /// 知らせがあれば出し、なければチェックを見せる
    private func show(_ message: String?) {
        if let message { showMessage(message, isError: false) } else { showDone() }
    }

    /// ⌘ 以外の修飾キーが離れるのを待つ。待っている間に取り消されたら、入力せずに終える
    private func readyToInsert() async throws {
        await TextInserter.waitForModifierRelease(flags: modifierFlags)
        try Task.checkCancellation()
    }

    private static func cancelSession(_ task: Task<TranscriptionSession?, Error>?) {
        Task { (try? await task?.value)??.cancel() }
    }

    /// 認識する。選んだモデルのファイルがなければ、Apple の音声認識で認識する。missing は、始めるときにないと分かっていたモデル
    private func transcribe(_ audio: RecordedAudio, session: Task<TranscriptionSession?, Error>?, language: String,
                            missing: LocalSpeechModel?, terms: [String] = []) async throws -> String {
        if let missing {
            return try await transcribeWithApple(audio, session: session, language: language, terms: terms, instead: missing, title: missing.title)
        }
        do {
            return try await recognize(audio, session: session, language: language, terms: terms, with: makeTranscriber)
        } catch let error as TranscriptionError {
            guard let missingModels, let title = error.missingModel, !Task.isCancelled else { throw error }
            // 録音の途中でモデルが消えた
            return try await transcribeWithApple(audio, session: nil, language: language, terms: terms, instead: missingModels.foundMissing(title), title: title)
        }
    }

    /// ないモデルの代わりに Apple の音声認識で認識し、知らせる。model が nil なら（利用者が消したか、エンジンを変えていたら）知らせない
    private func transcribeWithApple(_ audio: RecordedAudio, session: Task<TranscriptionSession?, Error>?, language: String, terms: [String],
                                     instead model: LocalSpeechModel?, title: String) async throws -> String {
        let text: String
        do {
            text = try await recognize(audio, session: session, language: language, terms: terms, with: makeAppleTranscriber)
        } catch {
            if error is CancellationError || Task.isCancelled { throw error }
            throw TranscriptionError.fallbackFailed(title, error.localizedDescription)
        }
        if let model, let missingModels, let notice = missingModels.takeNotice(model) {
            // 出すまでの間に取り直しが終わるか失敗したら、そのときの状態に合わせる
            notify(notice, isError: true, expires: false) { missingModels.notice(model) }
        }
        return text
    }

    private func recognize(_ audio: RecordedAudio, session task: Task<TranscriptionSession?, Error>?, language: String,
                           terms: [String], with makeTranscriber: (String) -> Transcriber) async throws -> String {
        if let task, let session = try await task.value {
            do {
                return try await session.finish()
            } catch {
                if Task.isCancelled { throw CancellationError() }
                NSLog("Koebumi: streaming transcription failed, retrying from audio: \(error)")
            }
        }
        let transcriber = makeTranscriber(language)
        return try await transcriber.transcribe(audio, Self.addingTerms(terms, to: transcriptionRequest(language: language)))
    }

    /// Claude Code の許可の確認に答える。「いいえ、〜」なら No を選んでから続きを整形して入力し、送信する。
    /// 履歴に残す、選んだ選択肢（と入力した文）を返す
    private func answer(_ spoken: String, to prompt: PermissionPrompt, agent: AgentTarget, job: Job, ctx: AppContextInfo,
                        surrounding: SurroundingText?) async throws -> String {
        guard let answer = AgentInput.answer(spoken, to: prompt) else { throw AgentInput.PromptError.noMatchingChoice }
        var instruction: String?
        if let rest = answer.rest {
            let named = FileNameFixer.fix(rest, files: agent.files)
            instruction = try await polish(named.text, mode: .dictate, category: ctx.category, appName: ctx.appName, target: nil,
                                           language: job.language, surrounding: surrounding, terms: named.names).text
        }
        try await readyToInsert()
        // 話している間にキーボードで答えていたら押さない。選択肢を矢印で動かしていることもあるので、選んでいる位置は読み直したものを使う
        let title = job.context.windowTitle
        guard let pid = job.context.pid,
              let current = await Task.detached(operation: { [readPrompt] in readPrompt(pid, title, agent.herdrPane) }).value,
              current.options == prompt.options
        else { throw AgentInput.PromptError.closed }
        try Task.checkCancellation()
        // 確認は、録音を始めた端末から読む。話している間に別のアプリへ移っていたら、そこに矢印と Enter を送らない
        let isThere = { [unowned self] in probe.place()?.pid == pid }
        guard isThere() else { throw AgentInput.PromptError.moved }
        await chooseOption(answer.choice - current.selected)
        var output = "\(answer.choice + 1). \(prompt.options[answer.choice])"
        if let instruction, !instruction.isEmpty {
            // No を選ぶと、Claude Code は「What should Claude do instead?」と聞いて入力欄に戻る
            try await Task.sleep(for: .milliseconds(300))
            guard isThere() else {
                copyText(instruction)
                throw AgentInput.PromptError.restCopied
            }
            await pasteText(instruction, settings.keepResultInClipboard)
            try await Task.sleep(for: TextInserter.pasteDelay)
            guard isThere() else { throw AgentInput.PromptError.restNotSent }
            await pressReturn(.zero)
            output += "\n" + instruction
        }
        return output
    }

    /// 整形済みテキストと、AI 整形を諦めて簡易整形にしたときの警告、AI を通さずに整えた文を返す
    private func polish(_ raw: String, mode: Mode, category: AppCategory, appName: String, target: String?, language: String,
                        surrounding: SurroundingText? = nil, terms: [String] = [], reply: MailReplyContext? = nil) async throws -> Polisher.Output {
        let s = settings
        let preset = s.style(for: category)
        let trial = mode == .dictate ? styleTrial(for: StyleTrial.Place(category: category, appName: appName), language: language) : nil
        let request = PolishRequest(
            transcript: raw,
            mode: mode,
            sourceLanguages: s.sttLanguages(current: language),
            targetLanguage: mode == .translate ? (target ?? s.currentTranslationTarget) : nil,
            appName: appName,
            category: category,
            styleDescription: preset.styleDescription(for: category),
            personalStyle: preset == .auto && s.personalizationEnabled ? personalization.profile.promptDescription(for: category) : nil,
            vocabulary: terms + dictionary.terms,
            corrections: s.personalizationEnabled ? personalization.corrections : [],
            aliases: dictionary.aliases,
            aliasHints: dictionary.aliasHints,
            notation: s.japaneseNotation,
            chatPunctuation: s.chatPunctuation,
            surrounding: surrounding,
            surroundingInPrompt: s.shareSurroundingWithLLM,
            allowsRewording: preset != .auto,
            codingAgent: category == .ai && CodingAgent.isLabel(appName),
            mailReply: reply,
            styleKeepsShortText: trial.flatMap { personalization.styleKeepsShortText($0.key) } == true
        )
        return try await Polisher.run(request, engine: makeEngine())
    }

    // MARK: - 学習した文体が短い文を変えるか

    /// 学習した文体で整形するときの StyleTrial。メールと、口調を指定した種類のアプリでは、短い文も AI に渡すので試さない
    private func styleTrial(for place: StyleTrial.Place, language: String) -> StyleTrial? {
        let s = settings, category = place.category
        guard s.personalizationEnabled, let engine = s.styleTrialEngine, category != .email, s.style(for: category) == .auto,
              let style = personalization.profile.promptDescription(for: category) else { return nil }
        return StyleTrial(style: style, place: place, languages: s.sttLanguages(current: language), engine: engine)
    }

    private func noteSpoken(_ place: StyleTrial.Place) {
        spokenPlaces.removeAll { $0 == place }
        spokenPlaces.insert(place, at: 0)
    }

    /// 最近話しかけた種類のアプリとエージェント（新しい順）。使っていないものまで試して、オンデバイスの AI を長く動かさない。
    /// 履歴を残さない設定でも分かるように、起動してから話した分は別に覚えておく
    private var recentPlaces: [StyleTrial.Place] {
        AgentWorkspace.unique(spokenPlaces + history.items.prefix(30).filter { $0.mode == .dictate }
            .map { StyleTrial.Place(category: $0.category, appName: $0.appName) })
    }

    /// 起動したときに 1 回呼ぶ。文体の学習・設定の変更・録音の終わりのたびに、記録のない文体があれば裏で試す
    func startStyleTrials() {
        styleTrialEvents = Publishers.MergeMany(
            $phase.map { _ in }.eraseToAnyPublisher(), $retrying.map { _ in }.eraseToAnyPublisher(),
            settingsStore.$settings.map { _ in }.eraseToAnyPublisher(),
            personalization.$profile.map { _ in }.eraseToAnyPublisher(), personalization.$isAnalyzing.map { _ in }.eraseToAnyPublisher()
        )
        // @Published は値が変わる前に知らせるので、変わってから見る
        .receive(on: RunLoop.main)
        .sink { [weak self] in self?.updateStyleTrials() }
    }

    private func updateStyleTrials() {
        let language = settings.currentDictationLanguage
        guard phase == .idle, retrying.isEmpty, !personalization.isAnalyzing,
              settings.sttLanguages(current: language).contains(where: { $0.hasPrefix("ja") }) else {
            styleTrials.cancel()
            return
        }
        styleTrials.start(recentPlaces.compactMap { styleTrial(for: $0, language: language) }, engine: makeEngine())
    }

    private static var noAskEngine: LLMError {
        .unavailable(t("Ask anything には AI エンジンが必要です（設定 > AI エンジン）", "Ask anything needs an AI engine (Settings > AI engines)"))
    }

    private func ask(_ query: String, engine: LLMEngine, selection: SelectionInfo?, appName: String, category: AppCategory = .other,
                     reply: MailReplyContext? = nil, history: [AskTurn], onAnswer: AskProgress? = nil) async throws -> AskOutcome {
        let request = AskRequest(
            query: Polisher.prepare(query, aliases: dictionary.aliases),
            selection: selection?.text,
            selectionEditable: selection?.editable ?? false,
            hasFocusedTextField: selection == nil && TextInserter.hasFocusedTextField(),
            appName: appName,
            vocabulary: dictionary.terms,
            category: category,
            // 返信先の名前は画面から読んだものなので、画面の文脈を AI に渡してよいときだけ渡す
            mailReply: settings.shareSurroundingWithLLM ? reply : nil,
            // 今も同じ文を選択しているなら、選択していた文を 2 度渡さない
            history: history.map { turn in
                var turn = turn
                if turn.selection == selection?.text { turn.selection = nil }
                return turn
            }
        )
        return try await engine.ask(request, onAnswer: onAnswer)
    }

    /// Ask anything の質問に答える。回答なら届いた分からカードに出し、書き換え・挿入・ページを開く動作は全部届いてから 1 回だけ行う。
    /// conversation は、続けて質問したときに出ていたカード。isCurrent は、この質問がまだ取り消されていないか。
    /// 途中で止めたり切れたりしたときも、1 つの質問を 1 件として、届いた分を item に入れる
    func performAsk(_ question: String, selection: SelectionInfo?, appName: String, category: AppCategory = .other,
                    reply: MailReplyContext? = nil, conversation: AnswerCardContent?, item: inout HistoryItem,
                    isCurrent: @escaping @MainActor () -> Bool) async throws {
        guard let engine = makeEngine() else { throw Self.noAskEngine }
        // 設定で AI を変えて送り先が変わっていたら、前のやり取りを送らず、カードにも出さない（新しい会話として始める）
        let previous = AskHistory.carried(conversation?.turns ?? [], to: engine.destination)
        if !previous.isEmpty { item.previousID = conversation?.itemID }
        item.destination = engine.destination
        let itemID = item.id
        let card = { (text: String, isStreaming: Bool, interruption: String?) in
            AnswerCardContent(question: question, answer: text, isStreaming: isStreaming, selection: selection?.text,
                              interruption: interruption, previous: previous, destination: engine.destination, itemID: itemID)
        }
        let feed = AnswerFeed { [weak self] text in
            // 取り消した質問の回答を、後から始めた質問のカードに混ぜない
            guard let self, isCurrent() else { return }
            if let text, !text.isEmpty {
                answer = card(text, true, nil)
            } else if answer?.isStreaming == true {
                answer = conversation
            }
        }
        // 書きかけの回答を取り下げて、質問する前のカードに戻す
        let withdraw = { [unowned self] in
            if isCurrent(), answer?.isStreaming == true { answer = conversation }
        }
        var outcome: AskOutcome
        do {
            // 空の回答は、前のやり取りとして渡さない（空の発言を受け付けない API がある）
            outcome = try await ask(question, engine: engine, selection: selection, appName: appName, category: category, reply: reply,
                                    history: previous.filter { !$0.answer.isEmpty && $0.answer != Self.emptyAnswer }, onAnswer: { feed.receive($0) })
            try Task.checkCancellation()
            feed.close()
        } catch {
            let written = feed.close()?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            // 断られたときは、途中まで届いた文を回答として残さない
            if case LLMError.refused = error {
                withdraw()
                throw error
            }
            let isCancelled = error is CancellationError || Task.isCancelled || !isCurrent()
            guard !written.isEmpty else {
                withdraw()
                throw error
            }
            item.askAction = "answer"
            item.output = written
            item.cutoff = isCancelled ? .stopped : .cut
            if isCancelled {
                item.errorMessage = t("途中で止めました", "Stopped before it finished")
                throw CancellationError()
            }
            item.status = .failed
            item.errorMessage = error.localizedDescription
            answer = card(written, false, Self.interruption(error))
            Sounds.error()
            phase = .idle
            return
        }
        if let reply { outcome = Self.fitting(outcome, to: reply) }
        if case .answer = outcome {} else { withdraw() }
        try await apply(outcome, selection: selection, card: { card($0, false, nil) }, item: &item,
                        isCurrent: { isCurrent() && !Task.isCancelled })
    }

    /// 途中で切れた回答の下に出す知らせ
    static func interruption(_ error: Error) -> String {
        let cut = t("回答が途中で切れました。届いたところまでを表示しています", "The answer was cut off. This is what arrived")
        // AI からの知らせ（混雑・利用上限など）だけを添える。通信エラーの文は、読んでも切れたこと以外は分からない
        guard let error = error as? LLMError else { return cut }
        if case .interrupted = error { return cut }
        return cut + t("（\(error.localizedDescription)）", " (\(error.localizedDescription))")
    }

    static var emptyAnswer: String { t("（回答が空でした）", "(Empty answer)") }

    /// メールで頼まれて書いた文の宛名と挨拶を、返信先に合わせる（AI に名前を渡さなかったときも、ここで宛名を入れる）
    private static func fitting(_ outcome: AskOutcome, to reply: MailReplyContext) -> AskOutcome {
        switch outcome {
        case .insert(let text): return .insert(MailReply.finishDraft(text, context: reply))
        case .replace(let text): return .replace(MailReply.adjust(text, context: reply))
        case .answer, .openURL: return outcome
        }
    }

    /// card は、文を出すカードを作る
    func apply(_ outcome: AskOutcome, selection: SelectionInfo?, card: (String) -> AnswerCardContent, item: inout HistoryItem,
                       isCurrent: () -> Bool) async throws {
        switch outcome {
        case .replace(let text):
            item.askAction = "replace"
            item.output = text
            lastInsertion = nil
            if let selection, selection.editable {
                try await readyToInsert()
                let replaced = await replaceSelection(selection, text, settings.keepResultInClipboard)
                guard isCurrent() else { return }
                if replaced {
                    showDone()
                } else {
                    showMessage(Self.notReplacedMessage, isError: false)
                }
                return
            } else if isCurrent() {
                answer = card(text)
            }
        case .insert(let text):
            item.askAction = "insert"
            item.output = text
            lastInsertion = nil
            try await readyToInsert()
            let inserted = await insertText(text, settings.keepResultInClipboard)
            guard isCurrent() else { return }
            if inserted { showDone() } else { showMessage(Self.copiedMessage, isError: false) }
            return
        case .openURL(let url, let description):
            item.askAction = "open_url"
            item.output = url.absoluteString
            NSWorkspace.shared.open(url)
            if isCurrent() {
                let host = url.host() ?? url.absoluteString
                showMessage(description.isEmpty ? t("\(host) を開きました", "Opened \(host)") : description, isError: false)
            }
            return
        case .answer(let text):
            item.askAction = "answer"
            item.output = text
            if isCurrent() {
                answer = card(text.isEmpty ? Self.emptyAnswer : text)
            }
        }
        if isCurrent() { phase = .idle }
    }

    // MARK: - 履歴からの操作

    /// 保存した音声をもう一度認識・整形する。結果はクリップボードにコピーする。
    /// 前のやり取りを別の AI に送ることになるときは、何も送らずに retryConsent で確かめる。allowed は、送ってよいと答えた送信先
    func retry(_ item: HistoryItem, allowing allowed: AskDestination? = nil) {
        // 前のやり取りなしで「2 番目は？」だけを聞くと、見当違いの答えで元の回答を上書きしてしまう
        guard let conversation = history.conversation(before: item) else {
            notify(t("前のやり取りが履歴に残っていないので、再処理できません", "Can't reprocess this follow-up because the earlier questions are no longer in History"), isError: true)
            return
        }
        guard let url = item.audioURL, let data = try? Data(contentsOf: url), let audio = WAV.decode(data) else {
            notify(t("この履歴には音声が保存されていません", "No audio saved for this item"), isError: true)
            return
        }
        let previous = conversation.filter { !$0.answer.isEmpty }
        // 認識を待つ間に設定が変わっても、確かめた AI に送る
        let engine = item.mode == .ask ? makeEngine() : nil
        // 確かめている間に設定が変わったら、確かめたのと違う AI には、前に答えた AI でも送らない
        if let engine, let allowed, engine.destination != allowed {
            notify(t("AI の設定が変わったので、送りませんでした。もう一度「再処理」を選んでください", "The AI setting changed, so nothing was sent. Choose Retry again"), isError: true)
            return
        }
        if let engine, allowed == nil, AskHistory.carried(previous, to: engine.destination) != previous {
            retryConsent = RetryConsent(item: item, engine: engine.name, destination: engine.destination)
            return
        }
        retrying.insert(item.id)
        Task {
            defer { retrying.remove(item.id) }
            var updated = item
            do {
                try await reprocess(&updated, audio: audio, engine: engine, history: previous)
                history.update(updated)
                let output = updated.output
                TextInserter.copyToClipboard(output)
                let copied = t("再処理しました。結果をコピーしました", "Reprocessed and copied to the clipboard")
                notify(copied, isError: false) {
                    TextInserter.clipboardText == output ? copied : t("再処理しました。結果は履歴にあります", "Reprocessed. The result is in History")
                }
            } catch {
                updated.status = .failed
                updated.errorMessage = error.localizedDescription
                history.update(updated)
                // 録音の後に出すこともあるので、今の入力の失敗と間違えない文にする
                notify(Self.retryFailedMessage(error), isError: true)
            }
        }
    }

    /// 音声をもう一度認識・整形して、結果を item に入れる。engine は、質問する AI。
    /// history は、続けて質問したときの前のやり取り（別の AI に送ってよいかは、retry で確かめてある）。
    /// 失敗したときは、認識し直した文だけが変わる
    func reprocess(_ item: inout HistoryItem, audio: RecordedAudio, engine: LLMEngine?, history: [AskTurn]) async throws {
        let language = item.language ?? settings.currentDictationLanguage
        let raw = try await transcribe(audio, session: nil, language: language, missing: missingModels?.missingModel())
        guard !raw.isEmpty else { throw TranscriptionError.empty }
        item.rawTranscript = raw
        if item.mode == .ask {
            let selection = item.selectedText.map { SelectionInfo(text: $0, editable: false) }
            guard let engine else { throw Self.noAskEngine }
            switch try await ask(raw, engine: engine, selection: selection, appName: item.appName, category: item.category, history: history) {
            case .answer(let s), .replace(let s), .insert(let s): item.output = s
            case .openURL(let u, _): item.output = u.absoluteString
            }
            item.errorMessage = nil
            item.cutoff = nil
            item.destination = engine.destination
        } else {
            let out = try await polish(raw, mode: item.mode, category: item.category, appName: item.appName,
                                       target: item.targetLanguage, language: language)
            item.output = out.text
            item.plainOutput = out.plain != out.text ? out.plain : nil
            item.wordCount = StatsStore.wordCount(out.text)
            if let warning = out.warning { item.errorMessage = warning }
        }
        item.status = .success
    }

    /// 直前に入力した文を、AI で整える前の文（フィラーの除去と表記の統一だけ）に置き換える。もう一度行うと AI の文に戻す。
    /// 入力欄のカーソルの直前にその文があると確かめられたときだけ置き換え、確かめられなければクリップボードにコピーする
    func revertLast() {
        if case .recording = phase { return }
        if phase == .processing { return }
        guard var last = lastInsertion else {
            notify(t("元に戻せる入力がありません", "Nothing to revert"), isError: false, isResponse: true)
            return
        }
        guard last.plain != last.polished else {
            notify(t("AI の整形で変わったところはありません", "AI cleanup changed nothing"), isError: false, isResponse: true)
            return
        }
        let toPlain = !last.showingPlain
        // 置き換えを、辞書の自動追加がユーザーの直しとみなさないよう、先に見張りを止める
        watcher.stop()
        Task {
            await TextInserter.waitForModifierRelease(flags: modifierFlags)
            guard await replaceInserted(last.current, last.other, settings.keepResultInClipboard) else {
                let other = last.other
                TextInserter.copyToClipboard(other)
                let copied = toPlain
                    ? t("入力した文を入力欄で確かめられなかったため、AI で整える前の文をクリップボードにコピーしました", "Couldn't find the text in the field, so the text before AI cleanup was copied")
                    : t("入力した文を入力欄で確かめられなかったため、AI で整えた文をクリップボードにコピーしました", "Couldn't find the text in the field, so the AI-polished text was copied")
                notify(copied, isError: false, isResponse: true) { TextInserter.clipboardText == other ? copied : nil }
                return
            }
            last.showingPlain = toPlain
            lastInsertion = last
            if settings.autoAddDictionary { watcher.start(inserted: last.current) }
            // 次の録音の後に出しても、どの文のことか分からないので、録音中なら出さない
            notify(toPlain
                ? t("AI で整える前の文に戻しました。もう一度押すと、AI で整えた文に戻ります", "Reverted AI cleanup. Press again to restore it")
                : t("AI で整えた文に戻しました", "Restored the AI-polished text"),
                isError: false, isResponse: true) { nil }
        }
    }

    func pasteLastResult() {
        guard let text = history.lastOutput else { return }
        Task { await insert(text) }
    }

    /// カーソル位置に入力する。入力欄がないところでは、貼り付けずにクリップボードに残して知らせる
    func insert(_ text: String) async {
        await TextInserter.waitForModifierRelease()
        if !(await insertText(text, settings.keepResultInClipboard)) {
            notify(Self.copiedMessage, isError: false, isResponse: true) { TextInserter.clipboardText == text ? Self.copiedMessage : nil }
        }
    }

    static var notReplacedMessage: String {
        t("置き換えられなかったので、クリップボードにコピーしました", "Couldn't replace the selection, so the result was copied to the clipboard")
    }

    static func retryFailedMessage(_ error: Error) -> String {
        t("履歴の再処理に失敗しました: \(error.localizedDescription)", "Couldn't reprocess the History item: \(error.localizedDescription)")
    }

    static var copiedMessage: String {
        t("入力欄がないので、クリップボードにコピーしました", "No text field, so it was copied to the clipboard")
    }

    func runStyleAnalysisNow() {
        guard let engine = LLMFactory.make(settings: settings) else { return }
        Task { await personalization.analyze(engine: engine) }
    }

    /// 開発用（--snapshot）: 音声バーの見た目を確認するために状態を直接設定する
    func setPreviewState(_ phase: Phase, mode: Mode, live: LiveTranscript = LiveTranscript(),
                         notice: RecordingNotice = .none) {
        self.phase = phase
        self.mode = mode
        self.live = live
        self.notice = notice
        voiceLevel.value = 0.55
    }

    // MARK: - メッセージ

    /// チェックを見せる秒数。この後 0.2 秒でフェードするので、合わせて 0.6 秒で消える
    static let doneDuration: TimeInterval = 0.4

    /// 入力が終わった後に、短いチェックを見せて消す。表示中に次の録音を始めたら、messageTask を取り消してすぐ切り替わる
    func showDone() {
        messageTask?.cancel()
        phase = .done
        messageTask = Task {
            try? await Task.sleep(for: .seconds(Self.doneDuration))
            if !Task.isCancelled, phase == .done { phase = .idle }
        }
    }

    /// 今の録音と関係のないこと（履歴の再処理の終わりなど）を知らせる。録音中・処理中に出すと、録音が続いているのに
    /// バーが消え、キーを離しても止まらなくなる。結果の表示中に出すと、入力のエラーなどを読む前に上書きする。
    /// どちらも、待機中に戻ってから出す。later は、そのときに出す文（出す意味がなければ nil）。
    /// isResponse は、たった今のキー操作への返事。前の表示が消えるのを待つと、押しても何も起きないように見えるので、すぐ置き換える
    /// expires が false なら、長く待たせた後でも出す（1 回しか出さない知らせ）
    func notify(_ text: String, isError: Bool, isResponse: Bool = false, expires: Bool = true, later: (() -> String?)? = nil) {
        let waits = switch phase {
        case .recording, .processing: true
        case .done, .message: !isResponse
        // 前の知らせを、これから出すところなら追い越さない
        case .idle: !isResponse && !waitingNotices.isEmpty
        }
        let notice = WaitingNotice(text: later ?? { text }, isError: isError, expires: expires)
        if waits { waitingNotices.append(notice) } else { show(notice, text) }
    }

    private struct WaitingNotice {
        var text: () -> String?
        var isError: Bool
        var expires: Bool
        var arrivedAt = ContinuousClock.now
        /// 読む前に消えて、出し直すもの
        var isRepeat = false
    }

    private func show(_ notice: WaitingNotice, _ text: String) {
        showMessage(text, isError: notice.isError)
        if !notice.expires, !notice.isRepeat { shownOnce = (notice, .now) }
    }

    /// 1 回しか出さない知らせを、読む間もなく次の録音で消すときは、待機中に戻ってからもう 1 回だけ出す
    private func keepUnreadNotice() {
        guard case .message = phase, let shown = shownOnce else { return }
        shownOnce = nil
        guard .now - shown.at < noticeReadTime else { return }
        var notice = shown.notice
        notice.isRepeat = true
        waitingNotices.insert(notice, at: 0)
    }

    private func showWaitingNotice() {
        while phase == .idle, !waitingNotices.isEmpty {
            let notice = waitingNotices.removeFirst()
            guard !notice.expires || .now - notice.arrivedAt < noticeLifetime, let text = notice.text() else { continue }
            show(notice, text)
        }
    }

    /// 今の録音の結果やエラーを出す。録音・処理が終わったものとして phase を変えるので、ほかの知らせには notify を使う
    private func showMessage(_ text: String, isError: Bool) {
        messageTask?.cancel()
        shownOnce = nil
        let message = Phase.message(text, isError: isError)
        phase = message
        messageTask = Task {
            try? await Task.sleep(for: .seconds(isError ? 4 : 2))
            if !Task.isCancelled, phase == message { phase = .idle }
        }
    }
}
