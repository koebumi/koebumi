import Foundation

/// SSE（text/event-stream）を、届いたバイト列から data ごとに取り出す。
/// 行は改行だけで区切る。`AsyncBytes.lines` は U+2028 などでも区切るので、JSON の途中で切れることがある
struct SSEParser {
    private var line: [UInt8] = []
    private var data: [String] = []
    private var skipsLineFeed = false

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

    /// 最後まで待って、まとめて受け取る
    func data() async throws -> Data {
        var all = Data()
        for try await chunk in chunks { all.append(chunk) }
        // 取り消すと、チャンクの列は失敗ではなく「終わり」になる
        try Task.checkCancellation()
        return all
    }

    /// data を届いた順に渡す。receive が false を返したら読むのをやめる
    func events(_ receive: (String) throws -> Bool) async throws {
        var parser = SSEParser()
        for try await chunk in chunks {
            for event in parser.append(chunk) where try !receive(event) { return }
        }
        try Task.checkCancellation()
        if let last = parser.finish() { _ = try receive(last) }
    }
}

extension HTTP {
    /// postJSON と同じ送り方で、応答を届いた分から受け取る。timeout は、次のデータが届くまで待つ時間
    static func streamJSON(url: URL, headers: [String: String], body: [String: Any], timeout: TimeInterval = 90) async throws -> StreamedResponse {
        let request = try jsonRequest(url: url, headers: headers, body: body, timeout: timeout)
        let (bytes, http) = try await retrying {
            let (bytes, response) = try await URLSession.shared.bytes(for: request)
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
        return StreamedResponse(status: http?.statusCode ?? 0, isEventStream: type.contains("event-stream"), chunks: chunks)
    }
}
