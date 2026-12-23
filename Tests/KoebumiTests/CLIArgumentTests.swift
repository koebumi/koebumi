import Testing
@testable import Koebumi

/// コマンドの引数の確認
@MainActor struct CLIArgumentTests {
    @Test func unknownSpeechNamesAreReported() throws {
        // 「kanaria」は、正しくは「kanaria-v1.0」。黙って別のモデルで動かない
        let model = try #require(CLI.speechArgumentProblem(["--stt", "local", "--stt-model", "kanaria"]))
        #expect(model.contains("kanaria-v1.0"))
        let engine = try #require(CLI.speechArgumentProblem(["--stt", "locale"]))
        #expect(engine.contains("local"))
    }

    @Test func knownNamesPass() {
        for model in LocalSpeechModel.allCases {
            #expect(CLI.speechArgumentProblem(["--stt", "local", "--stt-model", model.rawValue]) == nil)
        }
        // クラウドのモデルの名前は、サービスの側で増えるので確かめない
        #expect(CLI.speechArgumentProblem(["--stt", "openai", "--stt-model", "some-new-model"]) == nil)
        // 空なら、指定しなかったのと同じ
        #expect(CLI.speechArgumentProblem(["--stt", "local", "--stt-model", ""]) == nil)
        #expect(CLI.speechArgumentProblem([]) == nil)
    }

    @Test func aModelNameForAppleIsReported() {
        #expect(CLI.speechArgumentProblem(["--stt", "apple", "--stt-model", "haas-ja-v1.5"]) != nil)
    }
}
