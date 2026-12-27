import SwiftUI

/// 終わった会議の書き起こし。議事録の根拠から、その発言へ飛べる
struct TranscriptList: View {
    var rows: [TranscriptRow]
    var missed: [Meeting.Missed] = []
    /// 検索で合った所と、見せる発言
    var marks: [Int: TranscriptMark] = [:]
    var reveal: TranscriptSearch.Reveal?
    @Environment(\.pageProxy) private var proxy
    @State private var visible = VisibleRows()

    /// 全体が見えている発言。変わっても描き直さない
    private final class VisibleRows { var ids: Set<Int> = [] }

    var body: some View {
        LazyVStack(alignment: .leading, spacing: 0) {
            ForEach(TranscriptPlace.places(TranscriptItem.items(rows, missed: missed))) { place in
                if case .row(let row) = place.item {
                    TranscriptItemView(place: place, mark: marks[row.id])
                        .onScrollVisibilityChange(threshold: 0.95) { [visible] in if $0 { visible.ids.insert(row.id) } else { visible.ids.remove(row.id) } }
                        .onDisappear { [visible] in visible.ids.remove(row.id) }
                } else {
                    TranscriptItemView(place: place)
                }
            }
        }
        .task(id: reveal) {
            guard let reveal, let proxy, !visible.ids.contains(reveal.id) else { return }
            // 離れた行は位置を見積もって進むので、周りの行が並ぶたびに合わせ直す
            for i in 0..<6 {
                proxy.scrollTo(AnyHashable(reveal.id), anchor: UnitPoint(x: 0.5, y: 0.35))
                try? await Task.sleep(for: .milliseconds(60))
                if Task.isCancelled || (i > 1 && visible.ids.contains(reveal.id)) { return }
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
    @State private var arrivals = TranscriptArrivals()
    @State private var slide = TranscriptSlide()
    @Environment(\.meetingsPreview) private var preview

    /// 画像の書き出しでは、読み返している途中を描ける
    private var shown: TranscriptFollow { preview?.unread.map { TranscriptFollow(isFollowing: false, unread: $0) } ?? follow }

    var body: some View {
        let places = TranscriptPlace.places(TranscriptItem.items(document.rows, missed: missed, drafts: drafts.rows)), isStill = !shown.isFollowing
        let _ = arrivals.note(places.suffix(TranscriptArrivals.tail).map(\.item), isStill: isStill)
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(places) { place in
                    // 新しい行は、字だけを濃くする（行ごと動かすと、行が出るたびに窓を 20 コマほど描き直す）
                    TranscriptItemView(place: place, draft: arrivals.draft(of: place.id) ?? (arrivals.isNew(place.id) ? "" : nil), isStill: isStill)
                }
            }
            .background(TranscriptSlide.Anchor(slide: slide).accessibilityHidden(true))
            .padding(.top, 4)
            .padding(.bottom, 17)
            .padding(.trailing, 20)
        }
        .scrollPosition($position)
        .defaultScrollAnchor(preview?.unread == nil ? .bottom : .center, for: .initialOffset)
        .onScrollGeometryChange(for: TranscriptFollow.Geometry.self) {
            // containerSize は上の余白を除いた高さ
            TranscriptFollow.Geometry(offset: $0.contentOffset.y, contentHeight: $0.contentSize.height, viewHeight: $0.containerSize.height + $0.contentInsets.top)
        } action: { old, new in
            follow.scrolled(from: old, to: new)
            // 警告が出るなどして見える高さが変わっても、いちばん下を見せ続ける
            if follow.isFollowing, old.viewHeight != new.viewHeight { position.scrollTo(edge: .bottom) }
            // 仮の文が次の行へ伸びたとき。動きを付けると、伸びるたびに動き続け、その間に上へ読み返しても下へ引き戻される
            else if follow.isFollowing, new.contentHeight > old.contentHeight, new.remaining > 0.5, !drafts.rows.isEmpty {
                position.scrollTo(edge: .bottom)
                // 大きく増えたのは、並ぶ前の行の見積もりが変わったとき
                if new.contentHeight - old.contentHeight < 120 { slide.rise(new.contentHeight - old.contentHeight) }
            }
        }
        // 2 つの音声を別々に書き起こすので、最後の発言の前に入ることもある。最後の発言ではなく、数で気付く
        .onChange(of: document.rows.count + missed.count) { if follow.isFollowing { toLatest() } }
        .onChange(of: document.rows.count) { old, new in follow.added(new - old) }
        // 並ぶ前の行の高さは見積もりで、動いている間に変わる。動き終わったら、いちばん下に合わせ直す（しないと 25 pt 手前で止まることがある）
        .task(id: document.rows.count + missed.count) {
            try? await Task.sleep(for: .seconds(Motion.page.duration + 0.12))
            if !Task.isCancelled, follow.isFollowing { position.scrollTo(edge: .bottom) }
        }
        .mask(EdgeFade(top: 14, bottom: 18))
        .overlay {
            if document.rows.isEmpty, missed.isEmpty, drafts.rows.isEmpty { waiting }
        }
        .overlay(alignment: .bottom) {
            if !shown.isFollowing {
                TranscriptLatestButton(unread: shown.unread) { follow.isFollowing = true; toLatest() }
                    .padding(.bottom, 16)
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
            Text(t("声を待っています", "Waiting for speech")).font(.ui(13.5, .medium)).foregroundStyle(Palette.text)
            Text(t("話した言葉がここに出ます。\n緑の印が付いた文は途中で、話し終わってから数秒〜20 秒ほどで確定します。",
                   "What people say appears here.\nText with a green mark is a draft. It becomes final a few to about 20 seconds after someone finishes speaking."))
                .font(.ui(12.5))
                .lineSpacing(2)
                .foregroundStyle(Palette.textSecondary)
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
