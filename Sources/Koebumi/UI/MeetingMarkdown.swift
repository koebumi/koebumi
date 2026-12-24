import Foundation

/// 会議を Markdown にする（コピーと .md の保存で使う）
enum MeetingMarkdown {
    /// includesTranscript が true なら、最後に書き起こしも付ける。議事録がまだなければ、メモ（と書き起こし）だけになる
    static func text(_ meeting: Meeting, _ content: MeetingContent, includesTranscript: Bool) -> String {
        var blocks = ["# " + line(meeting.displayTitle),
                      "\(relativeDate(meeting.start, now: .distantPast)) · \(meetingLength(meeting.duration))"]
        func section(_ title: String, _ lines: [String]) {
            guard !lines.isEmpty else { return }
            blocks.append("## " + title)
            blocks.append(lines.joined(separator: "\n"))
        }
        if let minutes = content.minutes {
            section(MinutesSection.summary.title, minutes.summary.map { item($0.text) })
            section(MinutesSection.decisions.title, minutes.decisions.map { item($0.text) })
            section(MinutesSection.actions.title, minutes.actions.map(action))
            section(MinutesSection.openQuestions.title, minutes.openQuestions.map { item($0.text) })
            let topics = minutes.topics.filter { !$0.points.isEmpty }
            if !topics.isEmpty {
                blocks.append("## " + MinutesSection.topics.title)
                for topic in topics {
                    if !topic.heading.isEmpty { blocks.append("### " + line(topic.heading)) }
                    blocks.append(topic.points.map { item($0.text) }.joined(separator: "\n"))
                }
            }
        }
        let notes = content.notes.trimmingCharacters(in: .whitespacesAndNewlines)
        if !notes.isEmpty { blocks += ["## " + t("メモ", "Notes"), notes] }
        if includesTranscript, !content.utterances.isEmpty {
            blocks.append("## " + t("書き起こし", "Transcript"))
            blocks += content.utterances.map { utterance in
                let head = [utterance.speaker.title, playbackTime(utterance.start)].filter { !$0.isEmpty }.joined(separator: " ")
                return "**\(head)** " + line(utterance.text)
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
        let details = [action.owner.map { t("担当: ", "Owner: ") + line($0) }, action.due.map { t("期限: ", "Due: ") + line($0) }]
            .compactMap { $0 }.joined(separator: t("、", ", "))
        return "- [ ] " + line(action.task) + (details.isEmpty ? "" : t("（\(details)）", " (\(details))"))
    }

    private static func item(_ text: String) -> String {
        let text = line(text)
        // 「- 」や「# 」で始まる文が、箇条書きの中でさらに箇条書きや見出しにならないようにする
        let marks = text.prefix { "#>-+*".contains($0) }
        return "- " + (!marks.isEmpty && text.dropFirst(marks.count).first == " " ? "\\" : "") + text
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
