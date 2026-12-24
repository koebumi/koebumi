import Combine
import Foundation

struct AppSettings: Codable, Equatable {
    // 一般
    var uiLanguage: UILanguage = .systemDefault
    var appearance: Appearance = .system
    var sidebarMaterial: SidebarMaterial = .transparent
    var voiceBarAppearance: VoiceBarAppearance = .theme
    /// 録音中に書き起こした内容を、音声バーの上の札に出す（録音しながら書き起こすエンジンのときだけ）
    var showLiveTranscript = true
    var launchAtLogin = false
    var showInDock = true
    var onboardingCompleted = false
    /// セットアップの Fn キーの段階で「できた」を押した
    var fnKeyConfirmed = false
    /// セットアップの Fn キーの段階を、設定を変えずに飛ばした
    var fnKeySkipped = false
    /// 音声認識のエンジンを自分で選んだ（セットアップの段階か、設定 > AI エンジン）
    var speechEngineChosen = false

    // ショートカット（各操作に複数登録できる）
    var dictateShortcuts: [Shortcut] = [.fn]
    var translateShortcuts: [Shortcut] = [.fnLeftShift]
    var askShortcuts: [Shortcut] = [.fnSpace]
    var pasteLastShortcuts: [Shortcut] = [.commandOptionV]
    var revertLastShortcuts: [Shortcut] = [.commandOptionZ]
    /// ディクテーションの録音中に、ペンを出し入れする
    var penShortcuts: [Shortcut] = [.fnP]

    // オーディオ
    var microphoneUID: String?  // nil = 自動検出（システムの既定マイク。既定が Bluetooth なら内蔵マイク）
    var interactionSounds = true
    var muteWhileDictating = false

    // 言語
    var dictationLanguages: [String] = [Locale.preferredLanguages.first?.hasPrefix("ja") == false ? "en-US" : "ja-JP"]
    var activeDictationLanguage: String?
    var translationTargets: [String] = ["en-US"]
    var activeTranslationTarget: String?

    // 音声認識（BYOK）
    var sttProvider: STTProvider = .apple
    var sttModels: [String: String] = [:]  // provider → model
    var sttBaseURLs: [String: String] = [:]  // provider → base URL
    /// 「えーと」などのフィラーと言い直しを除いて書き起こす（Haas ja v1.5 と ElevenLabs）
    var removeFillersInTranscript = true

    // テキスト整形（BYOK）
    var llmProvider: LLMProvider = .appleOnDevice
    var claudeModel: String = ClaudeModel.opus.rawValue
    var codexModel = ""  // 空なら Codex の既定のモデル
    var compatService: CompatService = .openai
    var compatModels: [String: String] = [:]  // service → model
    var compatBaseURLs: [String: String] = [:]  // service → base URL
    var webSearch = true

    // 議事録
    /// 議事録を書く AI。nil なら、まだ選んでいない（会議の文をどこにも送らない）。.none なら書き起こしだけ
    var minutesProvider: LLMProvider?
    /// 議事録に使うモデル。空なら既定（provider か、OpenAI 互換ではサービスの名前 → モデル）
    var minutesModels: [String: String] = [:]
    /// 書き起こした後も、会議の録音を残す
    var keepMeetingAudio = false

    // 履歴・プライバシー
    var historyRetention: Retention = .forever
    var keepAudio = true
    var keepResultInClipboard = false

    // パーソナライズ・辞書
    var personalizationEnabled = true
    var autoAddDictionary = true
    var categoryStyles: [String: StylePreset] = [:]  // AppCategory → preset
    var appCategoryOverrides: [String: AppCategory] = [:]  // bundle ID → category
    /// 端末で Claude Code・Codex が動いていたら、AI チャットとして整形する
    var detectCodingAgents = true
    /// エージェントに「スラッシュ 〜」と話したら、スラッシュコマンドを入力する
    var agentVoiceCommands = true
    var japaneseNotation = JapaneseNotation()
    /// 「チャット」に分類したアプリでの句読点（どの言語にも使う）
    var chatPunctuation: ChatPunctuation = .noPunctuation
    var contextAwareness: ContextAwareness = .localOnly
    /// メールでは、返信先のメールに合わせて書き出しの挨拶と相手の敬称を直す
    var mailReplyStyle = true
    /// 呼び出す言葉だけを話すと入力する定型文（署名・挨拶など）
    var snippets: [Snippet] = []

