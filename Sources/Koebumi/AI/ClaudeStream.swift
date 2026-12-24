import Foundation

/// Claude の SSE のイベントを組み立てて、ストリーミングしないときと同じ形の応答にする
struct ClaudeStream {
    /// 前置きを書いてからツールを呼ぶことがある。回答だと分かる長さ（文字数）になるまでは出さない
    static let answerThreshold = 80

    private var message: [String: Any] = [:]
    private var blocks: [[String: Any]] = []
    /// ツールの引数の、届いた分の JSON（ブロックの番号ごと）
    private var inputs: [Int: String] = [:]
    /// 本文と思考の、届いた分（ブロックの番号ごと）。届くたびにブロックに書き足すと、そのたびに全文を写すので、最後に入れる
    private var pieces: [Int: (key: String, text: String)] = [:]
    /// ここまでの本文（text のブロックをつないだもの）
    private(set) var text = ""
    /// 書き換え・挿入・ページを開くツールを呼び始めたか
    private var callsTool = false
    /// message_stop まで届いたか。届かずに終わったら、途中で切れている
    private(set) var isFinished = false

    /// 回答として出してよい、ここまでの文。別の動作をしようとしているか、まだ分からなければ nil。
    /// written は、サーバー側のツールで止まる前の応答に書いてあった文
    func answer(after written: String) -> String? { callsTool ? nil : Self.shown(written + text) }

    static func shown(_ text: String) -> String? { text.reaches(answerThreshold) ? text : nil }

    /// ストリーミングしないときの応答と同じ形
    var response: [String: Any] {
        var blocks = blocks
        for (index, piece) in pieces { blocks[index][piece.key] = (blocks[index][piece.key] as? String ?? "") + piece.text }
        return message.merging(["content": blocks]) { _, new in new }
    }

    mutating func receive(_ event: [String: Any]) throws {
        let index = event["index"] as? Int ?? 0
        switch event["type"] as? String {
        case "message_start":
            message = event["message"] as? [String: Any] ?? [:]
        case "content_block_start":
            guard let block = event["content_block"] as? [String: Any] else { return }
            while blocks.count <= index { blocks.append([:]) }
            blocks[index] = block
            switch block["type"] as? String {
            case "text": text += block["text"] as? String ?? ""
            case "tool_use": callsTool = true
            // 途中で断られて別のモデルに替わった印。届いた文は取り消されず、次のモデルが続きを書く。
            // 断られたモデルが呼びかけたツールは使わない
            case "fallback": callsTool = false
            default: break
            }
        case "content_block_delta":
            guard blocks.indices.contains(index), let delta = event["delta"] as? [String: Any] else { return }
            switch delta["type"] as? String {
            case "text_delta":
                let piece = delta["text"] as? String ?? ""
                add(piece, to: "text", at: index)
                text += piece
            case "thinking_delta":
                add(delta["thinking"] as? String ?? "", to: "thinking", at: index)
            case "signature_delta":
                blocks[index]["signature"] = delta["signature"]
            case "input_json_delta":
                inputs[index, default: ""] += delta["partial_json"] as? String ?? ""
            case "citations_delta":
                if let citation = delta["citation"] {
                    blocks[index]["citations"] = (blocks[index]["citations"] as? [Any] ?? []) + [citation]
                }
            default:
                break
            }
        case "content_block_stop":
            guard let json = inputs.removeValue(forKey: index), !json.isEmpty else { return }
            // 読めない引数は空のままにする。必要な引数がないツールは実行されない
            blocks[index]["input"] = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any] ?? [:]
        case "message_delta":
            // stop_reason・stop_details・container など
            message.merge(event["delta"] as? [String: Any] ?? [:]) { _, new in new }
            // 書いた分のトークン数は、message_start ではなく、ここに届く
            if let usage = event["usage"] as? [String: Any] {
                message["usage"] = (message["usage"] as? [String: Any] ?? [:]).merging(usage) { _, new in new }
            }
        case "message_stop":
            isFinished = true
        case "error":
            // 200 で始まった後の失敗。混雑しているときなどに届く
            let error = event["error"] as? [String: Any] ?? [:]
            let status = ["overloaded_error": 529, "rate_limit_error": 429][error["type"] as? String ?? ""] ?? 500
            throw LLMError.http(status, error["message"] as? String ?? "")
        default:
            break  // ping と、後から増えたイベント
        }
    }

    private mutating func add(_ piece: String, to key: String, at index: Int) {
        pieces[index, default: (key, "")].text += piece
    }

    /// 続きを頼むために送り返せる形にする。途中で別のモデルに替わった応答では、替わる前のブロックのうち、
    /// 思考・ツールの呼び出し・結果のないサーバーのツールは送り返せない（本文と替わった印は残す）
    static func echoable(_ content: [[String: Any]]) -> [[String: Any]] {
        guard let boundary = content.lastIndex(where: { $0["type"] as? String == "fallback" }) else { return content }
        let finished = Set(content[..<boundary].compactMap { $0["tool_use_id"] as? String })
        return content.enumerated().filter { index, block in
            guard index < boundary else { return true }
            switch block["type"] as? String ?? "" {
            case "text", "fallback": return true
            case "server_tool_use": return finished.contains(block["id"] as? String ?? "")
            case let type: return type.hasSuffix("_tool_result")
            }
        }.map(\.element)
    }

    /// 使ってよいツールの呼び出し。断られたモデルが呼びかけたものは除く
    static func toolCalls(_ content: [[String: Any]]) -> [[String: Any]] {
        let start = content.lastIndex { $0["type"] as? String == "fallback" } ?? 0
        return content[start...].filter { $0["type"] as? String == "tool_use" }
    }
}
