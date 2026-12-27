import AppKit
import SwiftUI

// 端の窓の、見出しの下に重ねる場所。答えだけの窓でも、全体の窓でも、同じ部品を同じ所に置く

/// 上から、お知らせ（録音の警告・送れない理由と失敗）、線、答えか考えている質問
struct MeetingAnswerPlace: View {
    var warnings: [String]
    var notice: AnyView?
    var answer: AnyView?
    var waiting: MeetingWindowAnswers.Waiting?
    /// 見出しも会話もない、答えだけの窓か
    var isAlone = false
    /// 止めるかを確かめているので、薄くするか
    var isDimmed = false
    /// これより高くしない。超える分は、中でスクロールする
    var limit: CGFloat
    @Binding var notesHeight: CGFloat
    @Environment(\.edgeFit) private var fit

    /// 答えだけの窓で、お知らせの上に空ける。見出しの下では空けない
    static func top(hasNotes: Bool) -> CGFloat { hasNotes ? 10 : 0 }

    var body: some View {
        let hasNotes = !warnings.isEmpty || notice != nil, hasContent = answer != nil || waiting != nil
        Squeeze(limit: limit + (isAlone ? Self.top(hasNotes: hasNotes) + EdgeAnswerMetrics.bottom : 0)) {
            if hasNotes {
                notes(isShort: hasContent && fit != .regular)
                    .onGeometryChange(for: CGFloat.self, of: \.size.height) { notesHeight = $0 }
                    .padding(.top, isAlone ? Self.top(hasNotes: true) : 0)
                    .edgeOpens(0, staysFromPeek: true)
                    .squeezes(least: fit.note)
            }
            // 出入りの間、2 つが縦に並ばないように重ねる
            ZStack(alignment: .top) {
                if hasContent {
                    Group {
                        if let answer { answer } else if let waiting { CueThinking(question: waiting.question, text: waiting.text) }
                    }
                    .edgeOpens(0, staysFromPeek: true)
                    .transition(.opacity.animation(.easeOut(duration: EdgeReveal.faceTime)))
                }
            }
            .environment(\.isAnswerAlone, isAlone)
            .environment(\.answerRoom, limit - (hasNotes ? (warnings.isEmpty || notice == nil ? 1 : 2) * fit.note + 1 : 0))
            .edgeConfirms(isDimmed, MeetingWindowView.dim)
            .squeezes()
        }
        .frame(width: EdgeWindowMetrics.width)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(t("質問への答え", "Answer"))
    }

    /// isShort なら、それぞれ 1 行だけにする。警告の長さや答えの中身で、答えの場所を変えない
    private func notes(isShort: Bool) -> some View {
        Squeeze(limit: isShort ? (warnings.isEmpty || notice == nil ? 1 : 2) * fit.note + 1 : .infinity) {
            if !warnings.isEmpty {
                SqueezedScroll {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(Array(warnings.enumerated()), id: \.offset) { _, warning in EdgeAlertLine(text: warning, lines: isShort ? 1 : nil) }
                    }
                    .padding(.horizontal, EdgeAnswerMetrics.inset)
                    .padding(.bottom, notice == nil ? 11 : 8)
                }
                .squeezes(least: fit.note)
            }
            if let notice {
                SqueezedScroll { notice.padding(.horizontal, EdgeAnswerMetrics.inset).padding(.bottom, 11) }.squeezes(least: fit.note)
            }
            EdgeLine()
        }
    }
}

/// 窓の高さに合わせた、余白の詰め方。答えの中身では変えない。書いている途中で行が動かないようにする
enum EdgeFit {
    /// ふだん（窓は 300pt）、低い画面で余白を詰める、それでも足りないので質問の行も省く
    case regular, tight, tightest

    /// height は窓の高さ、notes は録音の警告と、送れない案内の数。答えの 1 行目と注意の行まで入る、いちばんゆったりした詰め方を選ぶ
    init(height: CGFloat, notes: Int, hasField: Bool) {
        self = [.regular, .tight].first { (fit: EdgeFit) in
            let question = fit.top + EdgeAnswerMetrics.question, lines = question + fit.headline + fit.caution + 19
            return MeetingWindowView.header + (hasField ? fit.field : 0) + fit.last + lines + (notes == 0 ? 0 : CGFloat(notes) * fit.note + 1) <= height
        } ?? .tightest
    }

