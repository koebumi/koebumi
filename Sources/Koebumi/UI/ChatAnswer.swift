import AppKit
import SwiftUI

// 会議の窓の、答えの吹き出し。会話の中でも、答えだけの小さな窓でも、同じ部品を使う

/// 会議の窓の色。見本（docs の edge-window-mock-6.html の 1 番）と同じ。字と地の明暗の差は、どれも 4.5:1 以上
enum ChatPalette {
    static let ground = Color.dynamic(0xf6f6f8, 0x27262a), rim = Color.dynamic(0xd3d3d9, 0x56555b)
    static let others = Color.dynamic(0xe6e6eb, 0x38373c), mine = Color.dynamic(0xdfebc9, 0x3b3f2b)
    static let othersName = Color.dynamic(0x66666d, 0xa3a2a8), mineName = Color.dynamic(0x4a730f, 0xa3c65b)
    static let text = Color.dynamic(0x1f1f23, 0xececee)
    /// 話している途中の文
    static let draft = Color.dynamic(0x56565d, 0xb9b8be)
    /// 会話の間の、小さな 1 行
    static let note = Color.dynamic(0x66666d, 0xa3a2a8)
    static let dots = Color.dynamic(0x66666d, 0xc9c8ce)
}

/// 答えの吹き出しの色。いちばん新しい答えだけ、窓の明暗と逆にして目立たせる
struct ChatInk {
    var ground: Color, text: Color, weak: Color

    static let newest = ChatInk(ground: .dynamic(0x1c1c1f, 0xf4f4f5), text: .dynamic(0xf4f4f5, 0x1c1c1f), weak: .dynamic(0xb5b5bb, 0x5b5b61))
    static let older = ChatInk(ground: .dynamic(0xcfcfd8, 0x4b4a52), text: .dynamic(0x1f1f23, 0xececee), weak: .dynamic(0x4c4c53, 0xc6c5cc))
}

enum ChatMetrics {
    static let inset: CGFloat = 14
    static var width: CGFloat { EdgeWindowMetrics.width - inset * 2 }
    static let radius: CGFloat = 15
    /// 吹き出しの幅は、中の 88% まで
    static var bubble: CGFloat { (width * 0.88).rounded(.down) }
    static let size: CGFloat = 14, line: CGFloat = 21.7
    /// 答えの余白と、1 行目
    static let answerInset = CGSize(width: 14, height: 10), headline: CGFloat = 17, headlineLine: CGFloat = 24.7
    static var answerWidth: CGFloat { width - answerInset.width * 2 }
    /// 質問の欄の高さ
    static let field: CGFloat = 34
    /// 会話の上に出す、知らせの 1 行の高さ
    static let notice: CGFloat = 34

    /// 補足が 2 つ以上のときに、頭に付ける点の幅
    static let bullet: CGFloat = 14
    /// 「資料にないこと」と注意の字
    static let caution: CGFloat = 12.5

    @MainActor static func measureHeadline(_ text: String) -> CGFloat { measure(text, headline, .semibold) }
    @MainActor static func measure(_ text: String, _ size: CGFloat, _ weight: NSFont.Weight = .regular) -> CGFloat {
        ceil((text as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: size, weight: weight)]).width)
    }
}

extension ChatCue {
    init(_ cue: MeetingCue) {
        // 見本には、置く時刻がない。相手の質問は、始まりを含む発言の下に置く
        self.init(id: cue.id, place: cue.place ?? (cue.request.kind == .automatic ? cue.time.map { $0 + 0.01 } : nil), isHeard: cue.request.kind == .automatic, typed: cue.request.kind == .typed ? cue.question : nil)
    }
}

/// 質問 1 つ分の答え。続きが届いたら、この札だけを描き直す
@MainActor
final class ChatCard: ObservableObject, Identifiable {
    enum Look: Equatable {
        case thinking
        case answer(CueAnswer)
        /// 資料に答えがない
        case missing
        /// 作れなかった理由
        case failed(String)
    }

