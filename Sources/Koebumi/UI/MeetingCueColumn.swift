import SwiftUI

extension EnvironmentValues {
    /// 会話で出た質問への答え。渡していなければ、答えの画面と設定はどこにも出ない
    @Entry var meetingCues: MeetingCues? = nil
    /// `--snapshot` で、出典の一節を開いて描く
    @Entry var previewsCueQuote = false
}

/// 録音中の画面の右側。質問に答える機能がオフなら、今までと同じメモだけの列にする（機能を見つける場所は設定）。オンなら、メモと答えを切り替える
struct MeetingSideColumn<Notes: View>: View {
    var meeting: UUID
    @ViewBuilder var notes: Notes
    @Environment(\.meetingCues) private var cues

    var body: some View {
        if let cues {
            MeetingCueTabs(meeting: meeting, cues: cues) { notes }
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
    enum Tab: Hashable { case answers, notes }

    var meeting: UUID
    @ObservedObject var cues: MeetingCues
    @ViewBuilder var notes: Notes
    @State private var tab = Tab.answers
    /// 答えの列で最後に見た答え
    @State private var lastSeen = -1

    private var latest: MeetingCue? { cues.shown.first { $0.answer != nil } }

    var body: some View {
        if cues.isOn, cues.meetingID == meeting {
            VStack(alignment: .leading, spacing: 12) {
                SegmentedControl(selection: $tab, options: [.answers, .notes]) {
                    $0 == .answers ? t("質問への答え", "Answers") : t("メモ", "Notes")
                }
                if tab == .answers {
                    MeetingCueColumn(cues: cues, materials: cues.materials)
                } else {
                    if let latest, latest.id > lastSeen { arrival(latest) }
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
                Text(t("新しい答え", "New answer")).font(.ui(12, .medium)).foregroundStyle(Palette.text).fixedSize()
                Text(cue.answer?.headline ?? "").font(.ui(12)).foregroundStyle(Palette.textSecondary).lineLimit(1)
                Spacer(minLength: 0)
                Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold)).foregroundStyle(Palette.textTertiary)
            }
            .padding(.horizontal, 11)
            .frame(height: 32)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Palette.card))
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
    @EnvironmentObject private var navigation: Navigation
    @State private var question = ""
    @State private var showsMaterials = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            CueList(cues: cues, retry: cues.retry) { if canWait { empty } }
            // 案内は下に置く。出ても消えても、上の答えの位置が変わらない
            notices
            asking
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .sheet(isPresented: $showsMaterials) { CueMaterialsSheet(materials: materials, isGeneral: cues.settings.settings.meetingCueGeneral) }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(t("質問に答える", "Answer questions")).font(.ui(13)).foregroundStyle(Palette.text).lineLimit(1)
                AsideSwitch(isOn: Binding { cues.isOn } set: { cues.setOn($0) }).accessibilityLabel(t("質問に答える", "Answer questions"))
                Spacer(minLength: 0)
                Button(materials.items.isEmpty ? t("資料なし", "No documents") : t("資料 \(materials.items.count) 件", "\(materials.items.count) document\(materials.items.count == 1 ? "" : "s")")) { showsMaterials = true }
                    .buttonStyle(.aside(.ghost, compact: true))
                    .fixedSize()
                    .accessibilityHint(t("資料を足すか外します", "Add or remove documents"))
            }
            // 高さを決めておき、状態が変わっても下の答えを動かさない
            Text(status).font(.ui(12)).foregroundStyle(Palette.textTertiary).lineLimit(1).frame(height: 16)
        }
    }

    /// 答えを待てる状態か。送れないときに「ここに出ます」と書かない
    private var canWait: Bool { !cues.preparation.isBlocked && cues.pause == nil }

    private var status: String {
        switch cues.preparation {
        case .none, .noMaterials, .blocked: return t("今は答えられません", "Can’t answer right now")
        case .reading: return t("資料を読んでいます…", "Reading your documents…")
        case .ready: break
        }
        if cues.pause != nil { return t("自動で答えるのを止めています", "Automatic answers are paused") }
        if cues.kind == .inPerson { return t("ボタンを押したときだけ答えます", "Answers only when you ask") }
        return cues.isChecking ? t("質問かを確かめています…", "Checking for a question…") : t("相手の質問を待っています", "Waiting for a question")
    }

    @ViewBuilder
    private var notices: some View {
        if cues.preparation == .noMaterials {
            CueNotice(text: (materials.unreadable.map { $0 + "\n" } ?? "") + CueMaterialStore.needed) {
                Button(t("資料を足す", "Add documents")) { CueMaterialsList.choose(materials) }.buttonStyle(.aside(compact: true))
                if !materials.items.isEmpty { Button(t("もう一度", "Try again")) { cues.resume() }.buttonStyle(.aside(.ghost, compact: true)) }
            }
        } else if case .blocked(let reason) = cues.preparation {
            CueNotice(text: reason) {
                if reason == CueKey.missing {
                    Button(t("AI エンジンを開く", "Open AI engines")) { navigation.go(.engines) }.buttonStyle(.aside(compact: true))
                } else {
                    Button(t("資料を見る", "Show documents")) { showsMaterials = true }.buttonStyle(.aside(compact: true))
                }
                Button(t("もう一度", "Try again")) { cues.resume() }.buttonStyle(.aside(.ghost, compact: true))
            }
        } else if let pause = cues.pause {
            CueNotice(text: pause.reason) {
                if let link = pause.link { Link(t("OpenAI のページを開く", "Open OpenAI"), destination: link).buttonStyle(.aside(compact: true)) }
                if pause.isSpending { Button(t("続ける", "Continue")) { cues.keepSpending() }.buttonStyle(.aside(compact: true)) }
                if pause.canResume { Button(t("もう一度", "Try again")) { cues.resume() }.buttonStyle(.aside(.ghost, compact: true)) }
            }
        } else if let failure = cues.failure {
            CueNotice(text: t("「\(failure.question)」を確かめられませんでした。", "Couldn’t check “\(failure.question)”. ") + failure.reason, lines: 4) {
                Button(t("送り直す", "Send again")) { cues.retry(failure.cue) }.buttonStyle(.aside(compact: true))
                Button(t("閉じる", "Dismiss")) { cues.failure = nil }.buttonStyle(.aside(.ghost, compact: true))
            }
        }
    }

    private var empty: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(cues.kind == .online
                ? t("相手が質問すると、答えがここに出ます。", "When someone asks a question, the answer appears here.")
                : t("対面の会議では声の主を分けられないので、自動では答えません。質問が出たら、下のボタンを押してください。",
                    "In-person meetings don’t tell speakers apart, so nothing is answered automatically. When a question comes up, use the button below."))
            if materials.items.isEmpty { Text(CueMaterialsList.emptyNote(isGeneral: cues.settings.settings.meetingCueGeneral)) }
        }
        .font(.ui(13))
        .foregroundStyle(Palette.textSecondary)
        .lineSpacing(3)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var asking: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button { cues.answerNow() } label: { Text(t("今の話から答える", "Answer what was just said")).frame(maxWidth: .infinity) }
                .buttonStyle(.aside)
                .disabled(!cues.canAsk || !cues.hasTalk)
                .help(t("相手の直前の話に、質問かどうかを確かめずに答えます", "Answers the last thing said, without checking whether it was a question"))
            AsideTextField(placeholder: t("質問を打つ", "Type a question"), text: $question) {
                // 送れないときは、打った文を残す
                guard cues.canAsk, !question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
                cues.ask(question)
                question = ""
            }
            .disabled(!cues.canAsk)
            .accessibilityLabel(t("質問を打つ", "Type a question"))
            if !cues.preparation.isBlocked, let problem = cues.askingProblem {
                Text(problem).font(.ui(12)).foregroundStyle(Palette.textSecondary).fixedSize(horizontal: false, vertical: true)
            }
        }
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
    /// 上を見ていない間に来た答えがある
    @State private var hasNew = false
    /// 列に出した中で、いちばん新しい札の番号。これより新しい札は、まだ足していない
    @State private var revealed = -1
    /// 上の端で読んでいる答えと、それを出した時刻
    @State private var read: (id: Int, since: ContinuousClock.Instant)?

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
    /// 読み終わるまでの残り。答えが伸びたら、その分だけ延びる
    private var remaining: Double {
        guard isAtTop, let read, let cue = visible.first(where: { $0.id == read.id }) else { return 0 }
        return holding(cue.answer) - read.since.elapsed
    }

    var body: some View {
        let shown = visible
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                if cues.shown.isEmpty { empty }
                ForEach(shown) { cue in
                    MeetingCueCard(cue: cue, retry: cues.canAsk ? retry : nil)
                        .onGeometryChange(for: ClosedRange<CGFloat>.self) { let frame = $0.frame(in: .named("cues")); return frame.minY...max(frame.minY, frame.maxY) }
                            action: { old, new in moved(cue.id, new) }
                        .onDisappear { reading.cards[cue.id] = nil }
                }
            }
            .coordinateSpace(.named("cues"))
            .frame(maxWidth: .infinity, alignment: .leading)
            // 読んでいる所を保つ間は、動きを付けない（動いている途中の位置に合わせてしまう）
            .transaction { if !isAtTop { $0.animation = nil } }
        }
        .scrollIndicators(.never)
        .scrollPosition($position)
        .onScrollGeometryChange(for: CGFloat.self) { $0.contentOffset.y + $0.contentInsets.top } action: { _, offset in
            reading.offset = offset
            if isAtTop != (offset < 12) { isAtTop = offset < 12 }
            // 上の端まで戻った。まだ足していない札があれば、読み終わるまでは知らせておく
            if isAtTop, cues.shown.first?.id ?? -1 <= revealed { hasNew = false }
        }
        .onChange(of: cues.shown.first?.id, initial: true) { reveal() }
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

