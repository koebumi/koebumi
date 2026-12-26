import AppKit
import SwiftUI

// 端の窓の、答えの場所。答えだけの窓でも、全体の窓でも、同じ部品を同じ所に置く

/// 上から、録音の警告・送れない理由と失敗・答え。答えがなければ、考えている質問か、待っていることを出す
struct MeetingAnswerPlace: View {
    @ObservedObject var controller: MeetingController
    @ObservedObject var answers: MeetingWindowAnswers
    /// これより高くしない。超える分は、中でスクロールする
    var limit: CGFloat

    static func isNeeded(_ controller: MeetingController, _ answers: MeetingWindowAnswers) -> Bool {
        answers.asking != nil || answers.answer != nil || !controller.warnings.isEmpty
    }

    var body: some View {
        let last: Part = answers.answer != nil ? .answer : answers.waiting?.isThinking == true ? .thinking : answers.notice != nil ? .notice : controller.warnings.isEmpty ? .waiting : .warnings
        Squeeze(limit: limit) {
            if !controller.warnings.isEmpty {
                SqueezedScroll {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(Array(controller.warnings.enumerated()), id: \.offset) { _, warning in EdgeAlertLine(text: warning.message) }
                    }
                    .padding(.horizontal, EdgeAnswerMetrics.inset)
                    .padding(.top, EdgeAnswerMetrics.top)
                    .padding(.bottom, last == .warnings ? EdgeAnswerMetrics.bottom : 2)
                }
                .squeezes(least: EdgeAnswerMetrics.least)
            }
            if let notice = answers.notice {
                SqueezedScroll {
                    notice
                        .padding(.horizontal, EdgeAnswerMetrics.inset)
                        .padding(.top, EdgeAnswerMetrics.top)
                        .padding(.bottom, last == .notice ? EdgeAnswerMetrics.bottom : 2)
                }
                .squeezes(least: EdgeAnswerMetrics.least)
            }
            switch last {
            case .answer: answers.answer.squeezes()
            case .thinking: if let waiting = answers.waiting { CueThinking(question: waiting.question, text: waiting.text) }
            case .waiting:
                Text(answers.waiting?.text ?? "")
                    .edgeText(13, height: 18)
                    .foregroundStyle(Palette.textSecondary)
                    .padding(.horizontal, EdgeAnswerMetrics.inset)
                    .padding(.top, 8)
                    .padding(.bottom, 12)
                    .frame(maxWidth: .infinity, alignment: .leading)
            case .notice, .warnings: EmptyView()
            }
        }
        .frame(width: EdgeWindowMetrics.width)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(t("質問への答え", "Answer"))
    }

    /// いちばん下に出すもの
    private enum Part { case warnings, notice, answer, thinking, waiting }
}

enum EdgeAnswerMetrics {
    static let inset: CGFloat = 14, top: CGFloat = 11, bottom: CGFloat = 13
    /// 質問の行の右に、× のために空ける
    static let close: CGFloat = 26
    /// 「次の答え」の行。中身が替わっても高さを変えない
    static let next: CGFloat = 38
    /// 場所が足りなくても見せる、警告や答えの 1 行目
    static let least: CGFloat = 32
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
            if let layout = layouts.first { FreshInkVeil(text: text, layout: layout, ground: EdgePalette.zone) }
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

    var body: some View {
        Text(text)
            .font(.ui(12))
            .foregroundStyle(Palette.textSecondary)
            .lineLimit(1)
            .frame(maxWidth: .infinity, minHeight: 17, maxHeight: 17, alignment: .leading)
            .padding(.trailing, EdgeAnswerMetrics.close)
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
    /// 送った質問が、欄から答えの場所へ飛んでいる途中か
    @Entry var isQuestionFlying = false
}

/// 答えを考えている間
private struct CueThinking: View {
    var question: String?
    var text: String
    @Environment(\.isQuestionFlying) private var isFlying

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            if let question {
                CueQuestion(text: question).edgePlays(.thinking, 0.4, onAppear: true) { EdgeLook(opacity: EdgeReveal.fade($0)) }.id(question)
                    // 送った文が飛んでくる間は、二重に見せない
                    .opacity(isFlying ? 0 : 1)
            }
            HStack(spacing: 8) {
                Text(text).edgeText(13.5, height: 20).foregroundStyle(EdgePalette.say).lineLimit(1)
                EdgeDots()
            }
            .edgePlays(.thinking, 0.4, onAppear: true) { EdgeLook(opacity: EdgeReveal.fade($0, after: 0.15)) }
            // 飛んでくる文は、この行の上を通る。着いてから出す
            .opacity(isFlying ? 0 : 1)
            .animation(.easeOut(duration: 0.16), value: isFlying)
            .accessibilityElement(children: .combine)
        }
        .padding(.horizontal, EdgeAnswerMetrics.inset)
        .padding(.top, EdgeAnswerMetrics.top)
        .padding(.bottom, EdgeAnswerMetrics.bottom)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// 端の窓に出す、最新の答え 1 つ。いつ替えるかは CueGlance が決める
struct CueGlanceView: View {
    @ObservedObject var glance: CueGlance
    @ObservedObject var cues: MeetingCues
    /// 最後に答えが替わった時刻
    @State private var changedAt: ContinuousClock.Instant?

