import SwiftUI

/// 書き起こしの 1 行。時刻、話し手（変わったときだけ）、文
struct TranscriptRowView: View {
    var row: TranscriptRow

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 14) {
            Text(playbackTime(row.utterance.start))
                .font(.ui(12).monospacedDigit())
                .foregroundStyle(Palette.textTertiary)
                .frame(width: 48, alignment: .trailing)
            VStack(alignment: .leading, spacing: 3) {
                if row.showsSpeaker {
                    Text(row.utterance.speaker.title)
                        .font(.ui(12, .semibold))
                        .foregroundStyle(row.utterance.speaker == .me ? Palette.text : Palette.textSecondary)
                }
                Text(row.utterance.text)
                    .font(.ui(14))
                    .foregroundStyle(Palette.text)
                    .lineSpacing(4)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.top, row.showsSpeaker ? 8 : 0)
        .accessibilityElement(children: .ignore)
        // 名前を省いた行でも、読み上げでは話し手を付ける
        .accessibilityLabel([row.utterance.speaker.title, row.utterance.text].filter { !$0.isEmpty }.joined(separator: "、"))
        .accessibilityValue(playbackTime(row.utterance.start))
    }
}

/// 話している途中の文。確定したら、同じ位置で TranscriptRowView に替わる。大きさと余白をそろえて、替わっても字が動かないようにする
struct DraftRowView: View {
    var row: MeetingDrafts.Row
    var showsSpeaker: Bool

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 14) {
            Text(playbackTime(row.start))
                .font(.ui(12).monospacedDigit())
                .foregroundStyle(Palette.textTertiary)
                .frame(width: 48, alignment: .trailing)
            VStack(alignment: .leading, spacing: 3) {
                if showsSpeaker {
                    Text(row.speaker.title)
                        .font(.ui(12, .semibold))
                        .foregroundStyle(row.speaker == .me ? Palette.text : Palette.textSecondary)
                }
                DraftLineView(line: row.line)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.top, showsSpeaker ? 8 : 0)
        // 1 秒に何度も変わる文は読み上げない。確定した発言だけを読める
        .accessibilityHidden(true)
    }
}

/// 文が変わったときは、ここだけを描き直す
private struct DraftLineView: View {
    @ObservedObject var line: MeetingDrafts.Line

    var body: some View {
        Text(line.text)
            .font(.ui(14))
            .foregroundStyle(Palette.textSecondary)
            .lineSpacing(4)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// 書き起こせなかったところ
struct MissedRowView: View {
    var missed: Meeting.Missed

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 14) {
            Text(playbackTime(missed.start))
                .font(.ui(12).monospacedDigit())
                .foregroundStyle(Palette.textTertiary)
                .frame(width: 48, alignment: .trailing)
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                Image(systemName: "exclamationmark.circle").font(.system(size: 11, weight: .medium))
                Text(t("書き起こせなかったところ  ", "Couldn’t be transcribed  ") + missed.label).font(.ui(12.5))
                    .fixedSize(horizontal: false, vertical: true)
            }
            .foregroundStyle(Palette.textSecondary)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 6)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(t("書き起こせなかったところ", "Couldn’t be transcribed"))
        .accessibilityValue(missed.label)
    }
}

/// 終わった会議の書き起こし。議事録の根拠から、その発言へ飛べる
struct TranscriptList: View {
    var rows: [TranscriptRow]
    var missed: [Meeting.Missed] = []

    var body: some View {
        LazyVStack(alignment: .leading, spacing: 10) {
            ForEach(TranscriptItem.items(rows, missed: missed)) { item in
                switch item {
                case .row(let row): TranscriptRowView(row: row).pageAnchor(row.id, outset: 6)
                case .missed(_, let missed): MissedRowView(missed: missed)
                // 終わった会議に、仮の文はない
                case .draft: EmptyView()
                }
            }
        }
    }
}

