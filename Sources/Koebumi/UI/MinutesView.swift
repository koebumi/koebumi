import SwiftUI

/// AI が書いた議事録。各行の右の時刻を押すと、根拠になった発言をその場で読める
struct MinutesView: View {
    var minutes: Minutes
    let document: MeetingDocument
    /// 「書き起こし」の、この発言へ移る
    var show: (Int) -> Void
    @Environment(\.meetingsPreview) private var preview
    @State private var opened: Set<String> = []

    var body: some View {
        VStack(alignment: .leading, spacing: 28) {
            lines(.summary, minutes.summary)
            lines(.decisions, minutes.decisions)
            if !minutes.actions.isEmpty {
                section(.actions) {
                    ForEach(Array(minutes.actions.enumerated()), id: \.offset) { i, action in
                        line("actions-\(i)", action.task, details: Self.details(action), sources: action.sources, fromNotes: action.fromNotes, symbol: "circle")
                    }
                }
            }
            lines(.openQuestions, minutes.openQuestions)
            let topics = minutes.topics.enumerated().filter { !$0.element.points.isEmpty }
            if !topics.isEmpty {
                section(.topics) {
                    ForEach(topics, id: \.offset) { i, topic in
                        VStack(alignment: .leading, spacing: 9) {
                            if !topic.heading.isEmpty {
                                Text(topic.heading)
                                    .font(.ui(14, .semibold))
                                    .foregroundStyle(Palette.text)
                                    .accessibilityAddTraits(.isHeader)
                            }
                            ForEach(Array(topic.points.enumerated()), id: \.offset) { j, point in
                                line("topics-\(i)-\(j)", point.text, sources: point.sources, fromNotes: point.fromNotes)
                            }
                        }
                        .padding(.top, i == topics.first?.offset ? 0 : 8)
                    }
                }
            }
            Text(footer)
                .font(.ui(12))
                .foregroundStyle(Palette.textTertiary)
                .lineSpacing(2)
                .fixedSize(horizontal: false, vertical: true)
        }
        .onAppear { if let line = preview?.openedLine { opened = [line] } }
        .onChange(of: minutes) { opened = [] }
    }

    private var footer: String {
        let date = relativeDate(minutes.date)
        let by = minutes.engine.isEmpty ? t("\(date) に作成。", "Written \(date). ") : t("\(date) に \(minutes.engine) が作成。", "Written by \(minutes.engine), \(date). ")
        return by + t("間違いが入ることがあるので、大事なところは右の時刻を押して元の発言を確かめてください。",
                      "It can contain mistakes. Press the time on the right of a line to check what was actually said.")
    }

    @ViewBuilder
    private func lines(_ kind: MinutesSection, _ items: [Minutes.Line]) -> some View {
        if !items.isEmpty {
            section(kind) {
                ForEach(Array(items.enumerated()), id: \.offset) { i, item in line("\(kind)-\(i)", item.text, sources: item.sources, fromNotes: item.fromNotes) }
            }
        }
    }

    private func section<Content: View>(_ kind: MinutesSection, @ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 11) {
            Text(kind.title)
                .font(.ui(17, .medium))
                .foregroundStyle(Palette.text)
                .accessibilityAddTraits(.isHeader)
            content()
        }
    }

    /// 担当と期限を 1 つの文につなぐ。印だけが次の行に離れないように、欄ごとに分けずに折り返す
    private static func details(_ action: Minutes.Action) -> MinutesDetails? {
        let parts = [action.owner.map { (t("担当: ", "Owner: ") + $0, action.isOwnerUnconfirmed) }, action.due.map { (t("期限: ", "Due: ") + $0, action.isDueUnconfirmed) }].compactMap { $0 }
        guard !parts.isEmpty else { return nil }
        let text = parts.enumerated().reduce(Text("")) { text, part in
            let (value, isUnconfirmed) = part.element
            let mark = isUnconfirmed ? Text("\u{00A0}\u{00A0}" + t("要確認", "Check")).font(.ui(11.5, .medium)).foregroundStyle(Palette.warning) : Text(verbatim: "")
            return Text("\(text)\(part.offset > 0 ? "  ·  " : "")\(value)\(mark)")
        }
        guard parts.contains(where: \.1) else { return MinutesDetails(text: text) }
        let reason = t("会議の文に見つかりませんでした。元の発言を確かめてください", "Not found in what was said. Check the transcript")
        return MinutesDetails(text: text, help: reason, spoken: parts.map { $0.0 + ($0.1 ? t("（要確認。\(reason)）", " (\(reason))") : "") }.joined(separator: t("、", ", ")))
    }

    private func line(_ id: String, _ text: String, details: MinutesDetails? = nil, sources: [Int], fromNotes: Bool, symbol: String? = nil) -> some View {
        MinutesLineView(text: text, details: details, symbol: symbol, sources: document.sources(sources), fromNotes: fromNotes,
                        isOpen: opened.contains(id), toggle: { withMotion(.reveal) { opened.formSymmetricDifference([id]) } }, show: show)
    }
}

