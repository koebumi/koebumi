import SwiftUI

extension EnvironmentValues {
    /// 会話で出た質問への答え。渡していなければ、答えの画面はどこにも出ない
    @Entry var meetingCues: MeetingCues? = nil
    /// `--snapshot` で、出典の一節を開いて描く
    @Entry var previewsCueQuote = false
}

/// 録音中の画面の右側。メモと、質問への答えを切り替える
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
    /// 選ぶまでは、オンなら答え、オフならメモを見せる
    @State private var chosen: Tab?
    /// 答えの列で最後に見た答え
    @State private var lastSeen = -1

    private var tab: Tab { chosen ?? (cues.isOn ? .answers : .notes) }
    private var latest: MeetingCue? { cues.shown.first { $0.answer != nil } }

    var body: some View {
        if cues.meetingID == meeting {
            VStack(alignment: .leading, spacing: 12) {
                SegmentedControl(selection: Binding { tab } set: { chosen = $0 }, options: [.answers, .notes]) {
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
        Button { chosen = .answers } label: {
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
            if cues.isOn {
                header
                notices
                CueList(cues: cues, retry: cues.retry) { if canWait { empty } }
                asking
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 20) {
                        MeetingCueIntroduction(cues: cues, materials: materials) { showsMaterials = true }
                        // オフにする前の答えは、読めるように残す
                        ForEach(cues.shown) { MeetingCueCard(cue: $0) }
                    }
                }
                .scrollIndicators(.never)
            }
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
                Button(materials.items.isEmpty ? t("資料なし", "No documents") : t("資料 \(materials.items.count) 件", "\(materials.items.count) documents")) { showsMaterials = true }
                    .buttonStyle(.aside(.ghost, compact: true))
                    .fixedSize()
                    .accessibilityHint(t("資料を足すか外します", "Add or remove documents"))
            }
            // 高さを決めておき、状態が変わっても下の答えを動かさない
            Text(status).font(.ui(12)).foregroundStyle(Palette.textTertiary).lineLimit(1).frame(height: 16)
        }
    }

    /// 答えを待てる状態か。送れないときに「ここに出ます」と書かない
    private var canWait: Bool { if case .blocked = cues.preparation { false } else { cues.pause == nil } }

    private var status: String {
        switch cues.preparation {
        case .none, .blocked: return t("今は答えられません", "Can’t answer right now")
        case .reading: return t("資料を読んでいます…", "Reading your documents…")
        case .ready: break
        }
        if cues.pause != nil { return t("自動で答えるのを止めています", "Automatic answers are paused") }
        if cues.kind == .inPerson { return t("ボタンを押したときだけ答えます", "Answers only when you ask") }
        return cues.isChecking ? t("質問かを確かめています…", "Checking for a question…") : t("相手の質問を待っています", "Waiting for a question")
    }

    @ViewBuilder
    private var notices: some View {
        if case .blocked(let reason) = cues.preparation {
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
                Button(t("もう一度", "Try again")) { cues.resume() }.buttonStyle(.aside(.ghost, compact: true))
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
                guard cues.canAsk, !question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
                cues.ask(question)
                question = ""
            }
            .disabled(!cues.canAsk)
            .accessibilityLabel(t("質問を打つ", "Type a question"))
        }
    }
}

/// 答えの一覧。古い答えを読んでいる間は、上に新しい答えが来ても、読んでいる所を動かさない
struct CueList<Empty: View>: View {
    @ObservedObject var cues: MeetingCues
    var retry: ((Int) -> Void)?
    @ViewBuilder var empty: Empty
    @State private var position = ScrollPosition(edge: .top)
    @State private var reading = Reading()
    /// 列の上の端を見ているか
    @State private var isAtTop = true
    /// 上を見ていない間に来た答えがある
    @State private var hasNew = false

    /// 描き直しに使わない、今の位置
    private final class Reading {
        var offset: CGFloat = 0
        /// 札の上の端と下の端
        var cards: [Int: ClosedRange<CGFloat>] = [:]
        /// 見えている中で、いちばん上の札
        var top: Int? { cards.filter { $0.value.upperBound > offset }.min { $0.value.lowerBound < $1.value.lowerBound }?.key }
    }

