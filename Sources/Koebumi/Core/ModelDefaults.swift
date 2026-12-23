import Foundation

/// 既定のモデルを替えたときの、保存した設定の移行。
/// 設定にモデル名が残っていると、止まったモデルを使い続けてしまう。前の既定値と同じ名前なら消して、今の既定値に従わせる。
/// 自分で書き換えた名前と、接続先を変えているサービスの名前には触らない。
enum ModelDefaults {
    /// 既定値を替えるたびに 1 つ増やす。移した後に前のモデルを自分で選び直した人を、もう一度移さないために使う
    static let generation = 1

    static let retiredSpeechModels: [STTProvider: String] = [.openai: "gpt-4o-transcribe"]
    static let retiredChatModels: [CompatService: String] = [
        .openai: "gpt-5-mini",
        .openrouter: "openai/gpt-5-mini",
        .gemini: "gemini-2.5-flash",
    ]
    /// 設定画面で選べた前の世代の Claude と、同じ階級の今のモデル
    static let retiredClaudeModels: [String: ClaudeModel] = [
        "claude-opus-5-5": .opus,
        "claude-sonnet-5-5": .sonnet,
    ]

    static func migrate(_ settings: inout AppSettings) {
        guard settings.modelDefaultsGeneration < generation else { return }
        settings.modelDefaultsGeneration = generation
        for (provider, old) in retiredSpeechModels
        where settings.sttModels[provider.rawValue] == old && settings.sttBaseURL(provider) == provider.defaultBaseURL {
            settings.sttModels[provider.rawValue] = nil
        }
        for (service, old) in retiredChatModels
        where settings.compatModels[service.rawValue] == old && settings.compatBaseURL(service) == service.defaultBaseURL {
            settings.compatModels[service.rawValue] = nil
        }
        if let model = retiredClaudeModels[settings.claudeModel] { settings.claudeModel = model.rawValue }
    }
}