    let id: Int
    @Published private(set) var look: Look
    /// 口に出す前に知らないと困ること
    @Published private(set) var caution: Caution?
    @Published private(set) var source: CueSourceNote?
    /// 言葉の切れ目で折った 1 行目・補足・資料にないこと。見せるためだけに使う
    private(set) var headline = "", points: [String] = [], missing: String?
    /// もう見せ終わったか。窓を開き直しても、左から見せる動きを繰り返さない
    var hasPlayed = false
    /// 見た目が同じまま書き終わることもあるので、これだけが変わっても知らせる
    @Published private(set) var isDone = false
    /// 何番目に届いた答えか。まだ答えていなければ nil
    var arrival: Int?

    enum Caution: Equatable {
        case waiting, outside
        /// 途中で止まった。理由があれば、もう一度頼める
        case stopped(String?)
    }

    init(_ cue: MeetingCue, unchecked: String? = nil) {
        id = cue.id
        look = .thinking
        show(cue, unchecked: unchecked)
    }

    func show(_ cue: MeetingCue, unchecked: String?) {
        let look: Look = if let unchecked { .failed(unchecked) } else if let error = cue.outcome.error, cue.answer == nil { .failed(error) }
            else if let answer = cue.answer { answer.kind == .notInMaterials ? .missing : .answer(answer) } else { .thinking }
        let caution: Caution? = !cue.isComplete ? (cue.state == .finished ? .stopped(cue.outcome.error) : .waiting) : cue.outcome.basis == .outside ? .outside : nil
        let source = CueSourceNote(cue)
        if isDone != (cue.state == .finished) { isDone.toggle() }
        if look != self.look {
            if case .answer(let answer) = look { fold(answer) }
            self.look = look
        }
        if caution != self.caution { self.caution = caution }
        if source != self.source { self.source = source }
    }

    private func fold(_ answer: CueAnswer) {
        func fold(_ text: String, _ size: CGFloat, _ weight: NSFont.Weight = .regular, inset: CGFloat = 0) -> String {
            ChatHeadline.lines(text, width: ChatMetrics.answerWidth - inset) { ChatMetrics.measure($0, size, weight) }.joined(separator: "\n")
        }
        headline = fold(answer.headline, ChatMetrics.headline, .semibold)
        points = answer.points.map { fold($0, ChatMetrics.size, inset: answer.points.count > 1 ? ChatMetrics.bullet : 0) }
        missing = answer.missing.map { fold(Self.missing($0), ChatMetrics.caution) }
    }

    static func missing(_ text: String) -> String { t("資料にないこと: ", "Not in your documents: ") + text }
}

/// 答えの元。確かめたいときに、答えに載せると見える
struct CueSourceNote: Equatable {
    var symbol: String, label = "", text: String

    init?(_ cue: MeetingCue) {
        guard cue.isComplete, let answer = cue.answer, answer.kind == .answer else { return nil }
        switch cue.outcome.basis {
        case .materials:
            guard let first = cue.outcome.citations.first else { return nil }
            (symbol, label, text) = ("doc.text", t("出典: ", "Source: "), first.source)
        case .outside: return nil
        default: (symbol, text) = ("text.bubble", t("この会議で前に話したことから", "From earlier in this meeting"))
        }
    }
}

extension EnvironmentValues {
    /// 画像の書き出しで、答えに載せた様子を描く
    @Entry var hoversAnswer = false
}

extension Text {
    /// 1 行の高さを決めて置く。字の大きさが違っても、行の間を見本どおりにそろえる
    func edgeText(_ size: CGFloat, _ weight: Font.Weight = .regular, height: CGFloat) -> some View {
        let gap = max(0, height - NSFont.systemFont(ofSize: size).lineHeight)
        return font(.ui(size, weight)).lineSpacing(gap).padding(.vertical, gap / 2)
    }
}

extension NSFont {
    /// SwiftUI の Text が 1 行に使う高さ
    var lineHeight: CGFloat { (ascender - descender + leading).rounded(.up) }
}

