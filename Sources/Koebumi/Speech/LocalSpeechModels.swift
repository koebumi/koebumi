import Foundation

/// この Mac で動かす音声認識モデル。並びは設定画面の並び。
/// 多くは speech-swift で動かす。Haas と Kanaria は speech.cpp（`SpeechCppModel`）、Granite はこのアプリの中の MLX のコード（`GraniteSpeechCTCModel`）で動かす。
/// 速さと正確さは 5 段階。M3 で読み上げ音声（日本語・英語・中国語と、日本語と英語が続く発話）を認識させて決めた。
enum LocalSpeechModel: String, Codable, CaseIterable, Identifiable {
    case qwen3Small = "qwen3-asr-0.6b"
    case qwen3Large = "qwen3-asr-1.7b"
    case moss = "moss-transcribe-diarize"
    case whisperTurbo = "whisper-large-v3-turbo"
    case cohere = "cohere-transcribe"
    case nemotron = "nemotron-3.5-asr-streaming"
    case haas15 = "haas-ja-v1.5"
    case kanaria = "kanaria-v1.0"
    /// 前の版の Haas。ダウンロード済みか、選んでいる人にだけ一覧に出す（isRetired）
    case haas = "haas-ja-v1.0"
    case granite = "granite-speech-5.0-turboctc"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .qwen3Small: return "Qwen3-ASR 0.6B"
        case .qwen3Large: return "Qwen3-ASR 1.7B"
        case .moss: return "MOSS Transcribe Diarize"
        case .whisperTurbo: return "Whisper Large v3 Turbo"
        case .cohere: return "Cohere Transcribe"
        case .nemotron: return "Nemotron 3.5 ASR Streaming"
        case .haas15: return "Haas ja v1.5"
        case .kanaria: return "Kanaria v1.0"
        case .haas: return "Haas ja v1.0"
        case .granite: return "Granite Speech 5.0 TurboCTC"
        }
    }

    /// 作った組織
    var maker: String {
        switch self {
        case .qwen3Small, .qwen3Large: return "Qwen"
        case .moss: return "OpenMOSS"
        case .whisperTurbo: return "OpenAI"
        case .cohere: return "Cohere"
        case .nemotron: return "NVIDIA"
        case .haas, .haas15: return "Third Intelligence"
        case .kanaria: return "Parakeet"
        case .granite: return "IBM"
        }
    }

    /// Hugging Face のリポジトリ。speech-swift 向けに変換された重み、speech.cpp 向けの GGUF、元の重み（Granite）のどれか
    var repo: String {
        switch self {
        case .qwen3Small: return "aufklarer/Qwen3-ASR-0.6B-MLX-4bit"
        case .qwen3Large: return "aufklarer/Qwen3-ASR-1.7B-MLX-4bit"
        case .moss: return "aufklarer/MOSS-Transcribe-Diarize-0.9B-MLX-5bit"
        case .whisperTurbo: return "aufklarer/Whisper-Large-v3-Turbo-CoreML"
        case .cohere: return "aufklarer/Cohere-Transcribe-2B-MLX-5bit"
        case .nemotron: return "aufklarer/Nemotron-3.5-ASR-Streaming-0.6B-CoreML-INT8"
        case .haas15: return "sakasegawa/Haas-ja-v1.5-GGUF"
        case .kanaria: return "sakasegawa/kanaria-GGUF"
        case .haas: return "sakasegawa/Haas-ja-v1.0-GGUF"
        case .granite: return "ibm-granite/granite-speech-5.0-470m-turboctc"
        }
    }

    /// ダウンロードの大きさ（バイト）。表示用の目安。
    var downloadBytes: Int64 {
        switch self {
        case .qwen3Small: return 680_000_000
        case .qwen3Large: return 2_100_000_000
        case .moss: return 1_000_000_000
        case .whisperTurbo: return 1_500_000_000
        case .cohere: return 1_600_000_000
        case .nemotron: return 642_000_000
        case .haas15: return 683_840_800
        case .kanaria: return 281_774_656
        case .haas: return 656_000_000
        case .granite: return 948_000_000
        }
    }

    var speed: Int {
        switch self {
        case .qwen3Small, .cohere, .nemotron, .haas, .haas15, .kanaria, .granite: return 5
        case .qwen3Large, .moss: return 4
        case .whisperTurbo: return 3
        }
    }

    var accuracy: Int {
        switch self {
        case .qwen3Large, .moss, .haas, .haas15, .kanaria: return 5
        case .qwen3Small, .whisperTurbo, .granite: return 4
        case .cohere, .nemotron: return 3
        }
    }

    /// 話した言語を自動で判定するか。しないモデルには、音声バーで選んだ言語を渡す。
    /// 日本語専用のモデルは、音声バーで日本語を選んだときだけ使える
    var detectsLanguage: Bool { self != .cohere && !isJapaneseOnly }

    /// 日本語だけを認識するか（Haas と Kanaria）
    var isJapaneseOnly: Bool { languageCount == 1 }

    /// 対応する言語の数
    var languageCount: Int {
        switch self {
        case .qwen3Small, .qwen3Large: return 30
        case .moss: return 50
        case .whisperTurbo: return 99
        case .cohere: return 14
        case .nemotron: return 75
        case .haas, .haas15, .kanaria: return 1
        case .granite: return 7
        }
    }

    /// 話す言語に合うおすすめのモデル。日本語だけを話すなら日本語専用のモデル、ほかの言語も話すなら言語を自動で判定する速いモデル
    static func recommended(for languages: [String]) -> LocalSpeechModel {
        !languages.isEmpty && languages.allSatisfy { Languages.isoCode($0) == "ja" } ? .haas15 : .qwen3Small
    }

    /// 後の版に替わったモデル。使っている人のために残し、新しく選ぶ人には見せない
    var isRetired: Bool { self == .haas }

    /// speech.cpp で読む重みのファイル。nil なら speech.cpp を使わないモデル。
    /// Q8_0 は F16 と正確さがほぼ同じで、大きさは半分（speech.cpp の docs/models/fastconformer.md）
    var speechCppFile: String? {
        switch self {
        case .haas15: return "Haas-629M-ja-v1.5-Q8_0.gguf"
        case .kanaria: return "Kanaria-262M-v1.0-Q8_0.gguf"
        case .haas: return "Haas-616M-ja-v1.0-Q8_0.gguf"
        default: return nil
        }
    }

    /// 「えーと」などのフィラーと言い直しを除いて書き起こす設定（transcript_mode）を受け取るか。受け取らないモデルに渡すとエラーになる
    var canRemoveFillers: Bool { self == .haas15 }

    /// speech.cpp の依頼に添える設定
    func speechCppOptions(removeFillers: Bool) -> [String: String] {
        canRemoveFillers ? ["transcript_mode": removeFillers ? "intended" : "verbatim"] : [:]
    }

    /// speech.cpp の語彙に渡す辞書の行。
    /// Haas v1.5 には、辞書に登録した語だけを読みを添えて渡す。画面から拾った語は、結果への影響を測っていないので渡さない。v1.0 は、辞書に「ChatGPT」があるだけで「コエブミの辞書に」を「ChatGPTに」と書いたので渡さない。Kanaria は語彙を受け取らない
    func speechCppKeywords(_ request: TranscriptionRequest) -> [String] {
        self == .haas15 ? SpeechCppModel.keywordLines(request.dictionary) : []
    }

    /// 一覧に出す説明。removesFillers は「フィラーと言い直しを除いて書き起こす」の設定
    func summary(removesFillers: Bool) -> String {
        switch self {
        case .qwen3Small:
            return t("話した言語を自動で判定します。速く、話し終えてすぐ文字になります。",
                     "Detects the language you speak. Fast: text appears right after you stop.")
        case .qwen3Large:
            return t("0.6B より正確です。日本語の文に続けて英語の文を話しても、両方を書き起こします。",
                     "More accurate than 0.6B. Transcribes both sentences when you switch languages mid-utterance.")
        case .moss:
            return t("会議の書き起こし向けのモデルです。日本語の文に続けて英語の文を話しても、両方を書き起こします。",
                     "Built for meeting transcripts. Transcribes both sentences when you switch languages mid-utterance.")
        case .whisperTurbo:
            return t("対応する言語が一番多いモデルです。日本語と中国語には句読点が付かないので、AI の整形で補います。",
                     "Supports the most languages. Japanese and Chinese come without punctuation, which AI cleanup adds.")
        case .cohere:
            return t("言語を自動で判定しないので、音声バーで選んだ言語で認識します。日本語は最初の部分が抜けることがあります。",
                     "Does not detect the language; it uses the one chosen on the voice bar. Japanese may lose its first words.")
        case .nemotron:
            return t("話している途中から、0.32 秒ごとに文字が出ます。日本語の正確さは Qwen3-ASR より少し劣ります。",
                     "Text appears while you speak, every 0.32 s. Japanese is a little less accurate than Qwen3-ASR.")
        case .haas15:
            return removesFillers
                ? t("日本語を一番正確に書き起こします。「えーと」や言い直しをなるべく除き、辞書の語も聞き取りやすくします。",
                    "The most accurate for Japanese. Leaves out most fillers and false starts, and listens for the words in your dictionary.")
                : t("日本語を一番正確に書き起こします。「えーと」や言い直しも残し、辞書の語を聞き取りやすくします。",
                    "The most accurate for Japanese. Keeps fillers and false starts, and listens for the words in your dictionary.")
        case .kanaria:
            return t("一番小さいモデルです。Haas とほぼ同じ正確さで、大きさは半分以下です。辞書は認識に使いません。",
                     "The smallest model. About as accurate as Haas at less than half the size. Does not use your dictionary while listening.")
        case .haas:
            return t("前の版です。今までどおり使えます。v1.5 のほうが正確で、「えーと」や言い直しを除く設定があります。",
                     "The previous version. It still works. v1.5 is more accurate and has a setting to leave out fillers and false starts.")
        case .granite:
            return t("日本語・英語など 7 言語に対応します。音声全体を一度に認識するので速いモデルです。日本語には句読点がほとんど付かないので、AI の整形で補います。",
                     "Supports 7 languages, including Japanese and English. Fast, since it reads the whole audio at once. Japanese comes with little punctuation, which AI cleanup adds.")
        }
    }

    /// モデルに渡す言語の書き方。nil なら渡さない（自動判定する、または言語を受け取らない）。
    func languageHint(for languages: [String]) -> String? {
        guard self == .cohere || languages.count == 1, let lang = languages.first else { return nil }
        let code = Languages.isoCode(lang)
        switch self {
        case .qwen3Small, .qwen3Large:
            // Qwen3-ASR は "language Japanese" のように英語の言語名で指示する
            return Locale(identifier: "en").localizedString(forLanguageCode: code)
        case .whisperTurbo, .cohere:
            return code
        case .nemotron:
            // Nemotron は "ja-JP" のような BCP-47 の書き方で受け取る。知らない書き方なら自動判定になる
            return lang
        case .moss, .haas, .haas15, .kanaria, .granite:
            // Haas と Kanaria は日本語だけを認識し、Granite は言語を受け取らない
            return nil
        }
    }

    /// Cohere Transcribe が認識できる言語
    static let cohereLanguages: Set<String> = ["en", "fr", "de", "it", "es", "pt", "el", "nl", "pl", "zh", "ja", "ko", "vi", "ar"]

    /// Granite Speech 5.0 TurboCTC が認識できる言語（モデルカードの Supported Languages）
    static let graniteLanguages: Set<String> = ["en", "fr", "de", "es", "pt", "it", "ja"]

    func supports(_ language: String) -> Bool {
        let code = Languages.isoCode(language)
        switch self {
        case .cohere: return Self.cohereLanguages.contains(code)
        case .haas, .haas15, .kanaria: return code == "ja"
        case .granite: return Self.graniteLanguages.contains(code)
        default: return true
        }
    }

    /// 認識に渡す言語（先頭が主言語）に対応していなければ、その言語。認識する直前と、始める前の確かめで同じ判定を使う
    func unsupportedLanguage(in languages: [String]) -> String? {
        languages.first.flatMap { supports($0) ? nil : $0 }
    }

    /// ダウンロードを始める前に空けておいてほしい大きさ。取ってきたファイルのほかに、macOS が使う分の余裕を足す
    var requiredFreeBytes: Int64 { downloadBytes + 500_000_000 }

    var sizeText: String {
        ByteCountFormatter.string(fromByteCount: downloadBytes, countStyle: .file)
    }
}

