import SwiftUI

extension EnvironmentValues {
    /// 会話で出た質問への答え。渡していなければ、答えの画面と設定はどこにも出ない
    @Entry var meetingCues: MeetingCues? = nil
    /// `--snapshot` で描く状態
    @Entry var cuePreview: CuePreview? = nil
}

struct CuePreview {
    /// 右の列で開いておくほう
    var tab: MeetingCueTab?
    /// 出典の一節を開き、コピーのボタンを出す
    var opensQuote = false
}

enum MeetingCueTab: Hashable { case notes, answers }

extension MeetingCues {
    /// 今していることを 1 行で。どの状態でも、送っているかどうかが分かるようにする
    var status: String {
        guard isOn else { return t("オフです。発言を送っていません", "Off. Nothing is being sent") }
        if preparation.isBlocked { return t("答えられません。送っていません", "Can’t answer. Nothing is sent") }
        if isCatchingUp { return t("直前の話を聞き取っています…", "Catching the last remark…") }
        if let latest = shown.first, latest.state != .finished, latest.answer == nil { return t("答えを考えています…", "Working on an answer…") }
        if hearingProblem != nil { return t("発言を聞き取れていません", "Can’t hear what’s said") }
        if preparation != .ready { return t("資料を読んでいます…", "Reading your documents…") }
        if pause != nil { return t("自動で答えるのを止めています", "Automatic answers are paused") }
        if kind == .inPerson { return t("頼んだときだけ送ります", "Sends only when you ask") }
        return isChecking ? t("質問かを確かめています…", "Checking for a question…") : t("相手の発言を送っています", "Sending what they say")
    }
}

extension MeetingCues {
    /// 答えられない理由か失敗があり、利用者に見てほしい
    var needsAttention: Bool {
        isOn && (preparation.isBlocked || pause != nil || hearingProblem != nil || failure != nil || shown.first.map { $0.outcome.error != nil && $0.id != desk.dismissed } == true)
    }
}

/// 録音中の画面の右側。メモと、質問への答えを切り替える。機能がオフのときも、あることに気付けるように両方を出し、メモから始める
struct MeetingSideColumn<Notes: View>: View {
    var meeting: UUID
    @ViewBuilder var notes: Notes
    @Environment(\.meetingCues) private var cues
    @Environment(\.cuePreview) private var preview

    var body: some View {
        if let cues {
            MeetingCueTabs(meeting: meeting, cues: cues, tab: preview?.tab) { notes }
        } else {
            MeetingNotesColumn { notes }
        }
    }
}

private struct MeetingNotesColumn<Notes: View>: View {
    @ViewBuilder var notes: Notes

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(t("メモ", "Notes")).font(.ui(12.5, .medium)).foregroundStyle(Palette.textSecondary).accessibilityAddTraits(.isHeader)
            notes.frame(maxHeight: .infinity)
        }
        .padding(.leading, 20)
        .frame(minWidth: 210, idealWidth: 280, maxWidth: 300)
    }
}

private struct MeetingCueTabs<Notes: View>: View {
    var meeting: UUID
    @ObservedObject var cues: MeetingCues
    var notes: Notes
    @State private var tab: MeetingCueTab
    /// 答えの列で最後に見た答え
    @State private var lastSeen: Int

    init(meeting: UUID, cues: MeetingCues, tab: MeetingCueTab?, @ViewBuilder notes: () -> Notes) {
        (self.meeting, self.cues, self.notes) = (meeting, cues, notes())
        _tab = State(initialValue: tab ?? (cues.isOn ? .answers : .notes))
        _lastSeen = State(initialValue: cues.isOn ? -1 : cues.shown.first?.id ?? -1)
    }

    /// メモを開いている間も、見てほしいことがあるのが分かるようにする
    private func mark(hasNew: Bool) -> SegmentMark? {
        guard tab == .notes else { return nil }
        if cues.needsAttention { return SegmentMark(color: Palette.warning, label: t("答えられない理由があります", "Something needs your attention")) }
        return hasNew ? SegmentMark(color: Palette.text, label: t("新しい答えがあります", "New answer")) : nil
    }

    private var latest: MeetingCue? { cues.shown.first { $0.answer != nil } }

