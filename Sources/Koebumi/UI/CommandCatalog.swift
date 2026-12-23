import AppKit
import SwiftUI

/// ⌘K の窓から開ける設定の行。ja・en は画面の見出しと同じ文字にする（その文字で行を探して色を付ける）。
/// 見出しを変えてここを直し忘れると CommandCatalogTests が落ちる
struct SettingEntry {
    var page: SidebarItem
    var ja: String
    var en: String
    var keywords: [String] = []

    var title: String { t(ja, en) }
    var id: String { "setting:\(page.rawValue):\(en)" }

    static let all: [SettingEntry] = [
        // 一般
        .init(page: .general, ja: "テーマ", en: "Theme", keywords: ["外観", "ダークモード", "ライト", "dark mode", "light", "appearance"]),
        .init(page: .general, ja: "サイドバー", en: "Sidebar", keywords: ["透明", "背景", "transparent"]),
        .init(page: .general, ja: "音声バー", en: "Voice bar", keywords: ["色", "color"]),
        .init(page: .general, ja: "話している内容を音声バーの上に出す", en: "Show live transcript above the voice bar", keywords: ["リアルタイム", "字幕", "live"]),
        .init(page: .general, ja: "表示言語", en: "Interface language", keywords: ["日本語", "英語", "English", "Japanese"]),
        .init(page: .general, ja: "ログイン時に起動", en: "Launch at login", keywords: ["自動起動", "startup"]),
        .init(page: .general, ja: "Dock にアイコンを表示", en: "Show app in Dock", keywords: ["メニューバー", "menu bar"]),
        .init(page: .general, ja: "入力した結果をクリップボードにも残す", en: "Keep results in the clipboard", keywords: ["コピー", "copy"]),
        .init(page: .general, ja: "自動でアップデートを確認", en: "Check for updates automatically", keywords: ["更新", "バージョン", "version"]),
        // ショートカット
        .init(page: .shortcuts, ja: "最後の結果を貼り付け", en: "Paste last result", keywords: ["ペースト", "ショートカット"]),
        .init(page: .shortcuts, ja: "AI の整形を元に戻す", en: "Revert AI cleanup", keywords: ["取り消し", "undo", "ショートカット"]),
        .init(page: .shortcuts, ja: "Fn（🌐）キー", en: "Fn (🌐) key", keywords: ["地球儀", "キーボード", "globe", "keyboard"]),
        .init(page: .shortcuts, ja: "ハンズフリーとプッシュトゥトーク", en: "Hands-free and push-to-talk", keywords: ["長押し", "hold"]),
        // オーディオ
        .init(page: .audio, ja: "マイク", en: "Microphone", keywords: ["入力デバイス", "input"]),
        .init(page: .audio, ja: "マイクのテスト", en: "Test microphone", keywords: ["音量", "レベル", "level"]),
        .init(page: .audio, ja: "インタラクションサウンド", en: "Interaction sounds", keywords: ["効果音", "音", "sound"]),
        .init(page: .audio, ja: "音声入力中は他の音声をミュート", en: "Mute other audio while dictating", keywords: ["消音", "音楽", "music"]),
        // 言語
        .init(page: .language, ja: "話す言語", en: "Languages you speak", keywords: ["音声認識", "speech"]),
        .init(page: .language, ja: "翻訳先", en: "Translation targets", keywords: ["translate"]),
        // AI エンジン
        .init(page: .engines, ja: "音声認識", en: "Speech recognition", keywords: ["モデル", "Whisper", "Qwen", "Haas", "ダウンロード", "model", "STT"]),
        .init(page: .engines, ja: "文章の整形・翻訳・Ask anything", en: "Cleanup, translation & Ask anything",
              keywords: ["モデル", "API キー", "Claude", "ChatGPT", "OpenAI", "Gemini", "Groq", "Ollama", "Codex", "API key", "model"]),
        .init(page: .engines, ja: "接続をテスト", en: "Test connection", keywords: ["確認", "check"]),
        // プライバシー
        .init(page: .privacy, ja: "履歴の保存期間", en: "Keep history", keywords: ["削除", "無期限", "retention"]),
        .init(page: .privacy, ja: "音声を保存する", en: "Save audio", keywords: ["録音", "recording"]),
        .init(page: .privacy, ja: "入力欄と画面の文章を読む", en: "Read the text field and window", keywords: ["画面の文脈", "人名", "context"]),
        .init(page: .privacy, ja: "データフォルダ", en: "Data folder", keywords: ["保存場所", "Finder"]),
        .init(page: .privacy, ja: "すべてのデータを削除", en: "Delete all data", keywords: ["リセット", "初期化", "reset"]),
        // スタイル
        .init(page: .style, ja: "パーソナライズ", en: "Personalization", keywords: ["学習", "文体", "learn"]),
        .init(page: .style, ja: "アプリごとのトーン", en: "Tone per app", keywords: ["敬語", "丁寧", "formal"]),
        .init(page: .style, ja: "日本語の表記", en: "Japanese notation", keywords: ["句読点", "空白", "ひらがな", "punctuation"]),
        .init(page: .style, ja: "チャット", en: "Chat", keywords: ["句読点", "Slack", "LINE", "punctuation"]),
        .init(page: .style, ja: "メール", en: "Email", keywords: ["挨拶", "敬称", "返信", "reply"]),
        .init(page: .style, ja: "定型文", en: "Snippets", keywords: ["署名", "テンプレート", "signature", "template"]),
        .init(page: .style, ja: "アプリの種類", en: "App categories", keywords: ["分類", "Claude Code", "category"]),
        // 辞書
        .init(page: .dictionary, ja: "直した単語を自動で追加", en: "Add corrected words automatically", keywords: ["自動学習", "learn"]),
    ]
}

