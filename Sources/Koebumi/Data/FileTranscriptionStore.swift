import Combine
import Foundation

/// ファイルの書き起こしの状態。画面を移っても続くように、アプリに 1 つだけ置く。
/// 結果は保存パネルで保存するまでメモリの中だけにあり、音声入力の履歴・統計・文体の学習には入れない
@MainActor
final class FileTranscriptionStore: ObservableObject {
    static let shared = FileTranscriptionStore()

    enum Phase: Equatable {
        case empty
        /// 選んだファイルを確かめている
        case checking
        /// 始める前
        case ready
        case running
        /// 取り消したか、失敗した。できた分は残り、続きから始められる
        case stopped
        case finished
    }

    struct Source: Equatable {
        var url: URL
        var duration: TimeInterval
        /// 選んだときのファイルの印。続きから始める前に、同じファイルかを確かめる
        var stamp: FileStamp?
        var name: String { url.lastPathComponent }
    }

    /// ファイルが差し替わったり、書き換わったりしたことを見分ける印
    struct FileStamp: Equatable {
        var size: Int?
        var modified: Date?
        /// 番号が変わらないディスクでだけ使う（外付けやネットワークのディスクでは、つなぎ直すと変わることがある）
        var number: Int?

        /// ファイルがなければ nil
        init?(_ url: URL) {
            let url = url.resolvingSymlinksInPath()
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path) else { return nil }
            size = attributes[.size] as? Int
            modified = attributes[.modificationDate] as? Date
            let volume = try? url.resourceValues(forKeys: [.volumeSupportsPersistentIDsKey])
            if volume?.volumeSupportsPersistentIDs == true { number = attributes[.systemFileNumber] as? Int }
        }
    }

    /// 始める前に直してもらうこと
    enum Obstacle: Equatable {
        case notDownloaded(String)
        case downloading(String)
        case missingKey(String)
        case unsupportedLanguage(engine: String, language: String)

        var message: String {
            switch self {
            case .notDownloaded(let engine):
                return t("\(engine) をまだダウンロードしていません。ダウンロードするか、ほかのエンジンを選んでください。", "\(engine) isn’t downloaded yet. Download it or choose another engine.")
            case .downloading(let engine):
                return t("\(engine) をダウンロードしています。終わると始められます。", "\(engine) is downloading. You can start when it finishes.")
            case .missingKey(let engine):
                return t("\(engine) の API キーが未設定です。キーを入れるか、ほかのエンジンを選んでください。", "The \(engine) API key isn’t set. Add it or choose another engine.")
            case .unsupportedLanguage(let engine, let language):
                return t("\(engine) は\(language)を認識できません。ほかのエンジンを選んでください。", "\(engine) can’t recognize \(language). Choose another engine.")
            }
        }
    }

    /// テストで差し替えるもの
    struct Dependencies {
        var duration: @Sendable (URL) async throws -> TimeInterval = { try await AudioFileReader.duration(of: $0) }
        var transcriber: @MainActor (AppSettings, String) -> FileTranscriber = { settings, language in
            let words = DictionaryStore.shared
            return FileTranscriber(settings: settings, language: language, vocabulary: words.terms,
                                   dictionary: words.entries.map(DictionaryTerm.init), aliases: words.aliases)
        }
        /// 録音しているか、その後の処理をしているか
        var isDictating: @MainActor () -> Bool = { LocalModelStore.shared.isDictating }
        var hasKey: @MainActor (STTProvider) -> Bool = { $0.keyAccount.flatMap { Keychain.get($0) }?.isEmpty == false }
        /// 譲っている間に、録音が終わったかを確かめる間隔
        var turnInterval: Duration = .milliseconds(150)
    }

    @Published private(set) var phase: Phase = .empty
    @Published private(set) var source: Source?
    @Published private(set) var sections: [TranscribedSection] = []
    /// 画面に出す段落。区間が増えたときだけ作り直す
    @Published private(set) var paragraphs: [TranscriptParagraph] = []
    /// 済んだ位置（秒）。続きはここから始める
    @Published private(set) var position: TimeInterval = 0
    /// 止まった理由か、ファイルを読めない理由
    @Published private(set) var problem: String?
    /// 音声入力が終わるのを待っている
    @Published private(set) var isYielding = false
    /// サービスの回数制限か混雑で待っている
    @Published private(set) var isPausedByService = false
    /// ファイルが変わったので、続きからは始められない
    @Published private(set) var needsRestart = false
    /// 終わったが、まだこの画面を見ていない
    @Published private(set) var isUnseen = false
    /// 書き起こした区間があるエンジン。途中で変えたら、使った順に並ぶ
    @Published private(set) var usedEngines: [String] = []
    /// 今の（最後に始めた）仕事のエンジン
    private var currentEngine = ""
    /// 選んだ言語。nil なら音声バーと同じ言語
    @Published var language: String?
    /// 結果をコピーか保存したか。していなければ、捨てる前に確かめる
    @Published private(set) var isKept = false

    private let dependencies: Dependencies
    private var task: Task<Void, Never>?
    /// 最後に始めた書き起こし。取り消しても進んでいる認識は途中で止まらないので、次はこれが終わってから始める
    private var transcription: Task<Void, Never>?
    /// 最後に読めなくなった位置（秒）
    private var lastFailure: TimeInterval?
    /// 今の仕事。取り消した後に届く前の結果を見分ける
    private var token = UUID()
    private var activity: NSObjectProtocol?

    init(_ dependencies: Dependencies = Dependencies()) {
        self.dependencies = dependencies
    }

    /// `--snapshot` で決まった状態の画面を描くためのもの
    init(preview phase: Phase, source: Source? = nil, sections: [TranscribedSection] = [], position: TimeInterval = 0,
         problem: String? = nil, isYielding: Bool = false, isPausedByService: Bool = false, needsRestart: Bool = false, isUnseen: Bool = false,
         engines: [String] = [], hasKey: Bool = true) {
        dependencies = Dependencies(hasKey: { _ in hasKey })
        self.phase = phase
        self.source = source
        self.sections = sections
        self.position = position
        self.problem = problem
        self.isYielding = isYielding
        self.isPausedByService = isPausedByService
        self.needsRestart = needsRestart
        self.isUnseen = isUnseen
        usedEngines = engines
        paragraphs = Subtitles.paragraphs(sections)
    }

    var progress: Double {
        guard let source, source.duration > 0 else { return 0 }
        return min(1, position / source.duration)
    }

    var text: String { Subtitles.text(sections) }
    var srt: String { Subtitles.srt(sections) }
    /// 文字数で割り振った時刻が混ざっているか
    var hasEstimatedTimes: Bool { sections.contains { $0.words.isEmpty } }
    /// 捨てる前に確かめる結果があるか
    var hasUnkeptResult: Bool { !sections.isEmpty && !isKept }
    /// アプリを終了すると失うものがあるか。書き起こしている途中か、保存もコピーもしていない結果があるとき
    var losesWorkOnQuit: Bool { phase == .running || hasUnkeptResult }
    /// 使ったエンジンの名前。書き起こしている間は、今のエンジンも含める
    var engineName: String {
        let names = (phase == .running || usedEngines.isEmpty) && !currentEngine.isEmpty && !usedEngines.contains(currentEngine)
            ? usedEngines + [currentEngine] : usedEngines
        return names.joined(separator: t("、", ", "))
    }

    // MARK: - ファイルを選ぶ

    /// ファイルを確かめて、始める前の画面を出す。前の結果は捨てる
    func open(_ url: URL) {
        reset()
        phase = .checking
        let token = token
        // 長さを調べている間に差し替わっても気付けるように、先に取る
        let stamp = FileStamp(url)
        task = Task {
            do {
                let duration = try await dependencies.duration(url)
                guard self.token == token else { return }
                source = Source(url: url, duration: duration, stamp: stamp)
                phase = .ready
            } catch {
                guard self.token == token else { return }
                problem = "\(url.lastPathComponent): \(error.localizedDescription)"
                phase = .empty
            }
        }
    }

    /// 最初の画面に戻す
    func reset() {
        stopWork()
        phase = .empty
        source = nil
        sections = []
        paragraphs = []
        position = 0
        problem = nil
        language = nil
        isKept = false
        needsRestart = false
        isUnseen = false
        usedEngines = []
        currentEngine = ""
        lastFailure = nil
    }

    func markKept() { isKept = true }

    func markSeen() {
        if isUnseen { isUnseen = false }
    }

    // MARK: - 言語とエンジン

    /// 言語を 1 つ選ぶ必要があるエンジンなら、その選択肢。自動で判定するエンジンなら空
    static func languages(_ settings: AppSettings) -> [String] {
        settings.sttNeedsFixedLanguage ? settings.selectableDictationLanguages : []
    }

    func language(_ settings: AppSettings) -> String {
        if let language, settings.selectableDictationLanguages.contains(language) { return language }
        return settings.currentDictationLanguage
    }

    /// クラウドのエンジンなら、音声の送り先。接続先を変えていれば、そのホスト名
    static func destination(_ settings: AppSettings) -> String? {
        let provider = settings.sttProvider
        guard provider != .apple, provider != .local else { return nil }
        if provider != .custom, settings.usesDefaultBaseURL(provider) { return provider.title }
        let url = settings.sttBaseURL(provider)
        return URL(string: url)?.host() ?? url
    }

    func obstacle(_ settings: AppSettings, models: LocalModelStore) -> Obstacle? {
        Self.obstacle(settings, language: language(settings), models: models, hasKey: dependencies.hasKey)
    }

    /// 会議の書き起こし（MeetingTranscription）でも使う
    static func obstacle(_ settings: AppSettings, language: String, models: LocalModelStore, hasKey: (STTProvider) -> Bool) -> Obstacle? {
        switch settings.sttProvider {
        case .apple: return nil
        case .local:
            let model = settings.localSpeechModel
            if case .downloading = models.state(model) { return .downloading(model.title) }
            guard models.state(model) == .ready else { return .notDownloaded(model.title) }
            if let language = model.unsupportedLanguage(in: settings.sttLanguages(current: language)) {
                return .unsupportedLanguage(engine: model.title, language: Languages.name(language))
            }
            return nil
        // 自分で立てたサーバーは、キーが要らないことがある
        case .custom: return nil
        case .openai, .groq, .elevenLabs:
            return hasKey(settings.sttProvider) ? nil : .missingKey(settings.sttProvider.title)
        }
    }

    // MARK: - 書き起こす

    /// 書き起こしを始める。止まっていたら続きから始める。クラウドのエンジンでは、ここで初めて音声を送る
    func start(_ settings: SettingsStore) {
        guard let source, phase == .ready || phase == .stopped, !needsRestart else { return }
        stopWork()
        // 別のファイルの続きを足さない。見つからないときは、読むときにそう伝える
        if let stamp = source.stamp, let now = FileStamp(source.url), now != stamp {
            needsRestart = true
            problem = AudioFileError.changed.localizedDescription
            phase = .stopped
            return
        }
        let token = token
        let choice = SpeechEngineChoice(settings.settings)
        var transcriber = dependencies.transcriber(settings.settings, language(settings.settings))
        transcriber.waitForTurn = { [weak self, weak settings] in
            try await self?.waitForTurn(token, choice, settings)
        }
        transcriber.onPause = { [weak self] in await self?.setPaused(token, $0) }
        currentEngine = settings.settings.sttName
        problem = nil
        isKept = false
        isUnseen = false
        phase = .running
        // 画面が隠れている間に、アプリの動きを遅くされないようにする
        activity = ProcessInfo.processInfo.beginActivity(options: .userInitiated, reason: "Transcribing a file")
        let previous = transcription
        let running = Task { [transcriber, position, lastFailure] in
            await previous?.value
            guard token == self.token else { return }
            do {
                try await transcriber.run(source.url, from: position, lastFailure: lastFailure) { [weak self] position, section in
                    await self?.advance(token, position, section)
                }
                end(token, .finished, nil)
            } catch AudioFileError.brokenAfter(let time) {
                // その先は読めないので、続きから始めても同じところで止まる。読めた分で終わりにする
                end(token, sections.isEmpty ? .stopped : .finished, AudioFileError.brokenAfter(time).localizedDescription)
            } catch AudioFileError.readFailed(let time) {
                if token == self.token { self.lastFailure = time }
                end(token, .stopped, AudioFileError.readFailed(time).localizedDescription)
            } catch {
                end(token, .stopped, error.localizedDescription)
            }
        }
        transcription = running
        task = running
    }

    /// 取り消す。できた分は残す。進んでいる認識の結果は、届いても使わない
    func cancel() {
        guard phase == .running else { return }
        stopWork()
        phase = position == 0 && sections.isEmpty ? .ready : .stopped
    }

    /// 今の仕事が終わるのを待つ（テスト用）
    func finishWork() async { await task?.value }

    private func stopWork() {
        task?.cancel()
        token = UUID()
        isYielding = false
        isPausedByService = false
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        activity = nil
    }

    private func advance(_ token: UUID, _ position: TimeInterval, _ section: TranscribedSection?) {
        guard token == self.token else { return }
        self.position = max(self.position, position)
        guard let section else { return }
        if !usedEngines.contains(currentEngine) { usedEngines.append(currentEngine) }
        sections.append(section)
        paragraphs = Subtitles.paragraphs(sections)
    }

    private func end(_ token: UUID, _ phase: Phase, _ problem: String?) {
        guard token == self.token else { return }
        stopWork()
        self.phase = phase
        self.problem = problem
        isUnseen = true
    }

    private func setPaused(_ token: UUID, _ paused: Bool) {
        if token == self.token { isPausedByService = paused }
    }

    /// 区間を認識する前に呼ばれる。録音とその後の処理の間は、同じ認識のプロセスを使わずに待つ
    private func waitForTurn(_ token: UUID, _ choice: SpeechEngineChoice, _ settings: SettingsStore?) async throws {
        while token == self.token, dependencies.isDictating() {
            if !isYielding { isYielding = true }
            try await Task.sleep(for: dependencies.turnInterval)
        }
        guard token == self.token else { throw CancellationError() }
        if isYielding { isYielding = false }
        // この Mac のモデルは 1 つしか読み込まない。切り替えた後も前のモデルを使うと、音声入力のたびに読み込み直すことになる
        if case .local(let model) = choice, let settings, SpeechEngineChoice(settings.settings) != choice {
            throw TranscriptionError.modelUnloaded(model.title)
        }
    }
}
