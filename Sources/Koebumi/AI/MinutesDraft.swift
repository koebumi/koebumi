import Foundation

/// AI が書いた JSON を読み取ったもの。根拠の番号は、まだ確かめていない
struct MinutesDraft: Codable, Equatable, Sendable {
    struct Line: Codable, Equatable, Sendable {
        var text: String
        var owner: String?
        var due: String?
        var sources: [Int] = []
        /// 根拠になったメモの番号（1 から）
        var notes: [Int] = []
    }

    struct Topic: Codable, Equatable, Sendable {
        var heading: String
        var points: [Line]
    }

    var title = ""
    var summary: [Line] = []
    var decisions: [Line] = []
    var actions: [Line] = []
    var openQuestions: [Line] = []
    var topics: [Topic] = []

    var isEmpty: Bool { lines.isEmpty }

    var lines: [Line] { summary + decisions + actions + openQuestions + topics.flatMap(\.points) }

    init() {}

    /// 読めないか、議事録の形でなければ nil。スキーマを守らせられないサービスの返事のために、番号の書き方や足りない項目には緩くする
    init?(json: String) {
        guard let object = try? JSONSerialization.jsonObject(with: Data(Prompts.extractJSON(json).utf8)) as? [String: Any],
              ["summary", "decisions", "topics"].contains(where: { object[$0] is [Any] }) else { return nil }
        func text(_ value: Any?) -> String { (value as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }
        func lines(_ value: Any?, _ key: String = "text") -> [Line] {
            (value as? [Any] ?? []).compactMap { item in
                if let plain = item as? String { return text(plain).isEmpty ? nil : Line(text: text(plain)) }
                guard let item = item as? [String: Any], case let body = text(item[key] ?? item["text"]), !body.isEmpty else { return nil }
                func optional(_ key: String) -> String? { text(item[key]).isEmpty ? nil : text(item[key]) }
                return Line(text: body, owner: optional("owner"), due: optional("due"),
                            sources: Self.numbers(item["sources"]), notes: Self.numbers(item["notes"]))
            }
        }
        title = text(object["title"])
        summary = lines(object["summary"])
        decisions = lines(object["decisions"])
        actions = lines(object["actions"], "task")
        openQuestions = lines(object["openQuestions"])
        topics = (object["topics"] as? [[String: Any]] ?? []).map { Topic(heading: text($0["heading"]), points: lines($0["points"])) }
    }

    /// 12、"12"、"[12]"、"N1"、"12, 15" のどれでも読む
    private static func numbers(_ value: Any?) -> [Int] {
        let items = value as? [Any] ?? value.map { [$0] } ?? []
        return items.flatMap { item -> [Int] in
            if let n = item as? Int { return [n] }
            return (item as? String ?? "").matches(of: #/\d+/#).compactMap { Int($0.output) }
        }
    }

    /// 次の段階のまとめに渡す文
    var outline: String {
        func mark(_ line: Line) -> String {
            "- " + MinutesPrompt.plain(line.text) + (line.owner.map { "（担当: \(MinutesPrompt.plain($0))）" } ?? "") + (line.due.map { "（期限: \(MinutesPrompt.plain($0))）" } ?? "")
                + " [" + line.sources.map(String.init).joined(separator: ", ") + "]"
                + (line.notes.isEmpty ? "" : " メモ " + line.notes.map { "N\($0)" }.joined(separator: ", "))
        }
        var sections: [(String, [Line])] = [("要点", summary), ("決まったこと", decisions), ("やること", actions), ("決まらなかったこと", openQuestions)]
        sections += topics.map { ("話題: " + MinutesPrompt.plain($0.heading), $0.points) }
        return sections.filter { !$0.1.isEmpty }.map { "\($0.0)\n" + $0.1.map(mark).joined(separator: "\n") }.joined(separator: "\n")
    }

    /// AI にまとめさせられないときに、そのままつなぐ
    static func joined(_ drafts: [MinutesDraft]) -> MinutesDraft {
        var out = MinutesDraft()
        out.title = drafts.first { !$0.title.isEmpty }?.title ?? ""
        for draft in drafts {
            out.summary += draft.summary
            out.decisions += draft.decisions
            out.actions += draft.actions
            out.openQuestions += draft.openQuestions
            out.topics += draft.topics
        }
        return out
    }
}