    /// 上の線を含めた質問の欄と、最新の 1 行の高さ
    var field: CGFloat { switch self { case .regular: 49; case .tight: 40; case .tightest: 31 } }
    var last: CGFloat { self == .regular ? 38 : 24 }
    /// 答えの上に空ける高さと、1 行目の上下に空ける高さ
    var top: CGFloat { switch self { case .regular: 8; case .tight: 4; case .tightest: 0 } }
    var gap: CGFloat { self == .regular ? 6 : 0 }
    /// 注意の行の上に空ける高さ
    var caution: CGFloat { switch self { case .regular: 8; case .tight: 3; case .tightest: 0 } }
    /// 場所が足りなくても見せる、お知らせの 1 行目と、答えの 1 行目
    var note: CGFloat { switch self { case .regular: 32; case .tight: 22; case .tightest: 20 } }
    var headline: CGFloat { self == .regular ? 36 : 30 }
    /// 「資料にないこと」の上に空ける高さと、場所が足りなくても見せる高さ。ふだんは 2 行、詰めたときは 1 行
    var missingGap: CGFloat { switch self { case .regular: 4; case .tight: 3; case .tightest: 0 } }
    var missing: CGFloat { missingGap + (self == .regular ? 38 : 19) }
    /// 質問・答えの 1 行目・「資料にないこと」・もう 1 つの注意か出典が、欠けずに入る高さ
    var heightWithMissing: CGFloat { (self == .tightest ? 0 : top + EdgeAnswerMetrics.question) + headline + missing + caution + 20 }

    /// 「資料にないこと」がある答えを room に置くときの詰め方。窓の残りの部分は変えない
    func withMissing(in room: CGFloat) -> EdgeFit {
        switch self {
        case .regular where heightWithMissing <= room: .regular
        case .regular, .tight: EdgeFit.tight.heightWithMissing <= room ? .tight : .tightest
        case .tightest: .tightest
        }
    }
}

enum EdgeAnswerMetrics {
    static let inset: CGFloat = 14, bottom: CGFloat = 14
    /// 質問の行の高さと、その右に × のために空ける幅
    static let question: CGFloat = 19.2, close: CGFloat = 23
    /// 「次の答えがあります」の行
    static let next: CGFloat = 38
}

extension Text {
    /// 1 行の高さを決めて置く。字の大きさが違っても、行の間を見本どおりにそろえる
    func edgeText(_ size: CGFloat, _ weight: Font.Weight = .regular, height: CGFloat) -> some View {
        let gap = max(0, height - NSFont.systemFont(ofSize: size).lineHeight)
        return font(.ui(size, weight)).lineSpacing(gap).padding(.vertical, gap / 2)
    }
}

private extension View {
    /// 書いている途中の答えは、届いた字から濃くする
    func inks(_ text: String) -> some View {
        overlayPreferenceValue(Text.LayoutKey.self) { layouts in
            if let layout = layouts.first { FreshInkVeil(text: text, layout: layout, ground: Palette.panel) }
        }
    }
}

extension NSFont {
    /// SwiftUI の Text が 1 行に使う高さ
    var lineHeight: CGFloat { (ascender - descender + leading).rounded(.up) }
}

/// 答えの上に出す質問。長ければ途中で切り、全文は乗せると読める
struct CueQuestion: View {
    var text: String
    /// 右に × を置くか
    var isClosable = false

    var body: some View {
        Text(text)
            .font(.ui(12))
            .foregroundStyle(Palette.textSecondary)
            .lineLimit(1)
            .frame(maxWidth: .infinity, minHeight: EdgeAnswerMetrics.question, maxHeight: EdgeAnswerMetrics.question, alignment: .leading)
            .padding(.trailing, isClosable ? EdgeAnswerMetrics.close : 0)
            .help(text)
            .accessibilityLabel(t("質問: ", "Question: ") + text)
    }
}

/// 確かめてほしいことの 1 行。端の窓では地を付けず、印だけで見分ける
struct EdgeAlertLine: View {
    var text: String
    var lines: Int?

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            EdgeAlertBadge(size: 15).padding(.top, 2).accessibilityHidden(true)
            Text(text)
                .edgeText(12.5, height: 19)
                .foregroundStyle(EdgePalette.say)
                .lineLimit(lines)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .help(lines == nil ? "" : text)
        .accessibilityElement(children: .combine)
    }
}