    var body: some View {
        if cues.meetingID == meeting {
            let arrived = tab == .notes ? latest.flatMap { $0.id > lastSeen ? $0 : nil } : nil
            VStack(alignment: .leading, spacing: 10) {
                SegmentedControl(selection: $tab, options: [.notes, .answers], title: { $0 == .answers ? t("質問への答え", "Answers") : t("メモ", "Notes") },
                                 mark: { $0 == .answers ? mark(hasNew: arrived != nil) : nil })
                if tab == .answers {
                    MeetingCueColumn(cues: cues, materials: cues.materials)
                } else {
                    if let arrived { arrival(arrived) }
                    notes.frame(maxHeight: .infinity)
                }
            }
            .padding(.leading, 20)
            // 答えの文は、メモより広い所で読む。窓が狭いときは、書き起こしと半分ずつにする
            .frame(minWidth: 210, idealWidth: 340, maxWidth: 380)
            .onChange(of: tab) { _, _ in lastSeen = latest?.id ?? lastSeen }
        } else {
            MeetingNotesColumn { notes }
        }
    }

    /// メモを書いている間に答えが来たことを、1 行で知らせる
    private func arrival(_ cue: MeetingCue) -> some View {
        Button { tab = .answers } label: {
            HStack(spacing: 8) {
                Text(t("新しい答え", "New answer")).font(.ui(12.5, .medium)).foregroundStyle(Palette.text).fixedSize()
                Text(cue.answer?.headline ?? "").font(.ui(12.5)).foregroundStyle(Palette.textSecondary).lineLimit(1)
                Spacer(minLength: 0)
                Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold)).foregroundStyle(Palette.textSecondary)
            }
            .padding(.horizontal, 11)
            .frame(height: 34)
            .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Palette.card))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .transition(.entrance())
    }
}

/// 質問への答えの列。新しいものが上
struct MeetingCueColumn: View {
    @ObservedObject var cues: MeetingCues
    @ObservedObject var materials: CueMaterialStore
    @State private var showsMaterials = false
    @State private var width: CGFloat = 320

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if cues.isOn || !cues.shown.isEmpty {
                header
                CueList(cues: cues, retry: cues.retry) { if canWait { empty } }
                if cues.isOn {
                    // 案内は下に置く。出ても消えても、上の答えの位置が変わらない
                    CueNotices(cues: cues, materials: materials, showMaterials: { showsMaterials = true })
                    MeetingAskBox(asking: MeetingWindowAnswers.Asking(cues, note: cues.askingProblem),
                                  // 狭い列では、欄の中の案内とボタンが 1 行に入らない
                                  isNarrow: width < (L10n.current == .en ? 325 : 265))
                }
            } else {
                introduction
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onGeometryChange(for: CGFloat.self, of: \.size.width) { width = $0 }
        .sheet(isPresented: $showsMaterials) { CueMaterialsSheet(materials: materials, isGeneral: cues.settings.settings.meetingCueGeneral) }
    }

    private var header: some View {
        // 状態の文の長さではなく、列の幅だけで段を決める。状態が変わっても、下の答えを動かさない
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 9) {
                toggle
                status
                documents
            }
            .frame(minWidth: 0, idealWidth: 312, maxWidth: .infinity)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 9) {
                    toggle
                    Spacer(minLength: 0)
                    documents
                }
                status
            }
        }
    }

    private var toggle: some View {
        AsideSwitch(isOn: Binding { cues.isOn } set: { cues.setOn($0) }).accessibilityLabel(t("質問に答える", "Answer questions"))
    }

    private var status: some View {
        Text(cues.status).font(.ui(12.5)).foregroundStyle(Palette.textSecondary).lineLimit(1).help(cues.status).frame(maxWidth: .infinity, alignment: .leading)
    }

    private var documents: some View {
        Button(materials.items.isEmpty ? t("資料なし", "No documents") : t("資料 \(materials.items.count) 件", "\(materials.items.count) document\(materials.items.count == 1 ? "" : "s")")) { showsMaterials = true }
            .buttonStyle(.aside(.ghost, compact: true))
            .fixedSize()
            .accessibilityHint(t("資料を足すか外します", "Add or remove documents"))
    }

    /// 答えを待てる状態か。送れないときに「ここに出ます」と書かない
    private var canWait: Bool { cues.isOn && !cues.preparation.isBlocked && cues.pause == nil }

    /// オンにする前に、何を送るかを読めるようにする
    private var introduction: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text(t("相手の質問に、資料と会話から答えを出します", "Get answers to their questions from your documents and the conversation"))
                    .font(.ui(15.5, .semibold)).foregroundStyle(Palette.text).lineSpacing(2).fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
                CueFacts(materials: materials, isGeneral: cues.settings.settings.meetingCueGeneral, isStacked: width < 265)
                Button(t("オンにする", "Turn on")) { cues.setOn(true) }.buttonStyle(.aside(.primary))
            }
            .padding(.top, 6)
            .padding(.bottom, 4)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollBounceBehavior(.basedOnSize)
    }

    private var empty: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(cues.kind == .online
                ? t("相手が質問すると、答えがここに出ます。", "When someone asks a question, the answer appears here.")
                : t("対面の会議では声の主を分けられないので、自動では答えません。質問が出たら、「直前の話に答える」を押してください。",
                    "In-person meetings don’t tell speakers apart, so nothing is answered automatically. When a question comes up, press “Answer the last remark”."))
            if materials.items.isEmpty { Text(CueMaterialsList.emptyNote(isGeneral: cues.settings.settings.meetingCueGeneral)) }
        }
        .font(.ui(13))
        .foregroundStyle(Palette.textSecondary)
        .lineSpacing(3)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.top, 4)
    }
}

