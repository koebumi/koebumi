import Foundation

/// SSE（text/event-stream）を、届いたバイト列から data ごとに取り出す。
/// 行は改行だけで区切る。`AsyncBytes.lines` は U+2028 などでも区切るので、JSON の途中で切れることがある
struct SSEParser {
    private var line: [UInt8] = []
    private var data: [String] = []
    private var skipsLineFeed = false
    private var isFirstLine = true

    /// 先頭に付くことがある印（BOM）。中身ではないので読み飛ばす
    static let mark: [UInt8] = [0xEF, 0xBB, 0xBF]

    /// 終わったイベントの data を返す（コメントや event だけのものは返さない）
    mutating func append(_ bytes: some Sequence<UInt8>) -> [String] {
        var events: [String] = []
        for byte in bytes {
            if skipsLineFeed {
                skipsLineFeed = false
                if byte == 0x0A { continue }
            }
            guard byte == 0x0A || byte == 0x0D else {
                line.append(byte)
                continue
            }
            skipsLineFeed = byte == 0x0D
            if let event = endLine() { events.append(event) }
        }
        return events
    }

    /// 応答が終わったときに呼ぶ。最後の空行を送らないサーバーのために、残りを返す
    mutating func finish() -> String? {
        if !line.isEmpty { _ = endLine() }
        return endLine()
    }

    private mutating func endLine() -> String? {
        defer { line = [] }
        if isFirstLine, line.starts(with: Self.mark) { line.removeFirst(Self.mark.count) }
        isFirstLine = false
        if line.isEmpty {
            defer { data = [] }
            return data.isEmpty ? nil : data.joined(separator: "\n")
        }
        let prefix = Array("data:".utf8)
        guard line.starts(with: prefix) else { return nil }
        var value = line.dropFirst(prefix.count)
        if value.first == 0x20 { value = value.dropFirst() }
        data.append(String(decoding: value, as: UTF8.self))
        return nil
    }
}

/// 届いた分から読む HTTP の応答。読むタスクを取り消すと、通信も止まる
struct StreamedResponse: Sendable {
    var status: Int
    var isEventStream: Bool
    var chunks: AsyncThrowingStream<Data, Error>
    /// サービスが「これだけ待ってから」と伝えてきた秒数（Retry-After）
    var retryAfter: Double?

    /// 最後まで待って、まとめて受け取る
    func data() async throws -> Data {
        var all = Data()
        for try await chunk in chunks { all.append(chunk) }
        // 取り消すと、チャンクの列は失敗ではなく「終わり」になる
        try Task.checkCancellation()
        return all
    }

    /// SSE なら、data を届いた順に receive に渡して nil を返す。receive が false を返したら読むのをやめる。
    /// SSE でなければ、まとめて受け取った中身を返す。Content-Type を付けないサーバーもあるので、中身でも見分ける
    func events(_ receive: (String) throws -> Bool) async throws -> Data? {
        var parser = SSEParser()
        var body = Data()
        var isEvents = isEventStream ? true : nil
        for try await chunk in chunks {
            var unread = chunk
            if isEvents != true {
                body.append(chunk)
                unread = body
                if isEvents == nil { isEvents = Self.startsWithEvent(body) }
            }
            guard isEvents == true else { continue }
            for event in parser.append(unread) where try !receive(event) { return nil }
        }
        try Task.checkCancellation()
        guard isEvents == true else { return body }
        if let last = parser.finish() { _ = try receive(last) }
        return nil
    }

    /// 最初の空でない行が SSE の行か。まだ決められなければ nil
    private static func startsWithEvent(_ body: Data) -> Bool? {
        if body.count < SSEParser.mark.count, SSEParser.mark.starts(with: body) { return nil }
        let line = body.dropFirst(body.starts(with: SSEParser.mark) ? SSEParser.mark.count : 0).drop { [0x20, 0x09, 0x0A, 0x0D].contains($0) }
        guard !line.isEmpty else { return nil }
        let fields = ["data:", "event:", "id:", "retry:", ":"].map { Array($0.utf8) }
        if fields.contains(where: { line.starts(with: $0) }) { return true }
        return fields.contains { $0.starts(with: line) } ? nil : false
    }
}

extension HTTP {
    /// postJSON と同じ送り方で、応答を届いた分から受け取る。timeout は、次のデータが届くまで待つ時間。
    /// staysOnOrigin なら、別の接続先への転送を断る（307 と 308 では、本文と x-api-key がそのまま渡る）
    static func streamJSON(url: URL, headers: [String: String], body: [String: Any], timeout: TimeInterval = 90,
                           retriesServerErrors: Bool = true, retries: Int = 2, staysOnOrigin: Bool = false) async throws -> StreamedResponse {
        let request = try jsonRequest(url: url, headers: headers, body: body, timeout: timeout)
        let guarding = staysOnOrigin ? RedirectGuard(AppSettings.origin(url.absoluteString)) : nil
        let (bytes, http) = try await retrying(serverErrors: retriesServerErrors, limit: retries) {
            let (bytes, response) = try await URLSession.shared.bytes(for: request, delegate: guarding)
            if let refused = guarding?.refused.value {
                bytes.task.cancel()
                throw RedirectRefused(destination: refused)
            }
            return (bytes, response as? HTTPURLResponse)
        } discard: { $0.task.cancel() }
        let chunks = AsyncThrowingStream<Data, Error> { continuation in
            let reading = Task {
                var line = Data()
                do {
                    for try await byte in bytes {
                        line.append(byte)
                        if byte == 0x0A {
                            continuation.yield(line)
                            line = Data()
                        }
                    }
                    if !line.isEmpty { continuation.yield(line) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in
                reading.cancel()
                bytes.task.cancel()
            }
        }
        let type = http?.value(forHTTPHeaderField: "Content-Type")?.lowercased() ?? ""
        return StreamedResponse(status: http?.statusCode ?? 0, isEventStream: type.contains("event-stream"), chunks: chunks,
                                retryAfter: http?.value(forHTTPHeaderField: "Retry-After").flatMap { seconds(retryAfter: $0) })
    }

    /// Retry-After は、秒数か日時で届く
    static func seconds(retryAfter value: String, now: Date = Date()) -> Double? {
        if let seconds = Double(value.trimmingCharacters(in: .whitespaces)) { return seconds >= 0 ? seconds : nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return formatter.date(from: value).map { max(0, $0.timeIntervalSince(now)) }
    }
}

/// 選んだ接続先が、別の接続先に送り直させようとした
struct RedirectRefused: LocalizedError, Equatable {
    var destination: String

    var errorDescription: String? {
        t("接続先が、別の場所（\(destination)）に転送しようとしたので、送るのをやめました。そこに送ってよければ、接続先をその URL に変えてください",
          "Stopped because the server tried to redirect to another address (\(destination)). If you want to send there, change the base URL to it")
    }
}

private final class RedirectGuard: NSObject, URLSessionTaskDelegate, Sendable {
    let origin: String
    let refused = Locked<String?>(nil)

    init(_ origin: String) { self.origin = origin }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        let next = AppSettings.origin(request.url?.absoluteString ?? "")
        if next == origin { return completionHandler(request) }
        refused.value = next
        completionHandler(nil)
    }
}