extension EnvironmentValues {
    /// 送った質問が、欄から答えの面へ飛んでいる途中か
    @Entry var isQuestionFlying = false
    /// 答えだけの窓か
    @Entry var isAnswerAlone = false
    /// 低い画面での、余白の詰め方
    @Entry var edgeFit = EdgeFit.regular
    /// お知らせを縮めたときに、答えに使える高さ
    @Entry var answerRoom = CGFloat.infinity
    /// 画像の書き出しで、答えに乗せた様子を描く
    @Entry var hoversAnswer = false
}

/// 答えを考えている間
private struct CueThinking: View {
    var question: String?
    var text: String
    @Environment(\.isQuestionFlying) private var isFlying
    @Environment(\.edgeFit) private var fit

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            // 質問がまだ分からない間も、下の文の場所を変えない
            if fit == .tightest {
                EmptyView()
            } else if let question {
                CueQuestion(text: question).edgePlays(.thinking, 0.4, onAppear: true) { EdgeLook(opacity: EdgeReveal.fade($0)) }.id(question)
                    // 送った文が飛んでくる間は、二重に見せない
                    .opacity(isFlying ? 0 : 1)
            } else {
                Color.clear.frame(height: EdgeAnswerMetrics.question)
            }
            HStack(spacing: 8) {
                Text(text).edgeText(14, height: 22.4).foregroundStyle(EdgePalette.say).lineLimit(1)
                EdgeDots()
            }
            .edgePlays(.thinking, 0.4, onAppear: true) { EdgeLook(opacity: EdgeReveal.fade($0, after: 0.15)) }
            // 飛んでくる文は、この行の上を通る。着いてから出す
            .opacity(isFlying ? 0 : 1)
            .animation(.easeOut(duration: 0.16), value: isFlying)
            .accessibilityElement(children: .combine)
        }
        .padding(.horizontal, EdgeAnswerMetrics.inset)
        .padding(.top, fit.top)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// 端の窓に出す、最新の答え 1 つ。いつ替えるかは CueGlance が決める
struct CueGlanceView: View {
    @ObservedObject var glance: CueGlance
    var close: @MainActor () -> Void
    /// 最後に出した答え。閉じた後の、消えていく間も見せる
    @State private var last: MeetingCue?
    /// 答えが替わったばかりか
    @State private var changed = EdgeSettling()
    @State private var hovering = false
    @Environment(\.isAnswerAlone) private var isAlone
    @Environment(\.hoversAnswer) private var hovers
    @Environment(\.isSnapshot) private var isSnapshot
    @Environment(\.edgeFit) private var windowFit
    @Environment(\.answerRoom) private var answerRoom

