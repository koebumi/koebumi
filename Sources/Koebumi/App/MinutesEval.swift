import Foundation

/// 議事録の採点。正解の語が入っているかで数えるので、外れと余計な行は、最後に目で読んで確かめる
enum MinutesEval {
    /// 正解の 1 項目
    struct Item: Codable, Equatable {
        var id: String
        /// すべての組について、どれか 1 つの語が入っていれば、この項目を書いた行とみなす
        var match: [[String]]
        /// やることの担当。どれか 1 つと合えば正解。nil なら、担当は決まっていない（書いていたら誤り）
        var owner: [String]?
        var due: [String]?
        /// 根拠として正しい発言の番号
        var sources: [Int]?
        /// 書いても書かなくてもよい
        var optional: Bool?
    }

    /// 書いてはいけないこと
    struct Forbidden: Codable, Equatable {
        var id: String
        var match: [[String]]
        /// 調べる場所（decisions・actions・summary・openQuestions・topics・title）。なければ全部
        var `in`: [String]?
        /// この語があれば、否定や経緯として書いたものなので、誤りにしない
        var unless: [String]?
    }

    struct Gold: Codable, Equatable {
        var decisions: [Item]
        var actions: [Item]
        var openQuestions: [Item]
        /// 要点に必ず入るべきこと
        var summary: [Item]
        var forbidden: [Forbidden]
    }

    struct Case: Decodable {
        var id: String
        var transcript: MinutesCommand.Transcript
        var gold: Gold

