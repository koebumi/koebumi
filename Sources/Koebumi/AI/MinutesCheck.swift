import Foundation

/// AI が書いた議事録を、書き起こしとメモに照らして確かめる
struct MinutesCheck {
    /// 根拠の番号もメモの番号もない行の扱い
    enum Unsupported: String, CaseIterable, Sendable {
        case drop, keep

        /// 普段の扱い。残した行は sources が空で fromNotes も false なので、画面で根拠がないと分かる。ここだけを変えれば、アプリと評価の両方が変わる
        static let standard = keep
    }

    /// 確かめて直したこと。評価で数える
    struct Report: Codable, Equatable, Sendable {
        /// 書いた根拠の番号の数と、そのうち、ない番号だった数
        var sources = 0
        var invalidSources = 0
        /// 根拠がなかった行（扱いにかかわらず、ここに残す）
        var unsupported: [String] = []
        var droppedOwners: [String] = []
        var droppedDues: [String] = []
        /// AI が書き落としたので、そのまま足したメモ
        var addedNotes: [String] = []
    }

    let prompt: MinutesPrompt
    let policy: Unsupported

    private let ids: Set<Int>
    private let order: [Int: Int]
    private let spoken: String
    private let speakers: Set<String>

    init(_ prompt: MinutesPrompt, policy: Unsupported = .standard) {
        self.prompt = prompt
        self.policy = policy
        let utterances = prompt.input.utterances
        ids = Set(utterances.map(\.id))
        order = Dictionary(utterances.enumerated().map { ($0.element.id, $0.offset) }, uniquingKeysWith: { a, _ in a })
        spoken = Self.normalize(utterances.map(\.text).joined(separator: "\n") + "\n" + prompt.input.notes)
        speakers = Set(utterances.compactMap { prompt.label($0.speaker) })
    }

    /// 途中のまとめ。ない番号だけを捨てる（次の段階が番号を引き継ぐので、ここで間違いを増やさない）
    func partial(_ draft: MinutesDraft, report: inout Report) -> MinutesDraft {
        var draft = draft
        func clean(_ lines: [MinutesDraft.Line]) -> [MinutesDraft.Line] {
            lines.map { line in
                var line = line
                line.sources = sources(line.sources, report: &report)
                return line
            }
        }
        draft.summary = clean(draft.summary)
        draft.decisions = clean(draft.decisions)
        draft.actions = clean(draft.actions)
        draft.openQuestions = clean(draft.openQuestions)
        draft.topics = draft.topics.map { .init(heading: $0.heading, points: clean($0.points)) }
        return draft
    }

    func minutes(_ draft: MinutesDraft, engine: String) -> (minutes: Minutes, report: Report) {
        var report = Report()
        /// 残す行だけを返す。同じ文の行は 1 つにし、根拠を合わせる
        func check(_ lines: [MinutesDraft.Line]) -> [MinutesDraft.Line] {
            var out: [MinutesDraft.Line] = []
            for var line in lines {
                line.text = Self.tidy(line.text)
                guard !line.text.isEmpty, !Self.saysNothing(line.text) else { continue }
                line.sources = sources(line.sources, report: &report)
                line.notes = line.notes.filter { prompt.noteLines.indices.contains($0 - 1) }
                if line.sources.isEmpty, line.notes.isEmpty, !comesFromNotes(line.text) {
                    report.unsupported.append(line.text)
                    if policy == .drop { continue }
                }
                if let i = out.firstIndex(where: { Self.normalize($0.text) == Self.normalize(line.text) }) {
                    out[i].sources = sorted(out[i].sources + line.sources)
                    out[i].notes += line.notes
                    out[i].owner = out[i].owner ?? line.owner
                    out[i].due = out[i].due ?? line.due
                } else {
                    out.append(line)
                }
            }
            return out
        }
        let summary = check(draft.summary), decisions = check(draft.decisions), actions = check(draft.actions), open = check(draft.openQuestions)
        var topics = draft.topics.map { MinutesDraft.Topic(heading: Self.tidy($0.heading), points: check($0.points)) }.filter { !$0.points.isEmpty }

        // メモは必ず議事録に入れる。AI が使ったと書いた番号と、ほぼ同じ文のどちらでも見つからないものを、そのまま足す
        let all = summary + decisions + actions + open + topics.flatMap(\.points)
        let used = Set(all.flatMap(\.notes)), texts = all.map(\.text)
        let missing = prompt.noteLines.enumerated().filter { i, note in !used.contains(i + 1) && !texts.contains { Self.covers($0, note) } }.map(\.element)
        if !missing.isEmpty {
            report.addedNotes = missing
            topics.append(.init(heading: prompt.foreignLanguage == nil ? "自分のメモ" : "My notes", points: missing.map { .init(text: $0) }))
        }

        func fromNotes(_ line: MinutesDraft.Line) -> Bool { !line.notes.isEmpty || comesFromNotes(line.text) }
        func plain(_ lines: [MinutesDraft.Line]) -> [Minutes.Line] { lines.map { .init(text: $0.text, sources: $0.sources, fromNotes: fromNotes($0)) } }
        let minutes = Minutes(
            title: Self.tidy(draft.title), summary: plain(summary), decisions: plain(decisions),
            actions: actions.map { action in
                let owner = action.owner.flatMap(owner), due = action.due.flatMap(due)
                if let was = action.owner, owner != was, !Self.isUndecided(was) { report.droppedOwners.append(was) }
                if let was = action.due, due == nil, !Self.isUndecided(was) { report.droppedDues.append(was) }
                return .init(task: action.text, owner: owner, due: due, sources: action.sources, fromNotes: fromNotes(action))
            },
            openQuestions: plain(open), topics: topics.map { .init(heading: $0.heading, points: plain($0.points)) }, engine: engine)
        return (minutes, report)
    }