    var body: some View {
        if let cue = glance.shown ?? last, let answer = cue.answer {
            let hasNext = isAlone && glance.hasNext, isPointed = hovering || hovers
            let missing = answer.kind == .notInMaterials ? nil : answer.missing.map { t("資料にないこと: ", "Not in your documents: ") + $0 }
            // 「次の答えがあります」の行は、下の余白の代わりに置く
            let room = answerRoom - (hasNext ? EdgeAnswerMetrics.next + 12 - EdgeAnswerMetrics.bottom : 0)
            let fit = missing == nil ? windowFit : windowFit.withMissing(in: room), isFull = missing != nil && fit.heightWithMissing > room
            // 警告と案内が両方出た低い画面で、ほかの注意もあるときだけ、答えと一緒にスクロールする
            let isInside = isFull && hasCaution(cue, answer)
            let source = source(of: cue, answer), showsSource = source != nil && isPointed && !isFull
            Squeeze {
                if fit != .tightest { CueQuestion(text: cue.question, isClosable: true).padding(.horizontal, EdgeAnswerMetrics.inset).padding(.top, fit.top) }
                SqueezedScroll {
                    text(cue, answer, source: source, missing: isInside ? missing : nil, fit: fit)
                        // 質問の行がなければ、× は答えの 1 行目の右に来る
                        .padding(.trailing, fit == .tightest ? EdgeAnswerMetrics.close : 0)
                        .padding(.horizontal, EdgeAnswerMetrics.inset)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        // 答えごとに、初めて見せるときだけ動かす
                        .id(cue.id)
                }
                .squeezes(least: fit.headline)
                // 答えが長くても、口に出す前に知らないと困ることが見えるように、スクロールの外に置く
                if let missing, !isInside {
                    SqueezedScroll {
                        // 1 行に縮めたときは「…」で続きを知らせ、乗せると全文をスクロールできる
                        missingLine(missing).lineLimit(fit == .regular || isPointed ? nil : 1).padding(.top, fit.missingGap).padding(.horizontal, EdgeAnswerMetrics.inset)
                    }
                    .squeezes(least: fit.missing)
                }
                caution(cue, answer, fit)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, EdgeAnswerMetrics.inset)
                if showsSource, let source {
                    HStack(spacing: 5) {
                        Image(systemName: source.symbol).font(.system(size: 11)).frame(width: 13, height: 13)
                        Text(source.text).font(.ui(12)).lineLimit(1).truncationMode(.middle).help(source.text)
                    }
                    .foregroundStyle(Palette.textSecondary)
                    .frame(maxWidth: .infinity, minHeight: 16, maxHeight: 16, alignment: .leading)
                    .padding(.horizontal, EdgeAnswerMetrics.inset)
                    .padding(.top, fit == .tightest ? 4 : 7)
                    // 1 行目の値として読み上げる
                    .accessibilityHidden(true)
                    .transition(.opacity.animation(.easeOut(duration: 0.12)))
                }
                if hasNext { next } else if isAlone { Color.clear.frame(height: EdgeAnswerMetrics.bottom) }
            }
            .overlay(alignment: .topTrailing) {
                EdgeIconButton(symbol: "xmark", help: glance.hasNext ? t("次の答えに替える", "Show the next answer") : t("この答えを閉じる", "Close this answer"), size: 24) { settled(close) }
                    .padding(.top, fit.top + (fit == .tightest ? fit.headline : EdgeAnswerMetrics.question) / 2 - 12)
                    .padding(.trailing, 9.5)
            }
            .contentShape(Rectangle())
            // 画像の書き出しでは、本物のポインタに左右されないようにする
            .onHover { hovering = $0 && !isSnapshot }
            .allowsHitTesting(glance.shown != nil)
            .onReceive(glance.$shown) { if let shown = $0 { last = shown } }
            .onChange(of: cue.id) { changed.start() }
            .task(id: Seen(id: cue.id, isDone: cue.state == .finished)) {
                guard cue.state == .finished, (try? await Task.sleep(for: .seconds(1))) != nil else { return }
                glance.played.insert(cue.id)
            }
        }
    }

    private struct Seen: Hashable { var id: Int, isDone: Bool }

    /// 答えが替わった所を続けて押しても、替わったばかりの答えまで閉じない
    private func settled(_ action: () -> Void) { if changed.isDone { action() } }

    private func text(_ cue: MeetingCue, _ answer: CueAnswer, source: Source?, missing: String?, fit: EdgeFit) -> some View {
        let plays = !glance.played.contains(cue.id), delays = EdgeReveal.wipeDelays
        return VStack(alignment: .leading, spacing: 0) {
            if answer.kind == .notInMaterials {
                Text(t("資料にありません", "Not in your documents")).edgeText(21, .medium, height: 29.4).foregroundStyle(Palette.textSecondary).padding(.vertical, fit.gap).edgeWipes(plays, after: delays.headline)
            } else {
                Text(answer.headline).edgeText(21, .semibold, height: 29.4).foregroundStyle(Palette.text).fixedSize(horizontal: false, vertical: true).inks(answer.headline).padding(.vertical, fit.gap)
                    .accessibilityValue(source.map { $0.label + $0.text } ?? "")
                    .edgeWipes(plays, after: delays.headline)
                ForEach(Array(answer.points.enumerated()), id: \.offset) { i, point in
                    HStack(alignment: .firstTextBaseline, spacing: 0) {
                        // 1 つだけなら、並びではない
                        if answer.points.count > 1 { Text(verbatim: "・").font(.ui(14)).accessibilityHidden(true) }
                        Text(point).edgeText(14, height: 22.4).fixedSize(horizontal: false, vertical: true).inks(point)
                    }
                    .foregroundStyle(EdgePalette.say)
                    .padding(.top, i == 0 ? 0 : 4)
                    .edgeWipes(plays, after: delays.points)
                }
                if let missing { missingLine(missing).padding(.top, fit.missingGap) }
            }
        }
    }

    private func missingLine(_ text: String) -> some View {
        Text(text).edgeText(12.5, height: 19).foregroundStyle(Palette.textSecondary).fixedSize(horizontal: false, vertical: true)
    }

    private func hasCaution(_ cue: MeetingCue, _ answer: CueAnswer) -> Bool { !cue.isComplete || (answer.kind == .answer && cue.outcome.basis == .outside) }

    /// 口に出す前に知らないと困ること。答えの動きを待たず、いつも出す
    @ViewBuilder
    private func caution(_ cue: MeetingCue, _ answer: CueAnswer, _ fit: EdgeFit) -> some View {
        if !cue.isComplete {
            Text(cue.state == .finished ? t("答えはここまでです", "The answer stops here") : t("続きと出典を待っています", "Waiting for the rest and its source"))
                .font(.ui(12)).lineLimit(1).foregroundStyle(Palette.textSecondary).frame(height: 16).padding(.top, fit.caution - (fit == .regular ? 1 : 0))
        } else if answer.kind == .answer, cue.outcome.basis == .outside {
            EdgeAlertLine(text: CueMark.outside).padding(.top, fit.caution)
        }
    }

    private struct Source { var symbol: String, label = "", text: String }

    /// 答えの元。確かめたいときに、答えに乗せると見える
    private func source(of cue: MeetingCue, _ answer: CueAnswer) -> Source? {
        guard cue.isComplete, answer.kind == .answer else { return nil }
        return switch cue.outcome.basis {
        case .materials: cue.outcome.citations.first.map { Source(symbol: "doc.text", label: t("出典: ", "Source: "), text: $0.source) }
        case .outside: nil
        default: Source(symbol: "text.bubble", text: t("この会議で前に話したことから", "From earlier in this meeting"))
        }
    }

    /// 答えだけの窓で、読んでいる答えを替えずに、次があることだけを伝える。開いた窓では、見出しに出る
    private var next: some View {
        HStack(spacing: 8) {
            Text(t("次の答えがあります", "There’s another answer"))
            Spacer(minLength: 0)
            Button(t("見る", "Show")) { settled { glance.showNext() } }.buttonStyle(EdgeButtonStyle(size: 12, inset: 7)).fixedSize()
        }
        .font(.ui(12))
        .foregroundStyle(Palette.textSecondary)
        .padding(.leading, EdgeAnswerMetrics.inset)
        .padding(.trailing, EdgeAnswerMetrics.inset - 7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(height: EdgeAnswerMetrics.next)
        .overlay(alignment: .top) { EdgeLine() }
        .padding(.top, 12)
    }
}

