import Foundation
@testable import Koebumi

/// OpenAI の代わりに、通信をせずに、決めた時刻に決めた中身を返す。テストごとに別のホスト名を使う
final class FakeCueOpenAI: URLProtocol, @unchecked Sendable {
    struct Step {
        var after = 0.0
        var event: String

        static let created = Step(event: #"{"type":"response.created","response":{"model":"gpt-6-luna","service_tier":"auto","status":"in_progress"}}"#)
        static func text(_ text: String, after: Double = 0) -> Step {
            Step(after: after, event: String(decoding: try! JSONSerialization.data(withJSONObject: ["type": "response.output_text.delta", "delta": text]), as: UTF8.self))
        }
        static let completed = Step(event: #"{"type":"response.completed","response":{"model":"gpt-6-luna","service_tier":"default","status":"completed","usage":{"input_tokens":1000,"output_tokens":50,"input_tokens_details":{"cached_tokens":900}}}}"#)
        static func error(_ code: String, _ message: String) -> Step { Step(event: #"{"type":"error","error":{"type":"tokens","code":"\#(code)","message":"\#(message)"}}"#) }
    }

    /// closes が false なら、終わっても接続を開けておく。status が 200 でなければ、steps の中身をそのまま本文にする
    struct Script {
        var steps: [Step]
        var closes = true
        var status = 200
        /// 応答を返さずに、通信が切れたことにする
        var failure: URLError.Code?

        static let silent = Script(steps: [.created], closes: false)
        static func answer(_ text: String = "出典: 1\n月額は 1,200 円です。", after: Double = 0) -> Script { Script(steps: [.created, .text(text, after: after), .completed]) }
        /// 使った量のうち、キャッシュの読み出しと書き込みを決めて答える
        static func answer(usage: (read: Int, write: Int)) -> Script {
            let json = #"{"type":"response.completed","response":{"model":"gpt-6-luna","status":"completed","usage":{"input_tokens":\#(usage.read + usage.write),"output_tokens":50,"input_tokens_details":{"cached_tokens":\#(usage.read),"cache_write_tokens":\#(usage.write)}}}}"#
            return Script(steps: [.created, .text("出典: 1\n月額は 1,200 円です。"), Step(event: json)])
        }
        static func failure(_ status: Int, _ json: String) -> Script { Script(steps: [Step(event: json)], status: status) }
    }

    private static let scripts = Locked<[String: @Sendable (Int, String) -> Script]>([:])
    private static let received = Locked<[String: [String]]>([:])
    private var playing: Task<Void, Never>?

    /// 決めた返事をする OpenAI と、受け取った要求の本文
    struct Server {
        var client: CueOpenAIClient
        var host: String
        var bodies: [String] { FakeCueOpenAI.received.value[host] ?? [] }
        var count: Int { bodies.count }
    }

    /// script には、何回目の要求か（1 から）と、要求の本文を渡す
    /// silence は、混んだ Mac で返事が遅れても送り直しが起きないよう、本物の 10 秒より長くしておく
    static func server(maxRetries: Int = 2, silence: Double = 300, onSpend: @escaping @Sendable (Double) -> Void = { _ in }, _ script: @escaping @Sendable (_ count: Int, _ body: String) -> Script) -> Server {
        let host = "\(UUID().uuidString.lowercased()).invalid"
        scripts.withLock { $0[host] = script }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FakeCueOpenAI.self]
        // 既定の 60 秒で先に切れると、返事を待つ上限を確かめるテストが不具合を見逃す
        configuration.timeoutIntervalForRequest = 3000
        return Server(client: CueOpenAIClient(apiKey: "sk-fake", maxRetries: maxRetries, base: URL(string: "https://\(host)/v1")!, session: URLSession(configuration: configuration), silence: silence, onSpend: onSpend), host: host)
    }

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host?.hasSuffix(".invalid") == true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let host = request.url!.host!, body = Self.body(request)
        let count = Self.received.withLock { $0[host, default: []].append(body); return $0[host]!.count }
        let script = Self.scripts.value[host]!(count, body)
        if let failure = script.failure { return client?.urlProtocol(self, didFailWithError: URLError(failure)) ?? () }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: script.status, httpVersion: nil, headerFields: ["Content-Type": "text/event-stream"])!, cacheStoragePolicy: .notAllowed)
        playing = Task {
            for step in script.steps {
                if step.after > 0 { try? await Task.sleep(for: .seconds(step.after)) }
                guard !Task.isCancelled else { return }
                client?.urlProtocol(self, didLoad: Data((script.status == 200 ? "data: \(step.event)\n\n" : step.event).utf8))
            }
            if script.closes { client?.urlProtocolDidFinishLoading(self) }
        }
    }

    override func stopLoading() { playing?.cancel() }

    private static func body(_ request: URLRequest) -> String {
        if let data = request.httpBody { return String(decoding: data, as: UTF8.self) }
        guard let stream = request.httpBodyStream else { return "" }
        stream.open()
        defer { stream.close() }
        var data = Data(), buffer = [UInt8](repeating: 0, count: 65_536)
        while case let count = stream.read(&buffer, maxLength: buffer.count), count > 0 { data.append(contentsOf: buffer[..<count]) }
        return String(decoding: data, as: UTF8.self)
    }
}
