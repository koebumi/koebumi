import Foundation
import Network
@testable import Koebumi

/// この Mac の中だけで待ち受ける HTTP サーバー。1 回の接続に 1 回だけ返事をする
final class LoopbackServer: @unchecked Sendable {
    typealias Reply = (status: Int, headers: [String: String], body: String)

    private let listener: NWListener
    private let received = Locked<[String]>([])
    let port: UInt16

    /// 受け取った要求の、頭の部分（要求の行とヘッダー）
    var requests: [String] { received.value }

    init(_ answer: @escaping @Sendable (_ head: String) -> Reply) async throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters), received = received
        listener.newConnectionHandler = { connection in
            connection.start(queue: .global())
            Self.read(connection, Data()) { head in
                received.withLock { $0.append(head) }
                let reply = answer(head)
                let headers = reply.headers.merging(["Content-Length": "\(reply.body.utf8.count)", "Connection": "close"]) { a, _ in a }.map { "\($0): \($1)\r\n" }.joined()
                connection.send(content: Data("HTTP/1.1 \(reply.status) X\r\n\(headers)\r\n\(reply.body)".utf8), completion: .contentProcessed { _ in connection.cancel() })
            }
        }
        port = try await withCheckedThrowingContinuation { done in
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    listener.stateUpdateHandler = nil
                    done.resume(returning: listener.port!.rawValue)
                case .failed(let error):
                    listener.stateUpdateHandler = nil
                    done.resume(throwing: error)
                default: break
                }
            }
            listener.start(queue: .global())
        }
        self.listener = listener
    }

    deinit { listener.cancel() }

    /// 要求の本文まで受け取ってから返す。途中で閉じると、送る側には接続の失敗に見える
    private static func read(_ connection: NWConnection, _ data: Data, _ done: @escaping @Sendable (String) -> Void) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { chunk, _, isOver, error in
            let data = data + (chunk ?? Data())
            if let end = data.range(of: Data("\r\n\r\n".utf8)) {
                let head = String(decoding: data[..<end.lowerBound], as: UTF8.self)
                let length = head.lowercased().firstMatch(of: #/content-length: (\d+)/#).flatMap { Int($0.output.1) } ?? 0
                if data.count - end.upperBound >= length { return done(head) }
            }
            if !isOver, error == nil { read(connection, data, done) }
        }
    }
}
