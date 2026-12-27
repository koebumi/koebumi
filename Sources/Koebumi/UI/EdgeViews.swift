import AppKit
import Combine
import SwiftUI

// 端のつまみと窓の見た目。中身のことは知らない

enum EdgeTabMetrics {
    static let width: CGFloat = 36
    static let height: CGFloat = 66
    /// 点々の取っ手を出すときに、下へ伸びる長さ
    static let grip: CGFloat = 14
    /// 見えている形の外側で、つまみとして反応する幅。画面の端とのすき間と同じにして、端まで届かせる
    static let reach = EdgePlacement.edge
}

enum EdgeWindowMetrics {
    static let width: CGFloat = 360
    static let radius: CGFloat = 18
    /// 窓の縁と、ボタンや欄との間
    static let inset: CGFloat = 8
    /// 窓の角と同じ中心になる、内側の部品の角
    static let innerRadius = radius - inset
    /// 見出しなどのボタンの高さと角
    static let button: CGFloat = 28
    static let buttonRadius: CGFloat = 9
    /// 質問の欄と、その横のボタンの高さ
    static let field: CGFloat = 36
}

/// 窓の中だけの色。小さい字と広い地が隣り合うので、ほかの画面より差を付ける
enum EdgePalette {
    static let line = Color.dynamic(0xe6e8ec, 0x2f3136)
    /// 相手の発言と、答えの補足。いちばん目立たせる答えの 1 行目（Palette.text）より、少しだけ弱い
    static let say = Color.dynamic(0x2b3036, 0xdcdfe3)
    /// 録音中の丸
    static let recording = Color.dynamic(0xd92d20, 0xf87171)
    /// 書き起こしの中の、答えを考えている質問
    static let question = Color.dynamic(0x16a34a, 0x4ade80, lightAlpha: 0.16, darkAlpha: 0.2)
    static let border = Color.dynamic(0xd3d7dd, 0x45474e)
    static let hover = Color.dynamic(0x0b0f19, 0xffffff, lightAlpha: 0.05, darkAlpha: 0.075)
    static let selection = Color.dynamic(0x0b0f19, 0xffffff, lightAlpha: 0.085, darkAlpha: 0.13)
}

@MainActor
final class EdgeContent: ObservableObject {
    @Published var tab = AnyView(EmptyView())
    @Published var window = AnyView(EmptyView())
}

/// 動いている間の形。毎回変わるので、つまみの状態（EdgeDock.State）とは別にし、形を使う部品だけを描き直す
@MainActor
final class EdgePoses: ObservableObject {
    @Published var tab = EdgeTabPose()
    @Published var side = EdgeSide.right
}

@MainActor
final class EdgeWindowPoses: ObservableObject {
    @Published var pose = EdgeWindowPose.rest
}

extension EnvironmentValues {
    /// つまみの、今の形。中身（鳥・棒）は、これに合わせて置く
    @Entry var edgeTabPose = EdgeTabPose()
}

struct EdgeTabRoot: View {
    @ObservedObject var state: EdgeDock.State
    @ObservedObject var content: EdgeContent
    @ObservedObject var poses: EdgePoses
    var handle = EdgeHandle()

    var body: some View {
        EdgeTab(state: state, pose: poses.tab, side: poses.side) { content.tab }
            .padding(EdgeTabMetrics.reach)
            .overlay(handle.accessibilityHidden(true))
            .environmentObject(state)
    }
}

struct EdgeWindowRoot: View {
    @ObservedObject var state: EdgeDock.State
    @ObservedObject var content: EdgeContent
    let poses: EdgeWindowPoses
    var onHover: @MainActor () -> Void = {}
    var onResize: @MainActor () -> Void = {}
    /// もうすぐ開くので、中身を先に作っておく
    var isPrepared = false

    var body: some View {
        // 閉じている間は、中身を作らない
        if state.shown != .closed || isPrepared {
            Posed(poses: poses, content: AnyView(content.window))
                .background(PointerTracker { _ in onHover() }.accessibilityHidden(true))
                .environmentObject(state)
                .onGeometryChange(for: CGSize.self, of: \.size) { _ in onResize() }
        }
    }

    /// 枠が動く間は、ここだけを描き直す。中身は作り直さない
    private struct Posed: View {
        @ObservedObject var poses: EdgeWindowPoses
        let content: AnyView

