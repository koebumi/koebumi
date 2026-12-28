import Foundation

/// 1 回の呼び出しで使ったトークン
struct CueUsage: Equatable, Sendable {
    /// キャッシュに当たらず、書き込みもしなかった入力
    var input = 0
    /// 30 分のキャッシュへの書き込みと、読み出し
    var cacheWrite = 0, cacheRead = 0
    var output = 0
    /// output のうち、考えるのに使った分
    var reasoning: Int?

    init(input: Int = 0, cacheWrite: Int = 0, cacheRead: Int = 0, output: Int = 0) {
        (self.input, self.cacheWrite, self.cacheRead, self.output) = (input, cacheWrite, cacheRead, output)
    }

    /// OpenAI の input_tokens は、キャッシュの分も含めた合計で届く
    init(openAI json: [String: Any]) {
        let details = json["input_tokens_details"] as? [String: Any]
        cacheRead = details?["cached_tokens"] as? Int ?? 0
        cacheWrite = details?["cache_write_tokens"] as? Int ?? 0
        input = max(0, (json["input_tokens"] as? Int ?? 0) - cacheRead - cacheWrite)
        output = json["output_tokens"] as? Int ?? 0
        reasoning = (json["output_tokens_details"] as? [String: Any])?["reasoning_tokens"] as? Int
    }

    var prompt: Int { input + cacheWrite + cacheRead }
}

/// GPT-6 Luna の費用（ドル）。単価は 2026-12-24 に https://developers.openai.com/api/docs/pricing で確かめた
enum CuePrice {
    /// 100 万トークンあたり、入力 $0.10・キャッシュの読み出し $0.01・出力 $0.50。キャッシュの書き込み（30 分）は入力の 1.25 倍。
    /// プロンプトが 27.2 万トークンを超えると、全体が高い単価になる
    static func dollars(_ usage: CueUsage) -> Double {
        let isLong = usage.prompt > 272_000
        let input = (Double(usage.input) + Double(usage.cacheWrite) * 1.25) * 0.1 + Double(usage.cacheRead) * 0.01
        return (input * (isLong ? 2 : 1) + Double(usage.output) * 0.5 * (isLong ? 1.5 : 1)) / 1_000_000
    }
}

/// API を呼んだ 1 回分の記録。会話や答えの文は持たない
struct CueCall: Equatable, Sendable {
    /// answer（答え）・warm（資料の温め）
    var role: String
    var usage = CueUsage()
    var dollars = 0.0
    /// 途中でやめたので、usage が最後まで届いていない。届いた分から見積もった
    var isEstimated = false
    var stopReason: String?
    /// 送り直した回数
    var retries = 0
    /// 送り直すまでに待った秒数。seconds に含まれる
    var waited = 0.0
    var seconds = 0.0
    /// 実際に答えたモデル。頼んだモデルと違うことがある
    var answeredModel: String?
    /// 応答に書かれた service_tier
    var serviceTier: String?
    /// 途中で切れたので、この後に送り直した試み
    var isResent = false
}

/// トークン数の目安。送る前に数える手段がないので、文字の種類から見積もる
enum TokenEstimate {
    /// 測定に使った資料と指示文（英数字と記号が約 2 万字、日本語が約 2.5 万字）が 27,415 トークンだった。それに合わせた値
    static func tokens(_ text: String) -> Int {
        var ascii = 0, others = 0
        for scalar in text.unicodeScalars { if scalar.isASCII { ascii += 1 } else { others += 1 } }
        return Int((Double(ascii) * 0.3 + Double(others) * 0.85).rounded(.up))
    }
}

/// 資料の量
enum MaterialsSize {
    /// 画面で見せる文字数（「約 4,000 字」）。上限はトークンで決めるので、数えた文字数をそのまま見せると、上限の数字と食い違う。
    /// トークン数の目安を日本語の文字数に直し、英数字は 3 文字ほどを 1 字とする（英語の画面では、英数字の文字数に直す）。
    /// 端数は切り捨てる。isOver は、上限を超えた量。上限と同じ数字に見えないよう、切り上げる
    static func characters(_ tokens: Int, isOver: Bool = false) -> String {
        func rounded(_ count: Double, _ step: Double) -> Int { Int((count / step + (isOver ? -1e-6 : 1e-6)).rounded(isOver ? .up : .down) * step) }
        let ja = Double(tokens) / 0.85, en = Double(tokens) / 0.3
        let man = rounded(ja, 1000)
        let japanese = ja < 10_000 ? "\(max(100, rounded(ja, 100)).formatted(.number.locale(Locale(identifier: "ja_JP")))) 字"
            : "\(man % 10_000 == 0 ? "\(man / 10_000)" : String(format: "%.1f", Double(man) / 10_000)) 万字"
        return t("約 \(japanese)", "about \(max(100, rounded(en, en < 10_000 ? 100 : 1000)).formatted(.number.locale(Locale(identifier: "en_US")))) characters")
    }

    /// OpenAI の上限を超えたときの案内に使う、トークンの数
    static func readable(_ count: Int) -> String {
        if count < 10_000 {
            let rounded = max(100, (count + 50) / 100 * 100)
            return t("\(rounded) トークン", "\(rounded) tokens")
        }
        return t(String(format: "%.1f 万トークン", Double(count) / 10_000), "\(Int((Double(count) / 1000).rounded()))k tokens")
    }
}

/// 会議 1 時間の費用の目安（ドル）
struct CueEstimate: Equatable, Sendable {
    /// 1 時間の、相手の発言の数とみなす値（測定の費用の計算と同じ）
    static let utterances = 300

    var hour: Double

    init(tokens materials: Int, instructions: CueInstructions = .materialsOnly) {
        let prompt = materials + TokenEstimate.tokens(instructions.rules)
        // 会話つきの発言は約 600 トークン、答えは考える分も含めて平均 80 トークンほどだった（測定）
        var each = CueUsage(input: 600, output: 80), start = 0.0
        if materials > 0 {
            each.cacheRead = prompt
            // 始めるときに 1 回、資料をキャッシュに入れる
            start = CuePrice.dollars(CueUsage(input: 20, cacheWrite: prompt, output: 10))
        } else {
            // 資料がなければ、キャッシュに入れない
            each.input += prompt
        }
        hour = start + Double(Self.utterances) * CuePrice.dollars(each)
    }

    var label: String { t("1 時間で\(Self.readable(hour))", "\(Self.readable(hour)) per hour") }

    static func readable(_ dollars: Double) -> String {
        let amount = String(format: "$%.2f", max(0.01, dollars))
        return t("約 \(amount)", "about \(amount)")
    }
}
