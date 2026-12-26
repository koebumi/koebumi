import SwiftUI

extension EnvironmentValues {
    /// 端の窓に出す書き起こし。時刻と名前を省き、文に幅を使う
    @Entry var isCompactTranscript = false
    /// 端の窓で、上に重なる答えの場所の高さ。書き起こしは、この下から見せる
    @Entry var transcriptTop: CGFloat = 0
    /// 上の端のぼかしの位置。答えの場所の高さが変わるときは、transcriptTop に少し遅れて付いていく
    @Entry var transcriptFade = TranscriptFade()
    /// 端の窓で、書き起こしの中に印を付ける、会議で出た質問
    @Entry var askedQuestions: [String] = []
}

struct TranscriptFade: Equatable {
    var top: CGFloat = 0
    var animation: Animation?
}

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
    @Environment(\.isCompactTranscript) private var isCompact
    @Environment(\.transcriptTop) private var top
    @Environment(\.transcriptFade) private var fade
    @Environment(\.askedQuestions) private var asked
    @Environment(\.edgeOpening) private var opening
    @Environment(\.meetingsPreview) private var preview

    /// 画像の書き出しでは、読み返している途中を描ける
    private var shown: TranscriptFollow { preview?.unread.map { TranscriptFollow(isFollowing: false, unread: $0) } ?? follow }

    var body: some View {
        let places = TranscriptPlace.places(TranscriptItem.items(document.rows, missed: missed, drafts: drafts.rows)), isStill = !shown.isFollowing
        let _ = arrivals.note(places, isStill: isStill)
        // 窓が出るとき、下の数行だけを、新しいほうから見せる
        let distances = Dictionary(uniqueKeysWithValues: places.suffix(12).reversed().enumerated().map { ($1.id, $0) })
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(places) { place in
                    let distance = distances[place.id] ?? 12, isMine = place.item.voice?.isMine == true
                    TranscriptItemView(place: place, draft: arrivals.draft(of: place.id), isStill: isStill)
                        .edgePlays(.line, EdgeReveal.lineTime, onAppear: arrivals.isNew(place.id), anchor: .bottomTrailing) { EdgeReveal.line(isMine: isMine && isCompact, $0) }
                        .edgePlays(.opening, EdgeReveal.openingTime, trigger: opening?.count ?? 0, onAppear: opening?.isNow == true) { EdgeReveal.openingRow(distance, $0) }
                }
            }
            .background(TranscriptSlide.Anchor(slide: slide).accessibilityHidden(true))
            .padding(.top, isCompact ? 14 : 4)
            .padding(.bottom, isCompact ? 12 : 17)
            .padding(.leading, isCompact ? TranscriptStyle.compactInset : 0)
            .padding(.trailing, isCompact ? TranscriptStyle.compactInset : 20)
        }
        // 答えの場所が伸び縮みしても、下にそろえた発言も、読み返している発言も動かさない。見える高さではなく、上の余白を変える
        .contentMargins(.top, top, for: .scrollContent)
        .scrollIndicators(isCompact ? .never : .automatic)
        .scrollPosition($position)
        .defaultScrollAnchor(preview?.unread == nil ? .bottom : .center, for: .initialOffset)
        // 狭い窓では、発言が少ないうちも、下の欄の近くに置く
        .defaultScrollAnchor(isCompact ? .bottom : nil, for: .alignment)
        .onScrollGeometryChange(for: TranscriptFollow.Geometry.self) {
            // containerSize は上の余白を除いた高さ。足し戻さないと、答えの場所が伸びただけで、上へ動かしたように見える
            TranscriptFollow.Geometry(offset: $0.contentOffset.y, contentHeight: $0.contentSize.height, viewHeight: $0.containerSize.height + $0.contentInsets.top, top: $0.contentInsets.top)
        } action: { old, new in
            // 上の余白が変わると、読んでいる発言がその分ずれる。元の位置に戻す（scrollTo は、余白の下の端に合わせる位置で受ける）
            if !follow.isFollowing, old.top != new.top, old.contentHeight > 0 { return position.scrollTo(y: old.offset + new.top) }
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
        .mask {
            if isCompact { CompactTranscriptFade(fade: fade) } else { EdgeFade(top: 14, bottom: 18) }
        }
        .overlay {
            if document.rows.isEmpty, missed.isEmpty, drafts.rows.isEmpty { waiting.padding(.top, top) }
        }
        .overlay(alignment: .bottom) {
            if !shown.isFollowing {
                TranscriptLatestButton(unread: shown.unread) { follow.isFollowing = true; toLatest() }
                    .padding(.bottom, isCompact ? 10 : 16)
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

/// 端の窓の、上の端のぼかし。答えの場所との境目に、切れた字の濃い線を残さない
private struct CompactTranscriptFade: View {
    var fade: TranscriptFade

    var body: some View {
        VStack(spacing: 0) {
            Color.clear.animation(fade.animation) { $0.frame(height: fade.top) }
            LinearGradient(stops: [.init(color: .clear, location: 0.08), .init(color: .black.opacity(0.18), location: 0.32), .init(color: .black.opacity(0.72), location: 0.68),
                                   .init(color: .black, location: 1)], startPoint: .top, endPoint: .bottom).frame(height: 50)
            Rectangle().fill(.black)
            LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom).frame(height: 8)
        }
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
