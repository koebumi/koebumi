import AppKit
import SwiftUI

// 端の窓の中の動き。つまみと窓の枠（EdgeMotion）と同じく、始まってからの秒数を渡せば、見え方が決まる。
// 画面では秒数だけを SwiftUI に進めさせるので、動き終われば何も描き直さない。数は見本（docs の edge-window-mock-3.html）と同じ

/// 部品の、ある時の見え方。置く場所は変えず、描くときだけ変える
struct EdgeLook: Equatable {
    var opacity = 1.0, x = 0.0, y = 0.0, scale = 1.0
    /// 左から見えている割合。1 で全部
    var wipe = 1.0

    /// 動きを減らす設定では、濃さだけを変える
    var calm: EdgeLook { EdgeLook(opacity: wipe < 1 ? min(opacity, wipe) : opacity) }
}

enum EdgeReveal {
    /// 何の動きか。画像では、種類ごとに決めた時刻で止める
    enum Kind: Hashable { case opening, answer, thinking, ink, sending, confirming, place }

    /// 窓が出るとき。order の小さい順に出す（答え 0、見出しと欄 1、発言は新しいほど先）
    static let openingTime = 0.36
    static func opening(_ order: Double, _ time: Double) -> Double { EdgeEase.out((time - 0.02 - order * 0.022) / 0.22) }
    /// 下から distance 番目の発言
    static func rowOrder(_ distance: Int) -> Double { 1 + Double(min(5, distance)) * 0.7 }
    static func openingRow(_ distance: Int, _ time: Double) -> EdgeLook {
        let v = opening(rowOrder(distance), time)
        return EdgeLook(opacity: v, y: (1 - v) * 12)
    }

    /// delay 秒待ってから、time 秒で濃くなる
    static func fade(_ time: Double, after delay: Double = 0, _ length: Double = 0.25) -> Double { EdgeEase.out((time - delay) / length) }

    /// 答えが、左から見えてくる
    static let wipeTime = 0.42, wipeDelays = (headline: 0.1, points: 0.2, source: 0.3)
    static func wipe(_ time: Double, after delay: Double) -> EdgeLook { EdgeLook(wipe: EdgeEase.clamp((time - delay) / wipeTime)) }

    /// 自分の新しい発言。右下から大きくなる
    static let lineTime = 0.3
    static func pop(_ time: Double) -> EdgeLook {
        let v = EdgeEase.out(time / lineTime)
        return EdgeLook(opacity: v, scale: 0.86 + 0.14 * v)
    }

    /// 送った質問が、欄から答えの場所へ飛ぶ。share は進んだ割合、lift は弧の高さ
    static let flightTime = 0.38
    static func flight(_ time: Double) -> (share: Double, lift: Double) {
        let t = EdgeEase.clamp(time / flightTime), v = t * t * (3 - 2 * t)
        return (v, sin(v * .pi) * 10)
    }

    /// 止める確認。share は 0 がふだん、1 が確認中。dir は、つまみのある向き（右が 1）
    static func header(_ share: Double, dir: Double) -> EdgeLook { EdgeLook(opacity: EdgeEase.clamp(1 - share * 2.2), x: -dir * share * 10) }
    /// 確認のボタン。つまみに近いほうが後
    static func confirmButton(_ share: Double, _ order: Int, dir: Double) -> EdgeLook {
        let v = EdgeEase.clamp(share * 1.7 - 0.45 - Double(order) * 0.12, 0, 1.2)
        return EdgeLook(opacity: EdgeEase.clamp(v), x: dir * (1 - v) * 18, scale: 0.88 + 0.12 * v)
    }
    static func confirmText(_ share: Double, dir: Double) -> EdgeLook {
        let v = EdgeEase.clamp(share * 1.7 - 0.45, 0, 1.2)
        return EdgeLook(opacity: EdgeEase.clamp(v), x: -dir * (1 - v) * 12)
    }
    static func dim(_ share: Double) -> Double { EdgeEase.clamp(1 - share * 0.6) }
    static let confirming = Animation.spring(response: 0.3, dampingFraction: 0.82)
    /// 答えの場所の高さ
    static let place = Animation.spring(response: 0.36, dampingFraction: 0.86)
}