/// オンにすると何が起きるか。右の列と設定の、両方で見せる
struct CueFacts: View {
    @ObservedObject var materials: CueMaterialStore
    var isGeneral: Bool
    /// 狭い所では、見出しを文の上に置く
    var isStacked = false

    private var facts: [(title: String, text: String)] {
        let label = CueEstimate(tokens: materials.tokens, instructions: isGeneral ? .general : .materialsOnly).label
        // 読み終わるまでは資料の分が入らず、安く見える
        let cost = materials.isMeasured ? t("\(label)。", label.prefix(1).uppercased() + label.dropFirst() + ".") : t("資料を読んでいます… ", "Reading your documents…")
        let limit = "$\(Int(MeetingCues.spendLimit))"
        return [
            (t("送るもの", "What’s sent"), t("相手の発言、直近の会話、資料の文字を OpenAI に送ります。音は送りません。",
                                         "What the other side says, the recent conversation and the text of your documents go to OpenAI. Audio is never sent.")),
            (t("送るとき", "When"), t("最初の声が聞こえたときと、相手が話し終わるたび。対面の会議では、頼んだときだけ。",
                                  "When the first voice is heard, and each time the other side finishes speaking. In person, only when you ask.")),
            (t("料金", "Cost"), t("\(cost)1 回の会議で \(limit) に達すると、自動で答えるのを止めます。", "\(cost) Automatic answers stop once a meeting reaches \(limit).")),
            (t("画面の共有", "Screen sharing"), t("答えが相手に見えることがあります。", "Others may see the answers.")),
        ]
    }

    var body: some View {
        Group {
            if isStacked {
                VStack(alignment: .leading, spacing: 9) {
                    ForEach(facts, id: \.title) { fact in VStack(alignment: .leading, spacing: 1) { title(fact.title); text(fact.text) } }
                }
            } else {
                Grid(alignment: .topLeading, horizontalSpacing: 14, verticalSpacing: 7) {
                    ForEach(facts, id: \.title) { fact in GridRow { title(fact.title).fixedSize(); text(fact.text) } }
                }
            }
        }
        .font(.ui(12.5))
        .lineSpacing(2)
        // 料金は、資料の量で決まる
        .task(id: materials.items.map(\.id)) { await materials.loadIfNeeded() }
    }