// MARK: - 高さを分け合う

private struct SqueezesKey: LayoutValueKey { static let defaultValue: CGFloat? = nil }

extension View {
    /// 場所が足りないとき、Squeeze がこの部品を縮める。least より低くはしない
    func squeezes(least: CGFloat = 0) -> some View { layoutValue(key: SqueezesKey.self, value: least) }
}

/// 縦に並べ、limit か渡された高さに収まらない分だけ、縮められる部品を縮める。下にあるものから先に、least まで縮める
struct Squeeze: Layout {
    var limit = CGFloat.infinity

    private func heights(_ width: CGFloat?, _ height: CGFloat, _ subviews: Subviews) -> [CGFloat] {
        let natural = subviews.map { $0.sizeThatFits(ProposedViewSize(width: width, height: nil)).height }
        var over = natural.reduce(0, +) - height, result = natural
        guard over > 0.01 else { return natural }
        let soft = subviews.enumerated().compactMap { i, subview -> (index: Int, least: CGFloat)? in
            // 中にも Squeeze があれば、そこで縮められない分も残す
            subview[SqueezesKey.self].map { (i, min(natural[i], max($0, subview.sizeThatFits(ProposedViewSize(width: width, height: 0)).height))) }
        }
        for (i, least) in soft.reversed() {
            let part = min(over, natural[i] - least)
            (result[i], over) = (result[i] - part, over - part)
        }
        // 残す分だけで場所を超えるなら、収めるほうを選ぶ。高さ 0 は、どこまで縮められるかを聞かれている
        let left = soft.reduce(0) { $0 + $1.least }
        if height > 0, over > 0.01, left > 0 { for (i, least) in soft { result[i] = least * max(0, left - over) / left } }
        return result
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? subviews.map { $0.sizeThatFits(.unspecified).width }.max() ?? 0
        return CGSize(width: width, height: heights(width, min(limit, proposal.height ?? .infinity), subviews).reduce(0, +))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for (subview, height) in zip(subviews, heights(bounds.width, bounds.height, subviews)) {
            subview.place(at: CGPoint(x: bounds.minX, y: y), proposal: ProposedViewSize(width: bounds.width, height: height))
            y += height
        }
    }
}