/// 窓が出た回数と、最後に中身が替わった時刻
struct EdgeOpening: Equatable {
    var count = 0
    var at = Date.distantPast
    /// 今、中身を替えたところか。窓に足した部品が、後から足されたのか、窓と一緒に出たのかを見分ける
    var isNow: Bool { Date().timeIntervalSince(at) < 0.15 }
}

extension EnvironmentValues {
    /// 画像の書き出しで、動きの種類ごとに止める時刻
    @Entry var edgeMoments: [EdgeReveal.Kind: Double] = [:]
    /// 端の窓の中でだけ入る
    @Entry var edgeOpening: EdgeOpening?
}

/// time 秒後の見え方で描く
private struct EdgeLooks: ViewModifier, Animatable {
    var time: Double
    var start: Double
    var wipes: Bool
    var anchor: UnitPoint
    var isCalm: Bool
    var look: (Double) -> EdgeLook

    var animatableData: Double { get { time } set { time = newValue } }

    func body(content: Content) -> some View {
        let full = look(max(0, time - start)), look = isCalm ? full.calm : full
        Group {
            if wipes {
                content.mask {
                    // 端の字の飾りが切れないように、少し外まで見せる
                    LinearGradient(stops: [.init(color: .black, location: min(1, max(0, look.wipe * 1.3 - 0.3))), .init(color: look.wipe >= 1 ? .black : .clear, location: min(1, look.wipe * 1.3))],
                                   startPoint: .leading, endPoint: .trailing).padding(-3)
                }
            } else {
                content
            }
        }
        .scaleEffect(look.scale, anchor: anchor)
        .offset(x: look.x, y: look.y)
        .opacity(look.opacity)
    }
}

/// trigger が変わるたびに、始めから動かす。plays なら、出たときにも動かす
private struct EdgePlays: ViewModifier {
    var kind: EdgeReveal.Kind
    var length: Double
    var trigger: Int
    var wipes: Bool
    var anchor: UnitPoint
    var look: (Double) -> EdgeLook
    @State private var hasStarted: Bool
    @Environment(\.edgeMoments) private var moments
    @Environment(\.isSnapshot) private var isSnapshot
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(kind: EdgeReveal.Kind, length: Double, trigger: Int, plays: Bool, wipes: Bool, anchor: UnitPoint, look: @escaping (Double) -> EdgeLook) {
        (self.kind, self.length, self.trigger, self.wipes, self.anchor, self.look) = (kind, length, trigger, wipes, anchor, look)
        _hasStarted = State(initialValue: !plays)
    }

    func body(content: Content) -> some View {
        // 秒数を戻さず、動かすたびに続きの区間へ進める。戻してから動かすと、1 コマだけ動き終わりが見える
        let start = Double(trigger) * length, end = start + (hasStarted ? length : 0)
        if isSnapshot {
            content.modifier(EdgeLooks(time: moments[kind] ?? length, start: 0, wipes: wipes, anchor: anchor, isCalm: false, look: look))
        } else {
            content
                .animation(.linear(duration: length)) { $0.modifier(EdgeLooks(time: end, start: start, wipes: wipes, anchor: anchor, isCalm: reduceMotion || Motion.isReduced, look: look)) }
                .onAppear { hasStarted = true }
        }
    }
}

extension View {
    func edgePlays(_ kind: EdgeReveal.Kind, _ length: Double, trigger: Int = 0, onAppear plays: Bool = false, wipes: Bool = false, anchor: UnitPoint = .center,
                   _ look: @escaping (Double) -> EdgeLook) -> some View {
        modifier(EdgePlays(kind: kind, length: length, trigger: trigger, plays: plays, wipes: wipes, anchor: anchor, look: look))
    }

    /// 止めるかを確かめている間の見え方。share は、0 がふだん、1 が確認中
    func edgeConfirms(_ isConfirming: Bool, _ look: @escaping (Double) -> EdgeLook) -> some View { modifier(EdgeConfirms(isConfirming: isConfirming, look: look)) }

    /// 答えが左から見えてくる
    func edgeWipes(_ plays: Bool, after delay: Double) -> some View {
        edgePlays(.answer, delay + EdgeReveal.wipeTime, onAppear: plays, wipes: true) { EdgeReveal.wipe($0, after: delay) }
    }

