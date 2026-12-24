import SwiftUI

/// 議事録を書く AI を選ぶ部品。会議の画面と、設定の「AI エンジン」に置く。
/// 仮のもの: 選ぶところだけがある（モデルやキーの欄は、議事録作りの担当が置き換える）
struct MinutesEngineSettings: View {
    @EnvironmentObject var settingsStore: SettingsStore

    var body: some View {
        SettingsGroup {
            SettingRow(title: t("エンジン", "Engine"), subtitle: t("普段の整形に使う AI とは別に選びます", "Separate from the AI used for everyday cleanup")) {
                PopupPicker(selection: $settingsStore.settings.minutesProvider,
                            options: [.claude, .claudeCode, .codex, .openAICompatible, LLMProvider.none],
                            title: Self.title)
            }
        }
    }

    private static func title(_ provider: LLMProvider?) -> String {
        switch provider {
        case nil: return t("選んでください", "Choose…")
        case .some(.none): return t("議事録を作らない（書き起こしだけ）", "No notes (transcript only)")
        // 長い名前では、狭い画面で見出しの場所がなくなる
        case .openAICompatible: return t("OpenAI 互換", "OpenAI-compatible")
        case .some(let provider): return provider.title
        }
    }
}