    var body: some View {
        if let cue = glance.shown, let answer = cue.answer {
            let isThinking = cues.thinking != nil, hasRow = glance.hasNext || isThinking, hasBasis = !cue.isComplete || answer.kind == .answer
            let bottom = hasRow ? 10 : EdgeAnswerMetrics.bottom
            Squeeze {
                CueQuestion(text: cue.question).padding(.horizontal, EdgeAnswerMetrics.inset).padding(.top, EdgeAnswerMetrics.top)
                SqueezedScroll {
                    text(cue, answer)
                        .padding(.horizontal, EdgeAnswerMetrics.inset)
                        .padding(.bottom, hasBasis ? 0 : bottom)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        // 答えごとに、初めて見せるときだけ動かす
                        .id(cue.id)
                }
                .squeezes(least: EdgeAnswerMetrics.least)
                // 答えが長くても、資料にない答えと書きかけの答えを見分けられるように、スクロールの外に置く
                if hasBasis {
                    basis(cue, answer)
                        .edgeWipes(!glance.played.contains(cue.id), after: EdgeReveal.wipeDelays.source)
                        .id(Seen(id: cue.id, isDone: cue.isComplete))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, EdgeAnswerMetrics.inset)
                        .padding(.bottom, bottom)
                }
                if hasRow { next }
            }
            .overlay(alignment: .topTrailing) {
                EdgeIconButton(symbol: "xmark", help: glance.hasNext ? t("次の答えに替える", "Show the next answer") : t("この答えを閉じる", "Close this answer"), size: 24) { settled { glance.close() } }
                    .padding(.top, 7)
                    .padding(.trailing, 8)
            }
            .onChange(of: cue.id) { changedAt = .now }
            .task(id: Seen(id: cue.id, isDone: cue.state == .finished)) {
                guard cue.state == .finished, (try? await Task.sleep(for: .seconds(1))) != nil else { return }
                glance.played.insert(cue.id)
            }
        }
    }

    private struct Seen: Hashable { var id: Int, isDone: Bool }

    /// 答えが替わった所を続けて押しても、替わったばかりの答えまで閉じない
    private func settled(_ action: () -> Void) {
        guard changedAt.map({ .now - $0 > .seconds(max(0.6, NSEvent.doubleClickInterval)) }) ?? true else { return }
        action()
    }