    /// 窓が出るときに、順に濃くなる。窓の外で使う部品では、何もしない
    func edgeOpens(_ order: Double, staysFromPeek: Bool = false) -> some View { modifier(EdgeOpens(order: order, staysFromPeek: staysFromPeek)) }
}

private struct EdgeConfirms: ViewModifier {
    var isConfirming: Bool
    var look: (Double) -> EdgeLook
    @Environment(\.edgeMoments) private var moments
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        let isCalm = reduceMotion || Motion.isReduced
        content.animation(isCalm ? Motion.fade.animation : EdgeReveal.confirming) {
            $0.modifier(EdgeLooks(time: moments[.confirming] ?? (isConfirming ? 1 : 0), start: 0, wipes: false, anchor: .center, isCalm: isCalm, look: look))
        }
    }
}

private struct EdgeOpens: ViewModifier {
    var order: Double
    /// 答えだけの窓から開いたときは、そのまま残す
    var staysFromPeek: Bool
    @Environment(\.edgeOpening) private var opening

    func body(content: Content) -> some View {
        content.edgePlays(.opening, EdgeReveal.openingTime, trigger: opening?.count ?? 0, onAppear: !staysFromPeek && opening?.isNow == true) {
            EdgeLook(opacity: EdgeReveal.opening(order, $0))
        }
    }
}

// MARK: - 新しい字だけを濃くする

/// 書き起こしや答えの文のうち、新しく増えた字と変わった字だけを、少しの間、薄いところから濃くする。
/// 変わっていない字は、位置がずれても動かさない
struct FreshInk: Equatable {
    static let fade = 0.24, step = 0.04
    /// 一度にたくさん届いても、これより待たせない
    static let longest = 0.3

    private(set) var letters: [Character]
    /// 字ごとの、出始める時刻
    private var born: [Double]
    var births: [Double] { born }

    /// もう出ている文から始める
    init(_ text: String) {
        letters = Array(text)
        born = Array(repeating: -.infinity, count: letters.count)
    }

    mutating func set(_ text: String, at now: Double) {
        let new = Array(text)
        guard new != letters else { return }
        let changes = new.difference(from: letters), count = changes.insertions.count, step = min(Self.step, Self.longest / Double(max(1, count)))
        for case .remove(let i, _, _) in changes.removals.reversed() { born.remove(at: i) }
        for (order, change) in changes.insertions.enumerated() {
            if case .insert(let i, _, _) = change { born.insert(now + Double(order) * step, at: i) }
        }
        letters = new
    }

    func opacity(_ i: Int, at now: Double) -> Double { EdgeEase.out((now - born[i]) / Self.fade) }
    /// 緑の印を置く字。まだ出ていない字の、すぐ前
    func markIndex(at now: Double) -> Int { (born.firstIndex { $0 > now } ?? born.count) - 1 }
    /// まだ濃くなりきっていない字と、出始める時刻
    func fresh(at now: Double) -> [(index: Int, born: Double)] {
        born.indices.compactMap { born[$0] + Self.fade > now && !letters[$0].isWhitespace ? ($0, born[$0]) : nil }
    }
}

extension Text.Layout {
    /// 字ごとの範囲。文の左上から
    var letterRects: [CGRect] {
        flatMap { line in line.flatMap { run in run.map { $0.typographicBounds.rect } } }
    }

    /// 字ごとの、その字まで出たときに緑の印を置く場所（左上）
    var markPlaces: [CGPoint] {
        flatMap { line in line.flatMap { run in run.map { CGPoint(x: $0.typographicBounds.rect.maxX + 4, y: $0.typographicBounds.origin.y - 11.5) } } }
    }

    /// range 字目の範囲を、行ごとにまとめたもの
    func lineRects(_ range: Range<Int>) -> [CGRect] {
        var rects: [CGRect] = [], start = 0
        for line in self {
            let letters = line.flatMap { run in run.map { $0.typographicBounds.rect } }
            let part = letters.indices.filter { range.contains($0 + start) }.map { letters[$0] }
            if let first = part.first { rects.append(part.dropFirst().reduce(first) { $0.union($1) }) }
            start += letters.count
        }
        return rects
    }
}

