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
    static let compactRadius: CGFloat = 13, compactInset: CGFloat = 14
    /// 13.5 pt の字を、21 pt の行に置く
    static let compactLeading: CGFloat = 5
}

/// 文。仮の文も確定した文も、同じ字・行の間・色で置く。仮の文は、終わりの印で見分ける（薄い字は、いちばん読みたい今の話が読みにくい）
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

    private var ground: Color { isMine ? TranscriptStyle.mine : Palette.panel }
    /// 答えの元になった質問の範囲
    private var question: Range<Int>? {
        guard isCompact, !isDraft, !isMine, let found = asked.lazy.compactMap({ text.range(of: $0) }).first else { return nil }
        return text.distance(from: text.startIndex, to: found.lowerBound)..<text.distance(from: text.startIndex, to: found.upperBound)
    }

    var body: some View {
        (mark.map { Text($0.highlighted(text)) } ?? Text(verbatim: text))
            .font(.ui(isCompact ? 13.5 : 14.5))
            .lineSpacing(isCompact ? TranscriptStyle.compactLeading : 6)
            .foregroundStyle(!isCompact ? Palette.text : isMine ? EdgePalette.mine : EdgePalette.say)
            .fixedSize(horizontal: false, vertical: true)
            .overlayPreferenceValue(Text.LayoutKey.self) { layouts in
                if let layout = layouts.first, isDraft || start != nil {
                    FreshInkVeil(text: text, layout: layout, ground: ground, old: isDraft ? old : start, isStill: isStill, hasMark: isDraft)
                    // 文が決まったら、印だけが薄れて消える
                    if !isDraft { DraftMark(text: layout).edgePlays(.ink, 0.3, onAppear: true) { EdgeLook(opacity: 1 - EdgeEase.out($0 / 0.3)) } }
                }
            }
            .backgroundPreferenceValue(Text.LayoutKey.self) { layouts in
                if let layout = layouts.first, let question { QuestionMark(text: layout, range: question) }
            }
            .padding(.vertical, isCompact ? TranscriptStyle.compactLeading / 2 : 0)
    }
}

/// まだ途中の文であることを示す、文の終わりの緑の縦棒。文の上に重ねるだけなので、付いても消えても、折り返しは変わらない
private struct DraftMark: View {
    var text: Text.LayoutKey.Value.Element

    var body: some View {
        GeometryReader { place in
            if let line = text.layout.last {
                let origin = place[text.origin], end = line.typographicBounds
                RoundedRectangle(cornerRadius: 1.25)
                    .fill(Palette.success)
                    .frame(width: 2.5, height: 13)
                    .offset(x: origin.x + end.rect.maxX + 4, y: origin.y + end.origin.y - 11.5)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// 質問が出た所の、緑の地。左から付き、残る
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
    var isStill: Bool
    /// 出たばかりの行は行ごと濃くするので、字は初めから出ていたことにする
    @Environment(\.draftBefore) private var before
    var body: some View { TranscriptText(text: line.text, isMine: isMine, isDraft: true, old: before, isStill: isStill) }
}

/// 書き起こしの 1 行。発言、仮の文、書き起こせなかったところ
struct TranscriptItemView: View {
    var place: TranscriptPlace
    var mark: TranscriptMark?
    /// 替わる前の仮の文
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
            line(TranscriptVoice(row.speaker), row.start, id: nil, copies: nil) { DraftLineText(line: row.line, isMine: row.speaker == .me, isStill: isStill) }
                // 1 秒に何度も変わる文は読み上げない。確定した発言だけを読める
                .accessibilityHidden(true)
        case .missed(_, let missed):
            MissedRowView(missed: missed)
                .padding(.leading, isCompact ? 0 : TranscriptStyle.time + TranscriptStyle.gutter + TranscriptStyle.inset)
                .padding(.top, isCompact ? 12 : 14)
        }
    }

    @ViewBuilder
    private func line(_ voice: TranscriptVoice, _ start: TimeInterval, id: Int?, copies text: String?, @ViewBuilder content: () -> some View) -> some View {
        if isCompact {
            CompactTranscriptLine(isMine: voice.isMine, starts: place.starts, ends: place.ends, content: content)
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

/// 端の窓の行。自分の発言は右に寄せて薄い地に、ほかは左の地の文に置く。名前と時刻は出さない
private struct CompactTranscriptLine<Content: View>: View {
    var isMine: Bool
    var starts: Bool
    var ends: Bool
    @ViewBuilder var content: Content
    /// 文を置ける幅
    private static var width: CGFloat { EdgeWindowMetrics.width - TranscriptStyle.compactInset * 2 }

    var body: some View {
        // HStack と Spacer で寄せると、余り方を調べるために同じ文を何通りもの幅で折り返し、仮の文が伸びるたびに前の行まで測り直す
        // （日本語の折り返しは重く、開いた窓の CPU が 3 割増えた）。余白と寄せなら、1 つの幅で済む
        Group {
            if isMine {
                content
                    .padding(.horizontal, 11)
                    .padding(.vertical, 6)
                    .background(shape.fill(TranscriptStyle.mine))
                    .padding(.leading, Self.width * 0.2)
            } else {
                content.padding(.trailing, Self.width * 0.08)
            }
        }
        .frame(maxWidth: .infinity, alignment: isMine ? .trailing : .leading)
        // 同じ人の続きは寄せて、話し手が替わる所で空ける
        .padding(.top, starts ? 12 : 5)
    }

    /// 続けて話した発言は、右の角を小さくしてつなげる
    private var shape: UnevenRoundedRectangle {
        let radius = TranscriptStyle.compactRadius, joined: CGFloat = 5
        return UnevenRoundedRectangle(topLeadingRadius: radius, bottomLeadingRadius: radius, bottomTrailingRadius: ends ? radius : joined, topTrailingRadius: starts ? radius : joined,
                                      style: .continuous)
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