    private func title(_ title: String) -> some View { Text(title).foregroundStyle(Palette.textSecondary) }
    private func text(_ text: String) -> some View {
        Text(text).foregroundStyle(Palette.text).fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// 送れない理由と失敗。右の列と端の窓の、両方で見せる
struct CueNotices: View {
    @ObservedObject var cues: MeetingCues
    @ObservedObject var materials: CueMaterialStore
    /// 端の窓では、議事録の画面を開く。資料やキーは、そこで直す
    var openPage: (@MainActor () -> Void)?
    var showMaterials: @MainActor () -> Void = {}
    @EnvironmentObject private var navigation: Navigation
    @ObservedObject private var desk: CueDesk

    init(cues: MeetingCues, materials: CueMaterialStore, openPage: (@MainActor () -> Void)? = nil, showMaterials: @escaping @MainActor () -> Void = {}) {
        (self.cues, self.materials, self.openPage, self.showMaterials, desk) = (cues, materials, openPage, showMaterials, cues.desk)
    }

    var body: some View {
        if cues.preparation == .noMaterials {
            CueNotice(text: (openPage == nil ? materials.unreadable.map { $0 + "\n" } ?? "" : "") + CueMaterialStore.needed) {
                page ?? AnyView(Button(t("資料を足す", "Add documents")) { CueMaterialsList.choose(materials) }.buttonStyle(.aside(compact: true)))
                if openPage == nil {
                    Button(t("設定を開く", "Open Settings")) {
                        navigation.go(.engines, to: .setting(t("資料にないことは、一般的な知識で答える", "Use general knowledge when documents don’t have it")))
                    }
                    .buttonStyle(.aside(compact: true))
                }
                if !materials.items.isEmpty { again }
            }
        } else if case .blocked(let reason) = cues.preparation {
            CueNotice(text: reason) {
                if let page {
                    page
                } else if reason == CueKey.missing {
                    Button(t("AI エンジンを開く", "Open AI engines")) { navigation.go(.engines) }.buttonStyle(.aside(compact: true))
                } else {
                    Button(t("資料を見る", "Show documents"), action: showMaterials).buttonStyle(.aside(compact: true))
                }
                again
            }
        } else if let pause = cues.pause {
            CueNotice(text: pause.reason) {
                if let link = pause.link { Link(t("OpenAI のページを開く", "Open OpenAI"), destination: link).buttonStyle(.aside(compact: true)) }
                if pause.isSpending { Button(t("続ける", "Continue")) { cues.keepSpending() }.buttonStyle(.aside(compact: true)) }
                if pause.canResume { again }
            }
        } else if let problem = cues.hearingProblem {
            CueNotice(text: t("発言を聞き取れないので、自動では答えられません。", "Can’t hear what’s said, so nothing is answered automatically. ") + problem, lines: 4) { page }
        } else if let failure = cues.failure {
            CueNotice(text: t("「\(failure.question)」を確かめられませんでした。", "Couldn’t check “\(failure.question)”. ") + failure.reason, lines: 4) {
                Button(t("送り直す", "Send again")) { cues.retry(failure.cue) }.buttonStyle(.aside(compact: true))
                Button(t("閉じる", "Dismiss")) { cues.failure = nil }.buttonStyle(.aside(.ghost, compact: true))
            }
        } else if openPage != nil, let cue = cues.shown.first, let error = cue.outcome.error, cue.id != desk.dismissed {
            // 右の列では、失敗は札の中に出る
            CueNotice(text: t("「\(cue.question)」に答えられませんでした。", "Couldn’t answer “\(cue.question)”. ") + error, lines: 4) {
                if cues.canAsk { Button(t("送り直す", "Send again")) { cues.retry(cue.id) }.buttonStyle(.aside(compact: true)) }
                Button(t("閉じる", "Dismiss")) { desk.dismissed = cue.id }.buttonStyle(.aside(.ghost, compact: true))
            }
        }
    }

    private var again: some View { Button(t("もう一度", "Try again")) { cues.resume() }.buttonStyle(.aside(.ghost, compact: true)) }
    private var page: AnyView? {
        openPage.map { AnyView(Button(t("議事録の画面を開く", "Open the meeting"), action: $0).buttonStyle(.aside(compact: true))) }
    }
}

/// 答えの一覧。読んでいる所を、新しい答えで動かさない。
/// 上の端では、いちばん新しい答えが出てから小さな窓と同じ秒数は、次の札を足さずに「新しい答えへ」だけを出し、過ぎたら足す。
/// 下へ動かして古い答えを読んでいる間は、上に足した分だけ位置をずらして、同じ所を見せ続ける
struct CueList<Empty: View>: View {
    @ObservedObject var cues: MeetingCues
    var retry: ((Int) -> Void)?
    /// 答えを読み終わるまで待つ秒数。変えるのは、テストだけ
    var holding: (CueAnswer?) -> Double = { CueGlance.holding($0) }
    @ViewBuilder var empty: Empty
    @State private var position = ScrollPosition(edge: .top)
    @State private var reading = Reading()
    /// 列の上の端を見ているか
    @State private var isAtTop = true
    /// 列のある窓が見えているか
    @State private var isOnScreen = false
    /// 上を見ていない間に来た答えがある
    @State private var hasNew = false
    /// 列に出した中で、いちばん新しい札の番号。これより新しい札は、まだ足していない
    @State private var revealed = -1
    /// 大きく出している札。下へ動かして読んでいる間は替えない（読んでいる札の字の大きさが変わる）
    @State private var emphasized: Int?
    /// 上の端で読んでいる答えと、それを出した時刻
    @State private var read: (id: Int, since: ContinuousClock.Instant)?

    /// 下の端で薄くなる長さ
    private static var fade: CGFloat { 18 }

    /// 描き直しに使わない、今の位置
    private final class Reading {
        var offset: CGFloat = 0
        /// 札の上の端と下の端
        var cards: [Int: ClosedRange<CGFloat>] = [:]
        /// 見えている中で、いちばん上の札
        var top: Int? { cards.filter { $0.value.upperBound > offset }.min { $0.value.lowerBound < $1.value.lowerBound }?.key }
    }

    /// 足した札だけ。新しい順
    private var visible: [MeetingCue] { cues.shown.filter { $0.id <= revealed } }
    private var newestAnswer: Int? { visible.first { $0.answer != nil }?.id }
    /// ここで読める中で、いちばん新しい答え。端の窓は、ここまでを読めたとみなして出し直さない
    private var listed: Int? { isOnScreen && isAtTop ? newestAnswer : nil }
    /// 読み終わるまでの残り。答えが伸びたら、その分だけ延びる
    private var remaining: Double {
        guard isAtTop, let read, let cue = visible.first(where: { $0.id == read.id }) else { return 0 }
        return holding(cue.answer) - read.since.elapsed
    }

    var body: some View {
        let shown = visible, top = shown.first?.id, large = isAtTop ? top : emphasized ?? top
        ScrollView {
            VStack(alignment: .leading, spacing: 2) {
                if cues.shown.isEmpty { empty }
                ForEach(shown) { cue in
                    MeetingCueCard(cue: cue, isLatest: cue.id == large, retry: cues.canAsk ? retry : nil)
                        .padding(.bottom, cue.id == large ? 4 : 0)
                        .onGeometryChange(for: ClosedRange<CGFloat>.self) { let frame = $0.frame(in: .named("cues")); return frame.minY...max(frame.minY, frame.maxY) }
                            action: { old, new in moved(cue.id, new) }
                        .onDisappear { reading.cards[cue.id] = nil }
                }
            }
            .coordinateSpace(.named("cues"))
            .padding(.bottom, Self.fade)
            .frame(maxWidth: .infinity, alignment: .leading)
            // 読んでいる所を保つ間は、動きを付けない（動いている途中の位置に合わせてしまう）
            .transaction { if !isAtTop { $0.animation = nil } }
        }
        .scrollIndicators(.never)
        .scrollPosition($position)
        // 字の途中で切らない。上の端では、いちばん新しい札をそのまま見せる
        .mask(EdgeFade(top: isAtTop ? 0 : 14, bottom: Self.fade))
        .background(WindowVisibility { isOnScreen = $0 }.accessibilityHidden(true))
        .onChange(of: listed, initial: true) { cues.desk.listed = listed }
        .onDisappear { cues.desk.listed = nil }
        .onScrollGeometryChange(for: CGFloat.self) { $0.contentOffset.y + $0.contentInsets.top } action: { _, offset in
            reading.offset = offset
            if isAtTop != (offset < 12) { isAtTop = offset < 12 }
            // 上の端まで戻った。まだ足していない札があれば、読み終わるまでは知らせておく
            if isAtTop, cues.shown.first?.id ?? -1 <= revealed { hasNew = false }
        }
        .onChange(of: cues.shown.first?.id, initial: true) { reveal() }
        .onChange(of: large, initial: true) { emphasized = large }
        // 読み始めた時刻。同じ答えが伸びても変えない
        .onChange(of: newestAnswer, initial: true) { read = newestAnswer.map { ($0, .now) } }
        .task(id: hasNew && isAtTop) {
            // 読み終わるまで待って、次の札を足す
            while hasNew, isAtTop, !Task.isCancelled {
                guard remaining > 0 else { return scrollToTop() }
                try? await Task.sleep(for: .seconds(max(0.05, remaining)))
            }
        }
        // 読んでいる答えの上に重ねないよう、下に出す
        .overlay(alignment: .bottom) {
            if hasNew {
                Button(action: scrollToTop) { Label(t("新しい答えへ", "Newest answer"), systemImage: "arrow.up") }
                    .buttonStyle(.aside(.primary, compact: true))
                    .padding(.bottom, 6)
                    .transition(.entrance())
            }
        }
        .motion(.reveal, value: hasNew)
        .motion(.reveal, value: shown.map(\.id))
    }

    /// 新しい札を足す。読んでいる途中なら、あることだけを知らせる
    private func reveal() {
        guard let first = cues.shown.first, first.id > revealed else { return }
        // 自分で頼んだ質問は、どこを読んでいても見せる
        guard first.isAutomatic else { return scrollToTop() }
        if remaining > 0 {
            hasNew = true
        } else {
            if !isAtTop { hasNew = true }
            revealed = first.id
        }
    }

    private func scrollToTop() {
        hasNew = false
        withMotion(.reveal) {
            revealed = max(revealed, cues.shown.first?.id ?? -1)
            position.scrollTo(edge: .top)
        }
    }

    /// 上に答えが足されたか、上の答えが書き足されて、読んでいる札が下へずれた分だけ進める
    private func moved(_ id: Int, _ frame: ClosedRange<CGFloat>) {
        let old = reading.cards[id], isReading = !isAtTop && reading.top == id
        reading.cards[id] = frame
        guard isReading, let old, old.lowerBound != frame.lowerBound else { return }
        reading.offset += frame.lowerBound - old.lowerBound
        position.scrollTo(y: reading.offset)
    }
}

/// 1 つの質問と答え。いちばん新しいものだけ、地を付けて字を大きくする
struct MeetingCueCard: View {
    var cue: MeetingCue
    var isLatest = true
    var retry: ((Int) -> Void)? = nil
    /// 原文の一節を見せている出典
    @State private var opened: Int?
    @State private var hovering = false
    @Environment(\.cuePreview) private var preview

    private var previewsQuote: Bool { preview?.opensQuote == true }
    /// コピーできる、書き終わった答え
    private var copied: String? { cue.state == .finished && cue.answer?.kind == .answer ? cue.answer?.text : nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Text(t("「\(cue.question)」", "“\(cue.question)”")).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                if let time = cue.time { Text(playbackTime(time)).monospacedDigit().fixedSize() }
            }
            .font(.ui(12))
            .foregroundStyle(Palette.textSecondary)
            .help(cue.question)
            .padding(.bottom, 4)
            if let answer = cue.answer { CueAnswerText(answer: answer, headline: isLatest ? .ui(15.5, .semibold) : .ui(14, .medium)) }
            state.padding(.top, cue.answer == nil ? 0 : 6)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12)
        .padding(.vertical, 11)
        .background(RoundedRectangle(cornerRadius: Metrics.cardRadius, style: .continuous).fill(isLatest ? Palette.card : .clear))
        .overlay(alignment: .bottomTrailing) {
            if let copied { TranscriptCopyButton(text: copied, isShown: hovering || previewsQuote, title: t("答えをコピー", "Copy this answer")).padding(7) }
        }
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .motion(.hover, value: hovering)
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder
    private var state: some View {
        if let error = cue.outcome.error {
            VStack(alignment: .leading, spacing: 8) {
                CueMark(text: error)
                if let retry { Button(t("送り直す", "Send again")) { retry(cue.id) }.buttonStyle(.aside(compact: true)) }
            }
        } else if cue.isCutOff {
            CueMark(text: t("途中で止めたので、答えはここまでです", "Stopped before the answer was finished"))
        } else if !cue.isComplete {
            HStack(spacing: 7) {
                StatusDot(color: Palette.textSecondary, pulsing: true)
                Text(waiting).font(.ui(12.5)).foregroundStyle(Palette.textSecondary)
            }
        } else if let answer = cue.answer, answer.kind == .answer {
            basis
        }
    }

    private var waiting: String {
        if cue.outcome.isRetrying { return t("返事が遅いので、送り直しています…", "Slow to respond. Sending again…") }
        if cue.state == .waiting { return t("順番を待っています…", "Waiting to be sent…") }
        // 根拠は最後に届く。それまでは、資料にある答えだと思わせない
        return cue.answer == nil ? t("答えを考えています…", "Working on an answer…") : t("続きと出典を待っています…", "Waiting for the rest and its source…")
    }

    @ViewBuilder
    private var basis: some View {
        VStack(alignment: .leading, spacing: 5) {
            if cue.outcome.basis == .materials {
                ForEach(Array(cue.outcome.citations.enumerated()), id: \.offset) { index, citation in source(citation, index) }
            } else {
                CueBasisNote(basis: cue.outcome.basis)
            }
        }
    }

    private func source(_ citation: CueCitation, _ index: Int) -> some View {
        let isOpen = opened == index || (previewsQuote && index == 0)
        return VStack(alignment: .leading, spacing: 6) {
            Button { withMotion(.reveal) { opened = isOpen ? nil : index } } label: {
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    Text(citation.source).multilineTextAlignment(.leading).lineLimit(2)
                    Image(systemName: "chevron.down").font(.system(size: 8, weight: .semibold)).rotationEffect(.degrees(isOpen ? 180 : 0))
                }
                .font(.ui(12))
                .foregroundStyle(Palette.textSecondary)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(t("資料の原文を見る", "Show the original text"))
            .accessibilityLabel(t("出典: ", "Source: ") + citation.source)
            .accessibilityHint(t("資料の原文を見せます", "Shows the original text"))
            .accessibilityValue(isOpen ? t("開いています", "Expanded") : t("閉じています", "Collapsed"))
            if isOpen {
                Text(citation.quote.trimmingCharacters(in: .whitespacesAndNewlines))
                    .font(.ui(12.5))
                    .foregroundStyle(Palette.textSecondary)
                    .lineSpacing(3)
                    .lineLimit(14)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.leading, 12)
                    .overlay(alignment: .leading) { Rectangle().fill(Palette.controlBorder).frame(width: 2) }
                    // コピーのボタンが、文に重ならない
                    .padding(.trailing, 28)
                    .transition(.entrance())
            }
        }
    }
}