    /// 既定のモデル名を替えた回数（ModelDefaults）。保存した設定がこれより古ければ、前の既定値のままのモデル名を今の既定値に移す
    var modelDefaultsGeneration = ModelDefaults.generation

    init() {}

    /// 日本語を話すか、日本語に翻訳する。日本語だけの設定（メール・表記）を出すかどうかを決める
    var writesJapanese: Bool { (dictationLanguages + translationTargets).contains { $0.hasPrefix("ja") } }

    func shortcuts(for mode: Mode) -> [Shortcut] {
        switch mode {
        case .dictate: return dictateShortcuts
        case .translate: return translateShortcuts
        case .ask: return askShortcuts
        }
    }

    mutating func setShortcuts(_ list: [Shortcut], for mode: Mode) {
        switch mode {
        case .dictate: dictateShortcuts = list
        case .translate: translateShortcuts = list
        case .ask: askShortcuts = list
        }
    }

    var currentDictationLanguage: String {
        let langs = selectableDictationLanguages
        if let a = activeDictationLanguage, langs.contains(a) { return a }
        return langs.first ?? "ja-JP"
    }

    /// 話す言語のうち、音声バーで選べるもの。言語を指定するこの Mac のモデルでは、認識できない言語を除く（Haas は日本語だけ）。
    /// 1 つも認識できないときは絞らず、認識するときに対応していないと伝える
    var selectableDictationLanguages: [String] {
        guard sttProvider == .local, sttNeedsFixedLanguage else { return dictationLanguages }
        let supported = dictationLanguages.filter(localSpeechModel.supports)
        return supported.isEmpty ? dictationLanguages : supported
    }

    var currentTranslationTarget: String {
        if let a = activeTranslationTarget, translationTargets.contains(a) { return a }
        return translationTargets.first ?? "en-US"
    }

    func sttModel(_ p: STTProvider) -> String {
        let v = sttModels[p.rawValue] ?? ""
        return v.isEmpty ? p.defaultModel : v
    }

    /// この Mac で動かす音声認識モデル（sttProvider が .local のときに使う）
    var localSpeechModel: LocalSpeechModel {
        LocalSpeechModel(rawValue: sttModel(.local)) ?? .qwen3Small
    }

    /// 音声認識に言語を 1 つ指定する必要があるか。Apple の音声認識と、言語を判定しないモデルは、音声バーで選んだ言語で認識する。
    var sttNeedsFixedLanguage: Bool {
        sttProvider == .apple || (sttProvider == .local && !localSpeechModel.detectsLanguage)
    }

    /// 音声認識に渡す言語。指定が要らないエンジンには話す言語をすべて渡し、自動判定に任せる。
    func sttLanguages(current: String) -> [String] {
        sttNeedsFixedLanguage ? [current] : dictationLanguages
    }

    /// 音声認識のエンジンをもう選んであるか。speechEngineChosen がなかった版で選んだ人も、選んだ跡から見分ける
    var hasChosenSpeechEngine: Bool {
        speechEngineChosen || sttProvider != .apple || sttModels[STTProvider.local.rawValue]?.isEmpty == false
    }

    /// 画面に出す音声認識の名前
    var sttTitle: String {
        sttProvider == .local ? localSpeechModel.title : sttProvider.title
    }

    /// 文中に出す音声認識の短い名前
    var sttName: String {
        switch sttProvider {
        case .apple: return t("Apple の音声認識", "Apple speech recognition")
        case .local: return localSpeechModel.title
        case .openai, .groq, .elevenLabs: return sttProvider.title
        case .custom: return t("カスタムの音声認識", "Custom speech recognition")
        }
    }

    func sttBaseURL(_ p: STTProvider) -> String {
        let v = sttBaseURLs[p.rawValue] ?? ""
        return v.isEmpty ? p.defaultBaseURL : v
    }

    func compatModel(_ s: CompatService) -> String {
        let v = compatModels[s.rawValue] ?? ""
        return v.isEmpty ? s.defaultModel : v
    }

