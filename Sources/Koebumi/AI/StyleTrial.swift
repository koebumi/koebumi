import CryptoKit
import Foundation

/// 学習した文体を渡すと AI が短い文を変えるかを、見本の文を実際に整形させて確かめる。
/// 変えない文体なら、直す所のない短い文は AI を待たずに入力してよい（PolishSkip）
struct StyleTrial: Equatable {
    /// 話しかける相手。エージェントには「AI チャット」と違う指示を渡すので、分けて試す
    struct Place: Hashable {
        var category: AppCategory
        /// エージェントの名前（CodingAgent.label）。エージェントでなければ nil
        var agent: String?

        init(category: AppCategory, appName: String) {
            self.category = category
            agent = category == .ai && CodingAgent.isLabel(appName) ? appName : nil
        }
    }

    var style: String
    var place: Place
    var languages: [String]
    /// 試す AI（AppSettings.styleTrialEngine）
    var engine: String

    /// 自作の短文。文体で変わりやすい形をひととおり入れ、変わりやすいものから並べる（1 文でも変わったら、残りは試さない）。
    /// 文体のせいで変わったかを見るので、Apple のオンデバイスモデルが文体を渡さなくても変える文（「会議は3時に終わった。」など）は入れない
    static let samples = [
        "今日は早めに帰るね。",  // 親しい相手に話すとき
        "すごくいいと思う！",  // 感嘆符
        "田中さん、少し待ってください。",  // 呼びかけ
        "楽しみです。",  // 気持ち
        "いいですね。",  // 相づち
        "資料を見ておいて。",  // くだけた依頼
        "確認をお願いします。",  // 丁寧な依頼
        "わかった。",  // 常体
        "ありがとうございます。",  // お礼
        "今どこにいますか？",  // 質問
        "了解です。",
        "明日の朝に送ります。",
    ]

    /// 本番の整形と同じ指示で、辞書と画面の語だけを除いたもの
    func request(_ sample: String) -> PolishRequest {
        PolishRequest(transcript: sample, mode: .dictate, sourceLanguages: languages, targetLanguage: nil,
                      appName: place.agent ?? place.category.sampleAppName, category: place.category,
                      styleDescription: place.category.defaultStyleDescription, personalStyle: style, vocabulary: [], corrections: [],
                      codingAgent: place.agent != nil)
    }

    /// 結果を記録するときの名前。文体と AI のほか、整形の指示か見本が変わったときも、試し直すように別の名前になる
    var key: String {
        let parts = [engine, Prompts.polishSystem] + Self.samples.map { Prompts.polishUser(request($0)) }
        return SHA256.hash(data: Data(parts.joined(separator: "\0").utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// AI を待っても、入力される文が決まった処理だけの文と同じか。
    /// 本番と同じ Polisher.run で比べるので、OutputGuard が捨てて決まった処理だけの文になったときは、変わらないと数える。
    /// 失敗したときも同じ文になるが、整形した結果ではないので、警告で見分けてエラーにする
    func keeps(_ sample: String, engine: LLMEngine) async throws -> Bool {
        let out = try await Polisher.run(request(sample), engine: engine)
        if let warning = out.warning { throw LLMError.unavailable(warning) }
        return out.text == out.plain
    }
}

private extension AppCategory {
    /// 見本を試すときの、入力先のアプリの名前
    var sampleAppName: String {
        switch self {
        case .email: "Mail"
        case .chat: "Slack"
        case .document, .other: "Notes"
        case .code: "Xcode"
        case .ai: "ChatGPT"
        }
    }
}

/// 結果の記録がない文体を、待機中に裏で 1 つずつ試して記録する。
/// オンデバイスのモデルは一度に 1 件しか処理しないので、録音・整形・学習が始まったら止め、待機中に戻ったら続きの見本から試す。
/// 取り消しても、整形中の 1 文（約 1.2 秒）が終わるまで次の整形は始まらない。2 秒話せば待たされず、0.6 秒だけ話したときは 0.6 秒遅れた（2026-12-24）
@MainActor
final class StyleTrialRunner {
    private let personalization: PersonalizationStore
    /// 続けて話すときや設定を入力している途中に始めないよう、待機中になってからこれだけ待つ
    private let delay: Duration
    /// 1 文にかける時間の上限。過ぎたら失敗とみなす
    private let timeout: Duration
    private var task: Task<Void, Never>?
    /// 途中で止めた文体の、変わらなかった見本の数
    private var passed: [String: Int] = [:]

    init(personalization: PersonalizationStore, delay: Duration = .seconds(5), timeout: Duration = .seconds(30)) {
        self.personalization = personalization
        self.delay = delay
        self.timeout = timeout
    }

    func cancel() {
        task?.cancel()
        task = nil
    }

    /// 今試しているものを止めて、記録がないものを待機中に試す。engine は、試すものがあるときだけ作る
    func start(_ trials: [StyleTrial], engine: @autoclosure () -> LLMEngine?) {
        cancel()
        let keyed = trials.map { ($0, $0.key) }.filter { personalization.styleKeepsShortText($0.1) == nil }
        guard !keyed.isEmpty, let engine = engine() else { return }
        task = Task {
            try? await Task.sleep(for: delay)
            for (trial, key) in keyed {
                guard let keeps = await run(trial, key: key, engine: engine) else { return }
                personalization.recordStyle(key, keepsShortText: keeps)
                passed[key] = nil
            }
        }
    }

    /// 止められたら nil。失敗したときも、同じ失敗を繰り返さないよう、文を変える文体とみなして記録する
    private func run(_ trial: StyleTrial, key: String, engine: LLMEngine) async -> Bool? {
        for sample in StyleTrial.samples.dropFirst(passed[key] ?? 0) {
            guard !Task.isCancelled else { return nil }
            let keeps = try? await PersonalizationStore.withTimeout(timeout) { try await trial.keeps(sample, engine: engine) }
            guard !Task.isCancelled else { return nil }
            guard keeps == true else {
                NSLog("Koebumi: the learned style changes short text (\(trial.place.agent ?? trial.place.category.rawValue))")
                return false
            }
            passed[key, default: 0] += 1
        }
        return true
    }
}
