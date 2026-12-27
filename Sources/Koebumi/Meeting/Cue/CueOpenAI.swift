import Foundation

/// Responses API に送る中身
enum OpenAIRequest {
    /// 資料までの並びは、温めるときも答えるときも同じバイト列にする。変わるもの（会話）は、キャッシュの印を付けた資料の後ろに置く
    static func body(rules: String, materials: String, tail: String) -> [String: Any] {
        [
            "model": CueInstructions.model, "stream": true, "store": false, "max_output_tokens": maxOutput,
            "reasoning": ["effort": CueInstructions.effort],
            "prompt_cache_options": ["mode": "explicit"],
            "input": [
                ["role": "developer", "content": [[
                    "type": "input_text", "text": rules + "\n\n<資料>" + materials + "</資料>",
                    "prompt_cache_breakpoint": ["mode": "explicit"],
                ] as [String: Any]]] as [String: Any],
                ["role": "user", "content": [["type": "input_text", "text": tail]]],
            ],
        ]
    }

    static let maxOutput = 2000

    /// 辞書の並びは毎回変わるので、キーの順をそろえる
    static func data(_ body: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys, .withoutEscapingSlashes])
    }

    /// 送る文の全部の、トークン数の目安
    static func promptTokens(_ body: [String: Any]) -> Int {
        (body["input"] as? [[String: Any]] ?? []).flatMap { $0["content"] as? [[String: Any]] ?? [] }.reduce(0) { $0 + TokenEstimate.tokens($1["text"] as? String ?? "") }
    }
}