    // MARK: - 根拠

    private func sources(_ numbers: [Int], report: inout Report) -> [Int] {
        report.sources += numbers.count
        report.invalidSources += numbers.count { !ids.contains($0) }
        return sorted(numbers.filter(ids.contains))
    }

    /// 重なりを除き、話した順に並べる
    private func sorted(_ numbers: [Int]) -> [Int] { Set(numbers).sorted { order[$0, default: 0] < order[$1, default: 0] } }

    /// 根拠の番号を書き忘れた行が、メモを写したものか
    private func comesFromNotes(_ text: String) -> Bool { prompt.noteLines.contains { Self.covers(text, $0) } }

    /// note の内容が text に入っているか。続く 2 文字の組の 7 割が入っていれば、同じ内容とみなす
    static func covers(_ text: String, _ note: String) -> Bool {
        let a = Array(normalize(note)), b = normalize(text)
        guard a.count > 1 else { return b.contains(String(a)) }
        let pairs = zip(a, a.dropFirst()).map { String([$0, $1]) }
        return pairs.count(where: b.contains) * 10 >= pairs.count * 7
    }

    // MARK: - 担当と期限

    /// 書き起こしかメモに出てくる名前だけを残す。何人もいるときは、出てくる人だけにする
    func owner(_ name: String) -> String? {
        let name = Self.tidy(name)
        guard !Self.isUndecided(name) else { return nil }
        if isKnown(name) { return name }
        let parts = name.split(separator: #/[、,，・\/／&＆と]|\s+and\s+/#).map { $0.trimmingCharacters(in: .whitespaces) }.filter { $0.count > 1 && isKnown($0) }
        return parts.isEmpty ? nil : parts.joined(separator: "、")
    }

    private func isKnown(_ name: String) -> Bool {
        // 「自分」「相手」は、話者として書き起こしに付いているときだけ使える
        if ["自分", "相手", "Me", "Them"].contains(name) { return speakers.contains(name) }
        let bare = Self.normalize(name.replacing(#/(?:さん|さま|様|くん|君|ちゃん|氏)$/#, with: ""))
        guard !bare.isEmpty else { return false }
        if spoken.contains(bare) { return true }
        // 辞書で直した名前は、聞き取られた形で出てくる
        return prompt.input.dictionary.contains { term in
            Self.normalize(term.term) == bare && term.heard.contains { !$0.isEmpty && spoken.contains(Self.normalize($0)) }
        }
    }

    /// 会議で言っていない日付や数字の入った期限は捨てる。言い方の違い（来週金曜・来週の金曜）は残す
    func due(_ text: String) -> String? {
        let text = Self.tidy(text)
        guard !Self.isUndecided(text) else { return nil }
        let normal = Self.normalize(text)
        let numbers = normal.matches(of: #/\d+/#).map { String($0.output) }, all = Set(spoken.matches(of: #/\d+/#).map { String($0.output) })
        guard numbers.allSatisfy(all.contains) else { return nil }
        let words = normal.filter { !("ぁ"..."ん").contains($0) && !$0.isNumber && $0.isLetter }
        return words.allSatisfy(spoken.contains) ? text : nil
    }

    // MARK: - 文

    private static func isUndecided(_ text: String) -> Bool {
        text.isEmpty || text.wholeMatch(of: #/[（(]?(?:未定|未確定|不明|なし|無し|特になし|担当なし|期限なし|担当者|担当者不明|話者不明|決まっていない|未記入|none|null|n\/a|unknown|tbd|undecided|-+|ー|—)[)）]?/#.ignoresCase()) != nil
    }

    /// 空の配列の代わりに書かれた「特になし」
    private static func saysNothing(_ text: String) -> Bool {
        isUndecided(text.trimmingCharacters(in: CharacterSet(charactersIn: "。.")))
    }

    /// 行の頭の箇条書きの記号と、行の終わりに書いてしまった番号を外す。
    /// 番号の間には必ず区切りを求める（省けるようにすると、長い数字の列の分け方を総当たりして、終わらなくなる）
    static func tidy(_ text: String) -> String {
        text.split(whereSeparator: \.isNewline).joined(separator: " ")
            .replacing(#/^\s*[-*・•]\s*/#, with: "")
            .replacing(#/\s*(?:[\[［【]\s*N?\d+(?:[\s,、]+N?\d+)*[\s,、]*[\]］】]\s*)+(?=[。.]?$)/#, with: "")
            .trimmingCharacters(in: .whitespaces)
    }

    /// 比べるための形。全角と半角、大文字と小文字、漢数字、空白と記号の違いをなくす
    static func normalize(_ text: String) -> String {
        JapaneseNumbers.arabize(text.precomposedStringWithCompatibilityMapping).lowercased().filter { $0.isLetter || $0.isNumber }
    }
}