/// 質問 1 つ分の、答えの場所。考えている間の点、答え、「資料にありません」、作れなかった理由のどれか
struct ChatAnswer: View {
    @ObservedObject var card: ChatCard
    var isNewest: Bool
    /// これより高くしない。超える分は、補足から先に、中でスクロールする
    var limit: CGFloat
    /// 作れなかった答えを、もう一度頼む。頼めないときは nil
    var retry: (@MainActor () -> Void)?
    /// 載せているかを伝える
    var point: @MainActor (Bool) -> Void = { _ in }

    var body: some View {
        switch card.look {
        case .thinking:
            ChatDots(color: ChatInk.newest.text)
                .padding(.horizontal, 14)
                .frame(height: 30)
                .background(RoundedRectangle(cornerRadius: ChatMetrics.radius, style: .circular).fill(ChatInk.newest.ground))
                .accessibilityElement()
                .accessibilityLabel(t("答えを考えています", "Working on an answer"))
        case .missing:
            note(t("資料にありません", "Not in your documents"))
        case .failed(let reason):
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                note(reason)
                if let retry { Button(t("もう一度", "Try again"), action: retry).buttonStyle(ChatLinkStyle()).fixedSize() }
            }
        case .answer(let answer):
            ChatAnswerBubble(card: card, answer: answer, ink: isNewest ? .newest : .older, limit: limit, retry: retry, point: point)
        }
    }

    private func note(_ text: String) -> some View {
        Text(text).edgeText(12.5, height: 18).foregroundStyle(ChatPalette.note).fixedSize(horizontal: false, vertical: true).padding(.leading, 4)
    }
}

/// 小さな 1 行の中のボタン
struct ChatLinkStyle: ButtonStyle {
    /// 答えの吹き出しの中に置くときの、吹き出しの色
    var ink: ChatInk?

    func makeBody(configuration: Configuration) -> some View {
        let fill = ink.map { $0.text.opacity(configuration.isPressed ? 0.28 : 0.16) } ?? (configuration.isPressed ? EdgePalette.selection : EdgePalette.hover)
        configuration.label.font(.ui(12.5, .semibold)).foregroundStyle(ink?.text ?? ChatPalette.text).padding(.horizontal, 7).padding(.vertical, 3)
            .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(fill))
            .contentShape(Rectangle())
    }
}

private struct ChatAnswerBubble: View {
    @ObservedObject var card: ChatCard
    var answer: CueAnswer
    var ink: ChatInk
    var limit: CGFloat
    var retry: (@MainActor () -> Void)?
    var point: @MainActor (Bool) -> Void
    @State private var hovering = false
    @Environment(\.hoversAnswer) private var hovers
    @Environment(\.isSnapshot) private var isSnapshot

