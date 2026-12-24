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
        ("東大の先生に会います", "東京大学大学院情報理工学系研究科の先生に会います。"),
        ("AWSに移します", "Amazon Web Servicesに移します。"),
        ("I can't make it tomorrow", "Unfortunately, I will not be able to attend tomorrow."),
        ("予算は三百五十万円で、参加者は二十四人です", "予算は350万円で、参加者は24人です。"),
        ("明日は渋谷で、違う、新宿で十時に集合して、受付を済ませてください", "明日は新宿で10時に集合して、受付を済ませてください。"),
        ("やることは3つあって、1つ目は資料作成、2つ目はメールの返信、3つ目は会議の準備です。",
         "やることは次のとおりです。\n1. 資料作成\n2. メールの返信\n3. 会議の準備"),
        ("資料は明日までに送ります、田中さんに", "田中さんに、資料は明日までに送ります。"),
    ])
    func doesNotCountRealFixes(_ source: String, _ output: String) {
        #expect(OutputGuard.unspoken(source: source, output: output) <= OutputGuard.unspokenLimit)
        #expect(OutputGuard.unspokenWords(source: source, output: output) <= OutputGuard.unspokenWordLimit)
    }

    @Test(arguments: [
        ("山田さんが来週来るって言ってたので、会議室を取っておいてもらえる", "山田様が来週いらっしゃるとおっしゃっていたので、会議室を確保しておいていただけますでしょうか？"),
        ("ごめん、少し遅れる", "申し訳ございません、少々遅れます。"),
        ("資料見ました。明日持っていきます", "資料を拝見いたしました。明日お持ちいたします。"),
    ])
    func doesNotCountPoliteRewording(_ source: String, _ output: String) {
        #expect(OutputGuard.unspoken(source: source, output: output) <= OutputGuard.unspokenLimit)
        #expect(OutputGuard.unspokenWords(source: source, output: output) <= OutputGuard.unspokenWordLimit)
    }

    /// 消した字の多い敬語化の途中に混ざった文は、字数の差し引きでは見つからない
    @Test func rejectsUnspokenTextInsidePoliteRewording() {
        let source = "すみません、来週の打ち合わせなんですけど、ちょっと都合が悪くなっちゃったので、再来週にずらしてもらえると助かるんですけど"
        let polite = "恐れ入りますが、来週の打ち合わせにつきまして、都合が悪くなってしまいましたので、再来週にずらしていただけますと幸いです。"
        #expect(OutputGuard.accepts(source: source, output: polite, allowsRewording: true))
        let mixed = polite.replacingOccurrences(of: "いただけますと幸いです", with: "いただけますと、会場の予約と機材の手配は弊社にて承りますので、幸いです")
        #expect(!OutputGuard.accepts(source: source, output: mixed, allowsRewording: true))
    }

    /// 録音の上限（10 分）まで話しても、同じ判定になる
    @Test(arguments: [1_600, 2_000, 5_000])
    func rejectsUnspokenTextInLongDictation(_ length: Int) {
        var body = ""
        var i = 0
        while body.count < length {
            i += 1
            body += "\(i)番目の画面は、\(i * 7)行目の見出しを短くして、余白を\(i * 3)ポイントに広げてから確認します。"
        }
        let source = "えーと、" + body
        #expect(OutputGuard.accepts(source: source, output: body))
        let late = body.index(body.startIndex, offsetBy: body.count * 5 / 6)
        let end = body[late...].firstIndex(of: "。").map(body.index(after:))!
        let mixed = body[..<end] + "関係者の予定を早めに押さえて、必要な機材の手配も済ませておくことが、これからの進行ではとても重要になります。" + body[end...]
        #expect(OutputGuard.unspoken(source: source, output: String(mixed)) > 40)
        #expect(!OutputGuard.accepts(source: source, output: String(mixed)))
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

@Suite struct PolishSkipTests {
    private func canSkip(_ request: PolishRequest) -> Bool {
        var r = request
        r.transcript = Polisher.prepare(r.transcript, aliases: r.aliases)
        return PolishSkip.canSkip(r, cleaned: BasicCleaner.clean(r.transcript))
    }

    @Test(arguments: ["はい。", "了解。", "明日の朝に送ります。", "資料を確認してください。", "会議室はどこですか？", "3時から始めます。",
                      "テストを直しておいて。", "いい感じですね！", "明日は 9時に来て。"])
    func skipsShortFinishedSentences(_ text: String) {
        #expect(canSkip(request(text)))
    }

    @Test(arguments: [
        "来週の打ち合わせの資料を、今日中に送ってください。",  // 長い
        "了解", "今何時", "明日の朝に送ります",  // 句読点がない
        "えーと、明日送ります。", "あの、明日送ります。", "まあいいと思います。",  // フィラー
        "3時、いや4時です。", "大阪、違う、名古屋です。", "赤じゃなくて青です。", "3時に4時から始めます。",  // 言い直し
        "明日、明日送ります。", "わ、わたしが行きます。",  // 繰り返し
        "1つ目は予算です。", "まず電源を切って。", "資料です。改行。送ります。",  // 列挙と改行
        "ギットハブを開いて。", "スラックに送って。",  // 英語の名前かもしれないカタカナ
        "APIを直して。", "Ship it today.", "확인해 주세요.",  // 日本語だけではない
        "今何時。", "誰が来るの。", "これで合ってるか。",  // 句点で終わる疑問文
    ])
    func sendsAnythingDoubtfulToTheAI(_ text: String) {
        #expect(!canSkip(request(text)))
    }

    /// AI に渡せば直っていた文
    @Test(arguments: [
        "3時、いえ4時です。", "3時、いえ、4時です。", "3時、家4時です。", "3時、家、4時です。", "大阪、あ名古屋です。",
        "3時、ごめん、4時です。", "3時、すみません、4時です。", "赤、違くて、青です。", "赤じゃね、青です。", "赤なし、青です。", "3時4時です。",
        "ま、いいです。", "了解です明日送ります。", "はい明日送ります。", "送りましたはい。", "了解明日送る。",
    ])
    func sendsCorrectionsFillersAndMissingPunctuationToTheAI(_ text: String) {
        #expect(!canSkip(request(text)))
    }

    @Test(arguments: ["お疲れ様です。", "はい、送ります。", "明日送りますので、お願いします。", "いいですね。", "送りましたか？", "見てくださいね。", "問題ないですよね。"])
    func politeEndingsAreNotMissingPunctuation(_ text: String) {
        #expect(canSkip(request(text)))
    }

    @Test(arguments: [
        "親しい文は。の代わりに！で終える", "Friendly. Ends sentences with exclamation marks.", "formality 70/100, verbosity 40/100. Polite, adds emojis.",
        "丁寧で、語尾に「ね」を付ける", "Polite. Omits particles.", "句読点を省く",
        "Avoids polite expressions.", "Not formal.", "丁寧ではない文体", "敬語なし",
    ])
    func sendsToTheAIWhenTheStyleMayChangeTheText(_ style: String) {
        for text in ["了解です。", "明日送ります。", "資料を見ておいて。"] {
            var r = request(text)
            r.personalStyle = style
            #expect(!canSkip(r))
        }
    }

    @Test func skipsWhenTheStyleIsOnlyAboutPoliteness() {
        func skips(_ text: String, _ style: String) -> Bool {
            var r = request(text)
            r.personalStyle = style
            return canSkip(r)
        }
        for style in ["常に丁寧な敬語", "formality 80/100, verbosity 30/100. Polite, concise sentences.", "丁寧で簡潔な文体。です・ます調を使う。"] {
            #expect(skips("明日送ります。", style))
            // 丁寧にした出力は OutputGuard.keepsRegister が使わないので、AI に渡しても変わらない
            #expect(skips("資料を見ておいて。", style))
        }
        // 1 文でカタカナもなければ、箇条書きと英語の用語の話は当てはまらない
        let lists = "Polite. Uses bulleted lists and English technical terms."
        #expect(skips("明日送ります。", lists))
        #expect(!skips("テストを直します。", lists))
        #expect(!skips("了解です。明日送ります。", lists))
        // くだけた文体では、です・ますの文を変えることがある
        for style in ["Casual and brief.", "formality 20/100, verbosity 30/100. Short sentences.", "カジュアルで短い文"] {
            #expect(!skips("明日送ります。", style))
            #expect(skips("資料を見ておいて。", style))
        }
    }

    @Test func sendsWordsNearTheDictionaryToTheAI() {
        func skips(_ text: String, _ vocabulary: [String]) -> Bool { canSkip(request(text, vocabulary: vocabulary)) }
        #expect(!skips("ギットに上げて。", ["Git"]))
        #expect(!skips("ぎっとに上げて。", ["Git"]))
        #expect(!skips("スラグを直して。", ["Slug"]))
        #expect(!skips("ヤノに頼んで。", ["矢野"]))
        #expect(!skips("公演の資料です。", ["講演"]))
        #expect(skips("来て。", ["Git"]))
        #expect(skips("明日の朝に送ります。", ["Git", "Claude Code", "矢野", "講演", "負荷試験"]))
        #expect(skips("講演の資料です。", ["講演"]))
    }

    @Test func sendsNamesThatAreNotOnTheScreenToTheAI() {
        func skips(_ text: String, inPrompt: Bool = true) -> Bool {
            var r = request(text)
            r.surrounding = SurroundingText(screen: "矢野さん  10:42\n資料をお願いします。")
            r.surroundingInPrompt = inPrompt
            return canSkip(r)
        }
        #expect(!skips("ヤノさんに送ります。"))
        #expect(!skips("矢の さんに送ります。"))
        #expect(!skips("ヤノに送ります。"))
        #expect(!skips("佐藤さんに送ります。"))
        #expect(skips("矢野さんに送ります。"))
        #expect(skips("皆さんに送ります。"))
        #expect(skips("明日の朝に送ります。"))
    }

    @Test func dependsOnWhereAndHowItIsWritten() {
        let text = "明日の朝に送ります。"
        #expect(!canSkip(request(text, category: .email)))
        var r = request(text)
        r.allowsRewording = true
        #expect(!canSkip(r))
        r = request(text)
        r.mode = .translate
        r.targetLanguage = "en-US"
        #expect(!canSkip(r))
        r = request("公園の資料です。")
        #expect(canSkip(r))
        r.aliasHints = ["公園": "講演"]
        #expect(!canSkip(r))
        r.aliasHints = [:]
        r.corrections = [Correction(original: "公園", preferred: "講演")]
        #expect(!canSkip(r))
        // 漢字だけの文は、話す言語の先頭が日本語のときだけ飛ばす
        r = request("了解。")
        r.sourceLanguages = ["zh-CN", "ja-JP"]
        #expect(!canSkip(r))
    }

    @Test func insertsTheBasicCleanupWithoutCallingTheAI() async throws {
        let engine = CannedEngine("別の文です。")
        var r = request("明日は 9時に来て下さい。", category: .chat)
        r.notation = JapaneseNotation()
        r.chatPunctuation = .noFinalPeriod
        let out = try await Polisher.run(r, engine: engine)
        #expect(engine.calls == 0)
        #expect(out == Polisher.Output(text: "明日は9時に来てください", plain: "明日は9時に来てください"))
        let used = CannedEngine("明日は9時に来てください。")
        _ = try await Polisher.run(request("えーと、明日は 9時に来て下さい。"), engine: used)
        #expect(used.calls == 1)
    }
}
