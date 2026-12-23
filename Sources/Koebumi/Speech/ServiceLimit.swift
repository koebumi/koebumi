import Foundation

/// クラウドのサービスの回数制限（429）や混雑（503・529）を受けたときに、待ってからやり直すかを決める。ファイルの書き起こしで使う
enum ServiceLimit {
    /// 続けてやり直す回数と、待つ長さの上限（秒）。サービスが長さを伝えてこないときは longestGuess、伝えてきたときは longestWait まで待つ
    static let maxRetries = 5
    static let longestGuess: TimeInterval = 60
    static let longestWait: TimeInterval = 300

    /// やり直す前に待つ秒数。やり直しても通らないエラーなら nil。retries は、同じ区間を続けてやり直した回数
    static func wait(_ error: Error, retries: Int) -> TimeInterval? {
        guard case TranscriptionError.http(let status, let body, let retryAfter) = error, [429, 503, 529].contains(status),
              retries < maxRetries, !isOutOfCredit(body) else { return nil }
        guard let retryAfter else { return min(longestGuess, 5 * pow(2, Double(retries))) }
        // 長すぎるとき（1 日の上限に達したときなど）は、待たずに理由を伝える
        guard retryAfter <= longestWait else { return nil }
        // 0 秒と伝えてきても、続けて断られたら間を空ける
        return max(retryAfter, retries == 0 ? 0 : pow(2, Double(retries)))
    }

    /// 残高がないか、利用枠を使い切ったことを表す印。文面には支払いの案内が入ることがあるので、印だけを見る
    private static let creditCodes: Set<String> = ["insufficient_quota", "quota_exceeded", "billing_hard_limit_reached", "billing_not_active",
                                                   "insufficient_credits", "insufficient_balance"]

    static func isOutOfCredit(_ body: String) -> Bool {
        guard let json = try? JSONSerialization.jsonObject(with: Data(body.utf8)) as? [String: Any] else { return false }
        // OpenAI 互換は error の code と type、ElevenLabs は detail の status と code に入る
        let details = [json, json["error"] as? [String: Any], json["detail"] as? [String: Any]].compactMap { $0 }
        return details.contains { detail in ["code", "type", "status"].contains { (detail[$0] as? String).map(creditCodes.contains) ?? false } }
    }

    /// `Retry-After` の値。秒数か、日付（Wed, 21 Oct 2026 07:28:00 GMT）で届く
    static func seconds(retryAfter value: String, now: Date = Date()) -> TimeInterval? {
        let value = value.trimmingCharacters(in: .whitespaces)
        if let seconds = TimeInterval(value) { return seconds.isFinite && seconds >= 0 ? seconds : nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return formatter.date(from: value).map { max(0, $0.timeIntervalSince(now)) }
    }
}
