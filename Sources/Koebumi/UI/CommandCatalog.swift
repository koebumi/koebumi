import AppKit
import SwiftUI

/// 同じ見出しの行が 2 つある画面で、どのまとまりの行かを見分ける
enum SettingScope: String {
    case speech, cleanup, tone, chat, notation

    var title: String {
        switch self {
        case .speech: return t("音声認識", "Speech recognition")
        case .cleanup: return t("文章の整形", "Cleanup")
        case .tone: return t("アプリごとのトーン", "Tone per app")
        case .chat: return t("チャット", "Chat")
        case .notation: return t("日本語の表記", "Japanese notation")
        }
    }

    /// 行の目印。まとまりを付けていない行は、見出しの文字がそのまま目印になる
    static func anchor(_ title: String, in scope: SettingScope?) -> String {
        scope.map { "\($0.rawValue)/\(title)" } ?? title
    }
}

/// 設定の画面にどの行が出るかを決めるもの。画面と ⌘K の窓の候補が、同じ条件を使う
struct SettingsScreenState {
    var settings = AppSettings()
    /// 配布用に作ったアプリだけが、アップデートを確かめられる
    var updaterAvailable = false
    var usesClaudeCode = false
    /// ダウンロード済みか、途中のファイルがある音声認識モデル（LocalModelStore.present）
    var presentModels: Set<LocalSpeechModel> = []
    /// 会議を録音しているか
    var meetingPhase = MeetingController.Phase.idle
    /// 会議の質問に答える設定を、画面に出しているか（環境の値 meetingCues を渡しているか）
    var answersInMeetings = false

    @MainActor static func current(_ settings: AppSettings) -> SettingsScreenState {
        SettingsScreenState(settings: settings, updaterAvailable: Updater.shared.isAvailable,
                            usesClaudeCode: DictionarySkill.claudeCodeUsed, presentModels: LocalModelStore.shared.present,
                            meetingPhase: MeetingController.shared.phase, answersInMeetings: true)
    }

    var engines: SpeechEngineSections {
        SpeechEngineSections(languages: settings.dictationLanguages, selected: SpeechEngineChoice(settings), downloaded: presentModels)
    }
}

/// ⌘K の窓から開ける設定の行。ja・en は画面の見出しと同じ文字にする（その文字で行を探して色を付ける）。
/// 画面の行と食い違うと CommandCatalogTests が落ちる
struct SettingEntry {
    var page: SidebarItem
    var ja: String
    var en: String
    var scope: SettingScope? = nil
    /// 前に選んだものを覚えておくための名前。書かなければ en を使う
    var key: String? = nil
    var keywords: [String] = []
    /// いまの設定で画面に出ているか
    var isShown = true
    /// ja・en がコードに書いてある見出しか（モード名・エンジン名などは違う）
    var isLiteral = true

    var title: String { t(ja, en) }
    var id: String { "setting:\(page.rawValue):\(key ?? SettingScope.anchor(en, in: scope))" }
    var anchor: String { SettingScope.anchor(title, in: scope) }

    static func shown(_ state: SettingsScreenState) -> [SettingEntry] { all(state).filter(\.isShown) }

    static func all(_ state: SettingsScreenState) -> [SettingEntry] {
        general(state) + shortcuts + audio + language + engines(state) + meetings(state) + privacy + style(state) + dictionary(state)
    }

    private static func general(_ state: SettingsScreenState) -> [SettingEntry] {
        [
            .init(page: .general, ja: "テーマ", en: "Theme", keywords: ["外観", "ダークモード", "ライト", "dark mode", "light", "appearance"]),
            .init(page: .general, ja: "サイドバー", en: "Sidebar", keywords: ["透明", "背景", "transparent"]),
            .init(page: .general, ja: "音声バー", en: "Voice bar", keywords: ["色", "color"]),
            .init(page: .general, ja: "話している内容を音声バーの上に出す", en: "Show live transcript above the voice bar", keywords: ["リアルタイム", "字幕", "live"]),
            .init(page: .general, ja: "表示言語", en: "Interface language", keywords: ["日本語", "英語", "English", "Japanese"]),
            .init(page: .general, ja: "ログイン時に起動", en: "Launch at login", keywords: ["自動起動", "startup"]),
            .init(page: .general, ja: "Dock にアイコンを表示", en: "Show app in Dock", keywords: ["メニューバー", "menu bar"]),
            .init(page: .general, ja: "入力した結果をクリップボードにも残す", en: "Keep results in the clipboard", keywords: ["コピー", "copy"]),
            .init(page: .general, ja: "自動でアップデートを確認", en: "Check for updates automatically", keywords: ["更新"], isShown: state.updaterAvailable),
            .init(page: .general, ja: "バージョン", en: "Version", keywords: ["更新", "アップデート", "update"], isShown: state.updaterAvailable),
        ]
    }