/// OpenAI の失敗。応答の文には組織の ID やキーの一部が入ることがあるので、画面には出さない（errorDescription は message を含めない）
struct OpenAIFailure: LocalizedError, Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case invalidKey, noBalance, spendLimit
        /// 待てば直る（上限超過）
        case rateLimited
        /// 待てば直る（混雑・サーバーの失敗）
        case temporary
        /// 1 回で送る量が、上限より大きい。待っても直らない
        case tooLarge
        /// 決めた時間までに、文字が 1 つも届かなかった
        case noReply
        /// 書いている途中で、続きが届かなくなった
        case stalled
        /// 別の接続先に送り直させようとした
        case redirected
        case other
    }

    static let billing = URL(string: "https://platform.openai.com/settings/organization/billing/")!
    /// これより長く待つなら、送り直さずに理由を出す（秒）
    static let longestWait = 10.0

    var kind: Kind
    var status: Int?
    var code: String?
    var message = ""
    /// サーバーが示した待ち時間（秒）
    var wait: Double?
    /// x-should-retry: false
    var forbidsRetry = false

    init(kind: Kind) { self.kind = kind }

    /// error（HTTP の本文か、ストリームの error / response.failed）から作る。
    /// ストリームの error は、文書では code と message が直に入るが、実際には error の中に入って届いた。どちらも読む
    init(_ json: [String: Any], status: Int? = nil, headers: [String: String] = [:]) {
        let error = json["error"] as? [String: Any] ?? json
        self.status = status
        code = error["code"] as? String
        message = error["message"] as? String ?? ""
        let type = error["type"] as? String
        wait = Self.wait(headers) ?? Self.wait(message)
        forbidsRetry = headers["x-should-retry"]?.lowercased() == "false"
        switch code {
        case "credit_balance_exhausted", "insufficient_quota", "billing_not_active": kind = .noBalance
        case "organization_spend_limit_exceeded", "project_spend_limit_exceeded", "api_key_spend_limit_exceeded", "organization_usage_limit_exceeded": kind = .spendLimit
        case "invalid_api_key": kind = .invalidKey
        case "rate_limit_exceeded", "slow_down": kind = .rateLimited
        case "server_error", "server_is_overloaded": kind = .temporary
        default:
            if type == "insufficient_quota" {
                kind = .noBalance
            } else if status == 401 {
                kind = .invalidKey
            } else if status == 429 || type == "rate_limit_error" || type == "tokens" || type == "requests" || message.hasPrefix("Rate limit reached") {
                kind = .rateLimited
            } else if (500...599).contains(status ?? 0) || type == "server_error" || type == "service_unavailable_error" {
                kind = .temporary
            } else {
                kind = .other
            }
        }
        if let limit = tokenLimit, let requested = Self.number(after: "Requested", in: message), requested > limit { kind = .tooLarge }
    }

    /// 「Limit 60000, Used 52459, Requested 27729」の Limit。回数の上限のときは nil
    private var tokenLimit: Int? { kind == .rateLimited && message.contains("tokens") ? Self.number(after: "Limit", in: message) : nil }

    private static func number(after word: String, in message: String) -> Int? {
        message.firstMatch(of: try! Regex(word + #":? ([\d,]+)"#, as: (Substring, Substring).self)).flatMap { Int($0.1.filter(\.isNumber)) }
    }

    /// 送った量だけで上限を超えているなら、待っても直らない
    func considering(promptTokens: Int) -> OpenAIFailure {
        guard let limit = tokenLimit, promptTokens > limit else { return self }
        var failure = self
        failure.kind = .tooLarge
        return failure
    }

    /// 送り直すまでの秒数。送り直さないなら nil。retries は、これまでに送り直した回数
    func delay(retries: Int) -> Double? {
        guard kind == .rateLimited || kind == .temporary, !forbidsRetry else { return nil }
        guard let wait else { return min(pow(2, Double(retries)), Self.longestWait) }
        return wait <= Self.longestWait ? wait : nil
    }

    /// 画面で開けるようにするページ
    var link: URL? { kind == .noBalance ? Self.billing : nil }

    /// 送り直しても直らず、利用者が何かするまで続く失敗か。1 つ出たら、自動で送るのを止める
    var needsUser: Bool { [.invalidKey, .noBalance, .spendLimit, .tooLarge, .redirected].contains(kind) }

    var errorDescription: String? {
        switch kind {
        case .invalidKey:
            // どの設定で直すかは、キーを選んだ所しか知らないので、MeetingCues が CueKey.rejected に替える
            return t("OpenAI の API キーが正しくありません", "OpenAI rejected the API key")
        case .noBalance:
            return t("OpenAI の残高がありません。請求の画面で残高を足してください", "Your OpenAI balance is empty. Add credit on the billing page")
        case .spendLimit:
            return t("OpenAI の利用額の上限に達しました。OpenAI の設定で上限を確認してください", "You reached your OpenAI spending limit. Check the limit in your OpenAI settings")
        case .rateLimited:
            let limit = message.contains("(TPM)") ? t(" 1 分あたりのトークン数の上限", "tokens-per-minute limit")
                : message.contains("(RPM)") ? t(" 1 分あたりの回数の上限", "requests-per-minute limit") : t("利用の上限", "usage limit")
            return t("OpenAI の\(limit)を超えました", "You went over OpenAI’s \(limit)")
                + (wait.map { t("（送り直せるまで約 \(Self.readable($0))）", " (try again in about \(Self.readable($0)))") } ?? t("。少し待ってから試してください", ". Try again shortly"))
        case .tooLarge:
            let limit = Self.number(after: "Limit", in: message).map { t("（\(MaterialsSize.readable($0))）", " (\(MaterialsSize.readable($0)))") } ?? ""
            return t("資料が多すぎて、1 回で OpenAI の\(message.contains("(TPM)") ? " 1 分あたりの" : "")トークン数の上限\(limit)を超えます。資料を減らしてください",
                     "Your documents are too long: one request goes over OpenAI’s token limit\(limit). Remove some documents")
        case .noReply: return t("OpenAI から返事がありません", "No reply from OpenAI")
        case .stalled: return t("OpenAI からの返事が途中で止まりました", "OpenAI’s reply stopped partway")
        case .redirected: return t("OpenAI が別の場所に転送しようとしたので、送るのをやめました。ネットワークの設定を確かめてください", "Stopped because the request was redirected away from OpenAI. Check your network settings")
        case .temporary:
            return t("OpenAI が混み合っているか、一時的に失敗しています。少し待ってから試してください", "OpenAI is busy or temporarily failing. Try again shortly")
        case .other:
            let place = [status.map(String.init), safeCode].compactMap { $0 }.joined(separator: " ")
            return t("OpenAI のエラー", "OpenAI error") + (place.isEmpty ? "" : t("（\(place)）", " (\(place))"))
        }
    }

    /// 決まった語だけの code。文や ID が入っていたら出さない
    private var safeCode: String? { code.flatMap { $0.range(of: "^[a-z_]{1,48}$", options: .regularExpression) == nil ? nil : $0 } }

    /// 開発用の結果に書く、サーバーの文。キーと ID は伏せる
    var detail: String? { message.isEmpty ? nil : String(Self.redacted(message).prefix(300)) }

    static func redacted(_ text: String) -> String {
        text.replacingOccurrences(of: #"\b(sk|org|proj|user|req)[-_][^\s"',)]+"#, with: "$1-…", options: .regularExpression)
    }

    static func readable(_ seconds: Double) -> String {
        if seconds < 60 { return t("\(Int(seconds.rounded(.up))) 秒", "\(Int(seconds.rounded(.up))) s") }
        if seconds < 3600 { return t("\(Int((seconds / 60).rounded(.up))) 分", "\(Int((seconds / 60).rounded(.up))) min") }
        return t("\(Int((seconds / 3600).rounded(.up))) 時間", "\(Int((seconds / 3600).rounded(.up))) h")
    }

    private static func wait(_ headers: [String: String]) -> Double? {
        if let value = headers["retry-after-ms"].flatMap(Double.init), value >= 0 { return value / 1000 }
        return headers["retry-after"].flatMap { HTTP.seconds(retryAfter: $0) }
    }

    /// ストリームの中の失敗にはヘッダーがない。「Please try again in 1m2.5s」「in 350ms」から読む
    static func wait(_ message: String) -> Double? {
        guard let match = message.firstMatch(of: #/try again in ((?:\d+(?:\.\d+)?(?:ms|h|m|s))+)/#) else { return nil }
        return match.1.matches(of: #/(\d+(?:\.\d+)?)(ms|h|m|s)/#).reduce(0) { total, part in
            total + (Double(part.1) ?? 0) * (["ms": 0.001, "s": 1, "m": 60, "h": 3600][String(part.2)] ?? 0)
        }
    }
}

/// Responses API のストリームを読む
struct CueOpenAIStream {
    private(set) var text = ""
    private(set) var usage: [String: Any]?
    private(set) var serviceTier: String?
    private(set) var model: String?
    /// completed か、途中で終わった理由（max_output_tokens など）
    private(set) var stopReason: String?
    private(set) var isFinished = false
    /// OpenAI が受け付けた。ここから先で通信が切れると、費用がかかっていることがある
    var hasBegun = false

    mutating func receive(_ event: [String: Any]) throws {
        let type = event["type"] as? String ?? ""
        if let response = event["response"] as? [String: Any] {
            usage = response["usage"] as? [String: Any] ?? usage
            // 終わるまでは、頼んだ値の「auto」が届く。実際に使われた区分だけを残す
            if let tier = response["service_tier"] as? String, tier != "auto" { serviceTier = tier }
            model = response["model"] as? String ?? model
        }
        switch type {
        case "response.output_text.delta":
            text += event["delta"] as? String ?? ""
        case "response.refusal.delta", "response.refusal.done":
            stopReason = "refusal"
        case "response.completed":
            stopReason = stopReason ?? "completed"
            isFinished = true
        case "response.incomplete":
            let details = (event["response"] as? [String: Any])?["incomplete_details"] as? [String: Any]
            stopReason = details?["reason"] as? String ?? "incomplete"
            isFinished = true
        case "response.failed":
            throw OpenAIFailure((event["response"] as? [String: Any])?["error"] as? [String: Any] ?? [:])
        case "error":
            throw OpenAIFailure(event)
        default:
            break
        }
    }
}

/// 返事が途絶えたら通信を切る。つながる前から見張れるように、通信が作られたところで受け取る。
/// 別の接続先への転送も断る（307 と 308 では、会話と資料がそのまま渡る）
private final class SilenceWatch: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private struct State {
        var task: URLSessionTask?
        var deadline: ContinuousClock.Instant
        var hasFired = false, isClosed = false, wasRedirected = false
    }
    private let state: Locked<State>
    /// 文字が届くたびに延ばす秒数。nil なら延ばさない
    private let silence: Double?
    private let origin: String
    private var timer: Task<Void, Never>?

    /// deadline を渡すと、文字が届いても延ばさず、その時刻に切る
    init(silence: Double, deadline: ContinuousClock.Instant?, origin: String) {
        self.origin = origin
        self.silence = deadline == nil ? silence : nil
        state = Locked(State(deadline: deadline ?? .now + .seconds(silence)))
        super.init()
        timer = Task { [state] in
            while !Task.isCancelled {
                let deadline = state.value.deadline
                guard (try? await Task.sleep(until: deadline, clock: .continuous)) != nil else { return }
                let isLate = state.withLock { state -> Bool in
                    guard !state.isClosed, state.deadline <= .now else { return false }
                    state.hasFired = true
                    return true
                }
                if isLate { return state.value.task?.cancel() ?? () }
            }
        }
    }

    var hasFired: Bool { state.value.hasFired }
    var wasRedirected: Bool { state.value.wasRedirected }

    func heard() {
        if let silence { state.withLock { $0.deadline = .now + .seconds(silence) } }
    }

    /// 見張りをやめ、残っている接続も閉じる
    func close() {
        timer?.cancel()
        state.withLock {
            $0.isClosed = true
            return $0.task
        }?.cancel()
    }

    func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) {
        let isLate = state.withLock {
            $0.task = task
            return $0.hasFired
        }
        if isLate { task.cancel() }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        if AppSettings.origin(request.url?.absoluteString ?? "") == origin { return completionHandler(request) }
        state.withLock { $0.wasRedirected = true }
        completionHandler(nil)
    }
}

/// OpenAI の Responses API（raw HTTP）。HTTP.streamJSON は、送り直した回数と費用が見えず、返事が途絶えたことにも 90 秒気付けないので、ここだけ自前で持つ
final class CueOpenAIClient: Sendable {
    struct Reply: Sendable {
        var text: String
        var stopReason: String?
    }

    /// 資料を渡し終えるまでの上限（秒）
    static let warmLimit = 20.0

    private let apiKey: String
    private let maxRetries: Int
    private let base: URL
    private let session: URLSession
    /// 文字が届かないまま待つ上限（秒）。普段は 2 秒以内に届く
    private let silence: Double
    /// 最後に届いた usage。usage が届く前に終わった呼び出しの見積もりに使う。
    /// isFirst は、資料をキャッシュに書くはずの呼び出し（温めか、最初の答え）だったか
    private let last = Locked<(usage: CueUsage, isFirst: Bool)?>(nil)
    /// 1 回送るたびに、使った金額（ドル）を渡す。温め・送り直し・取り消した呼び出しも含む
    private let onSpend: @Sendable (Double) -> Void

    /// 会話と資料を送る先。設定や環境変数では変えられない
    static let official = URL(string: "https://api.openai.com/v1")!
    /// 応答を、ディスクのキャッシュに残さない
    private static let ephemeral = URLSession(configuration: .ephemeral)

    /// base を変えるのは、テストと `--meeting-cue-eval`（偽のサーバー）だけ。session と silence を変えるのは、テストだけ
    init(apiKey: String, maxRetries: Int = 2, base: URL = CueOpenAIClient.official, session: URLSession? = nil, silence: Double = 10,
         onSpend: @escaping @Sendable (Double) -> Void = { _ in }) {
        self.onSpend = onSpend
        (self.apiKey, self.maxRetries, self.base, self.session, self.silence) = (apiKey, maxRetries, base, session ?? Self.ephemeral, silence)
    }

    /// 呼び出しを calls に記録しながら、答えを届いた分から onText に渡す（渡すのは、ここまでの全文）。
    /// 書き始める前の失敗は、待てば直るものだけ送り直す。返事がないときに送り直すのは 1 回だけ。
    /// 書き始めた後は、文がつながらないので送り直さない。
    /// limit は、送り直しも含めた全体の上限（秒）。onRetry は、送り直すと決めたときに呼ぶ
    func stream(_ body: [String: Any], role: String, calls: Locked<[CueCall]>, limit: Double? = nil, onRetry: () -> Void = {},
                onText: (String) -> Void) async throws -> Reply {
        var request = try HTTP.jsonRequest(url: base.appendingPathComponent("responses"), headers: ["Authorization": "Bearer \(apiKey)"], body: [:], timeout: 60)
        request.httpBody = try OpenAIRequest.data(body)
        let start = ContinuousClock.now, deadline = limit.map { start + .seconds($0) }
        var retries = 0, waited = 0.0, hasBeenSilent = false
        while true {
            // 資料を外して取り消した呼び出しは、もう送らない
            try Task.checkCancellation()
            var stream = CueOpenAIStream()
            let sent = ContinuousClock.now, watch = SilenceWatch(silence: silence, deadline: deadline, origin: AppSettings.origin(base.absoluteString))
            defer { watch.close() }
            do {
                let (bytes, response) = try await session.bytes(for: request, delegate: watch)
                let http = response as? HTTPURLResponse
                if watch.wasRedirected { throw OpenAIFailure(kind: .redirected) }
                guard http?.statusCode == 200 else {
                    var data = Data()
                    // 失敗の文は短い。終わらない応答を受け取り続けない
                    for try await byte in bytes { data.append(byte); if data.count >= 65_536 { break } }
                    let headers = Dictionary((http?.allHeaderFields ?? [:]).map { ("\($0.key)".lowercased(), "\($0.value)") }) { $1 }
                    throw OpenAIFailure((try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:], status: http?.statusCode, headers: headers)
                }
                stream.hasBegun = true
                var parser = SSEParser()
                func receive(_ data: String) throws {
                    guard let event = try? JSONSerialization.jsonObject(with: Data(data.utf8)) as? [String: Any] else { return }
                    let before = stream.text.utf8.count
                    try stream.receive(event)
                    if stream.text.utf8.count != before {
                        watch.heard()
                        onText(stream.text)
                    }
                }
                // 終わりの知らせが届いたら、接続が閉じるのを待たない
                reading: for try await byte in bytes {
                    for data in parser.append(CollectionOfOne(byte)) {
                        try receive(data)
                        if stream.isFinished { break reading }
                    }
                }
                if !stream.isFinished, let data = parser.finish() { try receive(data) }
                try Task.checkCancellation()
                guard stream.isFinished else { throw LLMError.interrupted }
                record(stream, body, role: role, start: start, retries: retries, waited: waited, in: calls)
                return Reply(text: stream.text, stopReason: stream.stopReason)
            } catch let raw {
                var error = raw
                if Task.isCancelled {
                    error = CancellationError()
                } else if watch.hasFired {
                    error = OpenAIFailure(kind: stream.text.isEmpty ? .noReply : .stalled)
                } else if let failure = raw as? OpenAIFailure {
                    error = failure.considering(promptTokens: OpenAIRequest.promptTokens(body))
                }
                let isSilent = (error as? OpenAIFailure)?.kind == .noReply
                var delay: Double?
                if stream.text.isEmpty, !Task.isCancelled {
                    delay = retries >= maxRetries ? nil : isSilent ? (hasBeenSilent ? nil : 0) : Self.delay(error, retries: retries)
                }
                if let wait = delay, let deadline, .now + .seconds(wait) >= deadline { delay = nil }
                guard let delay else {
                    record(stream, body, role: role, start: start, retries: retries, waited: waited, error: error, in: calls)
                    throw error
                }
                // 送り直す前の試みにも、費用がかかっていることがある
                record(stream, body, role: role, start: sent, error: error, isResent: true, in: calls)
                hasBeenSilent = hasBeenSilent || isSilent
                retries += 1
                waited += delay
                onRetry()
                if (try? await Task.sleep(for: .seconds(delay))) == nil {
                    calls.withLock { $0.append(CueCall(role: role, retries: retries, waited: waited, seconds: start.elapsed)) }
                    throw CancellationError()
                }
            }
        }
    }

    /// 送り直すまでの秒数。送り直さないなら nil
    static func delay(_ error: Error, retries: Int) -> Double? {
        if let failure = error as? OpenAIFailure {
            // 同時に断られた呼び出しが、また同時に送らないよう、少しずらす
            return failure.delay(retries: retries).map { $0 + .random(in: 0...0.25) }
        }
        if case LLMError.interrupted = error { return pow(2, Double(retries)) }
        // 使い回した接続が切れていただけのことが多いので、通信の失敗の 1 回目はすぐ送り直す
        return error is URLError ? (retries == 0 ? 0 : pow(2, Double(retries - 1))) : nil
    }

    /// 費用がかかったかもしれない失敗か。断られた呼び出しと、つながる前の失敗にはかからない
    private static func isBilled(_ error: Error?, _ stream: CueOpenAIStream) -> Bool {
        if !stream.hasBegun, let code = (error as? URLError)?.code { return !unsent.contains(code) }
        guard let failure = error as? OpenAIFailure else { return stream.hasBegun || error is CancellationError }
        switch failure.kind {
        case .noReply, .stalled: return true
        case .temporary: return stream.hasBegun
        default: return !stream.text.isEmpty
        }
    }

    /// 送る前に失敗したと分かるもの。ほかの通信の失敗は、送った後に切れたのかもしれない
    private static let unsent: Set<URLError.Code> = [
        .notConnectedToInternet, .dataNotAllowed, .internationalRoamingOff, .cannotFindHost, .dnsLookupFailed, .cannotConnectToHost, .secureConnectionFailed,
        .serverCertificateUntrusted, .serverCertificateHasBadDate, .serverCertificateNotYetValid, .serverCertificateHasUnknownRoot,
    ]

    /// isResent は、この後に送り直した試み。費用がかかっていなければ残さない（回数は、最後の記録の retries に入る）
    private func record(_ stream: CueOpenAIStream, _ body: [String: Any], role: String, start: ContinuousClock.Instant, retries: Int = 0, waited: Double = 0,
                        error: Error? = nil, isResent: Bool = false, in calls: Locked<[CueCall]>) {
        var call = CueCall(role: role, stopReason: stream.stopReason, retries: retries, waited: waited, seconds: start.elapsed,
                           answeredModel: stream.model, serviceTier: stream.serviceTier, isResent: isResent)
        if let json = stream.usage {
            call.usage = CueUsage(openAI: json)
            last.withLock { $0 = (call.usage, isFirst: $0 == nil || role == "warm") }
        } else if Self.isBilled(error, stream) {
            // usage は最後に届くので、途中で終わると分からない。前の呼び出しと同じだけ使ったとみなす。最初の呼び出しなら、送った全部をキャッシュに書いたとみなす。
            // 前の呼び出しが資料を書いたのなら、今度は読み出したとみなす。書くはずのない呼び出しでも書いていたら、キャッシュに当たっていないので、今度も書いたとみなす
            let last = last.value
            var usage = last?.usage ?? CueUsage(cacheWrite: OpenAIRequest.promptTokens(body))
            if last?.isFirst == true { (usage.cacheRead, usage.cacheWrite) = (usage.cacheRead + usage.cacheWrite, 0) }
            usage.output = max(usage.output, stream.text.count)
            call.usage = usage
            call.isEstimated = true
        } else if isResent {
            return
        }
        call.dollars = CuePrice.dollars(call.usage)
        onSpend(call.dollars)
        calls.withLock { $0.append(call) }
    }
}