        var body: some View { EdgeWindow(pose: poses.pose) { content } }
    }
}

/// つまみ。取っ手の分の場所はいつも取っておき、形だけを下へ伸ばす。content は 36 × 66 に置く
struct EdgeTab<Content: View>: View {
    @ObservedObject var state: EdgeDock.State
    var pose: EdgeTabPose
    var side = EdgeSide.right
    @ViewBuilder var content: Content

    /// 落ち着いた形で描く
    init(state: EdgeDock.State, @ViewBuilder content: () -> Content) {
        self.init(state: state, pose: .rest(isExpanded: state.isExpanded, side: state.side), side: state.side, content: content)
    }

    init(state: EdgeDock.State, pose: EdgeTabPose, side: EdgeSide, @ViewBuilder content: () -> Content) {
        (self.state, self.pose, self.side, self.content) = (state, pose, side, content())
    }

    var body: some View {
        content
            .frame(width: EdgeTabMetrics.width, height: EdgeTabMetrics.height)
            .overlay(alignment: .top) { EdgeGrip(shown: pose.dots).padding(.top, 60).accessibilityHidden(true) }
            // 中身は、伸び縮みする地の上の真ん中に付いていく
            .offset(x: pose.body.midX - EdgeTabMetrics.width / 2, y: pose.body.minY)
            .frame(height: EdgeTabMetrics.height + EdgeTabMetrics.grip, alignment: .top)
            .background(alignment: .topLeading) {
                EdgeSurface(shape: Capsule(style: .circular), fill: fill)
                    // 白い画面に白いつまみ、黒い画面に黒いつまみを置いても、形が分かるようにする
                    .background(Capsule(style: .circular).fill(.black.opacity(0.3)).padding(-0.5))
                    .frame(width: pose.body.width, height: pose.body.height)
                    .offset(x: pose.body.minX, y: pose.body.minY)
                    .motion(.hover, value: state.touch)
            }
            .overlay(alignment: .topLeading) {
                EdgeLightRing(light: state.light, side: side)
                    .frame(width: pose.body.width, height: pose.body.height)
                    .offset(x: pose.body.minX, y: pose.body.minY)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            .transformEffect(pose.transform)
            .opacity(pose.opacity)
            .environment(\.edgeTabPose, pose)
    }

    private var fill: Color {
        switch state.touch {
        case .none: return Palette.panel
        case .over: return .dynamic(0xf6f7f9, 0x26272b)
        case .pressed: return .dynamic(0xe9ebee, 0x141517)
        }
    }
}

private struct EdgeGrip: View {
    /// 左から順に出す、6 つの点の割合
    var shown: [Double]

    var body: some View {
        VStack(spacing: 3) {
            ForEach(0..<2, id: \.self) { row in
                HStack(spacing: 3) {
                    ForEach(0..<3, id: \.self) { column in
                        let v = shown[row * 3 + column]
                        Circle().frame(width: 2.5, height: 2.5).scaleEffect(max(0.01, v)).offset(y: (v - 1) * 3).opacity(v)
                    }
                }
            }
        }
        .foregroundStyle(Palette.textSecondary)
    }
}

/// 窓。幅は中身が決める（ふつうは EdgeWindowMetrics.width）。中身は動かさず、枠の見えている所だけを変える
struct EdgeWindow<Content: View>: View {
    var pose = EdgeWindowPose.rest
    @ViewBuilder var content: Content

    var body: some View {
        let shape = EdgeFrame(rect: pose.shape, radius: pose.radius)
        content
            .fixedSize()
            .opacity(pose.ink)
            .clipShape(shape)
            .background(EdgeSurface(shape: shape, hasRim: false))
            // 中身の地が端まであっても、縁を隠さない
            .overlay(shape.strokeBorder(EdgeSurface<EdgeFrame>.rim, lineWidth: 1).allowsHitTesting(false).accessibilityHidden(true))
            .opacity(pose.opacity)
    }
}

/// 窓の枠。rect が nil なら、置かれた場所の全部
struct EdgeFrame: InsettableShape {
    var rect: CGRect?
    var radius: Double
    var inset = 0.0

    func path(in bounds: CGRect) -> Path {
        let frame = (rect.map { $0.offsetBy(dx: bounds.minX, dy: bounds.minY) } ?? bounds).insetBy(dx: inset, dy: inset)
        return Path(roundedRect: frame, cornerRadius: max(0, radius - inset), style: .continuous)
    }