/// 新しい字を、地の色で覆ってから見せる。文そのものは描き直さない。
/// 覆いを薄くするのは Core Animation なので、話が続いても、1 コマごとに文を描かない（描き直す形では、CPU を 10〜12% 使った）
struct FreshInkVeil: View {
    var text: String
    var layout: Text.LayoutKey.Value.Element
    var ground: Color
    /// 前に出ていた文。nil なら、今の文を初めから出ていたものとする
    var old: String?
    /// 止まっている間に変わった字は、動かさずに出す
    var isStill = false
    /// 話している途中の文か。終わりに緑の縦棒を置き、出ていく字と一緒に進める
    var hasMark = false
    /// 文が決まったところか。印だけが薄れて消える
    var losesMark = false
    static let mark = CGSize(width: 2.5, height: 13)
    @Environment(\.isSnapshot) private var isSnapshot
    @Environment(\.edgeMoments) private var moments
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { place in
            let origin = place[layout.origin], rects = layout.layout.letterRects.map { $0.offsetBy(dx: origin.x, dy: origin.y) }
            let marks = hasMark || losesMark ? layout.layout.markPlaces.map { CGPoint(x: $0.x + origin.x, y: $0.y + origin.y) } : []
            if isSnapshot {
                let moment = moments[.ink] ?? .infinity, ink = { var ink = FreshInk(old ?? text); ink.set(text, at: 0); return ink }()
                let last = min(max(0, ink.markIndex(at: moment)), marks.count - 1)
                if old != nil {
                    ForEach(ink.fresh(at: moment).filter { $0.index < rects.count }, id: \.index) { letter in
                        ground.opacity(1 - ink.opacity(letter.index, at: moment)).frame(width: rects[letter.index].width, height: rects[letter.index].height)
                            .offset(x: rects[letter.index].minX, y: rects[letter.index].minY)
                    }
                }
                if marks.indices.contains(last) {
                    RoundedRectangle(cornerRadius: 1.25).fill(Palette.success).frame(width: Self.mark.width, height: Self.mark.height).opacity(losesMark ? 0 : 1).offset(x: marks[last].x, y: marks[last].y)
                }
            } else {
                Host(text: text, rects: rects, marks: marks, losesMark: losesMark, ground: NSColor(ground), old: old, isStill: isStill || reduceMotion || Motion.isReduced)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private struct Host: NSViewRepresentable {
        var text: String, rects: [CGRect], marks: [CGPoint], losesMark: Bool, ground: NSColor, old: String?, isStill: Bool
        func makeNSView(context: Context) -> Veil { Veil(old ?? text) }
        func updateNSView(_ view: Veil, context: Context) { view.show(text, rects, marks, ground, isStill: isStill)
            if losesMark { view.loseMark() } }
    }

    final class Veil: NSView {
        private(set) var ink: FreshInk
        private var veils: [CALayer] = []
        private let mark = CALayer()
        /// 覆っている字の数
        var count: Int { veils.count }

        init(_ text: String) {
            ink = FreshInk(text)
            super.init(frame: .zero)
            wantsLayer = true
            mark.cornerRadius = FreshInkVeil.mark.width / 2
            // まだ出ていない字の覆いに、隠れないようにする
            mark.zPosition = 1
            layer?.addSublayer(mark)
        }

        @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }
        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        func show(_ text: String, _ rects: [CGRect], _ marks: [CGPoint], _ ground: NSColor, isStill: Bool) {
            let now = CACurrentMediaTime()
            if isStill { ink = FreshInk(text) } else { ink.set(text, at: now) }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            // 折り返しが変わると字が動くので、残りの時間で覆い直す
            veils.forEach { $0.removeFromSuperlayer() }
            veils = []
            move(marks, at: now)
            effectiveAppearance.performAsCurrentDrawingAppearance {
                mark.backgroundColor = NSColor(Palette.success).cgColor
                for letter in ink.fresh(at: now) where letter.index < rects.count {
                    let veil = CALayer()
                    veil.frame = rects[letter.index]
                    veil.backgroundColor = ground.cgColor
                    veil.opacity = 0
                    let fade = CAKeyframeAnimation(keyPath: "opacity")
                    fade.values = (0...6).map { 1 - EdgeEase.out(Double($0) / 6) }
                    (fade.beginTime, fade.duration, fade.fillMode) = (letter.born, FreshInk.fade, .backwards)
                    veil.add(fade, forKey: "fade")
                    layer?.addSublayer(veil)
                    veils.append(veil)
                }
            }
            CATransaction.commit()
        }

        private var hasLost = false
        /// 緑の印を薄くして消す。SwiftUI で動かすと、確定のたびに窓全体を 20 コマほど描き直す
        func loseMark() {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            mark.opacity = 0
            if !hasLost {
                let fade = CAKeyframeAnimation(keyPath: "opacity")
                fade.values = (0...6).map { 1 - EdgeEase.out(Double($0) / 6) }
                fade.duration = 0.3
                mark.add(fade, forKey: "fade")
            }
            hasLost = true
            CATransaction.commit()
        }

        /// 緑の印を、字が出るのに合わせて進める
        private func move(_ marks: [CGPoint], at now: Double) {
            mark.isHidden = marks.isEmpty
            mark.removeAnimation(forKey: "move")
            guard let end = marks.last else { return }
            let size = FreshInkVeil.mark
            mark.frame = CGRect(origin: end, size: size)
            let left = ink.births.enumerated().filter { $0.element > now && $0.offset < marks.count }.sorted { $0.element < $1.element }
            guard let last = left.last, last.element > now + 0.01 else { return }
            let first = min(max(0, ink.markIndex(at: now)), marks.count - 1), length = last.element - now
            let steps = [(first, 0.0)] + left.map { ($0.offset, ($0.element - now) / length) }, moves = CAKeyframeAnimation(keyPath: "position")
            moves.calculationMode = .discrete
            moves.values = steps.map { NSValue(point: NSPoint(x: marks[$0.0].x + size.width / 2, y: marks[$0.0].y + size.height / 2)) }
            // 区切って進めるときは、時刻を 1 つ多く渡す
            moves.keyTimes = (steps.map { NSNumber(value: $0.1) } + [1])
            moves.duration = length
            mark.add(moves, forKey: "move")
        }

        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            effectiveAppearance.performAsCurrentDrawingAppearance { mark.backgroundColor = NSColor(Palette.success).cgColor }
        }
    }
}