        enum CodingKeys: String, CodingKey { case id, gold }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            id = try c.decode(String.self, forKey: .id)
            gold = try c.decode(Gold.self, forKey: .gold)
            transcript = try MinutesCommand.Transcript(from: decoder)
        }
    }

    struct Count: Codable, Equatable {
        var hit = 0
        var of = 0

        static func += (a: inout Self, b: Self) {
            a.hit += b.hit
            a.of += b.of
        }
    }

    struct Grade: Codable, Equatable {
        var decisions = Count()
        var actions = Count()
        var openQuestions = Count()
        /// 要点の欄に書けた数と、議事録のどこかに書けた数
        var summary = Count()
        var mentioned = Count()
        /// 拾えたやることのうち、担当・期限が合っていた数（決まっていないものを空にした場合も含む）
        var owners = Count()
        var dues = Count()
        /// 決まったこと・やることの欄に、正解にない行を書いた数
        var extraDecisions = 0
        var extraActions = 0
        /// 書いてはいけないことを書いた数
        var forbidden = 0
        /// 拾えた項目の行に付いた根拠の番号のうち、正しい発言を指していた数
        var sources = Count()
        /// 拾えた項目の行のうち、正しい発言を 1 つ以上指していた数
        var supported = Count()
        var problems: [String] = []

        mutating func add(_ b: Grade) {
            decisions += b.decisions
            actions += b.actions
            openQuestions += b.openQuestions
            summary += b.summary
            mentioned += b.mentioned
            owners += b.owners
            dues += b.dues
            extraDecisions += b.extraDecisions
            extraActions += b.extraActions
            forbidden += b.forbidden
            sources += b.sources
            supported += b.supported
        }
    }

    private struct Written {
        var text: String
        var owner: String?
        var due: String?
        var sources: [Int]
    }

    static func grade(_ minutes: Minutes, _ c: Case) -> Grade {
        var grade = Grade()
        let plain: ([Minutes.Line]) -> [Written] = { $0.map { Written(text: $0.text, sources: $0.sources) } }
        let decisions = plain(minutes.decisions), open = plain(minutes.openQuestions), summary = plain(minutes.summary)
        let topics = plain(minutes.topics.flatMap(\.points))
        let actions = minutes.actions.map { Written(text: $0.task, owner: $0.owner, due: $0.due, sources: $0.sources) }
        let everything = decisions + actions + open + summary + topics

        /// 1 つの欄を採点し、正解に当たらなかった行を返す
        func check(_ name: String, _ gold: [Item], _ lines: [Written], _ count: WritableKeyPath<Grade, Count>) -> [Written] {
            var matched = Set<Int>()
            for item in gold {
                // 担当や期限の語は、行の文に書かれることもある
                let found = lines.indices.filter { matches([lines[$0].text, lines[$0].owner, lines[$0].due].compactMap { $0 }.joined(separator: " "), item.match) }
                matched.formUnion(found)
                let isOptional = item.optional == true
                if !isOptional { grade[keyPath: count].of += 1 }
                guard let first = found.first else {
                    if !isOptional { grade.problems.append("missed \(name) \(item.id)" + (everything.contains { matches($0.text, item.match) } ? " (written elsewhere)" : "")) }
                    continue
                }
                if !isOptional { grade[keyPath: count].hit += 1 }
                if count == \.actions {
                    compare("owner", item.owner, found.compactMap { lines[$0].owner }, item, \.owners)
                    compare("due", item.due, found.compactMap { lines[$0].due }, item, \.dues)
                }
                if let sources = item.sources.map(Set.init) {
                    let cited = Set(found.flatMap { lines[$0].sources })
                    grade.sources += Count(hit: cited.intersection(sources).count, of: cited.count)
                    grade.supported += Count(hit: cited.isDisjoint(with: sources) ? 0 : 1, of: 1)
                    if cited.isDisjoint(with: sources) { grade.problems.append("wrong sources \(item.id): \(cited.sorted()) for \(lines[first].text)") }
                }
            }
            return lines.indices.filter { !matched.contains($0) }.map { lines[$0] }
        }

        func compare(_ name: String, _ gold: [String]?, _ written: [String], _ item: Item, _ count: WritableKeyPath<Grade, Count>) {
            let isRight = gold.map { gold in written.contains { w in gold.contains { matches(w, [[$0]]) } } } ?? written.isEmpty
            grade[keyPath: count] += Count(hit: isRight ? 1 : 0, of: 1)
            if !isRight { grade.problems.append("wrong \(name) \(item.id): \(written.isEmpty ? "—" : written.joined(separator: "|")), expected \(gold?.first ?? "—")") }
        }

        let extraDecisions = check("decision", c.gold.decisions, decisions, \.decisions)
        let extraActions = check("action", c.gold.actions, actions, \.actions)
        _ = check("open", c.gold.openQuestions, open, \.openQuestions)
        _ = check("summary", c.gold.summary, summary, \.summary)
        for item in c.gold.summary { grade.mentioned += Count(hit: everything.contains { matches($0.text, item.match) } ? 1 : 0, of: 1) }
        grade.extraDecisions = extraDecisions.count
        grade.extraActions = extraActions.count
        grade.problems += extraDecisions.map { "extra decision: \($0.text)" } + extraActions.map { "extra action: \($0.text) (\($0.owner ?? "—"), \($0.due ?? "—"))" }

        let places = ["title": [Written(text: minutes.title, sources: [])], "decisions": decisions, "actions": actions, "openQuestions": open, "summary": summary, "topics": topics]
        for item in c.gold.forbidden {
            let lines = (item.in ?? places.keys.sorted()).flatMap { places[$0] ?? [] }
            for line in lines where matches(line.text, item.match) && !(item.unless ?? []).contains(where: { matches(line.text, [[$0]]) }) {
                grade.forbidden += 1
                grade.problems.append("forbidden \(item.id): \(line.text)")
            }
        }
        return grade
    }

    static func matches(_ text: String, _ groups: [[String]]) -> Bool {
        let text = MinutesCheck.normalize(text)
        return groups.allSatisfy { $0.contains { text.contains(MinutesCheck.normalize($0)) } }
    }
}

extension MinutesEval.Grade {
    /// 1 行にした成績
    var line: String {
        func show(_ c: MinutesEval.Count) -> String { "\(c.hit)/\(c.of)" }
        return "decisions \(show(decisions)) +\(extraDecisions)  actions \(show(actions)) +\(extraActions) (owner \(show(owners)) due \(show(dues)))"
            + "  open \(show(openQuestions))  summary \(show(summary)) (anywhere \(show(mentioned)))  forbidden \(forbidden)"
            + "  sources \(show(sources)) lines \(show(supported))"
    }
}