    private static var shortcuts: [SettingEntry] {
        let words: [Mode: [String]] = [.dictate: ["音声入力", "録音", "dictation"], .translate: ["通訳", "translation"], .ask: ["質問", "書き換え", "question"]]
        return Mode.allCases.map {
            .init(page: .shortcuts, ja: $0.title, en: $0.title, key: "mode.\($0.rawValue)",
                  keywords: ["ショートカット", "キー", "ホットキー", "shortcut", "hotkey"] + (words[$0] ?? []), isLiteral: false)
        } + [
            .init(page: .shortcuts, ja: "最後の結果を貼り付け", en: "Paste last result", keywords: ["ペースト", "ショートカット", "shortcut"]),
            .init(page: .shortcuts, ja: "AI の整形を元に戻す", en: "Revert AI cleanup", keywords: ["取り消し", "undo", "ショートカット", "shortcut"]),
            .init(page: .shortcuts, ja: "画面に描く", en: "Draw on screen", keywords: ["ペン", "スクリーンショット", "画像", "ショートカット", "pen", "screenshot"]),
            .init(page: .shortcuts, ja: "キャンセル", en: "Cancel", keywords: ["Esc", "中止", "ショートカット", "stop"]),
            .init(page: .shortcuts, ja: "Fn（🌐）キー", en: "Fn (🌐) key", keywords: ["地球儀", "キーボード", "globe", "keyboard"]),
            .init(page: .shortcuts, ja: "「🌐キーを押して」を「何もしない」に", en: "Set “Press 🌐 key to” to “Do Nothing”", keywords: ["Fn", "地球儀", "絵文字", "globe", "emoji"]),
            .init(page: .shortcuts, ja: "ハンズフリーとプッシュトゥトーク", en: "Hands-free and push-to-talk", keywords: ["長押し", "hold"]),
        ]
    }

    private static let audio: [SettingEntry] = [
        .init(page: .audio, ja: "マイク", en: "Microphone", keywords: ["入力デバイス", "input"]),
        .init(page: .audio, ja: "マイクのテスト", en: "Test microphone", keywords: ["音量", "レベル", "level"]),
        .init(page: .audio, ja: "インタラクションサウンド", en: "Interaction sounds", keywords: ["効果音", "音", "sound"]),
        .init(page: .audio, ja: "音声入力中は他の音声をミュート", en: "Mute other audio while dictating", keywords: ["消音", "音楽", "music"]),
    ]

    private static let language: [SettingEntry] = [
        .init(page: .language, ja: "話す言語", en: "Languages you speak", keywords: ["音声認識", "speech"]),
        .init(page: .language, ja: "翻訳先", en: "Translation targets", keywords: ["translate"]),
    ]