// MARK: - 書き起こしの行の出方

/// 書き起こしの行の出方。新しく出たときと、窓が出たとき。
/// 行の数だけ並ぶので、2 つの動きを 1 つの部品にまとめ、動く行だけを withAnimation で動かす
/// （全部の行に `.animation(_:body:)` を付けると、話が続く間、開いた窓の CPU が 15% ほど増えた）
struct TranscriptRowPlays: ViewModifier {
    /// 下から何番目か
    var distance: Int
    var opening: EdgeOpening?
    /// 新しく出たときの秒数と、窓が出たときの秒数。窓が出るたびに、戻さずに続きの区間へ進める
    @State private var line: Double
    @State private var entry: Double
    @Environment(\.edgeMoments) private var moments
    @Environment(\.isSnapshot) private var isSnapshot
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private static let length = EdgeReveal.openingTime

    init(distance: Int, opening: EdgeOpening?, pops: Bool) {
        (self.distance, self.opening) = (distance, opening)
        _line = State(initialValue: pops ? 0 : Self.length)
        _entry = State(initialValue: Self.start(opening) + (opening?.isNow == true ? 0 : Self.length))
    }

    private static func start(_ opening: EdgeOpening?) -> Double { Double(opening?.count ?? 0) * length }

    func body(content: Content) -> some View {
        let start = Self.start(opening)
        content
            .modifier(Looks(line: isSnapshot ? Self.length : line, opening: isSnapshot ? start + (moments[.opening] ?? Self.length) : entry, start: start,
                            distance: distance, isCalm: reduceMotion || Motion.isReduced))
            .onAppear(perform: play)
            .onChange(of: opening?.count) { play() }
    }