    var body: some View {
        let plays = !card.hasPlayed
        let shape = RoundedRectangle(cornerRadius: ChatMetrics.radius, style: .circular)
        Squeeze(limit: max(0, limit - ChatMetrics.answerInset.height * 2)) {
            SqueezedScroll {
                // 折った行を並べるだけで、文に見えない字を混ぜない
                Text(verbatim: card.headline)
                    .edgeText(ChatMetrics.headline, .semibold, height: ChatMetrics.headlineLine)
                    .foregroundStyle(ink.text)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .edgeWipes(plays, after: 0)
            .squeezes(least: ChatMetrics.headlineLine, order: 1)
            // 読み上げは、折る前の文にする
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(answer.headline)
            .accessibilityValue(card.source.map { $0.label + $0.text } ?? "")
            .accessibilityAction(named: t("答えをコピー", "Copy the answer")) { TranscriptCopyButton.copy(answer.text) }
            if !answer.points.isEmpty {
                SqueezedScroll {
                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(Array(zip(answer.points, card.points).enumerated()), id: \.offset) { _, point in
                            HStack(alignment: .firstTextBaseline, spacing: 0) {
                                // 1 つだけなら、並びではない
                                if answer.points.count > 1 { Text(verbatim: "・").font(.ui(ChatMetrics.size)).frame(width: ChatMetrics.bullet, alignment: .leading).accessibilityHidden(true) }
                                Text(verbatim: point.1).edgeText(ChatMetrics.size, height: ChatMetrics.line).fixedSize(horizontal: false, vertical: true).accessibilityLabel(point.0)
                            }
                        }
                    }
                    .foregroundStyle(ink.text)
                    .padding(.top, 2)
                }
                .edgeWipes(plays, after: 0.1)
                .squeezes(order: 0)
            }
            if let missing = answer.missing, let folded = card.missing {
                SqueezedScroll { line(folded).accessibilityLabel(ChatCard.missing(missing)).padding(.top, 5) }.squeezes(least: 24, order: 2)
            }
            switch card.caution {
            case .waiting: line(t("続きと出典を待っています", "Waiting for the rest and its source")).padding(.top, 5)
            case .stopped(let reason):
                VStack(alignment: .leading, spacing: 4) {
                    line(t("答えはここまでです", "The answer stops here"))
                    if let reason {
                        line(reason)
                        if let retry { Button(t("もう一度", "Try again"), action: retry).buttonStyle(ChatLinkStyle(ink: ink)).padding(.bottom, 2) }
                    }
                }
                .padding(.top, 5)
            case .outside:
                HStack(alignment: .top, spacing: 6) {
                    EdgeAlertBadge(size: 14).padding(.top, 2.5).accessibilityHidden(true)
                    line(CueMark.outside, ink.text)
                }
                .padding(.top, 6)
                .accessibilityElement(children: .combine)
            case nil: EmptyView()
            }
        }
        .padding(.horizontal, ChatMetrics.answerInset.width)
        .padding(.vertical, ChatMetrics.answerInset.height)
        .frame(width: ChatMetrics.width, alignment: .leading)
        .background(shape.fill(ink.ground))
        // 答えの字を動かさないように、下の縁に重ねる
        .overlay(alignment: .bottomLeading) {
            if hovering || hovers, let source = card.source {
                HStack(spacing: 5) {
                    Image(systemName: source.symbol).font(.system(size: 10.5))
                    Text(source.text).font(.ui(12)).lineLimit(1).truncationMode(.middle)
                }
                .foregroundStyle(ChatPalette.text)
                .padding(.horizontal, 9)
                .frame(height: 22)
                .background(Capsule(style: .circular).fill(ChatPalette.ground))
                .overlay(Capsule(style: .circular).strokeBorder(ChatPalette.rim, lineWidth: 1))
                .frame(maxWidth: ChatMetrics.answerWidth, alignment: .leading)
                .padding(.leading, 10)
                .offset(y: 11)
                // 1 行目の値として読み上げる
                .accessibilityHidden(true)
                .allowsHitTesting(false)
                .transition(.opacity.animation(.easeOut(duration: 0.12)))
            }
        }
        .contentShape(shape)
        .contextMenu { Button(t("答えをコピー", "Copy the answer")) { TranscriptCopyButton.copy(answer.text) } }
        // 画像の書き出しでは、本物のポインタに左右されないようにする
        .onHover { on in
            guard !isSnapshot, hovering != on else { return }
            hovering = on
            point(on)
        }
        .onDisappear { if hovering { point(false) } }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(t("質問への答え", "Answer"))
        .task(id: card.isDone) {
            guard card.isDone, (try? await Task.sleep(for: .seconds(1))) != nil else { return }
            card.hasPlayed = true
        }
    }