/// 資料の一節を見せられないときの、答えの元
private struct CueBasisNote: View {
    var basis: CueBasis

    var body: some View {
        if basis == .outside {
            CueMark(text: CueMark.outside)
        } else {
            Text(t("この会議で前に話したことから", "From earlier in this meeting")).font(.ui(12)).foregroundStyle(Palette.textSecondary)
        }
    }
}

/// 端の窓に出す、最新の答え 1 つ。いつ替えるかは CueGlance が決める
struct CueGlanceView: View {
    @ObservedObject var glance: CueGlance

    var body: some View {
        if let cue = glance.shown, let answer = cue.answer {
            HStack(alignment: .top, spacing: 4) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(t("「\(cue.question)」", "“\(cue.question)”")).font(.ui(12)).foregroundStyle(Palette.textSecondary).lineLimit(1).help(cue.question)
                    CueAnswerText(answer: answer, headline: .ui(15, .semibold), isBrief: true)
                    basis(cue, answer)
                    if glance.hasNext {
                        Button { glance.showNext() } label: { Label(t("次の答えがあります", "There’s a newer answer"), systemImage: "arrow.right") }
                            .buttonStyle(.aside(compact: true))
                            .padding(.top, 4)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                EdgeIconButton(symbol: "xmark", help: glance.hasNext ? t("次の答えに替える", "Show the next answer") : t("この答えを閉じる", "Close this answer"), size: 24) { glance.close() }.padding(.top, -5).padding(.trailing, -7)
            }
        }
    }