/// 設定画面で選ぶ音声認識。Apple の内蔵・この Mac のモデル・クラウドを 1 つの一覧に並べる。
enum SpeechEngineChoice: Hashable, Identifiable {
    case apple
    case local(LocalSpeechModel)
    case cloud(STTProvider)

    var id: String {
        switch self {
        case .apple: return "apple"
        case .local(let m): return "local." + m.rawValue
        case .cloud(let p): return "cloud." + p.rawValue
        }
    }

    /// フィラーと言い直しを除くかどうかを選べるか
    var canRemoveFillers: Bool {
        switch self {
        case .apple: return false
        case .local(let m): return m.canRemoveFillers
        case .cloud(let p): return p == .elevenLabs
        }
    }

    static let cloud: [SpeechEngineChoice] = [.cloud(.openai), .cloud(.elevenLabs), .cloud(.groq), .cloud(.custom)]

    init(_ settings: AppSettings) {
        switch settings.sttProvider {
        case .apple: self = .apple
        case .local: self = .local(settings.localSpeechModel)
        default: self = .cloud(settings.sttProvider)
        }
    }

    func apply(to settings: inout AppSettings) {
        settings.speechEngineChosen = true
        switch self {
        case .apple: settings.sttProvider = .apple
        case .local(let m):
            settings.sttProvider = .local
            settings.sttModels[STTProvider.local.rawValue] = m.rawValue
        case .cloud(let p): settings.sttProvider = p
        }
    }
}