/// 録音中の書き起こし。新しい発言が来たら下へ進む。読み返している間は動かさず、「最新へ」を出す
struct LiveTranscriptView: View {
    @ObservedObject var document: MeetingDocument
    @ObservedObject var drafts: MeetingDrafts
    var missed: [Meeting.Missed] = []
    @State private var follow = TranscriptFollow()
    @State private var position = ScrollPosition(edge: .bottom)
    /// 仮の文を必要としている所としての、この画面の番号
    @State private var place = UUID()

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 10) {
                ForEach(TranscriptItem.items(document.rows, missed: missed, drafts: drafts.rows)) { item in
                    switch item {
                    case .row(let row): TranscriptRowView(row: row)
                    case .missed(_, let missed): MissedRowView(missed: missed)
                    case .draft(let row, let showsSpeaker): DraftRowView(row: row, showsSpeaker: showsSpeaker)
                    }
                }
            }
            .padding(.vertical, 16)
            .padding(.trailing, 20)
        }
        .scrollPosition($position)
        .defaultScrollAnchor(.bottom, for: .initialOffset)
        .onScrollGeometryChange(for: TranscriptFollow.Geometry.self) {
            TranscriptFollow.Geometry(offset: $0.contentOffset.y + $0.contentInsets.top, contentHeight: $0.contentSize.height, viewHeight: $0.containerSize.height)
        } action: { old, new in
            follow.scrolled(from: old, to: new)
            // 警告が出るなどして見える高さが変わっても、いちばん下を見せ続ける
            if follow.isFollowing, old.viewHeight != new.viewHeight { position.scrollTo(edge: .bottom) }
            // 仮の文が次の行へ伸びたとき。動きを付けると、伸びるたびに動き続け、その間に上へ読み返しても下へ引き戻される
            else if follow.isFollowing, new.contentHeight > old.contentHeight, new.remaining > 0.5, !drafts.rows.isEmpty { position.scrollTo(edge: .bottom) }
        }
        // 2 つの音声を別々に書き起こすので、最後の発言の前に入ることもある。最後の発言ではなく、数で気付く
        .onChange(of: document.rows.count + missed.count) { if follow.isFollowing { toLatest() } }
        .mask(EdgeFade(top: 10, bottom: 18))
        .overlay {
            if document.rows.isEmpty, missed.isEmpty, drafts.rows.isEmpty { waiting }
        }
        .overlay(alignment: .bottom) {
            if !follow.isFollowing {
                Button { follow.isFollowing = true; toLatest() } label: { Label(t("最新へ", "Latest"), systemImage: "arrow.down") }
                    .buttonStyle(.aside(.primary, compact: true))
                    .padding(.bottom, 14)
                    .transition(.entrance(y: 6))
            }
        }
        .motion(.reveal, value: follow.isFollowing)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(t("書き起こし", "Transcript"))
        // 見えない間は、仮の文を作らせない（電池を使わない）
        .background(WindowVisibility { [drafts, place] in drafts.setNeeded($0, by: place) }.accessibilityHidden(true))
    }

    private func toLatest() { withMotion(.page) { position.scrollTo(edge: .bottom) } }

    private var waiting: some View {
        VStack(spacing: 6) {
            Text(t("声を待っています", "Waiting for speech")).font(.ui(13.5, .medium)).foregroundStyle(Palette.textSecondary)
            Text(t("話した言葉がここに出ます。\n薄い字は途中の文で、話し終わってから数秒〜20 秒ほどで確定します。",
                   "What people say appears here.\nLighter text is a draft. It becomes final a few to about 20 seconds after someone finishes speaking."))
                .font(.ui(12.5))
                .foregroundStyle(Palette.textTertiary)
                .multilineTextAlignment(.center)
        }
        .padding(24)
        .allowsHitTesting(false)
    }
}

/// メモ欄
struct MeetingNotesEditor: View {
    @ObservedObject var draft: MeetingNotesDraft
    var minHeight: CGFloat = 90
    /// もう議事録がある。書いただけでは反映されない
    var hasMinutes = false

    var body: some View {
        AsideTextEditor(text: $draft.text, minHeight: minHeight)
            .overlay(alignment: .topLeading) {
                if draft.text.isEmpty {
                    Text(hasMinutes ? t("ここに書いたメモは、議事録を作り直すと反映します。", "Notes you add here go in when you write the minutes again.")
                                    : t("気になったことを書いておくと、議事録に反映します。", "Jot down what matters. It goes into the minutes."))
                        .font(.ui(13.5))
                        .foregroundStyle(Palette.textTertiary)
                        .lineSpacing(2)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 8)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .accessibilityLabel(t("メモ", "Notes"))
            .onDisappear { draft.flush() }
    }
}
