import Foundation

/// 会議を Markdown にする（コピーと .md の保存で使う）
enum MeetingMarkdown {
    /// includesTranscript が true なら、最後に書き起こしも付ける。議事録がまだなければ、メモ（と書き起こし）だけになる
    static func text(_ meeting: Meeting, _ content: MeetingContent, includesTranscript: Bool) -> String {
        var blocks = ["# " + inline(meeting.displayTitle),
                      "\(relativeDate(meeting.start, now: .distantPast)) · \(meetingLength(meeting.duration))"]
        if !meeting.missed.isEmpty {
            blocks.append(t("書き起こせなかったところ: ", "Parts that couldn’t be transcribed: ") + meeting.missed.sorted { $0.start < $1.start }.map(\.label).joined(separator: t("、", ", ")))
        }
        // 画面と同じく、なくなった発言を指す番号は数えない
        let known = Set(content.utterances.map(\.id))
        func unsupported(_ sources: [Int], _ fromNotes: Bool) -> String {
            fromNotes || sources.contains(where: known.contains) ? "" : t("（根拠なし）", " (no source)")
        }
        func item(_ line: Minutes.Line) -> String { "- " + block(line.text) + unsupported(line.sources, line.fromNotes) }
        func section(_ title: String, _ lines: [String]) {
            guard !lines.isEmpty else { return }
            blocks.append("## " + title)
            blocks.append(lines.joined(separator: "\n"))
        }
        if let minutes = content.minutes {
            // 受け取った人には、画面の知らせが見えない
            if minutes.isJoinedOnly {
                blocks.append(t("この議事録は、部分ごとに書いたものをつないだだけです。途中で変わった決定の、前のほうが残っていることがあります。",
                                "These minutes were written in parts and just joined together. A decision that changed later may still appear in its earlier form."))
            }
            section(MinutesSection.summary.title, minutes.summary.map(item))
            section(MinutesSection.decisions.title, minutes.decisions.map(item))
            section(MinutesSection.actions.title, minutes.actions.map { action($0) + unsupported($0.sources, $0.fromNotes) })
            section(MinutesSection.openQuestions.title, minutes.openQuestions.map(item))
            let topics = minutes.topics.filter { !$0.points.isEmpty }
            if !topics.isEmpty {
                blocks.append("## " + MinutesSection.topics.title)
                for topic in topics {
                    if !topic.heading.isEmpty { blocks.append("### " + inline(topic.heading)) }
                    blocks.append(topic.points.map(item).joined(separator: "\n"))
                }
            }
        }
        let notes = content.notes.trimmingCharacters(in: .whitespacesAndNewlines)
        if !notes.isEmpty { blocks += ["## " + t("メモ", "Notes"), notes] }
        let transcript = TranscriptItem.items(TranscriptRow.rows(content.utterances), missed: meeting.missed)
        if includesTranscript, !transcript.isEmpty {
            blocks.append("## " + t("書き起こし", "Transcript"))
            blocks += transcript.map { entry in
                guard case .row(let row) = entry else {
                    guard case .missed(_, let missed) = entry else { return "" }
                    return "*" + t("書き起こせなかったところ ", "Couldn’t be transcribed: ") + missed.label + "*"
                }
                let utterance = row.utterance
                let head = [utterance.speaker.title, playbackTime(utterance.start)].filter { !$0.isEmpty }.joined(separator: " ")
                return "**\(head)** " + inline(utterance.text)
            }
        }
        return blocks.joined(separator: "\n\n") + "\n"
    }

    /// 保存するときのファイル名の案。フォルダの区切りなど、名前に使えない文字を除く
    static func fileName(_ meeting: Meeting) -> String {
        let name = line(meeting.displayTitle).map { "/:\\".contains($0) ? "-" : String($0) }.joined()
            .trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        return (name.isEmpty ? "Koebumi" : String(name.prefix(80))) + ".md"
    }

