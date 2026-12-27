import Foundation

/// 質問に答えるときに使う、OpenAI のキー
enum CueKey {
    static let origin = AppSettings.origin(CueOpenAIClient.official.absoluteString)

    /// キーを入れるか直せる、設定のページ
    enum Place: Equatable, Sendable {
        /// 「会議」の、議事録を書く AI のキー
        case minutes
        /// 「AI エンジン」の、共通のキー
        case shared
    }

    /// 議事録の AI が本物の OpenAI なら、議事録のキーを使う。違うか、入っていなければ、共通の OpenAI のキーを使う。
    /// どちらも、本物の OpenAI のために入れたキーだけを使う（別の接続先のために入れたキーを、OpenAI に送らない）。なければ nil。
    /// read には、キーの置き場所の名前からキーを読む関数を渡す（`SettingsStore.apiKey`）
    static func resolve(_ settings: AppSettings, read: (String) -> String) -> String? { find(settings, read: read)?.key }

    /// 使っているキーを直す所。キーがなければ、入れれば使えるようになる所
    static func place(_ settings: AppSettings, read: (String) -> String) -> Place {
        // 直す所が 1 つに決まるなら、キーを読まない
        guard usesMinutesKey(settings) else { return .shared }
        return find(settings, read: read)?.place ?? .minutes
    }

    private static func usesMinutesKey(_ settings: AppSettings) -> Bool {
        settings.minutesProvider == .openAICompatible && AppSettings.origin(settings.minutesBaseURL(settings.minutesService)) == origin
    }

    private static func find(_ settings: AppSettings, read: (String) -> String) -> (key: String, place: Place)? {
        if usesMinutesKey(settings) {
            let key = settings.minutesAPIKey(settings.minutesService, read: read)
            if !key.isEmpty { return (key, .minutes) }
        }
        let shared = CompatService.openai.keyAccount
        guard (settings.apiKeyOrigins[shared] ?? settings.sharedKeyOrigin(shared)) == origin else { return nil }
        let key = read(shared)
        return key.isEmpty ? nil : (key, .shared)
    }

    static func missing(_ place: Place) -> String {
        switch place {
        case .minutes: t("OpenAI の API キーがありません。設定の「会議」で、議事録を書く AI のキーを入れてください", "No OpenAI API key. Add one for the minutes AI in Settings > Meeting settings")
        case .shared: t("OpenAI の API キーがありません。設定の「AI エンジン」で OpenAI のキーを入れてください", "No OpenAI API key. Add one in Settings > AI engines")
        }
    }

    static func rejected(_ place: Place) -> String {
        switch place {
        case .minutes: t("OpenAI の API キーが正しくありません。設定の「会議」で、議事録を書く AI のキーを入れ直してください", "OpenAI rejected the API key. Enter the minutes AI key again in Settings > Meeting settings")
        case .shared: t("OpenAI の API キーが正しくありません。設定の「AI エンジン」で入れ直してください", "OpenAI rejected the API key. Enter it again in Settings > AI engines")
        }
    }
}