    func inset(by amount: CGFloat) -> EdgeFrame { EdgeFrame(rect: rect, radius: radius, inset: inset + amount) }
}

/// 透けない地と、細い縁。影はウインドウが付ける
struct EdgeSurface<S: InsettableShape>: View {
    var shape: S
    var fill = Palette.panel
    var hasRim = true
    @Environment(\.isSnapshot) private var isSnapshot

    static var rim: Color { .dynamic(0x000000, 0xffffff, lightAlpha: 0.12, darkAlpha: 0.26) }

    var body: some View {
        shape.fill(fill)
            .overlay(shape.strokeBorder(hasRim ? Self.rim : .clear, lineWidth: 1))
            // ウインドウの影は画像に写らない
            .shadow(color: .black.opacity(isSnapshot ? 0.26 : 0), radius: isSnapshot ? 6 : 0, y: 3)
    }
}

// MARK: - 部品

/// 窓の中のボタン
struct EdgeButtonStyle: ButtonStyle {
    /// field は、右の列で、質問の欄の横に並べるボタン
    enum Kind { case plain, primary, outline, field }
    var kind = Kind.plain
    /// 字の大きさと、字の左右の余白
    var size: CGFloat = 12.5, inset: CGFloat = 10

    func makeBody(configuration: Configuration) -> some View { Label(configuration: configuration, style: self) }

    private struct Label: View {
        let configuration: ButtonStyleConfiguration
        let style: EdgeButtonStyle
        @State private var hovering = false
        @Environment(\.isEnabled) private var isEnabled

        var body: some View {
            let kind = style.kind, isField = kind == .field, shape = RoundedRectangle(cornerRadius: isField ? EdgeWindowMetrics.innerRadius : EdgeWindowMetrics.buttonRadius, style: .continuous)
            configuration.label
                .font(.ui(style.size, .medium))
                .lineLimit(1)
                .foregroundStyle(kind == .primary ? Palette.inverseText : Palette.text)
                .padding(.horizontal, isField ? 12 : style.inset)
                .frame(height: isField ? EdgeWindowMetrics.field : EdgeWindowMetrics.button)
                .background(shape.fill(configuration.isPressed || isField && hovering ? EdgePalette.selection : hovering || isField ? EdgePalette.hover : .clear))
                .background(shape.fill(kind == .primary ? Palette.inverse : .clear))
                .overlay(shape.strokeBorder(kind == .outline || isField ? EdgePalette.border : .clear, lineWidth: 1))
                .contentShape(shape)
                .opacity(isEnabled ? 1 : 0.4)
                .onHover { hovering = $0 && isEnabled }
                .motion(.hover, value: hovering)
        }
    }
}

/// 窓の中の、印だけのボタンの形。見出しと答えの中では 24 pt にする
struct EdgeIconStyle: ButtonStyle {
    var size = EdgeWindowMetrics.button
    /// 押している間を伝える
    var pressed: @MainActor (Bool) -> Void = { _ in }

    func makeBody(configuration: Configuration) -> some View { Icon(configuration: configuration, style: self) }

    private struct Icon: View {
        let configuration: ButtonStyleConfiguration
        let style: EdgeIconStyle
        @State private var hovering = false

        var body: some View {
            let isLarge = style.size > 24
            configuration.label
                .font(.system(size: isLarge ? 13 : 11, weight: .medium))
                .foregroundStyle(hovering ? Palette.text : isLarge ? EdgePalette.say : Palette.textSecondary)
                .frame(width: style.size, height: style.size)
                .background(RoundedRectangle(cornerRadius: isLarge ? EdgeWindowMetrics.buttonRadius : 7, style: .continuous).fill(hovering ? EdgePalette.hover : .clear))
                .contentShape(Rectangle())
                .onHover { hovering = $0 }
                .motion(.hover, value: hovering)
                .onChange(of: configuration.isPressed) { style.pressed(configuration.isPressed) }
                .onDisappear { style.pressed(false) }
        }
    }
}

struct EdgeIconButton: View {
    var symbol: String
    var help: String
    var size = EdgeWindowMetrics.button
    var action: @MainActor () -> Void

