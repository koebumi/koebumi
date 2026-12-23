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
        var name: String { url.lastPathComponent }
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
    /// 始めたときのエンジンの名前
    @Published private(set) var engineName = ""
    /// 選んだ言語。nil なら音声バーと同じ言語
    @Published var language: String?
    /// 結果をコピーか保存したか。していなければ、捨てる前に確かめる
    @Published private(set) var isKept = false

    private let dependencies: Dependencies
    private var task: Task<Void, Never>?
    /// 今の仕事。取り消した後に届く前の結果を見分ける
    private var token = UUID()
    private var activity: NSObjectProtocol?

    init(_ dependencies: Dependencies = Dependencies()) {
        self.dependencies = dependencies
    }

    /// `--snapshot` で決まった状態の画面を描くためのもの
    init(preview phase: Phase, source: Source? = nil, sections: [TranscribedSection] = [], position: TimeInterval = 0,
         problem: String? = nil, isYielding: Bool = false, engineName: String = "", hasKey: Bool = true) {
        dependencies = Dependencies(hasKey: { _ in hasKey })
        self.phase = phase
        self.source = source
        self.sections = sections
        self.position = position
        self.problem = problem
        self.isYielding = isYielding
        self.engineName = engineName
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

    // MARK: - ファイルを選ぶ

    /// ファイルを確かめて、始める前の画面を出す。前の結果は捨てる
    func open(_ url: URL) {
        reset()
        phase = .checking
        let token = token
        task = Task {
            do {
                let duration = try await dependencies.duration(url)
                guard self.token == token else { return }
                source = Source(url: url, duration: duration)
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
    }

    func markKept() { isKept = true }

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
        switch settings.sttProvider {
        case .apple: return nil
        case .local:
            let model = settings.localSpeechModel
            if case .downloading = models.state(model) { return .downloading(model.title) }
            guard models.state(model) == .ready else { return .notDownloaded(model.title) }
            let language = language(settings)
            guard !settings.sttNeedsFixedLanguage || model.supports(language) else {
                return .unsupportedLanguage(engine: model.title, language: Languages.name(language))
            }
            return nil
        // 自分で立てたサーバーは、キーが要らないことがある
        case .custom: return nil
        case .openai, .groq, .elevenLabs:
            return dependencies.hasKey(settings.sttProvider) ? nil : .missingKey(settings.sttProvider.title)
        }
    }

    // MARK: - 書き起こす

    /// 書き起こしを始める。止まっていたら続きから始める。クラウドのエンジンでは、ここで初めて音声を送る
    func start(_ settings: SettingsStore) {
        guard let source, phase == .ready || phase == .stopped else { return }
        stopWork()
        let token = token
        let choice = SpeechEngineChoice(settings.settings)
        var transcriber = dependencies.transcriber(settings.settings, language(settings.settings))
        transcriber.waitForTurn = { [weak self, weak settings] in
            try await self?.waitForTurn(token, choice, settings)
        }
        engineName = settings.settings.sttName
        problem = nil
        isKept = false
        phase = .running
        // 画面が隠れている間に、アプリの動きを遅くされないようにする
        activity = ProcessInfo.processInfo.beginActivity(options: .userInitiated, reason: "Transcribing a file")
        task = Task { [transcriber, position] in
            do {
                try await transcriber.run(source.url, from: position) { [weak self] position, section in
                    await self?.advance(token, position, section)
                }
                end(token, .finished, nil)
            } catch AudioFileError.brokenAfter(let time) {
                // その先は読めないので、続きから始めても同じところで止まる。読めた分で終わりにする
                end(token, sections.isEmpty ? .stopped : .finished, AudioFileError.brokenAfter(time).localizedDescription)
            } catch {
                end(token, .stopped, error.localizedDescription)
            }
        }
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
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        activity = nil
    }

    private func advance(_ token: UUID, _ position: TimeInterval, _ section: TranscribedSection?) {
        guard token == self.token else { return }
        self.position = max(self.position, position)
        guard let section else { return }
        sections.append(section)
        paragraphs = Subtitles.paragraphs(sections)
    }

    private func end(_ token: UUID, _ phase: Phase, _ problem: String?) {
        guard token == self.token else { return }
        stopWork()
        self.phase = phase
        self.problem = problem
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