/// 設定画面の一覧の並び。話す言語に合うおすすめを 1 つ上に出し、残りを 3 つに分ける
struct SpeechEngineSections: Equatable {
    var recommended: SpeechEngineChoice
    var japaneseOnly: [SpeechEngineChoice]
    var multilingual: [SpeechEngineChoice]
    var cloud: [SpeechEngineChoice]

    /// downloaded はダウンロード済み（かダウンロード中か、途中のファイルがある）モデル。前の版のモデルは、これに入っているか選んでいるときだけ並べる
    init(languages: [String], selected: SpeechEngineChoice, downloaded: Set<LocalSpeechModel>) {
        let best = LocalSpeechModel.recommended(for: languages)
        let models = LocalSpeechModel.allCases.filter {
            $0 != best && (!$0.isRetired || downloaded.contains($0) || selected == .local($0))
        }
        recommended = .local(best)
        japaneseOnly = models.filter(\.isJapaneseOnly).map { .local($0) }
        // Apple の音声認識は、macOS が対応する言語から音声バーで選ぶ
        multilingual = [.apple] + models.filter { !$0.isJapaneseOnly }.map { .local($0) }
        cloud = SpeechEngineChoice.cloud
    }

    var all: [SpeechEngineChoice] { [recommended] + japaneseOnly + multilingual + cloud }
}
