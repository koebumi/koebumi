import Foundation
import FoundationModels

@Generable
struct AppleMinutesLine {
    var text: String
    @Guide(description: "Numbers of the utterances that say this", .maximumCount(4))
    var sources: [Int]
}

@Generable
struct AppleMinutesAction {
    var task: String
    @Guide(description: "Who took it on. Empty string if unknown")
    var owner: String
    @Guide(description: "Deadline as spoken. Empty string if not said")
    var due: String
    @Guide(description: "Numbers of the utterances that say this", .maximumCount(4))
    var sources: [Int]
}

@Generable
struct AppleMinutesTopic {
    var heading: String
    @Guide(.maximumCount(6))
    var points: [AppleMinutesLine]
}

@Generable
struct AppleMinutes {
    var title: String
    @Guide(.maximumCount(6))
    var topics: [AppleMinutesTopic]
    @Guide(description: "Only what was agreed. Empty if nothing was agreed", .maximumCount(8))
    var decisions: [AppleMinutesLine]
    @Guide(description: "Only tasks someone took on. Empty if none", .maximumCount(10))
    var actions: [AppleMinutesAction]
    @Guide(.maximumCount(6))
    var openQuestions: [AppleMinutesLine]
    @Guide(.maximumCount(5))
    var summary: [AppleMinutesLine]
}

/// Apple のオンデバイスモデル
struct AppleMinutesModel: MinutesModel {
    var name: String { t("Apple オンデバイス", "Apple on-device") }
    /// 文脈の 8,192 トークンに、指示と形の説明（約 1,600）と返事（2,400）も入る。日本語は 1 字で約 0.6 トークンなので、見積もりの 5,500 は約 3,500 トークンになる。
    /// 文脈が 4,096 の Mac では、その分だけ小さくする
    var partLimit: Int { max(1_000, 5_500 - max(0, 8_192 - SystemLanguageModel.default.contextSize) * 5 / 4) }
    var deadline: Duration { .seconds(300) }

    func reply(system: String, user: String, form: MinutesForm) async throws -> MinutesReply {
        let engine = AppleLLMEngine()
        let session = try engine.makeSession(instructions: system)
        let options = GenerationOptions(samplingMode: .greedy, maximumResponseTokens: 2_400)
        do {
            return try await engine.mapErrors {
                let response = try await session.respond(to: user, generating: AppleMinutes.self, options: options)
                return MinutesReply(text: response.rawContent.jsonString)
            }
        } catch let error as LanguageModelSession.GenerationError {
            // 長さの上限で切れると、決めた形に読み取れない
            if case .decodingFailure = error { return MinutesReply(text: "", isCut: true) }
            throw error
        }
    }
}