    private func play() {
        let end = Self.start(opening) + Self.length
        guard !isSnapshot, line < Self.length || entry < end else { return }
        withAnimation(.linear(duration: Self.length)) { (line, entry) = (Self.length, end) }
    }

    private struct Looks: ViewModifier, Animatable {
        var line: Double, opening: Double
        var start: Double
        var distance: Int, isCalm: Bool

        var animatableData: AnimatablePair<Double, Double> {
            get { AnimatablePair(line, opening) }
            set { (line, opening) = (newValue.first, newValue.second) }
        }

        func body(content: Content) -> some View {
            var look = EdgeReveal.pop(line)
            let entry = EdgeReveal.openingRow(distance, opening - start)
            (look.opacity, look.y) = (look.opacity * entry.opacity, entry.y)
            if isCalm { look = look.calm }
            return content.scaleEffect(look.scale, anchor: .bottomTrailing).offset(x: look.x, y: look.y).opacity(look.opacity)
        }
    }
}

/// 今、新しく出た行。並べ直したときや、上へ読み返したときに出てくる前の行は、動かさない
@MainActor
final class TranscriptArrivals {
    private var last: [AnyHashable: TranscriptItem]?
    private var entered: [AnyHashable: Date] = [:]
    /// 仮の文から替わった発言と、その仮の文
    private var drafts: [AnyHashable: (text: String, at: Date)] = [:]
    /// 新しい行は、終わりのほうにだけ入る
    private static let tail = 24

    func note(_ places: [TranscriptPlace], isStill: Bool) {
        let items = places.suffix(Self.tail).map(\.item), now = Date()
        defer { last = Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { $1 }) }
        guard let last, !isStill else { return }
        // 会議を開いた直後に、前の発言がまとめて入る
        let new = items.filter { last[$0.id] == nil }
        guard new.count < 5 else { return }
        for item in new {
            // 同じ人の仮の文が出ていたなら、それが確定したもの。もう読んでいる文なので、行は動かさない
            if case .row(let row) = item, let draft = last.values.compactMap({ item -> MeetingDrafts.Row? in
                if case .draft(let draft, _) = item, draft.speaker == row.utterance.speaker { draft } else { nil }
            }).min(by: { $0.start < $1.start }) {
                let isGone = !items.contains { $0.id == TranscriptItem.draft(draft, showsSpeaker: false).id }
                drafts[item.id] = (isGone ? draft.line.text : row.utterance.text, now)
            } else {
                entered[item.id] = now
            }
        }
        entered = entered.filter { now.timeIntervalSince($0.value) < 1 }
        drafts = drafts.filter { now.timeIntervalSince($0.value.at) < 1 }
    }

    func isNew(_ id: AnyHashable) -> Bool { entered[id].map { Date().timeIntervalSince($0) < 0.3 } ?? false }
    func draft(of id: AnyHashable) -> String? { drafts[id].flatMap { Date().timeIntervalSince($0.at) < 0.3 ? $0.text : nil } }
}

/// 下にそろえた書き起こしが伸びたとき、伸びた分だけ下げて描いてから、ばねで戻す。
/// 位置は先に決まっていて、描く場所だけを Core Animation がずらすので、動いている間に上へ読み返しても引き戻されない
@MainActor
final class TranscriptSlide {
    fileprivate weak var view: NSView?

    func rise(_ height: CGFloat) {
        guard !Motion.isReduced, let layer = view?.enclosingScrollView?.documentView?.layer else { return }
        let spring = CASpringAnimation(keyPath: "transform.translation.y"), speed = 2 * Double.pi / 0.3
        (spring.mass, spring.stiffness, spring.damping) = (1, speed * speed, 2 * 0.9 * speed)
        // 続けて伸びたときは、前の動きに足す
        spring.isAdditive = true
        spring.fromValue = layer.superlayer?.contentsAreFlipped() ?? true ? height : -height
        spring.toValue = 0
        spring.duration = spring.settlingDuration
        layer.add(spring, forKey: nil)
    }

    struct Anchor: NSViewRepresentable {
        var slide: TranscriptSlide
        func makeNSView(context: Context) -> NSView { NSView() }
        func updateNSView(_ view: NSView, context: Context) { slide.view = view }
    }
}