/// 1 つの質問と答え
struct MeetingCueCard: View {
    var cue: MeetingCue
    var retry: ((Int) -> Void)? = nil
    /// 原文の一節を見せている出典
    @State private var opened: Int?
    @Environment(\.previewsCueQuote) private var previewsQuote

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text((cue.time.map { playbackTime($0) + t("　", "  ") } ?? "") + t("「\(cue.question)」", "“\(cue.question)”"))
                .font(.ui(12.5))
                .foregroundStyle(Palette.textSecondary)
                .lineLimit(2)
                .help(cue.question)
                .padding(.bottom, 5)
            if let answer = cue.answer { CueAnswerText(answer: answer) }
            state.padding(.top, cue.answer == nil ? 0 : 9)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(RoundedRectangle(cornerRadius: Metrics.cardRadius, style: .continuous).fill(Palette.card))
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
        VStack(alignment: .leading, spacing: 7) {
            switch cue.outcome.basis {
            case .materials: ForEach(Array(cue.outcome.citations.enumerated()), id: \.offset) { index, citation in source(citation, index) }
            case .conversation: Text(t("この会議で前に話したことから", "From earlier in this meeting")).font(.ui(12)).foregroundStyle(Palette.textSecondary)
            case .outside: CueMark(text: CueMark.outside)
            }
        }
    }

    private func source(_ citation: CueCitation, _ index: Int) -> some View {
        let isOpen = opened == index || (previewsQuote && index == 0)
        return VStack(alignment: .leading, spacing: 6) {
            Button { withMotion(.reveal) { opened = isOpen ? nil : index } } label: {
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    Text(t("出典: ", "Source: ") + citation.source).multilineTextAlignment(.leading).lineLimit(2)
                    Image(systemName: "chevron.down").font(.system(size: 8, weight: .semibold)).rotationEffect(.degrees(isOpen ? 180 : 0))
                }
                .font(.ui(12))
                .foregroundStyle(Palette.textSecondary)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(t("資料の原文を見る", "Show the original text"))
            .accessibilityHint(t("資料の原文を見せます", "Shows the original text"))
            .accessibilityValue(isOpen ? t("開いています", "Expanded") : t("閉じています", "Collapsed"))
            if isOpen {
                Text(citation.quote.trimmingCharacters(in: .whitespacesAndNewlines))
                    .font(.ui(12.5))
                    .foregroundStyle(Palette.text)
                    .lineSpacing(3)
                    .lineLimit(14)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
                    .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Palette.hover))
                    .transition(.entrance())
            }
        }
    }
}

/// 答えの文。1 行目を大きく出し、補足を下に並べる
struct CueAnswerText: View {
    var answer: CueAnswer
    /// 小さな窓では、長い答えを途中で切る
    var isBrief = false

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            if answer.kind == .notInMaterials {
                Text(t("資料にありません", "Not in your documents")).font(.ui(14, .medium)).foregroundStyle(Palette.textSecondary)
            } else {
                Text(answer.headline)
                    .font(.ui(15.5, .semibold))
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

    /// 小さな窓では、文字を選べるようにすると押してもドラッグしても反応しなくなる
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
            SymbolBadge(symbol: "exclamationmark", size: 14).alignmentGuide(.firstTextBaseline) { $0[.bottom] - 3 }.accessibilityHidden(true)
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
        VStack(alignment: .leading, spacing: 9) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                SymbolBadge(symbol: "exclamationmark", size: 16).alignmentGuide(.firstTextBaseline) { $0[.bottom] - 3.5 }.accessibilityHidden(true)
                Text(text).font(.ui(12.5)).foregroundStyle(Palette.text).lineSpacing(2).lineLimit(lines).fixedSize(horizontal: false, vertical: true)
            }
            FlowLayout(spacing: 6) { buttons }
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