    private static func engines(_ state: SettingsScreenState) -> [SettingEntry] {
        let s = state.settings
        let choice = SpeechEngineChoice(s)
        var cloud: STTProvider?
        if case .cloud(let p) = choice { cloud = p }
        let compat = s.llmProvider == .openAICompatible
        let subscription = s.llmProvider == .claudeCode || s.llmProvider == .codex

        func speech(_ ja: String, _ en: String, _ keywords: [String] = [], _ shown: Bool) -> SettingEntry {
            .init(page: .engines, ja: ja, en: en, scope: .speech, keywords: ["音声認識", "speech"] + keywords, isShown: shown)
        }
        func cleanup(_ ja: String, _ en: String, _ keywords: [String] = [], _ shown: Bool = true) -> SettingEntry {
            .init(page: .engines, ja: ja, en: en, scope: .cleanup, keywords: ["整形", "翻訳", "cleanup"] + keywords, isShown: shown)
        }
        return [
            .init(page: .engines, ja: "音声認識のおすすめ", en: "Recommended speech recognition", keywords: ["モデル", "Whisper", "model", "STT"]),
            .init(page: .engines, ja: "日本語専用", en: "Japanese only", keywords: ["音声認識", "モデル", "ダウンロード", "model"]),
            .init(page: .engines, ja: "多言語", en: "Multilingual", keywords: ["音声認識", "モデル", "ダウンロード", "model"]),
            .init(page: .engines, ja: "クラウド", en: "Cloud", keywords: ["音声認識", "API", "speech"]),
        ] + state.engines.all.map { engine in
            let title = SpeechEngineInfo.title(engine)
            return .init(page: .engines, ja: title, en: title, scope: .speech, key: "engine.\(engine.id)",
                         keywords: ["音声認識", "モデル", "speech", "model"], isLiteral: false)
        } + [
            speech("音声モデル", "Speech model", ["ダウンロード", "Apple", "download"], choice == .apple),
            speech("フィラーと言い直しを除いて書き起こす", "Leave out fillers and false starts", ["えーと", "あのー", "um"], choice.canRemoveFillers),
            speech("API キー", "API key", [], cloud?.keyAccount != nil && cloud != .custom),
            speech("API キー（任意）", "API key (optional)", [], cloud == .custom),
            speech("モデル", "Model", [], cloud != nil),
            speech("ベース URL", "Base URL", ["接続先", "endpoint"], cloud != nil),

            .init(page: .engines, ja: "文章の整形・翻訳・Ask anything", en: "Cleanup, translation & Ask anything",
                  keywords: ["モデル", "API キー", "Claude", "ChatGPT", "OpenAI", "Gemini", "Groq", "Ollama", "Codex", "API key", "model"]),
            cleanup("エンジン", "Engine", ["Claude", "ChatGPT", "OpenAI", "Gemini", "Groq", "Ollama", "Codex", "Apple Intelligence"]),
            cleanup("状態", "Status", ["ログイン", "Apple Intelligence", "login"], s.llmProvider == .appleOnDevice || subscription),
            cleanup("Anthropic API key", "Anthropic API key", ["Claude", "API キー"], s.llmProvider == .claude),
            cleanup("サービス", "Service", ["OpenAI", "Gemini", "Groq", "Ollama"], compat),
            cleanup("API キー", "API key", [], compat && s.compatService.requiresKey),
            cleanup("API キー（任意）", "API key (optional)", [], compat && !s.compatService.requiresKey),
            cleanup("モデル", "Model", [], s.llmProvider == .claude || subscription || compat),
            cleanup("ベース URL", "Base URL", ["接続先", "endpoint"], compat),
            cleanup("Ask anything で Web 検索を使う", "Use web search in Ask anything", ["インターネット", "ウェブ", "internet"], s.llmProvider == .claude),
            cleanup("簡易整形のみ", "Basic cleanup only", [], s.llmProvider == .none),
            cleanup("接続をテスト", "Test connection", ["確認", "check"]),
        ]
    }

    /// 会議の設定。行の順は、画面と同じ（会議の進む順）
    private static func meetings(_ state: SettingsScreenState) -> [SettingEntry] {
        [
            .init(page: .meetingSettings, ja: "会議の始まりと終わりを知らせる", en: "Tell me when meetings start and end",
                  keywords: ["議事録", "検知", "自動", "通知", "Zoom", "Meet", "Teams", "detect", "notify", "auto stop"]),
            .init(page: .meetingSettings, ja: "会議で出た質問に答える", en: "Answer questions asked in meetings",
                  keywords: ["会議", "資料", "カンペ", "回答", "OpenAI", "meeting", "documents", "cue"], isShown: state.answersInMeetings),
            .init(page: .meetingSettings, ja: "OpenAI の API キー", en: "OpenAI API key",
                  keywords: ["会議", "質問", "meeting", "question"], isShown: state.answersInMeetings && CueKey.place(state.settings) == .shared),
            .init(page: .meetingSettings, ja: "資料にないことは、一般的な知識で答える", en: "Use general knowledge when documents don’t have it",
                  keywords: ["会議", "質問", "meeting", "question"], isShown: state.answersInMeetings),
            .init(page: .meetingSettings, ja: "つまみの横に、最新の答えを出す", en: "Show the latest answer beside the edge tab",
                  keywords: ["会議", "質問", "小さな窓", "meeting", "question"], isShown: state.answersInMeetings),
            .init(page: .meetingSettings, ja: "議事録を書く AI", en: "AI for meeting minutes", keywords: ["会議", "モデル", "Claude", "ChatGPT", "meeting", "model"]),
            .init(page: .meetingSettings, ja: "会議の録音を残す", en: "Keep meeting recordings", keywords: ["議事録", "音声", "削除", "audio", "delete"]),
        ]
    }