    private static func action(_ action: Minutes.Action) -> String {
        // 会議の文で確かめられなかった担当と期限は、書き出した先でも分かるようにする
        func mark(_ isUnconfirmed: Bool) -> String { isUnconfirmed ? t("〔要確認〕", " [unconfirmed]") : "" }
        let details = [action.owner.map { t("担当: ", "Owner: ") + inline($0) + mark(action.isOwnerUnconfirmed) }, action.due.map { t("期限: ", "Due: ") + inline($0) + mark(action.isDueUnconfirmed) }]
            .compactMap { $0 }.joined(separator: t("、", ", "))
        return "- [ ] " + inline(action.task) + (details.isEmpty ? "" : t("（\(details)）", " (\(details))"))
    }

    /// 段落や箇条書きの先頭に置く文。「- 」「# 」「1. 」「---」などで始まっていても、箇条書きや見出しや線にならないようにする
    private static func block(_ text: String) -> String {
        let text = line(text)
        let escaped = inline(text)
        func endsMark(_ rest: Substring) -> Bool { rest.isEmpty || rest.first == " " }
        let digits = text.prefix { $0.isASCII && $0.isNumber }
        if !digits.isEmpty, let mark = text.dropFirst(digits.count).first, mark == "." || mark == ")", endsMark(text.dropFirst(digits.count + 1)) {
            return digits + "\\" + escaped.dropFirst(digits.count)
        }
        let isRule = text.filter { $0 != " " }.count >= 3 && text.allSatisfy { $0 == "-" || $0 == " " }
        let isHeading = text.hasPrefix("#") && endsMark(text.drop { $0 == "#" })
        let isItem = (text.hasPrefix("-") || text.hasPrefix("+")) && endsMark(text.dropFirst())
        return (isRule || isHeading || isItem || text.hasPrefix(">") ? "\\" : "") + escaped
    }

    /// 文の中の、書式になる文字を打ち消す。型の名前（List<String>）や変数の名前が消えたり、文の途中が斜体になったりしないようにする
    private static func inline(_ text: String) -> String {
        let characters = Array(line(text))
        func isWord(_ i: Int) -> Bool { characters.indices.contains(i) && (characters[i].isLetter || characters[i].isNumber) }
        return characters.enumerated().map { i, c in
            switch c {
            case "\\", "`", "*", "<", "[", "~": return "\\" + String(c)
            // 語の中の _（file_name）は書式にならないので、読みやすいまま残す
            case "_": return isWord(i - 1) && isWord(i + 1) ? "_" : "\\_"
            // &amp; のような書き方だけが、別の文字に変わる
            case "&": return isWord(i + 1) || characters.dropFirst(i + 1).first == "#" ? "\\&" : "&"
            default: return String(c)
            }
        }.joined()
    }

    /// 1 行にする
    private static func line(_ text: String) -> String {
        text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.joined(separator: " ")
    }
}

/// 議事録の項目。画面と Markdown で同じ見出しを使う
enum MinutesSection {
    case summary, decisions, actions, openQuestions, topics

    var title: String {
        switch self {
        case .summary: return t("要点", "Summary")
        case .decisions: return t("決まったこと", "Decisions")
        case .actions: return t("やること", "Action items")
        case .openQuestions: return t("決まらなかったこと", "Open questions")
        case .topics: return t("話したこと", "Discussion")
        }
    }
}

/// 会議の長さ。「1時間5分」「42分」
func meetingLength(_ seconds: TimeInterval) -> String {
    let minutes = Int((seconds.isFinite ? max(0, seconds) : 0) / 60)
    if minutes < 1 { return t("1分未満", "Under 1 min") }
    let h = minutes / 60, m = minutes % 60
    if h == 0 { return t("\(m)分", "\(m) min") }
    return m == 0 ? t("\(h)時間", "\(h) hr") : t("\(h)時間\(m)分", "\(h) hr \(m) min")
}