    @ViewBuilder
    private func basis(_ cue: MeetingCue, _ answer: CueAnswer) -> some View {
        if !cue.isComplete {
            note(cue.state == .finished ? t("答えはここまでです", "The answer stops here") : t("続きと出典を待っています…", "Waiting for the rest and its source…"))
        } else if answer.kind == .answer {
            if cue.outcome.basis == .materials { note(t("出典: ", "Source: ") + (cue.outcome.citations.first?.source ?? "")) } else { CueBasisNote(basis: cue.outcome.basis) }
        }
    }

    private func note(_ text: String) -> some View { Text(text).font(.ui(12)).foregroundStyle(Palette.textSecondary).lineLimit(1) }
}

/// 答えの文。1 行目を大きく出し、補足を下に並べる
struct CueAnswerText: View {
    var answer: CueAnswer
    var headline: Font
    /// 端の窓では、長い答えを途中で切る
    var isBrief = false

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            if answer.kind == .notInMaterials {
                Text(t("資料にありません", "Not in your documents")).font(.ui(14, .medium)).foregroundStyle(Palette.textSecondary)
            } else {
                Text(answer.headline)
                    .font(headline)
                    .foregroundStyle(Palette.text)
                    .lineSpacing(2)
                    .lineLimit(isBrief ? 4 : nil)
                    .fixedSize(horizontal: false, vertical: true)
                ForEach(Array(answer.points.prefix(isBrief ? 3 : .max).enumerated()), id: \.offset) { _, point in
                    HStack(alignment: .firstTextBaseline, spacing: 7) {
                        Text(verbatim: "・").frame(width: 9).accessibilityHidden(true)
                        Text(point).lineLimit(isBrief ? 2 : nil).fixedSize(horizontal: false, vertical: true)
                    }
                    .font(.ui(13))
                    .foregroundStyle(Palette.text)
                }
                if let missing = answer.missing {
                    Text(t("資料にないこと: ", "Not in your documents: ") + missing)
                        .font(.ui(12.5))
                        .foregroundStyle(Palette.textSecondary)
                        .lineLimit(isBrief ? 2 : nil)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .modifier(Selectable(isOn: !isBrief))
    }

    /// 端の窓はキー入力を受けないので、選んでもコピーできない
    private struct Selectable: ViewModifier {
        var isOn: Bool
        func body(content: Content) -> some View {
            if isOn { content.textSelection(.enabled) } else { content }
        }
    }
}

/// 確かめてほしいことの印
struct CueMark: View {
    var text: String