    private static let privacy: [SettingEntry] = [
        .init(page: .privacy, ja: "履歴の保存期間", en: "Keep history", keywords: ["削除", "無期限", "retention"]),
        .init(page: .privacy, ja: "音声を保存する", en: "Save audio", keywords: ["録音", "recording"]),
        .init(page: .privacy, ja: "入力欄と画面の文章を読む", en: "Read the text field and window", keywords: ["画面の文脈", "人名", "context"]),
        .init(page: .privacy, ja: "ペンで描いた所の画像", en: "Images from the pen", keywords: ["画面収録", "スクリーンショット", "screen recording", "screenshot"]),
        .init(page: .privacy, ja: "データフォルダ", en: "Data folder", keywords: ["保存場所", "Finder"]),
        .init(page: .privacy, ja: "すべてのデータを削除", en: "Delete all data", keywords: ["リセット", "初期化", "reset"]),
    ]

    private static func style(_ state: SettingsScreenState) -> [SettingEntry] {
        let japanese = state.settings.writesJapanese
        func notation(_ ja: String, _ en: String, _ keywords: [String]) -> SettingEntry {
            .init(page: .style, ja: ja, en: en, scope: .notation, keywords: keywords, isShown: japanese)
        }
        return [
            .init(page: .style, ja: "パーソナライズ", en: "Personalization", keywords: ["学習", "文体", "learn"]),
            .init(page: .style, ja: "アプリごとのトーン", en: "Tone per app", keywords: ["敬語", "丁寧", "formal"]),
        ] + AppCategory.allCases.map {
            .init(page: .style, ja: $0.title, en: $0.title, scope: .tone, key: "tone.\($0.rawValue)",
                  keywords: ["トーン", "敬語", "丁寧", "tone", "formal"], isLiteral: false)
        } + [
            .init(page: .style, ja: "チャット", en: "Chat", keywords: ["句読点", "Slack", "LINE", "punctuation"]),
            .init(page: .style, ja: "句読点", en: "Punctuation", scope: .chat, keywords: ["Slack", "LINE", "句点", "period"]),
            .init(page: .style, ja: "メール", en: "Email", keywords: ["挨拶", "敬称", "返信", "reply"], isShown: japanese),
            .init(page: .style, ja: "返信先に合わせて、挨拶と敬称を直す", en: "Match greetings and honorifics to the email you reply to",
                  keywords: ["メール", "お世話になっております", "様"], isShown: japanese),
            .init(page: .style, ja: "定型文", en: "Snippets", keywords: ["署名", "テンプレート", "signature", "template"]),
            .init(page: .style, ja: "日本語の表記", en: "Japanese notation", keywords: ["句読点", "空白", "ひらがな", "punctuation"], isShown: japanese),
            notation("句読点", "Punctuation", ["、。", "，．", "句点"]),
            notation("英単語の前後の空白", "Spaces around English words", ["スペース", "半角"]),
            notation("補助動詞・形式名詞をひらがなで書く", "Write auxiliary verbs and formal nouns in hiragana", ["ください", "漢字", "kanji"]),
            notation("疑問文の文末を「？」にする", "End questions with ？", ["はてな", "疑問符", "question mark"]),
            .init(page: .style, ja: "アプリの種類", en: "App categories", keywords: ["分類", "category"]),
            .init(page: .style, ja: "Claude Code・Codex・T3 Code を見分ける", en: "Detect Claude Code, Codex and T3 Code",
                  keywords: ["ターミナル", "エージェント", "terminal", "agent"]),
            .init(page: .style, ja: "スラッシュコマンド", en: "Slash commands",
                  keywords: ["Claude Code", "Codex", "T3 Code", "ターミナル", "terminal"], isShown: state.settings.detectCodingAgents),
        ]
    }

    private static func dictionary(_ state: SettingsScreenState) -> [SettingEntry] {
        [
            .init(page: .dictionary, ja: "直した単語を自動で追加", en: "Add corrected words automatically", keywords: ["自動学習", "learn"]),
            .init(page: .dictionary, ja: "読みを足すと、正しい表記で入力されます", en: "Add how a word is heard to get the right spelling", keywords: ["置き換え", "聞き取られ方", "replace"]),
            .init(page: .dictionary, ja: "Claude Code から単語を追加", en: "Add words from Claude Code", keywords: ["スキル", "skill"], isShown: state.usesClaudeCode),
        ]
    }
}

/// ⌘K の窓から実行できる操作
enum CommandAction: String, CaseIterable {
    case meetingOnline, meetingInPerson, meetingStop, newWord, copyLast, themeLight, themeDark, themeSystem, setup, importWords, report, dataFolder, checkUpdates