/// ⌘K の窓から実行できる操作
enum CommandAction: String, CaseIterable {
    case newWord, copyLast, themeLight, themeDark, themeSystem, setup, importWords, report, dataFolder, checkUpdates

    var id: String { "action:\(rawValue)" }

    var title: String {
        switch self {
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
    /// 履歴のほかの候補。数が少ないので、窓を開くたびに作り直す
    static func fixedItems(settings: AppSettings, dictionary: [DictionaryEntry], lastOutput: String?, updaterAvailable: Bool) -> [CommandItem] {
        var items: [CommandItem] = []
        for action in CommandAction.allCases {
            switch action {
            case .checkUpdates where !updaterAvailable, .copyLast where lastOutput == nil: continue
            case .themeLight where settings.appearance == .light, .themeDark where settings.appearance == .dark,
                 .themeSystem where settings.appearance == .system: continue
            default: break
            }
            items.append(CommandItem(id: action.id, kind: .action, title: action.title,
                                     subtitle: action == .copyLast ? lastOutput.map { String($0.prefix(80)) } : nil,
                                     symbol: action.symbol, keywords: action.keywords))
        }
        items += SidebarItem.allCases.map {
            CommandItem(id: "page:\($0.rawValue)", kind: .page, title: $0.title, symbol: $0.symbol, keywords: $0.keywords)
        }
        items += SettingEntry.all.filter { updaterAvailable || $0.en != "Check for updates automatically" }.map {
            CommandItem(id: $0.id, kind: .setting, title: $0.title, subtitle: $0.page.title, symbol: $0.page.symbol, keywords: $0.keywords)
        }
        items += dictionary.map {
            CommandItem(id: "word:\($0.id.uuidString)", kind: .dictionary, title: $0.term,
                        subtitle: $0.aliases.isEmpty ? nil : $0.aliases.joined(separator: "、"),
                        symbol: SidebarItem.dictionary.symbol, keywords: $0.aliases)
        }
        return items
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

    /// 最近使ったものに覚えるのは、操作・画面・設定だけ。履歴と辞書は中身なので覚えない
    static func isRemembered(_ item: CommandItem) -> Bool {
        [.action, .page, .setting].contains(item.kind)
    }

    enum Outcome: Equatable { case done, copied }

    static func perform(_ id: String) -> Outcome {
        let navigation = Navigation.shared
        if let action = CommandAction.allCases.first(where: { $0.id == id }) { return perform(action) }
        if let entry = SettingEntry.all.first(where: { $0.id == id }) {
            navigation.go(entry.page, to: .setting(entry.title))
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

    private static func perform(_ action: CommandAction) -> Outcome {
        let navigation = Navigation.shared
        let store = SettingsStore.shared
        switch action {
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