/// 中身の高さで置き、縮められたら中でスクロールする。続きがある側は、薄くして知らせる
struct SqueezedScroll<Content: View>: View {
    @ViewBuilder var content: Content
    @State private var cut = Cut()

    private struct Cut: Equatable { var top = false, bottom: CGFloat = 0 }

    var body: some View {
        ScrollView { content.frame(maxWidth: .infinity, alignment: .leading) }
            .scrollIndicators(.never)
            .scrollBounceBehavior(.basedOnSize)
            .onScrollGeometryChange(for: Cut.self) { Cut(top: $0.contentOffset.y > 1,
                    // 1 行目しか見えない高さでは、その行を薄くしない。いちばん高い 1 行目の字は、上から 24pt までに入る
                    bottom: $0.contentSize.height - $0.containerSize.height - $0.contentOffset.y > 1 ? max(0, min(22, $0.containerSize.height / 4, $0.containerSize.height - 24)) : 0) } action: { cut = $1 }
            .mask(EdgeFade(top: cut.top ? 12 : 0, bottom: cut.bottom))
    }
}

// MARK: - 考えている間の点

/// 波打つ 3 つの点。動かすのは Core Animation なので、待つ間、アプリは何もしない
struct EdgeDots: View {
    @Environment(\.isSnapshot) private var isSnapshot
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    static let size: CGFloat = 5, gap: CGFloat = 3.5
    /// 1 周の秒数
    static let period = 2 * Double.pi / 7

    /// time 秒後に、i 番目の点が上がっている高さ
    static func lift(_ i: Int, at time: Double) -> Double { 4 * pow(max(0, sin(time * 7 - Double(i) * 0.85)), 2) }

    var body: some View {
        Group {
            if isSnapshot {
                HStack(spacing: Self.gap) {
                    ForEach(0..<3, id: \.self) { i in Circle().fill(Palette.textSecondary).frame(width: Self.size, height: Self.size).offset(y: -Self.lift(i, at: 0.25)) }
                }
            } else {
                Host(isCalm: reduceMotion || Motion.isReduced)
            }
        }
        .frame(width: Self.size * 3 + Self.gap * 2, height: Self.size)
        .accessibilityHidden(true)
    }

    private struct Host: NSViewRepresentable {
        var isCalm: Bool
        func makeNSView(context: Context) -> Dots { Dots() }
        func updateNSView(_ view: Dots, context: Context) { view.isCalm = isCalm }
    }

    final class Dots: NSView {
        private let dots = (0..<3).map { _ in CALayer() }
        var isCalm = false { didSet { if isCalm != oldValue { play() } } }

        init() {
            super.init(frame: .zero)
            wantsLayer = true
            for (i, dot) in dots.enumerated() {
                dot.frame = CGRect(x: CGFloat(i) * (EdgeDots.size + EdgeDots.gap), y: 0, width: EdgeDots.size, height: EdgeDots.size)
                dot.cornerRadius = EdgeDots.size / 2
                layer?.addSublayer(dot)
            }
        }

        @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            tint()
            play()
        }

        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            tint()
        }

        private func tint() {
            effectiveAppearance.performAsCurrentDrawingAppearance {
                for dot in dots { dot.backgroundColor = NSColor(Palette.textSecondary).cgColor }
            }
        }

        private func play() {
            for (i, dot) in dots.enumerated() {
                dot.removeAllAnimations()
                guard window != nil, !isCalm else { continue }
                let wave = CAKeyframeAnimation(keyPath: "transform.translation.y")
                wave.values = (0...24).map { EdgeDots.lift(i, at: EdgeDots.period * Double($0) / 24) }
                (wave.duration, wave.repeatCount) = (EdgeDots.period, .infinity)
                dot.add(wave, forKey: "wave")
            }
        }
    }
}
