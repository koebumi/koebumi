import Foundation

/// 既定のモデルを替えたときの、保存した設定の移行。
/// 設定にモデル名が残っていると、止まったモデルを使い続けてしまう。前の既定値と同じ名前なら消して、今の既定値に従わせる。
/// 自分で書き換えた名前と、接続先を変えているサービスの名前には触らない。
/// 接続先を変えていて名前が空なら、前の既定値で動いていたので、その名前を書き込んで同じモデルを使い続ける（新しいモデルがその接続先にあるとは限らない）。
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
        for (provider, old) in retiredSpeechModels {
            settings.sttModels[provider.rawValue] = migrated(settings.sttModels[provider.rawValue], from: old,
                                                             usesDefaultServer: settings.usesDefaultBaseURL(provider))
        }
        for (service, old) in retiredChatModels {
            settings.compatModels[service.rawValue] = migrated(settings.compatModels[service.rawValue], from: old,
                                                               usesDefaultServer: settings.usesDefaultBaseURL(service))
        }
        if let model = retiredClaudeModels[settings.claudeModel] { settings.claudeModel = model.rawValue }
    }

    /// 移した後のモデル名。nil なら今の既定値に従う
    private static func migrated(_ name: String?, from old: String, usesDefaultServer: Bool) -> String? {
        if usesDefaultServer { return name == old ? nil : name }
        return (name ?? "").isEmpty ? old : name
    }
}
