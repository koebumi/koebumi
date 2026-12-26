import SwiftUI

// 書き起こしの行の見た目。大きいページ（録音中・終わった会議）と、端の窓で、同じ決まりにそろえる

extension EnvironmentValues {
    /// 画像の書き出しで、仮の文が伸びる途中を描くときの、前の文
    @Entry var draftBefore: String?
}

/// 誰の声か。相手が何人いても、名前と自分かどうかだけで見た目を決める
struct TranscriptVoice: Equatable {
    var id: String
    /// 空なら、誰の声かが分からない（対面の会議）。名前も地も出さない
    var name: String
    var isMine: Bool

    init(_ speaker: Utterance.Speaker) { (id, name, isMine) = (speaker.rawValue, speaker.title, speaker == .me) }
}

/// 続けて話した発言を 1 つのまとまりに見せるための、行の位置
struct TranscriptPlace: Identifiable, Equatable {
    var item: TranscriptItem
    /// まとまりの始めと終わり
    var starts = true
    var ends = true
    var id: AnyHashable { item.id }

    /// 誰の声か分からない会議では、全部が 1 つのまとまりになり、時刻が始めにしか出ない。これだけたつごとに分ける（秒）
    static let unnamedLength: TimeInterval = 60

    static func places(_ items: [TranscriptItem]) -> [TranscriptPlace] {
        var places: [TranscriptPlace] = [], last: TranscriptVoice?, began: TimeInterval = 0
        places.reserveCapacity(items.count)
        for item in items {
            let voice = item.voice
            let continues = voice != nil && voice == last && !(voice!.name.isEmpty && item.start - began >= unnamedLength)
            if continues { places[places.count - 1].ends = false } else { began = item.start }
            places.append(TranscriptPlace(item: item, starts: !continues))
            last = voice
        }
        return places
    }
}

extension TranscriptItem {
    /// 書き起こせなかったところは nil。前後の発言を、同じ人でも別のまとまりにする
    var voice: TranscriptVoice? {
        switch self {
        case .row(let row): TranscriptVoice(row.utterance.speaker)
        case .draft(let row, _): TranscriptVoice(row.speaker)
        case .missed: nil
        }
    }
}

enum TranscriptStyle {
    /// 自分の発言の地。Palette.card は、暗いほうで窓の地との差が足りない
    static let mine = Color.dynamic(0xf1f3f5, 0x292a2f)
    static let time: CGFloat = 44
    /// 時刻の右の端から、文の左の端まで
    static let gutter: CGFloat = 4, inset: CGFloat = 12
    static let radius: CGFloat = 12
    /// 狭い窓
    static let compactInset: CGFloat = 14, compactGap: CGFloat = 9
    /// 13.5 pt の字を、21.6 pt の行に置く
    static let compactLeading: CGFloat = 5.6
}

/// 文。仮の文も確定した文も、同じ字・行の間・色で置く。大きいページでは、仮の文を終わりの印で見分ける（薄い字は、いちばん読みたい今の話が読みにくい）
private struct TranscriptText: View {
    var text: String
    var isMine: Bool
    var isDraft = false
    var mark: TranscriptMark?
    /// 仮の文から替わったばかりの発言で、前に出ていた文
    var old: String?
    /// 読み返している間は、字を動かさない
    var isStill = false
    @Environment(\.isCompactTranscript) private var isCompact
    @Environment(\.askedQuestions) private var asked
    /// 仮の文から替わった行は、出たときの文と比べる。後から old が消えても、動きを途中で止めない
    @State private var start: String?

    init(text: String, isMine: Bool, isDraft: Bool = false, mark: TranscriptMark? = nil, old: String? = nil, isStill: Bool = false) {
        (self.text, self.isMine, self.isDraft, self.mark, self.old, self.isStill) = (text, isMine, isDraft, mark, old, isStill)
        _start = State(initialValue: old)
    }

    private var ground: Color { isMine && !isCompact ? TranscriptStyle.mine : Palette.panel }
    /// 答えを考えている質問の範囲
    private var question: Range<Int>? {
        guard isCompact, !isDraft, !isMine, let found = asked.lazy.compactMap({ text.range(of: $0) }).first else { return nil }
        return text.distance(from: text.startIndex, to: found.lowerBound)..<text.distance(from: text.startIndex, to: found.upperBound)
    }

    var body: some View {
        (mark.map { Text($0.highlighted(text)) } ?? Text(verbatim: text))
            .font(.ui(isCompact ? 13.5 : 14.5))
            .lineSpacing(isCompact ? TranscriptStyle.compactLeading : 6)
            .foregroundStyle(!isCompact ? Palette.text : isMine ? Palette.textSecondary : EdgePalette.say)
            .fixedSize(horizontal: false, vertical: true)
            .overlayPreferenceValue(Text.LayoutKey.self) { layouts in
                if let layout = layouts.first, isDraft || start != nil {
                    FreshInkVeil(text: text, layout: layout, ground: ground, old: isDraft ? old : start, isStill: isStill,
                                 hasMark: isDraft && !isCompact, losesMark: !isDraft && !isCompact && start?.isEmpty == false)
                }
            }
            .backgroundPreferenceValue(Text.LayoutKey.self) { layouts in
                if let layout = layouts.first, let question { QuestionMark(text: layout, range: question) }
            }
            .padding(.vertical, isCompact ? TranscriptStyle.compactLeading / 2 : 0)
    }
}