    var body: some View {
        Button(action: action) { Image(systemName: symbol) }
            .buttonStyle(EdgeIconStyle(size: size))
            .help(help)
            .accessibilityLabel(help)
    }
}

/// 窓の中を分ける線
struct EdgeLine: View {
    var body: some View { Rectangle().fill(EdgePalette.line).frame(height: 1).accessibilityHidden(true) }
}

/// 直してほしいことがある印
struct EdgeAlertBadge: View {
    var size: CGFloat = 16

    var body: some View {
        Image(systemName: "exclamationmark")
            .font(.system(size: size * 0.6, weight: .heavy))
            .foregroundStyle(Color.dynamic(0xffffff, 0x1b1c1f))
            .frame(width: size, height: size)
            .background(Circle().fill(Palette.warning))
    }
}

/// 記録を止めて、保存に回ったことを示すチェック。drawn は、左から描いた割合
struct EdgeCheck: View {
    var drawn: Double

    var body: some View {
        Path { path in
            path.move(to: CGPoint(x: 1.5, y: 7))
            path.addLine(to: CGPoint(x: 6, y: 11.2))
            path.addLine(to: CGPoint(x: 14.5, y: 1.8))
        }
        .trimmedPath(from: 0, to: drawn)
        .stroke(Palette.success, style: StrokeStyle(lineWidth: 2.3, lineCap: .round, lineJoin: .round))
        .frame(width: 16, height: 13)
    }
}

/// 音の大きさで伸び縮みする、3 本の縦棒。まん中が今の大きさで、両わきは少し遅れて、低く動く
enum EdgeBars {
    static let width: CGFloat = 3, spacing: CGFloat = 3, height: CGFloat = 16
    /// 大きさ（0…1）の、部屋の雑音と、はっきりした声。Resampler16k.level の値で、-40 dB と -20 dB
    static let quiet: Float = 0.22, loud: Float = 0.66

    /// 棒の高さ。2pt ごとの 6 段階に丸め、変わらない間は描き直さずに済ませる
    static func height(_ level: Float, scale: Float = 1) -> CGFloat {
        let voice = min(1, max(0, (level - quiet) / (loud - quiet)))
        return 4 + CGFloat((voice * scale * 5).rounded()) * 2
    }

    /// 新しい順の 3 回分の大きさから、左・まん中・右の高さ
    static func heights(_ past: [Float]) -> [CGFloat] { [height(past[1], scale: 0.7), height(past[0]), height(past[2], scale: 0.8)] }
    /// 動きを減らす設定では、声があるかないかだけ
    static func calmHeights(_ past: [Float]) -> [CGFloat] { Array(repeating: past.contains { $0 > 0.3 } ? 10 : 4, count: 3) }
}

extension EdgeBars {
    /// i 番目の棒の、まん中からのずれ（下が大きい）と濃さ。立ち上がるときは下から、チェックに変わるときはまん中へ集まる
    static func place(_ i: Int, _ pose: EdgeTabPose, height: CGFloat) -> (x: CGFloat, y: CGFloat, height: CGFloat, opacity: Double) {
        let rise = pose.bars[i], join = pose.gather
        return (CGFloat(i - 1) * (width + spacing) * (1 - join), (1 - rise) * 7, 4 + (height - 4) * (1 - join), rise * pose.barOpacity)
    }
}

/// つまみは会議の間ずっと出ているので、SwiftUI の描き直しを通さず、Core Animation の層の高さだけを変える
struct EdgeLevelBars: NSViewRepresentable {
    /// 音の大きさ（0…1）
    var level: AnyPublisher<Float, Never>
    var pose = EdgeTabPose()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeNSView(context: Context) -> Bars { Bars(level) }
    func updateNSView(_ bars: Bars, context: Context) {
        bars.isCalm = reduceMotion
        bars.pose = pose
    }

    final class Bars: NSView {
        private let bars = (0..<3).map { _ in CALayer() }
        private(set) var heights: [CGFloat] = [4, 4, 4]
        var isCalm = false
        var pose = EdgeTabPose() {
            didSet { if (pose.bars, pose.gather, pose.barOpacity) != (oldValue.bars, oldValue.gather, oldValue.barOpacity) { place() } }
        }
        private var level: Float = 0
        /// 新しい順
        private var past = [Float](repeating: 0, count: 5)
        private var timer: Timer?
        var isRunning: Bool { timer != nil }
        private var cancellable: AnyCancellable?