    private func line(_ text: String, _ color: Color? = nil) -> some View {
        Text(text).edgeText(ChatMetrics.caution, height: 19).foregroundStyle(color ?? ink.weak).fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// 窓を閉じている間に届いた答え。吹き出しを 1 つだけ出す
struct ChatPeek: View {
    @ObservedObject var answers: MeetingWindowAnswers
    /// 会話の窓を開いたときの高さと、その上の知らせの高さ、低い画面か
    var height: CGFloat, notice: CGFloat, isLow: Bool
    /// 最後に出した答え。消えていく間も見せる
    @State private var last: ChatCard?
    /// 答えの上下の余白。低い画面では、会話の窓と同じ高さの答えが収まるように詰める
    static func inset(isLow: Bool) -> CGFloat { isLow ? 8 : ChatMetrics.inset }
    /// 「次の答えがあります」の高さ
    static let next: CGFloat = 26

    /// 答えの高さの上限。会話の窓の中と同じにして、開いても折り返しや長さを変えない
    static func limit(_ height: CGFloat, notice: CGFloat, isLow: Bool, hasNext: Bool) -> CGFloat {
        let inset = inset(isLow: isLow)
        // 低い画面では、会話の窓より、画面の端の近くまで使う
        let room = isLow ? height - notice - ChatFollow.lowTop + inset + EdgePlacement.windowMargin - EdgePlacement.peekMargin : height
        return max(0, min(ChatFollow.limit(height - notice, isLow: isLow), room - inset * 2 - (hasNext ? next : 0)))
    }

    /// 会話の窓の下の端より、どれだけ上に置くか。answer は答えの高さ。開いたときに、答えの字の場所が変わらない
    static func lift(_ height: CGFloat, answer: CGFloat, notice: CGFloat, isLow: Bool, hasNext: Bool) -> CGFloat {
        // 「次の答えがあります」の分だけ短くした答えは、開くと下へ伸びる
        let isCut = answer >= limit(height, notice: notice, isLow: isLow, hasNext: hasNext) - 0.5
        let whole = isCut ? max(answer, ChatFollow.limit(height - notice, isLow: isLow)) : answer
        let isTight = isLow && height - notice - ChatFollow.below - whole < ChatFollow.leastFade
        return (isTight ? ChatFollow.lowBelow : ChatFollow.below) + whole - answer - inset(isLow: isLow) - (hasNext ? next : 0)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let card = answers.answer ?? last {
                ChatAnswer(card: card, isNewest: true, limit: Self.limit(height, notice: notice, isLow: isLow, hasNext: answers.hasNext)).id(card.id)
            }
            if answers.hasNext {
                Text(t("次の答えがあります", "There’s another answer")).edgeText(12.5, height: 18).foregroundStyle(ChatPalette.note).padding(.top, 8).padding(.leading, 4)
            }
        }
        .padding(.horizontal, ChatMetrics.inset)
        .padding(.vertical, Self.inset(isLow: isLow))
        .frame(width: EdgeWindowMetrics.width, alignment: .leading)
        .onReceive(answers.$answer) { if let card = $0 { last = card } }
    }
}

// MARK: - 高さを分け合う

private struct SqueezesKey: LayoutValueKey { static let defaultValue: (least: CGFloat, order: Int)? = nil }

extension View {
    /// 場所が足りないとき、Squeeze がこの部品を縮める。least より低くはしない。order の小さいものから縮める
    func squeezes(least: CGFloat = 0, order: Int) -> some View { layoutValue(key: SqueezesKey.self, value: (least, order)) }
}

/// 縦に並べ、limit か渡された高さに収まらない分だけ、縮められる部品を、order の順に least まで縮める
struct Squeeze: Layout {
    var limit = CGFloat.infinity

