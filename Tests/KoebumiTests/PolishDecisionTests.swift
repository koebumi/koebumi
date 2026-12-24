import Foundation
import Testing
@testable import Koebumi

/// 決めた文を順に返すエンジン。何回呼ばれたかを数える
private final class CannedEngine: LLMEngine, @unchecked Sendable {
    let name = "test"
    let supportsWebSearch = false
    let destination = AskDestination(service: "test")
    private let outputs: [String]
    private let count = Locked(0)
    var calls: Int { count.withLock { $0 } }

    init(_ outputs: String...) { self.outputs = outputs }

    func polish(_ request: PolishRequest) async throws -> String {
        let i = count.withLock { n in defer { n += 1 }; return n }
        return outputs[min(i, outputs.count - 1)]
    }
    func ask(_ request: AskRequest, onAnswer: AskProgress?) async throws -> AskOutcome { throw LLMError.badResponse }
    func analyzeStyle(samples: [StyleSample], current: StyleProfile) async throws -> StyleAnalysis { throw LLMError.badResponse }
}

private func request(_ transcript: String, category: AppCategory = .other, vocabulary: [String] = []) -> PolishRequest {
    PolishRequest(transcript: transcript, mode: .dictate, sourceLanguages: ["ja-JP"], targetLanguage: nil, appName: "Notes",
                  category: category, styleDescription: "", personalStyle: nil, vocabulary: vocabulary, corrections: [])
}

@Suite struct UnspokenTextTests {
    static let vocabulary = ["Kubernetes", "Terraform", "Grafana", "負荷試験", "障害対応", "定例会議"]
    static let spoken = "来週の発表に向けて、画面の設計を見直してから、試作品を触ってもらって、感想を集めるところまで進めておきたいと思っています。"
    /// 小さいモデルが、渡した辞書の語の一覧を文の後ろに書き写した
    static let echoed = spoken + "Kubernetes, Terraform, Grafana，負荷試験，障害対応，定例会議。"
    static let continued = spoken + "そのためには関係者の予定を早めに押さえ、必要な機材の手配も済ませておくことが重要になります。"

    @Test func rejectsTextThatWasNotSpoken() {
        #expect(!OutputGuard.accepts(source: Self.spoken, output: Self.echoed, vocabulary: Self.vocabulary))
        #expect(!OutputGuard.accepts(source: Self.spoken, output: Self.continued))
    }

    @Test func rejectsUnspokenTextInTheMiddle() {
        let output = Self.spoken.replacingOccurrences(of: "試作品を", with: "関係者の予定を早めに押さえて機材の手配も済ませ、試作品を")
        #expect(!OutputGuard.accepts(source: Self.spoken, output: output))
    }

    @Test(arguments: [
        ("クロードコードを開いて", "Claude Codeを開いて。"),
        ("スイフトユーアイとエックスコードで画面を作ります", "SwiftUIとXcodeで画面を作ります。"),
        ("ブイエスコードを入れ直して", "Visual Studio Codeを入れ直して。"),
        ("予算は三百五十万円で、参加者は二十四人です", "予算は350万円で、参加者は24人です。"),
        ("明日は渋谷で、違う、新宿で十時に集合して、受付を済ませてください", "明日は新宿で10時に集合して、受付を済ませてください。"),
        ("やることは3つあって、1つ目は資料作成、2つ目はメールの返信、3つ目は会議の準備です。",
         "やることは次のとおりです。\n1. 資料作成\n2. メールの返信\n3. 会議の準備"),
        ("資料は明日までに送ります、田中さんに", "田中さんに、資料は明日までに送ります。"),
    ])
    func doesNotCountRealFixes(_ source: String, _ output: String) {
        #expect(OutputGuard.unspoken(source: source, output: output) <= OutputGuard.unspokenLimit)
    }

    @Test(arguments: [
        ("山田さんが来週来るって言ってたので、会議室を取っておいてもらえる", "山田様が来週いらっしゃるとおっしゃっていたので、会議室を確保しておいていただけますでしょうか？"),
        ("ごめん、少し遅れる", "申し訳ございません、少々遅れます。"),
        ("資料見ました。明日持っていきます", "資料を拝見いたしました。明日お持ちいたします。"),
    ])
    func doesNotCountPoliteRewording(_ source: String, _ output: String) {
        #expect(OutputGuard.unspoken(source: source, output: output) <= OutputGuard.unspokenLimit)
    }

    @Test func retriesOnceThenUsesTheBasicCleanup() async throws {
        let engine = CannedEngine(Self.echoed)
        let out = try await Polisher.run(request(Self.spoken, vocabulary: Self.vocabulary), engine: engine)
        #expect(engine.calls == 2)
        #expect(out == Polisher.Output(text: Self.spoken, plain: Self.spoken))
        let recovering = CannedEngine(Self.echoed, Self.spoken)
        #expect(try await Polisher.run(request(Self.spoken, vocabulary: Self.vocabulary), engine: recovering).text == Self.spoken)
    }
}