    static var outside: String { t("資料にない答え。言う前に確かめてください", "Not from your documents. Check before you say it") }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 7) {
            EdgeAlertBadge(size: 14).alignmentGuide(.firstTextBaseline) { $0[.bottom] - 3 }.accessibilityHidden(true)
            Text(text).font(.ui(12.5, .medium)).foregroundStyle(Palette.text).lineSpacing(2).fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// 列の中に置く案内。幅が狭いので、ボタンは文の下に置く
private struct CueNotice<Buttons: View>: View {
    var text: String
    var lines: Int? = nil
    @ViewBuilder var buttons: Buttons

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                EdgeAlertBadge(size: 16).alignmentGuide(.firstTextBaseline) { $0[.bottom] - 3.5 }.accessibilityHidden(true)
                Text(text).font(.ui(12.5)).foregroundStyle(Palette.text).lineSpacing(2).lineLimit(lines).fixedSize(horizontal: false, vertical: true)
            }
            // ボタンがないときに、間を空けない
            FlowLayout(spacing: 6) { buttons.padding(.top, 9) }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Palette.card))
    }
}

/// 録音を止めた後に、答えを読み返すボタン。次の会議を始めるか、アプリを終えるまで出る
struct MeetingCueReview: View {
    var meeting: UUID
    @Environment(\.meetingCues) private var cues

    var body: some View {
        if let cues { Review(cues: cues, meeting: meeting) }
    }

    private struct Review: View {
        @ObservedObject var cues: MeetingCues
        var meeting: UUID
        @State private var isOpen = false

        var body: some View {
            let count = cues.shown.filter { $0.answer != nil }.count
            if cues.meetingID == meeting, !cues.isActive, count > 0 {
                Button(t("質問への答え（\(count)）", "Answers (\(count))")) { isOpen = true }
                    .buttonStyle(.aside(compact: true))
                    .sheet(isPresented: $isOpen) { MeetingCueReviewSheet(cues: cues) }
            }
        }
    }
}

struct MeetingCueReviewSheet: View {
    @ObservedObject var cues: MeetingCues
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        SheetLayout(title: t("質問への答え", "Answers"),
                    subtitle: t("この答えは保存されません。次の録音を始めるか、Koebumi を終了すると消えます。", "These answers aren’t saved. They go away when you start another recording or quit Koebumi."), width: 520) {
            CueList(cues: cues) { EmptyView() }.frame(height: 380)
        } buttons: {
            Spacer()
            Button(t("閉じる", "Close")) { dismiss() }.buttonStyle(.aside(.primary)).keyboardShortcut(.defaultAction)
        }
    }
}