    private func text(_ cue: MeetingCue, _ answer: CueAnswer) -> some View {
        let plays = !glance.played.contains(cue.id), delays = EdgeReveal.wipeDelays
        return VStack(alignment: .leading, spacing: 0) {
            if answer.kind == .notInMaterials {
                Text(t("資料にありません", "Not in your documents")).edgeText(17, .medium, height: 24).foregroundStyle(Palette.textSecondary).padding(.top, 3).edgeWipes(plays, after: delays.headline)
            } else {
                Text(answer.headline).edgeText(17, .semibold, height: 24).foregroundStyle(Palette.text).fixedSize(horizontal: false, vertical: true).inks(answer.headline).padding(.top, 3)
                    .edgeWipes(plays, after: delays.headline)
                ForEach(Array(answer.points.enumerated()), id: \.offset) { _, point in
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        // 1 つだけなら、並びではない
                        if answer.points.count > 1 { Text(verbatim: "・").font(.ui(13.5)).accessibilityHidden(true) }
                        Text(point).edgeText(13.5, height: 20).fixedSize(horizontal: false, vertical: true).inks(point)
                    }
                    .foregroundStyle(EdgePalette.say)
                    .padding(.top, 4)
                    .edgeWipes(plays, after: delays.points)
                }
                if let missing = answer.missing {
                    Text(t("資料にないこと: ", "Not in your documents: ") + missing)
                        .edgeText(12.5, height: 19)
                        .foregroundStyle(Palette.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 4)
                        .edgeWipes(plays, after: delays.points)
                }
            }
        }
    }

    /// 答えの元。資料にない答えは、口に出す前に気付けるように印を付ける
    @ViewBuilder
    private func basis(_ cue: MeetingCue, _ answer: CueAnswer) -> some View {
        if !cue.isComplete {
            source(cue.state == .finished ? t("答えはここまでです", "The answer stops here") : t("続きと出典を待っています", "Waiting for the rest and its source"), nil)
        } else if answer.kind == .answer {
            switch cue.outcome.basis {
            case .materials: source(cue.outcome.citations.first?.source ?? "", "doc.text", label: t("出典: ", "Source: "))
            case .outside: EdgeAlertLine(text: CueMark.outside).padding(.top, 8)
            default: source(t("この会議で前に話したことから", "From earlier in this meeting"), "text.bubble")
            }
        }
    }

    private func source(_ text: String, _ symbol: String?, label: String = "") -> some View {
        HStack(spacing: 5) {
            if let symbol { Image(systemName: symbol).font(.system(size: 11)).frame(width: 13, height: 13).accessibilityHidden(true) }
            Text(text).font(.ui(12)).lineLimit(1).truncationMode(.middle).help(text).accessibilityLabel(label + text)
        }
        .foregroundStyle(Palette.textSecondary)
        .frame(height: 16)
        .padding(.top, 8)
    }

    /// 読んでいる答えを替えずに、次があることだけを伝える
    private var next: some View {
        HStack(spacing: 8) {
            if glance.hasNext {
                Text(t("次の答えがあります", "There’s another answer"))
                Spacer(minLength: 0)
                Button(t("次の答えを見る", "Show it")) { settled { glance.showNext() } }.buttonStyle(EdgeButtonStyle(kind: .small)).fixedSize()
            } else {
                Text(t("次の質問に答えています", "Answering the next question"))
                EdgeDots()
            }
        }
        .font(.ui(12))
        .foregroundStyle(Palette.textSecondary)
        .padding(.horizontal, EdgeAnswerMetrics.inset)
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(height: EdgeAnswerMetrics.next)
        .overlay(alignment: .top) { Rectangle().fill(EdgePalette.line).frame(height: 1).accessibilityHidden(true) }
    }
}

// MARK: - 高さを分け合う

private struct SqueezesKey: LayoutValueKey { static let defaultValue: CGFloat? = nil }

extension View {
    /// 場所が足りないとき、Squeeze がこの部品を縮める。least より低くはしない
    func squeezes(least: CGFloat = 0) -> some View { layoutValue(key: SqueezesKey.self, value: least) }
}

/// 縦に並べ、limit か渡された高さに収まらない分を、縮められる部品だけで分け合う。低い部品はそのままにし、高いものから縮める
struct Squeeze: Layout {
    var limit = CGFloat.infinity

    private func heights(_ width: CGFloat?, _ height: CGFloat, _ subviews: Subviews) -> [CGFloat] {
        let natural = subviews.map { $0.sizeThatFits(ProposedViewSize(width: width, height: nil)).height }
        guard natural.reduce(0, +) > height + 0.01 else { return natural }
        var room = height, soft: [(index: Int, least: CGFloat)] = []
        for (i, subview) in subviews.enumerated() {
            guard let least = subview[SqueezesKey.self] else { room -= natural[i]; continue }
            // 中にも Squeeze があれば、そこで縮められない分も残す
            soft.append((i, min(natural[i], max(least, subview.sizeThatFits(ProposedViewSize(width: width, height: 0)).height))))
        }
        // 残す分だけで場所を超えるなら、収めるほうを選ぶ。高さ 0 は、どこまで縮められるかを聞かれている
        if height > 0, soft.reduce(0, { $0 + $1.least }) > max(0, room) { soft = soft.map { ($0.index, 0) } }
        // 縮める部品の高さをそろえる線を、ちょうど収まる所まで下げる
        func share(_ level: CGFloat) -> [CGFloat] { soft.map { max($0.least, min(natural[$0.index], level)) } }
        var low: CGFloat = 0, high = max(0, room)
        for _ in 0..<20 {
            let level = (low + high) / 2
            if share(level).reduce(0, +) > room { high = level } else { low = level }
        }
        var result = natural
        for (one, height) in zip(soft, share(low)) { result[one.index] = height }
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

    private struct Cut: Equatable { var top = false, bottom = false }

    var body: some View {
        ScrollView { content.frame(maxWidth: .infinity, alignment: .leading) }
            .scrollIndicators(.never)
            .scrollBounceBehavior(.basedOnSize)
            .onScrollGeometryChange(for: Cut.self) { Cut(top: $0.contentOffset.y > 1, bottom: $0.contentSize.height - $0.containerSize.height - $0.contentOffset.y > 1) } action: { cut = $1 }
            .mask(EdgeFade(top: cut.top ? 12 : 0, bottom: cut.bottom ? 22 : 0))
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