    func compatBaseURL(_ s: CompatService) -> String {
        let v = compatBaseURLs[s.rawValue] ?? ""
        return v.isEmpty ? s.defaultBaseURL : v
    }

    /// 接続先が既定のままか（末尾の「/」の有無は区別しない）
    func usesDefaultBaseURL(_ p: STTProvider) -> Bool { Self.isSameURL(sttBaseURL(p), p.defaultBaseURL) }

    func usesDefaultBaseURL(_ s: CompatService) -> Bool { Self.isSameURL(compatBaseURL(s), s.defaultBaseURL) }

    private static func isSameURL(_ a: String, _ b: String) -> Bool {
        let slash = CharacterSet(charactersIn: "/")
        return a.trimmingCharacters(in: slash) == b.trimmingCharacters(in: slash)
    }

    /// 学習した文体を見本の文で試す AI（StyleTrial）。オンデバイスのモデルは macOS と一緒に新しくなるので、版が変わったら試し直す。
    /// クラウドの AI では、頼まれていない送信と費用が増えるので試さない（nil）
    var styleTrialEngine: String? {
        llmProvider == .appleOnDevice ? "appleOnDevice " + ProcessInfo.processInfo.operatingSystemVersionString : nil
    }

    func style(for category: AppCategory) -> StylePreset {
        categoryStyles[category.rawValue] ?? .auto
    }