/// 答えを考えている質問の、緑の地。左から付く
private struct QuestionMark: View {
    var text: Text.LayoutKey.Value.Element
    var range: Range<Int>

    var body: some View {
        GeometryReader { place in
            let origin = place[text.origin]
            ForEach(Array(text.layout.lineRects(range).enumerated()), id: \.offset) { _, line in
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(EdgePalette.question)
                    .frame(width: line.width, height: line.height)
                    .edgePlays(.answer, 0.5, onAppear: true, wipes: true) { EdgeLook(wipe: EdgeEase.out($0 / 0.5)) }
                    .offset(x: origin.x + line.minX, y: origin.y + line.minY)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// 文が変わったときは、ここだけを描き直す
private struct DraftLineText: View {
    @ObservedObject var line: MeetingDrafts.Line
    var isMine: Bool
    /// 前に出ていた文。空なら、全部の字が新しい。nil なら、今の文を初めから出ていたものとする
    var old: String?
    var isStill: Bool
    @Environment(\.draftBefore) private var before
    var body: some View { TranscriptText(text: line.text, isMine: isMine, isDraft: true, old: old ?? before, isStill: isStill) }
}

/// 書き起こしの 1 行。発言、仮の文、書き起こせなかったところ
struct TranscriptItemView: View {
    var place: TranscriptPlace
    var mark: TranscriptMark?
    /// 替わる前の仮の文。新しい行では空
    var draft: String?
    var isStill = false
    @Environment(\.isCompactTranscript) private var isCompact

    var body: some View {
        switch place.item {
        case .row(let row):
            line(TranscriptVoice(row.utterance.speaker), row.utterance.start, id: row.id, copies: row.utterance.text) {
                TranscriptText(text: row.utterance.text, isMine: row.utterance.speaker == .me, mark: mark, old: draft, isStill: isStill).textSelection(.enabled)
            }
            .accessibilityElement(children: .ignore)
            // 名前を省いた行でも、読み上げでは話し手を付ける
            .accessibilityLabel([row.utterance.speaker.title, row.utterance.text].filter { !$0.isEmpty }.joined(separator: "、"))
            .accessibilityValue(playbackTime(row.utterance.start))
            .accessibilityAction(named: t("この発言をコピー", "Copy this remark")) { TranscriptCopyButton.copy(row.utterance.text) }
        case .draft(let row, _):
            line(TranscriptVoice(row.speaker), row.start, id: nil, copies: nil) { DraftLineText(line: row.line, isMine: row.speaker == .me, old: draft, isStill: isStill) }
                // 1 秒に何度も変わる文は読み上げない。確定した発言だけを読める
                .accessibilityHidden(true)
        case .missed(_, let missed):
            MissedRowView(missed: missed)
                .padding(.leading, isCompact ? 0 : TranscriptStyle.time + TranscriptStyle.gutter + TranscriptStyle.inset)
                .padding(.top, isCompact ? TranscriptStyle.compactGap : 14)
        }
    }

    @ViewBuilder
    private func line(_ voice: TranscriptVoice, _ start: TimeInterval, id: Int?, copies text: String?, @ViewBuilder content: () -> some View) -> some View {
        if isCompact {
            // 端の窓では、左にそろえた地の文だけにする。自分の発言は、字の濃さで見分ける
            content().frame(maxWidth: .infinity, alignment: .leading).padding(.top, TranscriptStyle.compactGap)
        } else {
            PageTranscriptLine(id: id, voice: voice, start: start, starts: place.starts, ends: place.ends, isCurrent: mark?.current != nil, copies: text, content: content)
        }
    }
}

/// 大きいページの行。左に時刻、まとまりの上に名前、自分の発言だけ薄い地
private struct PageTranscriptLine<Content: View>: View {
    var id: Int?
    var voice: TranscriptVoice
    var start: TimeInterval
    var starts: Bool
    var ends: Bool
    /// 検索で、今いる発言
    var isCurrent: Bool
    /// コピーする文。仮の文では nil
    var copies: String?
    @ViewBuilder var content: Content
    @State private var hovering = false
    @Environment(\.meetingsPreview) private var preview
    @Environment(\.highlightedAnchor) private var highlighted

    var body: some View {
        let isHovered = hovering || (id != nil && preview?.hoveredUtterance == id)
        VStack(alignment: .leading, spacing: voice.isMine ? 2 : 0) {
            if starts, !voice.name.isEmpty {
                Text(voice.name)
                    .font(.ui(12, .semibold))
                    .foregroundStyle(voice.isMine ? Palette.text : Palette.textSecondary)
                    .padding(.leading, TranscriptStyle.time + TranscriptStyle.gutter + TranscriptStyle.inset)
            }
            if let id { row(isHovered).pageAnchor(id, outset: 2) } else { row(isHovered) }
        }
        .padding(.top, starts ? 14 : 0)
    }

    private func row(_ isHovered: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: TranscriptStyle.gutter) {
            Text(playbackTime(start))
                .font(.ui(12).monospacedDigit())
                .foregroundStyle(Palette.textSecondary)
                .fixedSize()
                .frame(width: TranscriptStyle.time, alignment: .trailing)
                .opacity(starts || isHovered || isCurrent ? 1 : 0)
            content
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.leading, TranscriptStyle.inset)
                // コピーのボタンが、文に重ならない
                .padding(.trailing, 40)
                // 発言の間は、1 つの発言の中の行の間より広くする
                .padding(.top, voice.isMine && starts ? 10 : 7)
                .padding(.bottom, voice.isMine && ends ? 10 : 7)
                // 乗せても地は変えない。自分の発言の地と、見分けられなくなる
                .background { if voice.isMine { ground } }
                .overlay(alignment: .topTrailing) {
                    if let copies { TranscriptCopyButton(text: copies, isShown: isHovered).padding(.top, 4).padding(.trailing, 6) }
                }
        }
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .motion(.hover, value: isHovered)
    }

    /// 続けて話した発言の地は、すき間なくつなげる
    private var ground: some View {
        let top = starts ? TranscriptStyle.radius : 0, bottom = ends ? TranscriptStyle.radius : 0
        let shape = UnevenRoundedRectangle(topLeadingRadius: top, bottomLeadingRadius: bottom, bottomTrailingRadius: bottom, topTrailingRadius: top, style: .continuous)
        let isMarked = id.map { highlighted == AnyHashable($0) } ?? false
        // 議事録の根拠から飛んできた印は、行の後ろに付く。この地に隠れるので、上にも重ねる
        return shape.fill(TranscriptStyle.mine)
            .overlay(shape.fill(Palette.selection).opacity(isMarked ? 1 : 0).motion(.fade, value: isMarked))
    }
}

/// 発言の文だけをコピーする。ふだんは見えず、乗せるか、キーボードで選ぶと出る
struct TranscriptCopyButton: View {
    var text: String
    var isShown: Bool
    var title = t("この発言をコピー", "Copy this remark")
    @State private var copied = false
    @State private var reset: Task<Void, Never>?
    @FocusState private var focused: Bool

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)
        Button {
            Self.copy(text)
            copied = true
            reset?.cancel()
            reset = Task {
                try? await Task.sleep(for: .seconds(1.2))
                if !Task.isCancelled { copied = false }
            }
        } label: {
            Image(systemName: copied ? "checkmark" : "doc.on.doc")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(copied ? Palette.text : Palette.textSecondary)
                .frame(width: 24, height: 24)
                .background(shape.fill(Palette.control))
                .overlay(shape.strokeBorder(Palette.controlBorder, lineWidth: 1))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focused($focused)
        .opacity(isShown || focused || copied ? 1 : 0)
        .help(copied ? t("コピーしました", "Copied") : title)
        .accessibilityLabel(title)
    }

    static func copy(_ text: String) {
        TextInserter.copyToClipboard(text)
        AccessibilityNotification.Announcement(t("コピーしました", "Copied")).post()
    }
}

/// 書き起こせなかったところ
struct MissedRowView: View {
    var missed: Meeting.Missed

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 7) {
            Image(systemName: "exclamationmark.circle").font(.system(size: 11, weight: .medium))
            Text(t("書き起こせなかったところ  ", "Couldn’t be transcribed  ") + missed.label)
                .font(.ui(12.5))
                .fixedSize(horizontal: false, vertical: true)
        }
        .foregroundStyle(Palette.textSecondary)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 2)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(t("書き起こせなかったところ", "Couldn’t be transcribed"))
        .accessibilityValue(missed.label)
    }
}

/// 読み返している間に出す、最新へ戻るボタン。増えた発言があれば、その数も出す
struct TranscriptLatestButton: View {
    /// 読み返している間に増えた発言の数
    var unread: Int
    var action: @MainActor () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Text(Self.title(unread)).monospacedDigit()
                Image(systemName: "arrow.down").font(.system(size: 10.5, weight: .semibold)).accessibilityHidden(true)
            }
            .font(.ui(12.5, .medium))
            .foregroundStyle(Palette.inverseText)
            .padding(.horizontal, 13)
            .frame(height: 30)
            .background(Capsule().fill(Palette.inverse).shadow(color: .black.opacity(0.2), radius: 5, y: 3))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    static func title(_ unread: Int) -> String {
        unread > 0 ? t("新しい発言 \(unread) 件", "\(unread) new") : t("最新へ", "Latest")
    }
}