/// やることの行の下に出す、担当と期限
private struct MinutesDetails {
    var text: Text
    /// 「要確認」の理由。印がなければ ""
    var help = ""
    /// 印があるときに、VoiceOver が読む文
    var spoken: String?
}

private struct MinutesLineView: View {
    var text: String
    var details: MinutesDetails?
    /// 行頭の記号。nil なら点
    var symbol: String?
    var sources: [Utterance]
    /// 自分のメモが根拠に入っている行
    var fromNotes: Bool
    var isOpen: Bool
    var toggle: () -> Void
    var show: (Int) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Group {
                    if let symbol {
                        Image(systemName: symbol).font(.system(size: 10, weight: .medium)).foregroundStyle(Palette.textSecondary)
                    } else {
                        Text("•").font(.ui(14)).foregroundStyle(Palette.textTertiary)
                    }
                }
                .frame(width: 12)
                .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(text)
                        .font(.ui(14))
                        .foregroundStyle(Palette.text)
                        .lineSpacing(4)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                    if let details {
                        details.text
                            .font(.ui(12.5))
                            .foregroundStyle(Palette.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .help(details.help)
                            .accessibilityLabel(details.spoken.map { Text($0) } ?? details.text)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                origin
            }
            if isOpen, !sources.isEmpty { quotes.transition(.entrance(y: -4)) }
        }
    }

    @ViewBuilder
    private var origin: some View {
        if let first = sources.first {
            SourceButton(time: playbackTime(first.start), count: sources.count, isOpen: isOpen, action: toggle)
        } else if fromNotes {
            Text(t("メモから", "From notes")).font(.ui(11.5)).foregroundStyle(Palette.textTertiary).padding(.trailing, 7)
        } else {
            Text(t("根拠なし", "No source")).font(.ui(11.5)).foregroundStyle(Palette.textSecondary).padding(.trailing, 7)
                .help(t("AI が、元になった発言を示せなかった行です。書き起こしで確かめてください", "The AI could not point to what was said. Check the transcript"))
        }
    }

    private var quotes: some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(sources) { utterance in
                HStack(alignment: .top, spacing: 10) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text([utterance.speaker.title, playbackTime(utterance.start)].filter { !$0.isEmpty }.joined(separator: "  "))
                            .font(.ui(12, .medium).monospacedDigit())
                            .foregroundStyle(Palette.textSecondary)
                        Text(utterance.text)
                            .font(.ui(13))
                            .foregroundStyle(Palette.text)
                            .lineSpacing(3)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    IconButton(symbol: "arrow.right", help: t("書き起こしのこの位置を見る", "Show in the transcript"), size: 24) { show(utterance.id) }
                }
            }
        }
        .padding(.leading, 14)
        .padding(.trailing, 6)
        .padding(.vertical, 11)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Palette.card))
        .padding(.leading, 22)
    }
}

/// 根拠の発言を開くボタン。最初の発言の時刻を出す
private struct SourceButton: View {
    var time: String
    var count: Int
    var isOpen: Bool
    var action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Text(count > 1 ? "\(time) +\(count - 1)" : time).monospacedDigit()
                Image(systemName: "chevron.down").font(.system(size: 8, weight: .bold)).rotationEffect(.degrees(isOpen ? 180 : 0))
            }
            .font(.ui(11.5, .medium))
            .foregroundStyle(hovering || isOpen ? Palette.text : Palette.textSecondary)
            .padding(.horizontal, 7)
            .frame(height: 22)
            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(hovering || isOpen ? Palette.selection : Palette.hover))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .fixedSize()
        .onHover { hovering = $0 }
        .motion(.hover, value: hovering)
        .help(t("元の発言を見る", "Show what was said"))
        .accessibilityLabel(t("元の発言を見る。\(time) から \(count) 件", "Show what was said, from \(time), \(count) in total"))
        .accessibilityValue(isOpen ? t("開いています", "Expanded") : t("閉じています", "Collapsed"))
    }
}