    private func heights(_ width: CGFloat?, _ height: CGFloat, _ subviews: Subviews) -> [CGFloat] {
        let natural = subviews.map { $0.sizeThatFits(ProposedViewSize(width: width, height: nil)).height }
        var over = natural.reduce(0, +) - height, result = natural
        guard over > 0.01 else { return natural }
        let soft = subviews.enumerated().compactMap { i, subview in subview[SqueezesKey.self].map { (index: i, least: min(natural[i], $0.least), order: $0.order) } }.sorted { $0.order < $1.order }
        for (i, least, _) in soft {
            let part = min(over, natural[i] - least)
            (result[i], over) = (result[i] - part, over - part)
        }
        // 残す分だけで場所を超えるなら、収めるほうを選ぶ。高さ 0 は、どこまで縮められるかを聞かれている
        let left = soft.reduce(0) { $0 + $1.least }
        if height > 0, over > 0.01, left > 0 { for (i, least, _) in soft { result[i] = least * max(0, left - over) / left } }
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
                    // 1 行目しか見えない高さでは、その行を薄くしない。1 行目の字は、上から 24pt までに入る
                    bottom: $0.contentSize.height - $0.containerSize.height - $0.contentOffset.y > 1 ? max(0, min(22, $0.containerSize.height / 4, $0.containerSize.height - 24)) : 0) } action: { cut = $1 }
            .mask(EdgeFade(top: cut.top ? 12 : 0, bottom: cut.bottom))
    }
}

// MARK: - 考えている間の点

/// 波打つ 3 つの点。動かすのは Core Animation なので、待つ間、アプリは何もしない
struct ChatDots: View {
    var color: Color
    @Environment(\.isSnapshot) private var isSnapshot
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    static let size: CGFloat = 4.5, gap: CGFloat = 5
    /// 1 周の秒数と、隣の点との遅れ
    static let period = 1.2, delay = 0.15

    /// 1 周のうち share まで進んだ点の、上がった割合。30% でいちばん上に来て、60% で戻る
    static func lift(_ share: Double) -> Double {
        let share = share - share.rounded(.down)
        return share < 0.6 ? (1 - cos(share / 0.6 * 2 * .pi)) / 2 : 0
    }

    var body: some View {
        Group {
            if isSnapshot {
                HStack(spacing: Self.gap) {
                    ForEach(0..<3, id: \.self) { i in
                        let lift = Self.lift(0.4 - Double(i) * Self.delay / Self.period)
                        Circle().fill(color).frame(width: Self.size, height: Self.size).opacity(0.35 + 0.65 * lift).offset(y: -3 * lift)
                    }
                }
            } else {
                Host(color: NSColor(color), isCalm: reduceMotion || Motion.isReduced)
            }
        }
        .frame(width: Self.size * 3 + Self.gap * 2, height: Self.size)
        .accessibilityHidden(true)
    }

    private struct Host: NSViewRepresentable {
        var color: NSColor, isCalm: Bool
        func makeNSView(context: Context) -> Dots { Dots() }
        func updateNSView(_ view: Dots, context: Context) { (view.color, view.isCalm) = (color, isCalm) }
    }

    final class Dots: NSView {
        private let dots = (0..<3).map { _ in CALayer() }
        var color = NSColor.labelColor { didSet { if color != oldValue { tint() } } }
        var isCalm = false { didSet { if isCalm != oldValue { play() } } }

        init() {
            super.init(frame: .zero)
            wantsLayer = true
            for (i, dot) in dots.enumerated() {
                dot.frame = CGRect(x: CGFloat(i) * (ChatDots.size + ChatDots.gap), y: 0, width: ChatDots.size, height: ChatDots.size)
                dot.cornerRadius = ChatDots.size / 2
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
                for dot in dots { dot.backgroundColor = color.cgColor }
            }
        }

        private func play() {
            for (i, dot) in dots.enumerated() {
                dot.removeAllAnimations()
                guard window != nil, !isCalm else { continue }
                let shares = (0...24).map { ChatDots.lift(Double($0) / 24 - Double(i) * ChatDots.delay / ChatDots.period) }
                for (key, values) in [("transform.translation.y", shares.map { 3 * $0 }), ("opacity", shares.map { 0.35 + 0.65 * $0 })] {
                    let wave = CAKeyframeAnimation(keyPath: key)
                    wave.values = values
                    (wave.duration, wave.repeatCount) = (ChatDots.period, .infinity)
                    dot.add(wave, forKey: key)
                }
            }
        }
    }
}