    var id: String { "action:\(rawValue)" }

    var title: String {
        switch self {
        case .meetingOnline: return t("オンライン会議の記録を始める", "Record an online meeting")
        case .meetingInPerson: return t("対面の会議の記録を始める", "Record an in-person meeting")
        case .meetingStop: return t("会議の記録を止める", "Stop recording the meeting")
        case .newWord: return t("新しい単語を辞書に追加", "Add a word to the dictionary")
        case .copyLast: return t("最後の結果をコピー", "Copy last result")
        case .themeLight: return t("ライトテーマにする", "Use the light theme")
        case .themeDark: return t("ダークテーマにする", "Use the dark theme")
        case .themeSystem: return t("テーマをシステムに合わせる", "Match the system theme")
        case .setup: return t("セットアップを開く", "Open setup")
        case .importWords: return t("辞書に CSV を取り込む", "Import a CSV into the dictionary")
        case .report: return t("パーソナライズのレポートを見る", "View the personalization report")
        case .dataFolder: return t("データフォルダを Finder で開く", "Show the data folder in Finder")
        case .checkUpdates: return t("アップデートを確認", "Check for updates")
        }
    }

    var symbol: String {
        switch self {
        case .meetingOnline: return Meeting.Kind.online.symbol
        case .meetingInPerson: return Meeting.Kind.inPerson.symbol
        case .meetingStop: return "stop.circle"
        case .newWord: return "plus"
        case .copyLast: return "doc.on.doc"
        case .themeLight: return Appearance.light.symbol
        case .themeDark: return Appearance.dark.symbol
        case .themeSystem: return Appearance.system.symbol
        case .setup: return "checklist"
        case .importWords: return "square.and.arrow.down"
        case .report: return "person.text.rectangle"
        case .dataFolder: return "folder"
        case .checkUpdates: return "arrow.triangle.2.circlepath"
        }
    }

    var keywords: [String] {
        switch self {
        case .meetingOnline, .meetingInPerson, .meetingStop: return ["議事録", "録音", "ミーティング", "meeting", "minutes", "notes"]
        case .newWord: return ["単語", "用語", "登録", "word", "term"]
        case .copyLast: return ["直前", "クリップボード", "clipboard", "recent"]
        case .themeLight, .themeDark, .themeSystem: return ["外観", "見た目", "切り替え", "appearance", "mode"]
        case .setup: return ["許可", "権限", "マイク", "アクセシビリティ", "permission"]
        case .importWords: return ["単語", "一括", "bulk"]
        case .report: return ["文体", "学習", "style"]
        case .dataFolder: return ["保存場所"]
        case .checkUpdates: return ["更新", "バージョン", "version"]
        }
    }
}

/// 候補を集め、選ばれたものを実行する
@MainActor
enum CommandCatalog {
    /// 操作・画面・設定の候補。いま使えるものと、いま画面に出ている設定だけを並べる。数が少ないので、窓を開くたびに作り直す
    static func fixedItems(_ state: SettingsScreenState, lastOutput: String?) -> [CommandItem] {
        let settings = state.settings
        var items: [CommandItem] = []
        for action in CommandAction.allCases {
            switch action {
            case .checkUpdates where !state.updaterAvailable, .copyLast where lastOutput == nil: continue
            case .meetingOnline where state.meetingPhase != .idle, .meetingInPerson where state.meetingPhase != .idle,
                 .meetingStop where state.meetingPhase != .recording: continue
            case .themeLight where settings.appearance == .light, .themeDark where settings.appearance == .dark,
                 .themeSystem where settings.appearance == .system: continue
            default: break
            }
            items.append(CommandItem(id: action.id, kind: .action, title: action.title,
                                     subtitle: action == .copyLast ? lastOutput.map { String($0.prefix(80)) } : nil,
                                     symbol: action.symbol, keywords: action.keywords))
        }
        items += SidebarItem.allCases.map {
            CommandItem(id: "page:\($0.rawValue)", kind: .page, title: $0.title,
                        // 「会議」だけでは、「議事録」の画面と見分けが付かない
                        subtitle: $0 == .meetingSettings ? $0.section.title : nil, symbol: $0.symbol, keywords: $0.keywords)
        }
        items += SettingEntry.shown(state).map {
            CommandItem(id: $0.id, kind: .setting, title: $0.title,
                        subtitle: [$0.page.title, $0.scope?.title].compactMap { $0 }.joined(separator: " · "),
                        symbol: $0.page.symbol, keywords: $0.keywords)
        }
        return items
    }