        init(_ level: AnyPublisher<Float, Never>) {
            super.init(frame: NSRect(x: 0, y: 0, width: 15, height: EdgeBars.height))
            wantsLayer = true
            for bar in bars {
                bar.cornerRadius = EdgeBars.width / 2
                bar.bounds.size = CGSize(width: EdgeBars.width, height: 4)
                layer?.addSublayer(bar)
            }
            cancellable = level.sink { [weak self] value in MainActor.assumeIsolated { self?.receive(value) } }
        }

        @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

        override var intrinsicContentSize: NSSize { NSSize(width: EdgeBars.width * 3 + EdgeBars.spacing * 2, height: EdgeBars.height) }

        override func layout() {
            super.layout()
            place()
        }

        /// つまみの形に合わせて置く
        private func place() {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            for (i, bar) in bars.enumerated() {
                let place = EdgeBars.place(i, pose, height: heights[i])
                bar.position = CGPoint(x: bounds.midX + place.x, y: bounds.midY - place.y)
                bar.opacity = Float(place.opacity)
                if bar.bounds.height != place.height, pose.gather > 0 { bar.bounds.size.height = place.height }
            }
            CATransaction.commit()
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            tint()
            if window == nil { stop() }
        }

        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            tint()
        }

        private func tint() {
            effectiveAppearance.performAsCurrentDrawingAppearance {
                let color = NSColor(Palette.success).cgColor
                for bar in bars { bar.backgroundColor = color }
            }
        }

        private func receive(_ value: Float) {
            level = value
            // 部屋の雑音の中の揺れでは、動き出さない。つまみを隠している間も動かさない
            guard timer == nil, value > EdgeBars.quiet, window?.isVisible != false else { return }
            let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] timer in
                MainActor.assumeIsolated {
                    guard let self else { return timer.invalidate() }
                    self.step()
                }
            }
            timer.tolerance = 0.02
            RunLoop.main.add(timer, forMode: .common)
            self.timer = timer
        }

        private func stop() {
            timer?.invalidate()
            timer = nil
        }

        /// 0.1 秒進める。静かになって、棒が元の高さに戻ったら止まる
        func step() {
            guard window?.isVisible != false else { return stop() }
            past = [level] + past.dropLast()
            let new = isCalm ? EdgeBars.calmHeights(past) : EdgeBars.heights(past)
            if new != heights {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                for (bar, (old, height)) in zip(bars, zip(heights, new)) where old != height {
                    if !isCalm { bar.add(Self.spring(from: bar.presentation()?.bounds.height ?? old, to: height), forKey: "height") }
                    bar.bounds.size.height = height
                }
                CATransaction.commit()
                heights = new
            }
            if past.allSatisfy({ $0 <= EdgeBars.quiet }) { stop() }
        }

        /// 今の高さから、ばねで次の高さへ（0.16 秒、戻りの強さ 0.62）。動かすのは Core Animation なので、アプリは何もしない
        private static func spring(from: CGFloat, to: CGFloat) -> CASpringAnimation {
            let spring = CASpringAnimation(keyPath: "bounds.size.height"), w = 2 * Double.pi / 0.16
            (spring.mass, spring.stiffness, spring.damping) = (1, w * w, 2 * 0.62 * w)
            (spring.fromValue, spring.toValue) = (from, to)
            spring.duration = spring.settlingDuration
            return spring
        }
    }
}