    // 新しい項目を追加しても古い設定ファイルを読めるよう、欠けたキーは既定値で埋める。
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = AppSettings()
        func v<T: Decodable>(_ key: CodingKeys, _ def: T) -> T {
            (try? c.decodeIfPresent(T.self, forKey: key)) ?? def
        }
        uiLanguage = v(.uiLanguage, d.uiLanguage)
        appearance = v(.appearance, d.appearance)
        sidebarMaterial = v(.sidebarMaterial, d.sidebarMaterial)
        voiceBarAppearance = v(.voiceBarAppearance, d.voiceBarAppearance)
        showLiveTranscript = v(.showLiveTranscript, d.showLiveTranscript)
        launchAtLogin = v(.launchAtLogin, d.launchAtLogin)
        showInDock = v(.showInDock, d.showInDock)
        onboardingCompleted = v(.onboardingCompleted, d.onboardingCompleted)
        fnKeyConfirmed = v(.fnKeyConfirmed, d.fnKeyConfirmed)
        fnKeySkipped = v(.fnKeySkipped, d.fnKeySkipped)
        speechEngineChosen = v(.speechEngineChosen, d.speechEngineChosen)
        dictateShortcuts = v(.dictateShortcuts, d.dictateShortcuts)
        translateShortcuts = v(.translateShortcuts, d.translateShortcuts)
        askShortcuts = v(.askShortcuts, d.askShortcuts)
        pasteLastShortcuts = v(.pasteLastShortcuts, d.pasteLastShortcuts)
        revertLastShortcuts = v(.revertLastShortcuts, d.revertLastShortcuts)
        penShortcuts = v(.penShortcuts, d.penShortcuts)
        // ペンのなかった設定で Fn + P をほかの操作に使っていたら、その操作を残し、ペンのショートカットは空にする（音声バーのボタンは使える）
        if !c.contains(.penShortcuts), !Set(penShortcuts).isDisjoint(with: Mode.allCases.flatMap(shortcuts(for:)) + pasteLastShortcuts + revertLastShortcuts) {
            penShortcuts = []
        }
        microphoneUID = v(.microphoneUID, d.microphoneUID)
        interactionSounds = v(.interactionSounds, d.interactionSounds)
        muteWhileDictating = v(.muteWhileDictating, d.muteWhileDictating)
        dictationLanguages = v(.dictationLanguages, d.dictationLanguages)
        activeDictationLanguage = v(.activeDictationLanguage, d.activeDictationLanguage)
        translationTargets = v(.translationTargets, d.translationTargets)
        activeTranslationTarget = v(.activeTranslationTarget, d.activeTranslationTarget)
        sttProvider = v(.sttProvider, d.sttProvider)
        sttModels = v(.sttModels, d.sttModels)
        sttBaseURLs = v(.sttBaseURLs, d.sttBaseURLs)
        removeFillersInTranscript = v(.removeFillersInTranscript, d.removeFillersInTranscript)
        llmProvider = v(.llmProvider, d.llmProvider)
        claudeModel = v(.claudeModel, d.claudeModel)
        codexModel = v(.codexModel, d.codexModel)
        compatService = v(.compatService, d.compatService)
        compatModels = v(.compatModels, d.compatModels)
        compatBaseURLs = v(.compatBaseURLs, d.compatBaseURLs)
        webSearch = v(.webSearch, d.webSearch)
        minutesProvider = (try? c.decodeIfPresent(LLMProvider.self, forKey: .minutesProvider)) ?? nil
        minutesModels = v(.minutesModels, d.minutesModels)
        keepMeetingAudio = v(.keepMeetingAudio, d.keepMeetingAudio)
        historyRetention = v(.historyRetention, d.historyRetention)
        keepAudio = v(.keepAudio, d.keepAudio)
        keepResultInClipboard = v(.keepResultInClipboard, d.keepResultInClipboard)
        personalizationEnabled = v(.personalizationEnabled, d.personalizationEnabled)
        autoAddDictionary = v(.autoAddDictionary, d.autoAddDictionary)
        categoryStyles = v(.categoryStyles, d.categoryStyles)
        appCategoryOverrides = v(.appCategoryOverrides, d.appCategoryOverrides)
        detectCodingAgents = v(.detectCodingAgents, d.detectCodingAgents)
        agentVoiceCommands = v(.agentVoiceCommands, d.agentVoiceCommands)
        japaneseNotation = v(.japaneseNotation, d.japaneseNotation)
        chatPunctuation = v(.chatPunctuation, Self.legacyChatPunctuation(decoder))
        contextAwareness = v(.contextAwareness, d.contextAwareness)
        mailReplyStyle = v(.mailReplyStyle, d.mailReplyStyle)
        snippets = v(.snippets, d.snippets)
        modelDefaultsGeneration = v(.modelDefaultsGeneration, 0)
        ModelDefaults.migrate(&self)
    }

    /// チャットの句読点は、以前は日本語の表記ルールの中にあった。その前は「チャットでは文末の「。」を付けない」のオン・オフだった
    private enum LegacyKeys: String, CodingKey {
        case japaneseNotation, chatPunctuation, omitChatPeriod
    }

    /// 以前の設定を引き継ぐ。どこにもなければ以前の初期値の「そのまま」にする（「句読点を付けない」は新しく使い始めた人の初期値）
    private static func legacyChatPunctuation(_ decoder: Decoder) -> ChatPunctuation {
        guard let old = try? decoder.container(keyedBy: LegacyKeys.self).nestedContainer(keyedBy: LegacyKeys.self, forKey: .japaneseNotation)
        else { return .keep }
        if let rule = try? old.decodeIfPresent(ChatPunctuation.self, forKey: .chatPunctuation) { return rule }
        return (try? old.decodeIfPresent(Bool.self, forKey: .omitChatPeriod)) == true ? .noFinalPeriod : .keep
    }
}

@MainActor
final class SettingsStore: ObservableObject {
    static let shared = SettingsStore()
    private static let fileName = "settings.json"

    @Published var settings: AppSettings {
        didSet {
            guard settings != oldValue else { return }
            guard !isPreview else { return }
            L10n.current = settings.uiLanguage
            Storage.save(settings, to: Self.fileName)
        }
    }

    /// `--snapshot` で決まった設定の画面を描くためのもの。ファイルに書かない
    private let isPreview: Bool

    init(preview settings: AppSettings) {
        isPreview = true
        self.settings = settings
    }

    private init() {
        isPreview = false
        let loaded = Storage.load(AppSettings.self, from: Self.fileName) ?? AppSettings()
        settings = loaded
        L10n.current = loaded.uiLanguage
    }

    // API キーはキーチェーンに保存する
    func apiKey(_ account: String) -> String { Keychain.get(account) ?? "" }

    func setAPIKey(_ value: String, for account: String) {
        objectWillChange.send()
        Keychain.set(value.trimmingCharacters(in: .whitespacesAndNewlines), for: account)
    }
}