    nonisolated static func dictionaryItems(_ dictionary: [DictionaryEntry]) -> [CommandItem] {
        dictionary.map {
            CommandItem(id: "word:\($0.id.uuidString)", kind: .dictionary, title: $0.term,
                        subtitle: $0.aliases.isEmpty ? nil : $0.aliases.joined(separator: "、"),
                        symbol: SidebarItem.dictionary.symbol, keywords: $0.aliases)
        }
    }

    nonisolated static func historyItems(_ history: [HistoryItem]) -> [CommandItem] {
        history.compactMap { item in
            let text = item.output.isEmpty ? item.rawTranscript : item.output
            guard !text.isEmpty else { return nil }
            return CommandItem(id: "history:\(item.id.uuidString)", kind: .history,
                               title: text.prefix(1000).split(whereSeparator: \.isNewline).joined(separator: " "),
                               subtitle: item.appName.isEmpty ? nil : item.appName, symbol: item.mode.symbol,
                               keywords: item.rawTranscript.isEmpty ? [] : [String(item.rawTranscript.prefix(1000))], date: item.date)
        }
    }

    /// 前の版で覚えた、「AI エンジン」と「プライバシー」にあった会議の行を、移した先の行にする
    static func updated(_ recent: [String]) -> [String] {
        let moved = SettingEntry.all(SettingsScreenState()).filter { $0.page == .meetingSettings }.flatMap { entry in
            [SidebarItem.engines, .privacy].map { page in
                var old = entry
                old.page = page
                return (old.id, entry.id)
            }
        }
        let current = Dictionary(uniqueKeysWithValues: moved)
        var seen: Set<String> = []
        return recent.map { current[$0] ?? $0 }.filter { seen.insert($0).inserted }
    }

    /// 最近使ったものに覚えるのは、操作・画面・設定だけ。履歴と辞書は中身なので覚えない
    static func isRemembered(_ item: CommandItem) -> Bool {
        [.action, .page, .setting].contains(item.kind)
    }

    enum Outcome: Equatable { case done, copied }

    static func perform(_ id: String) -> Outcome {
        let navigation = Navigation.shared
        if let action = CommandAction.allCases.first(where: { $0.id == id }) { return perform(action) }
        if let entry = SettingEntry.all(.current(SettingsStore.shared.settings)).first(where: { $0.id == id }) {
            navigation.go(entry.page, to: .setting(entry.anchor))
            return .done
        }
        let parts = id.split(separator: ":", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { return .done }
        switch parts[0] {
        case "page": if let page = SidebarItem(rawValue: parts[1]) { navigation.go(page) }
        case "word": if let id = UUID(uuidString: parts[1]) { navigation.go(.dictionary, to: .word(id)) }
        case "history": if let id = UUID(uuidString: parts[1]) { navigation.go(.history, to: .history(id)) }
        default: break
        }
        return .done
    }

    /// 議事録の画面を出してから始める。録音が始まると、画面がその会議を開く
    private static func startMeeting(_ kind: Meeting.Kind) {
        let meetings = MeetingController.shared
        Navigation.shared.go(.meetings)
        meetings.startError = nil
        meetings.start(kind)
        if let id = meetings.meetingID { Navigation.shared.open(meeting: id) }
    }

    private static func perform(_ action: CommandAction) -> Outcome {
        let navigation = Navigation.shared
        let store = SettingsStore.shared
        switch action {
        case .meetingOnline: startMeeting(.online)
        case .meetingInPerson: startMeeting(.inPerson)
        case .meetingStop:
            let id = MeetingController.shared.meetingID
            MeetingController.shared.stop()
            if let id { navigation.open(meeting: id) } else { navigation.go(.meetings) }
        case .newWord: navigation.go(.dictionary, to: .newWord)
        case .importWords: navigation.go(.dictionary, to: .importWords)
        case .report: navigation.go(.home, to: .report)
        case .themeLight: store.settings.appearance = .light
        case .themeDark: store.settings.appearance = .dark
        case .themeSystem: store.settings.appearance = .system
        case .setup: navigation.showOnboarding = true
        case .dataFolder: NSWorkspace.shared.open(Storage.root)
        case .checkUpdates: Updater.shared.checkForUpdates()
        case .copyLast:
            guard let text = HistoryStore.shared.lastOutput else { return .done }
            TextInserter.copyToClipboard(text)
            return .copied
        }
        return .done
    }
}