/// つまみの縁を回る光。回るのは Core Animation なので、長く待っても、アプリは描き直さない。画像では、同じ計算から描く
struct EdgeLightRing: View {
    var light: EdgeLight
    var side: EdgeSide
    @Environment(\.isSnapshot) private var isSnapshot
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if isSnapshot {
            GeometryReader { place in
                let path = Path(EdgeLight.path(in: place.size, side: side, laps: Layers.laps))
                ForEach(Array(light.segments.enumerated()), id: \.offset) { _, part in
                    if light.tail > 0.004 {
                        path.trimmedPath(from: Layers.share(part.from), to: Layers.share(part.to)).stroke(Palette.text, lineWidth: 1.8).opacity(part.opacity)
                    }
                }
            }
        } else {
            Layers.Host(phase: light.phase, side: side, isCalm: reduceMotion)
        }
    }

    final class Layers: NSView {
        struct Host: NSViewRepresentable {
            var phase: EdgeLight.Phase
            var side: EdgeSide
            var isCalm: Bool

            func makeNSView(context: Context) -> Layers { Layers() }
            func updateNSView(_ view: Layers, context: Context) {
                view.isCalm = isCalm
                if view.side != side { view.side = side }
                view.follow(phase)
            }
        }

        /// 消える動きは次の周まで進むので、道を何周分かつなげておく
        static let laps = 4
        /// 光の場所（0 が 1 周目の始まり）を、つなげた道の中の割合にする
        static func share(_ at: Double) -> Double { min(1, max(0, (at + 1) / Double(laps))) }

        private let parts = (0..<EdgeLight.parts).map { _ in CAShapeLayer() }
        private var light = EdgeLight(), since = CACurrentMediaTime()
        var isCalm = false
        var side = EdgeSide.right { didSet { needsLayout = true } }
        var isTurning: Bool { parts[0].animationKeys()?.isEmpty == false }

        init() {
            super.init(frame: .zero)
            wantsLayer = true
            for (part, segment) in zip(parts, EdgeLight().segments) {
                (part.fillColor, part.lineWidth, part.strokeStart, part.strokeEnd, part.opacity) = (nil, 1.8, 0, 0, Float(segment.opacity))
                layer?.addSublayer(part)
            }
        }

        @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func layout() {
            super.layout()
            guard bounds.width > 4, bounds.height > bounds.width else { return }
            var flip = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: bounds.height)
            let path = EdgeLight.path(in: bounds.size, side: side, laps: Self.laps).copy(using: &flip)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            for part in parts { (part.frame, part.path) = (bounds, path) }
            CATransaction.commit()
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            tint()
        }

        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            tint()
        }

        private func tint() {
            effectiveAppearance.performAsCurrentDrawingAppearance {
                let color = NSColor(Palette.text).cgColor
                for part in parts { part.strokeColor = color }
            }
        }

        private var followed = EdgeLight.Phase.off

        /// 光の様子が変わったときだけ、続きの動きを Core Animation に渡す
        func follow(_ phase: EdgeLight.Phase) {
            guard phase != followed else { return }
            followed = phase
            // 前に渡した動きが、今どこまで進んだか
            let now = CACurrentMediaTime()
            EdgeEase.whole(now - since) { light.advance($0) }
            since = now
            switch phase {
            case .turning: light.turn()
            case .landing: light.land()
            case .fading: light.fade()
            case .off: light = EdgeLight()
            }
            isCalm ? glow() : play()
        }

        /// 動きを減らす設定では、回さずに縁を明るくする
        private func glow() {
            let isOn = light.phase == .turning
            for (i, part) in parts.enumerated() {
                part.removeAllAnimations()
                (part.strokeStart, part.strokeEnd) = i == 0 ? (Self.share(0), Self.share(1)) : (0, 0)
                part.opacity = i == 0 ? (isOn ? 0.55 : 0) : part.opacity
            }
        }

        private func play() {
            for (part, segment) in zip(parts, EdgeLight().segments) {
                part.removeAllAnimations()
                (part.strokeStart, part.strokeEnd, part.opacity) = (0, 0, Float(segment.opacity))
            }
            guard light.isOn else { return }
            // 今の様子が落ち着くまで（尾が伸びきるか、消えるまで）を、1/60 秒ごとに書き出す
            var next = light, frames = [next.segments], step = 1.0 / 60
            let shift = -next.head.rounded(.down)
            while next.isOn, frames.count < 120, next.phase != .turning || next.tail < EdgeLight.longest {
                next.advance(step)
                if next.isOn { frames.append(next.segments) }
            }
            step *= Double(frames.count - 1)
            let start = (layer?.convertTime(CACurrentMediaTime(), from: nil) ?? 0)
            for (i, part) in parts.enumerated() {
                for (key, value) in [("strokeStart", \EdgeLight.Segment.from), ("strokeEnd", \.to)] {
                    let intro = CAKeyframeAnimation(keyPath: key)
                    intro.values = frames.map { Self.share($0[i][keyPath: value] + shift) }
                    intro.duration = max(step, 0.001)
                    (intro.beginTime, intro.fillMode) = (start, .both)
                    intro.isRemovedOnCompletion = next.phase != .turning
                    part.add(intro, forKey: key + "-intro")
                    guard next.phase == .turning, let last = frames.last?[i][keyPath: value] else { continue }
                    let from = last - next.head.rounded(.down), loop = CABasicAnimation(keyPath: key)
                    (loop.fromValue, loop.toValue) = (Self.share(from), Self.share(from + 1))
                    (loop.duration, loop.repeatCount, loop.beginTime) = (1 / EdgeLight.speed, .infinity, start + step)
                    part.add(loop, forKey: key + "-loop")
                }
            }
        }
    }
}