    var body: some View {
        let shown = cues.shown
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                if shown.isEmpty { empty }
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
            if isAtTop { hasNew = false }
        }
        .onChange(of: shown.first?.id) {
            guard let first = shown.first, !isAtTop else { return }
            // 自分で頼んだ質問は、どこを読んでいても見せる
            if first.isAutomatic { hasNew = true } else { scrollToTop() }
        }
        .overlay(alignment: .top) {
            if hasNew, !isAtTop {
                Button(action: scrollToTop) { Label(t("新しい答えへ", "Newest answer"), systemImage: "arrow.up") }
                    .buttonStyle(.aside(.primary, compact: true))
                    .padding(.top, 6)
                    .transition(.entrance())
            }
        }
        .motion(.reveal, value: hasNew)
        .motion(.reveal, value: shown.map(\.id))
    }

    private func scrollToTop() { withMotion(.reveal) { position.scrollTo(edge: .top) } }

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
            case .materials: EmptyView()
            case .conversation: Text(t("この会議で前に話したことから", "From earlier in this meeting")).font(.ui(12)).foregroundStyle(Palette.textSecondary)
            case .outside: CueMark(text: CueMark.outside)
            }
            // 一般的な知識を足した答えでも、資料から引いた所は確かめられるようにする
            ForEach(Array(cue.outcome.citations.enumerated()), id: \.offset) { index, citation in source(citation, index) }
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

/// オンにする前の説明。何が・いつ・どこへ送られるかと、費用と、画面共有のこと
struct MeetingCueIntroduction: View {
    @ObservedObject var cues: MeetingCues
    @ObservedObject var materials: CueMaterialStore
    var showMaterials: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(t("会議で出た質問への答えを、ここに出します", "See answers to questions here"))
                .font(.ui(15, .medium))
                .foregroundStyle(Palette.text)
                .fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: 10) {
                ForEach(Self.facts(kind: cues.kind, cost: cost), id: \.self) { fact in
                    HStack(alignment: .firstTextBaseline, spacing: 7) {
                        Text(verbatim: "・").frame(width: 9).accessibilityHidden(true)
                        Text(fact).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .font(.ui(12.5))
            .foregroundStyle(Palette.textSecondary)
            .lineSpacing(3)
            FlowLayout(spacing: 8) {
                Button(t("オンにする", "Turn on")) { cues.setOn(true) }.buttonStyle(.aside(.primary))
                Button(materials.items.isEmpty ? t("資料を選ぶ", "Choose documents") : t("資料 \(materials.items.count) 件", "\(materials.items.count) documents"), action: showMaterials)
                    .buttonStyle(.aside)
            }
            Text(t("次の会議でも同じ設定を使います。録音中はいつでもオフにできます。", "Stays on for your next meetings. You can turn it off at any time."))
                .font(.ui(12))
                .foregroundStyle(Palette.textTertiary)
                .lineSpacing(2)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .task { await materials.loadIfNeeded() }
    }

    private var cost: String { CueEstimate(tokens: materials.tokens, instructions: cues.settings.settings.meetingCueGeneral ? .general : .materialsOnly).label }

    static func facts(kind: Meeting.Kind, cost: String) -> [String] {
        [kind == .online
            ? t("相手が話し終わるたびに、その発言と直近の会話、選んだ資料の文字を OpenAI に送ります。音は送りません。",
                "Each time the other side finishes speaking, their words, the recent conversation and the text of your documents are sent to OpenAI. Audio is never sent.")
            : t("対面の会議では、あなたが頼んだときだけ、直近の会話と選んだ資料の文字を OpenAI に送ります。音は送りません。",
                "In person, the recent conversation and the text of your documents are sent to OpenAI only when you ask. Audio is never sent."),
         // 頼んだときだけ送る会議では、1 時間の目安は当てはまらない
         kind == .online ? t("OpenAI の API の料金がかかります。目安は、\(cost)です。", "OpenAI charges your API account: \(cost), as a guide.")
                         : t("頼むたびに、OpenAI の API の料金がかかります。", "OpenAI charges your API account each time you ask."),
         t("画面を共有していると、答えが相手に見えることがあります。", "If you share your screen, others may see the answers.")]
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
