import Foundation

/// 質問に答えるときに使う、OpenAI のキー
enum CueKey {
    static let origin = AppSettings.origin(CueOpenAIClient.official.absoluteString)

    /// 議事録の AI が本物の OpenAI なら、議事録のキーを使う。違うか、入っていなければ、共通の OpenAI のキーを使う。
    /// どちらも、本物の OpenAI のために入れたキーだけを使う（別の接続先のために入れたキーを、OpenAI に送らない）。なければ nil。
    /// read には、キーの置き場所の名前からキーを読む関数を渡す（`SettingsStore.apiKey`）
    static func resolve(_ settings: AppSettings, read: (String) -> String) -> String? {
        if settings.minutesProvider == .openAICompatible, AppSettings.origin(settings.minutesBaseURL(settings.minutesService)) == origin {
            let key = settings.minutesAPIKey(settings.minutesService, read: read)
            if !key.isEmpty { return key }
        }
        let shared = CompatService.openai.keyAccount
        guard (settings.apiKeyOrigins[shared] ?? settings.sharedKeyOrigin(shared)) == origin else { return nil }
        let key = read(shared)
        return key.isEmpty ? nil : key
    }

    static var missing: String {
        t("OpenAI の API キーがありません。設定の「AI エンジン」で OpenAI のキーを入れてください", "No OpenAI API key. Add one in Settings > AI engines")
    }
}