// MARK: - 1 行の欄

/// 1 行の欄。端の窓では、押したときだけ、窓がキー入力を受ける。文があれば、右に送るボタンを出す
struct EdgeTextField: View {
    var placeholder: String
    /// 枠も地も付けない。窓の下の端に、幅いっぱいに置く
    var isBare = false
    /// 送るボタンの名前
    var sendTitle: String
    @Binding var text: String
    var canSend = true
    /// 渡した文を受け取ったら true。受け取られなければ、打った文を残す
    var submit: @MainActor (String) -> Bool
    @State private var focused = false
    @State private var link = EdgeFieldLink()
    /// 送った回数
    @State private var sent = 0
    @Environment(\.edgeFit) private var fit

    var body: some View {
        let isBlank = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, shape = RoundedRectangle(cornerRadius: EdgeWindowMetrics.innerRadius, style: .continuous)
        HStack(spacing: 4) {
            EdgeField(placeholder: placeholder, text: $text, focused: $focused, link: link) { question in
                guard submit(question) else { return false }
                sent += 1
                return true
            }
            // 送った文が離れてから、案内の文が戻る。続けて打ち始めた字は、待たせない
            .edgePlays(.sending, 0.47, trigger: sent) { [isBlank] in EdgeLook(opacity: isBlank ? EdgeReveal.fade($0, after: 0.22) : 1) }
            // 出入りを動かすと、消えていく途中のボタンが 0.1 秒ほど押せる
            if !isBlank {
                Button { link.send() } label: {
                    Image(systemName: "arrow.up")
                        .font(.system(size: 12.5, weight: .bold))
                        .foregroundStyle(Palette.inverseText)
                        .frame(width: 26, height: 26)
                        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Palette.inverse))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!canSend)
                .opacity(canSend ? 1 : 0.35)
                .help(sendTitle)
                .accessibilityLabel(sendTitle)
                .transition(.identity)
            }
        }
        .animation(nil, value: isBlank)
        .padding(.leading, isBare ? 14 : 9)
        .padding(.trailing, isBare ? (isBlank ? 0 : 10) : 5)
        .frame(height: isBare ? fit.field - 1 : EdgeWindowMetrics.field)
        .background(shape.fill(isBare ? .clear : Palette.control))
        .overlay { if !isBare { shape.strokeBorder(focused ? Palette.textSecondary : EdgePalette.border, lineWidth: focused ? 1.5 : 1) } }
        .contentShape(Rectangle())
        // 字の上下の余白を押しても打ち始められる
        .onTapGesture { link.begin() }
        .motion(.hover, value: focused)
    }
}

/// 送るボタンから、欄を動かす
@MainActor
final class EdgeFieldLink {
    fileprivate weak var input: EdgeFieldInput?

    func begin() { input?.begin() }
    func send() { (input?.delegate as? EdgeField.Coordinator)?.send() }
}

