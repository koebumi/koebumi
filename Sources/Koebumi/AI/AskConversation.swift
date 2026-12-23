import Foundation

/// Ask anything の、終わった 1 往復
struct AskTurn: Equatable, Sendable {
    var question: String
    var answer: String
    /// 質問したときに選択していた文（「これを要約して」の「これ」）
    var selection: String? = nil
    /// 回答した AI の送信先。分からなければ nil
    var destination: AskDestination? = nil
    /// 回答が途中で終わったか（自分で止めた、通信が切れたなど）
    var isPartial = false
}

/// 質問と回答の送り先。同じ送り先なら、モデルを変えても会話を続ける
struct AskDestination: Codable, Equatable, Sendable {
    var service: String
    /// 接続先を変えられるサービスの、URL のホスト（ポートがあれば付ける）
    var host = ""

    init(service: String, url: String = "") {
        self.service = service
        guard let parts = URLComponents(string: url.trimmingCharacters(in: .whitespaces)) else {
            host = url
            return
        }
        host = (parts.host ?? "").lowercased()
        // 同じ Mac の中でも、ポートが違えば別のサーバー（手元で動くモデルと、クラウドへの中継など）
        let standard = ["https": 443, "http": 80][parts.scheme?.lowercased() ?? ""]
        if let port = parts.port, port != standard { host += ":\(port)" }
    }
}

/// 回答が届くたびに、ここまでの全文の読み出し方を渡す。画面に出すのは 1 秒に 20 回までなので、文は出すときにだけ作る
/// （届くたびに全文を作ると、長い回答では長さの二乗で時間がかかる）。どのスレッドから、いつ呼んでもよい。
/// 読み出して nil なら、出していた文の取り下げ（書き換えなど別の動作だと分かったときと、応答を捨てて最初からやり直すとき）
typealias AskProgress = @Sendable (_ answer: @escaping @Sendable () -> String?) -> Void

/// AI に渡す前のやり取りを、エンジンに入る量まで減らす
enum AskHistory {
    /// トークン数の見積もり。正確な数はモデルごとに違うので、多めに数える（日本語は 1 字、英数字は 3 字で 1 トークン）
    static func tokens(_ text: String) -> Int {
        var ascii = 0, other = 0
        for scalar in text.unicodeScalars {
            if scalar.isASCII { ascii += 1 } else { other += 1 }
        }
        return (ascii + 2) / 3 + other
    }

    static func tokens(_ turn: AskTurn) -> Int {
        tokens(turn.question) + tokens(turn.answer) + tokens(turn.selection ?? "") + overhead(turn)
    }

    /// 役割やタグ、途中で終わった印など、文のほかに増える分
    private static func overhead(_ turn: AskTurn) -> Int { 8 + (turn.isPartial ? tokens(Prompts.cutOffNote) : 0) }

    /// 続けて質問するときに渡してよい、前のやり取り。1 つでも送り先が違えば、どれも渡さない
    /// （この Mac の中だけで答えた内容を、後からクラウドへ送らないため）
    static func carried(_ turns: [AskTurn], to destination: AskDestination) -> [AskTurn] {
        turns.allSatisfy { $0.destination == destination } ? turns : []
    }

    /// 新しいものから順に、limit トークンに収まるだけ残す。
    /// 入らないときは、まず選択していた文を省き、それでも入らなければ、そこから古いものをすべて省く（話の途中だけが抜けないように）。
    /// 「それ」が指すことの多い直前の 1 往復だけは、質問と回答を縮めて残す
    static func fit(_ turns: [AskTurn], limit: Int) -> [AskTurn] {
        var rest = limit
        var kept: [AskTurn] = []
        for var turn in turns.reversed() {
            if tokens(turn) > rest { turn.selection = nil }
            if tokens(turn) > rest {
                guard kept.isEmpty, let short = shortened(turn, limit: rest) else { break }
                turn = short
            }
            rest -= tokens(turn)
            kept.append(turn)
        }
        return kept.reversed()
    }

    private static func shortened(_ turn: AskTurn, limit: Int) -> AskTurn? {
        let room = limit - overhead(turn)
        guard room >= 60 else { return nil }
        var turn = turn
        turn.question = clip(turn.question, to: room / 3)
        turn.answer = clip(turn.answer, to: room - tokens(turn.question))
        return turn
    }

    /// 長い文の中ほどを省く。続きを頼まれることがあるので、頭だけでなく終わりも残す
    static func clip(_ text: String, to limit: Int) -> String {
        guard tokens(text) > limit else { return text }
        let mark = "\n…\n"
        let room = max(0, limit - tokens(mark) - 2)
        let tail = room / 3
        return prefix(text, room - tail) + mark + String(prefix(String(text.reversed()), tail).reversed())
    }

    private static func prefix(_ text: String, _ limit: Int) -> String {
        // 3 倍して数え、端数の切り上げを重ねない
        var used = 0
        var end = text.startIndex
        while end < text.endIndex {
            used += text[end].unicodeScalars.reduce(0) { $0 + ($1.isASCII ? 1 : 3) }
            if used > limit * 3 { break }
            end = text.index(after: end)
        }
        return String(text[..<end])
    }
}
