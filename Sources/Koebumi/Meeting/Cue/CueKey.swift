import Foundation

/// 質問に答えるときに使う、OpenAI のキー
enum CueKey {
    static let origin = AppSettings.origin(CueOpenAIClient.official.absoluteString)

    /// キーを入れるか直せる所。どれも、設定の「会議」にある
    enum Place: Equatable, Sendable {
        /// 「議事録を書く AI」のキーの欄
        case minutes
        /// 「会議中の質問への答え」の、「OpenAI の API キー」の行。整形・音声認識と共通のキー
        case shared
        /// 共通のキーは別の接続先のもの。ここで入れると、そのキーが別の接続先に送られるので、欄を出さずに「議事録を書く AI」で OpenAI を選んでもらう
        case choosesMinutes
    }

    /// 議事録の AI が本物の OpenAI なら、議事録のキーを使う。違うか、入っていなければ、共通の OpenAI のキーを使う。
    /// どちらも、本物の OpenAI のために入れたキーだけを使う（別の接続先のために入れたキーを、OpenAI に送らない）。なければ nil。
    /// read には、キーの置き場所の名前からキーを読む関数を渡す（`SettingsStore.apiKey`）
    static func resolve(_ settings: AppSettings, read: (String) -> String) -> String? {
        if usesMinutesKey(settings) {
            let key = settings.minutesAPIKey(settings.minutesService, read: read)
            if !key.isEmpty { return key }
        }
        guard isSharedKeyForOpenAI(settings) else { return nil }
        let key = read(shared)
        return key.isEmpty ? nil : key
    }

    /// キーを入れるか直す所。設定だけで決まり、キーは読まない。設定の行・案内の文・ボタンの行き先・⌘K の候補が、これに従う
    static func place(_ settings: AppSettings) -> Place {
        if usesMinutesKey(settings) { return .minutes }
        // 今あるキーが OpenAI のもので、次に入れるキーも OpenAI だけに送られるとき
        return isSharedKeyForOpenAI(settings) && settings.sharedKeyOrigin(shared) == origin ? .shared : .choosesMinutes
    }

    static let shared = CompatService.openai.keyAccount

    private static func isSharedKeyForOpenAI(_ settings: AppSettings) -> Bool { (settings.apiKeyOrigins[shared] ?? settings.sharedKeyOrigin(shared)) == origin }

    private static func usesMinutesKey(_ settings: AppSettings) -> Bool {
        settings.minutesProvider == .openAICompatible && AppSettings.origin(settings.minutesBaseURL(settings.minutesService)) == origin
    }

    static func missing(_ place: Place) -> String {
        switch place {
        case .minutes: t("OpenAI の API キーがありません。設定の「会議」で、議事録を書く AI のキーを入れてください", "No OpenAI API key. Add one for the minutes AI in Settings > Meeting settings")
        case .shared: t("OpenAI の API キーがありません。設定の「会議」の「OpenAI の API キー」に入れてください", "No OpenAI API key. Add one under “OpenAI API key” in Settings > Meeting settings")
        case .choosesMinutes: t("OpenAI の API キーがありません。共通のキーは別の接続先に使う設定なので、", "No OpenAI API key. The shared key is set up for another address. ") + choose
        }
    }

    static func rejected(_ place: Place) -> String {
        switch place {
        case .minutes: t("OpenAI の API キーが正しくありません。設定の「会議」で、議事録を書く AI のキーを入れ直してください", "OpenAI rejected the API key. Enter the minutes AI key again in Settings > Meeting settings")
        case .shared: t("OpenAI の API キーが正しくありません。設定の「会議」の「OpenAI の API キー」に入れ直してください", "OpenAI rejected the API key. Enter it again under “OpenAI API key” in Settings > Meeting settings")
        case .choosesMinutes: t("OpenAI の API キーが正しくありません。共通のキーは別の接続先に使う設定なので、", "OpenAI rejected the API key. The shared key is set up for another address. ") + choose
        }
    }

    /// 初めて OpenAI を選ぶと、整形のベース URL が写る。別の接続先のままでは使えないので、空（既定）に戻してもらう
    private static var choose: String {
        t("設定の「会議」の「議事録を書く AI」で OpenAI を選び、ベース URL を空にして、キーを入れてください",
          "In Settings > Meeting settings, choose OpenAI under “AI for meeting minutes”, leave the base URL empty and add a key")
    }
}