struct EdgeField: NSViewRepresentable {
    var placeholder: String
    @Binding var text: String
    @Binding var focused: Bool
    var link: EdgeFieldLink
    var submit: @MainActor (String) -> Bool

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> EdgeFieldInput {
        let field = EdgeFieldInput()
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: 13.5)
        field.textColor = NSColor(Palette.text)
        field.placeholderAttributedString = NSAttributedString(string: placeholder, attributes: [
            .foregroundColor: NSColor(Palette.textSecondary), .font: NSFont.systemFont(ofSize: 13.5)])
        field.cell?.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.setAccessibilityLabel(placeholder)
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.delegate = context.coordinator
        context.coordinator.input = field
        link.input = field
        return field
    }

    func updateNSView(_ field: EdgeFieldInput, context: Context) {
        context.coordinator.field = self
        link.input = field
        // 変換している字を、書き戻しで消さない
        if (field.currentEditor() as? NSTextView)?.hasMarkedText() == true { return }
        if field.stringValue != text { field.stringValue = text }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextFieldDelegate {
        fileprivate var field: EdgeField
        fileprivate weak var input: EdgeFieldInput?
        fileprivate init(_ field: EdgeField) { self.field = field }

        func focus(_ on: Bool) {
            // 描き直しの途中で呼ばれることがある
            DispatchQueue.main.async { [self] in if field.focused != on { field.focused = on } }
        }

        func controlTextDidChange(_ notification: Notification) {
            if let input = notification.object as? NSTextField { field.text = input.stringValue }
        }

        func controlTextDidEndEditing(_ notification: Notification) { focus(false) }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
            // 変換中の Enter と Esc は、変換のためのもの
            guard !textView.hasMarkedText() else { return false }
            switch command {
            case #selector(NSResponder.insertNewline(_:)): send()
            // 打ちかけの文は残す
            case #selector(NSResponder.cancelOperation(_:)):
                if let panel = control.window as? EdgeWindowPanel { panel.cancelOperation(nil) } else { control.window?.makeFirstResponder(nil) }
            default: return false
            }
            return true
        }

        /// Enter と、送るボタン
        func send() {
            guard let input else { return }
            let editor = input.currentEditor() as? NSTextView
            if let editor, editor.hasMarkedText() {
                // 変換の途中で送るボタンを押した。見えている字のまま決めて、日本語入力には忘れさせる（後からもう一度入らないように）
                editor.unmarkText()
                editor.inputContext?.discardMarkedText()
            }
            let whole = editor?.string ?? input.stringValue, text = whole.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, field.submit(text) else {
                if field.text != whole { field.text = whole }
                return
            }
            field.text = ""
            input.stringValue = ""
            // 端の窓では、送ったら会議へ戻る。続けて聞くときは、もう一度押す
            (input.window as? EdgeWindowPanel)?.endTyping()
        }
    }
}

final class EdgeFieldInput: NSTextField {
    private var panel: EdgeWindowPanel? { window as? EdgeWindowPanel }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    /// 窓を出しただけで、欄が選ばれないようにする
    override var acceptsFirstResponder: Bool { panel?.isTyping ?? super.acceptsFirstResponder }

    override func mouseDown(with event: NSEvent) {
        panel?.beginTyping()
        super.mouseDown(with: event)
    }

    /// 欄を載せている窓。解放中の窓には弱参照を作れず、作ると落ちるので、載せたときに作っておく
    private weak var home: EdgeWindowPanel?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let panel { home = panel }
    }

    /// 打っている間に欄がなくなったら、キー入力を元のアプリへ返す
    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        // 窓ごと解放されるときは home が空になっていて、返すものもない
        guard newWindow == nil, let home, home.isTyping else { return }
        // 画面を作り替えている途中なので、次の回で返す
        DispatchQueue.main.async { [weak self, weak home] in
            if self?.window == nil { home?.endTyping() }
        }
    }

    func begin() {
        panel?.beginTyping()
        if currentEditor() == nil { window?.makeFirstResponder(self) }
    }

    /// VoiceOver で欄を選んだとき
    override func setAccessibilityFocused(_ focused: Bool) {
        if focused { begin() }
        super.setAccessibilityFocused(focused)
    }

    override func becomeFirstResponder() -> Bool {
        let became = super.becomeFirstResponder()
        if became { (delegate as? EdgeField.Coordinator)?.focus(true) }
        return became
    }
}

// MARK: - 押す・つかむ

/// つまみの全体を覆い、押す・つかむ・乗せるを受け取る。フォーカスを奪わないパネルでは、SwiftUI のジェスチャだけでは見分けられない
struct EdgeHandle: NSViewRepresentable {
    var down: @MainActor () -> Void = {}
    var dragged: @MainActor () -> Void = {}
    var up: @MainActor () -> Void = {}
    var hover: @MainActor () -> Void = {}

    func makeNSView(context: Context) -> HandleView { HandleView() }
    func updateNSView(_ view: HandleView, context: Context) { view.handle = self }

    final class HandleView: NSView {
        var handle = EdgeHandle()

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func mouseDown(with event: NSEvent) { handle.down() }
        override func mouseDragged(with event: NSEvent) { handle.dragged() }
        override func mouseUp(with event: NSEvent) { handle.up() }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            guard trackingAreas.isEmpty else { return }
            addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect], owner: self))
        }

        override func mouseEntered(with event: NSEvent) { handle.hover() }
        override func mouseMoved(with event: NSEvent) { handle.hover() }
        override func mouseExited(with event: NSEvent) { handle.hover() }
    }
}
