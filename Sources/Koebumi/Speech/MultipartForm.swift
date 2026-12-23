import Foundation

/// 音声ファイルを送る multipart/form-data。項目の組み立てと送信を分けて、送る内容をテストできるようにする
struct MultipartForm: Equatable {
    struct Field: Equatable {
        var name: String
        var value: String
        init(_ name: String, _ value: String) {
            self.name = name
            self.value = value
        }
    }

    var fields: [Field] = []

    /// 同じ名前の項目の値（配列は同じ名前を繰り返して送る）
    func values(_ name: String) -> [String] { fields.filter { $0.name == name }.map(\.value) }

    func body(boundary: String, wav: Data) -> Data {
        var body = Data()
        for field in fields {
            body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(field.name)\"\r\n\r\n\(field.value)\r\n".utf8))
        }
        body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"audio.wav\"\r\nContent-Type: audio/wav\r\n\r\n".utf8))
        body.append(wav)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))
        return body
    }

    /// 送って、応答の状態コードと本文、待つように指示された秒数を返す
    func post(to url: URL, headers: [String: String], wav: Data) async throws -> (status: Int, data: Data, retryAfter: TimeInterval?) {
        let boundary = "koebumi-\(UUID().uuidString)"
        var request = URLRequest(url: url, timeoutInterval: 120)
        request.httpMethod = "POST"
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        request.httpBody = body(boundary: boundary, wav: wav)
        let (data, response) = try await URLSession.shared.data(for: request)
        let http = response as? HTTPURLResponse
        return (http?.statusCode ?? 0, data, http?.value(forHTTPHeaderField: "Retry-After").flatMap { ServiceLimit.seconds(retryAfter: $0) })
    }

    /// 書き起こしの応答（JSON の text）を読む。OpenAI 互換の API と ElevenLabs で同じ形
    static func transcript(status: Int, data: Data, retryAfter: TimeInterval? = nil) throws -> String {
        guard status == 200 else { throw TranscriptionError.http(status, String(decoding: data, as: UTF8.self), retryAfter: retryAfter) }
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let text = json["text"] as? String else {
            throw TranscriptionError.http(status, String(decoding: data, as: UTF8.self))
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
