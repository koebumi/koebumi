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
    static let width: CGFloat = 340
    static let radius: CGFloat = 18
    /// 窓の縁と、ボタンや欄との間
    static let inset: CGFloat = 8
    /// 窓の角と同じ中心になる、内側の部品の角
    static let innerRadius = radius - inset
    /// 見出しなどのボタンの高さと角
    static let button: CGFloat = 28
    static let buttonRadius: CGFloat = 9
}

@MainActor
final class EdgeContent: ObservableObject {
    @Published var tab = AnyView(EmptyView())
    @Published var window = AnyView(EmptyView())
}

struct EdgeTabRoot: View {
    @ObservedObject var state: EdgeDock.State
    @ObservedObject var content: EdgeContent
    var handle = EdgeHandle()

    var body: some View {
        EdgeTab(state: state) { content.tab }
            .padding(EdgeTabMetrics.reach)
            // ウインドウは、しまっている取っ手の分だけ短い。上の端をそろえる
            .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity, alignment: .top)
            .overlay(handle.accessibilityHidden(true))
            .environmentObject(state)
    }
}

struct EdgeWindowRoot: View {
    @ObservedObject var state: EdgeDock.State
    @ObservedObject var content: EdgeContent
    var onHover: @MainActor () -> Void = {}
    var onResize: @MainActor () -> Void = {}

    var body: some View {
        // 閉じている間は、中身を作らない
        if state.shown != .closed {
            EdgeWindow { content.window }
                .background(PointerTracker { _ in onHover() }.accessibilityHidden(true))
                .environmentObject(state)
                .onGeometryChange(for: CGSize.self, of: \.size) { _ in onResize() }
        }
    }
}

/// つまみ。取っ手の分の場所はいつも取っておき、形だけを下へ伸ばす。content は 36 × 66 に置く
struct EdgeTab<Content: View>: View {
    @ObservedObject var state: EdgeDock.State
    @ViewBuilder var content: Content

    var body: some View {
        let height = EdgeTabMetrics.height + (state.isExpanded ? EdgeTabMetrics.grip : 0)
        content
            .frame(width: EdgeTabMetrics.width, height: EdgeTabMetrics.height)
            .overlay(alignment: .top) {
                EdgeGrip().padding(.top, 60).opacity(state.isExpanded ? 1 : 0).accessibilityHidden(true)
            }
            .frame(height: height, alignment: .top)
            .background {
                EdgeSurface(shape: Capsule(style: .circular), fill: fill)
                    // 白い画面に白いつまみ、黒い画面に黒いつまみを置いても、形が分かるようにする
                    .background(Capsule(style: .circular).fill(.black.opacity(0.3)).padding(-0.5))
            }
            .motion(.reveal, value: state.isExpanded)
            .motion(.hover, value: state.touch)
            .frame(height: EdgeTabMetrics.height + EdgeTabMetrics.grip, alignment: .top)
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
    var body: some View {
        VStack(spacing: 3) {
            ForEach(0..<2, id: \.self) { _ in
                HStack(spacing: 3) { ForEach(0..<3, id: \.self) { _ in Circle().frame(width: 2.5, height: 2.5) } }
            }
        }
        .foregroundStyle(Palette.textSecondary)
    }
}

/// 窓。幅は中身が決める（ふつうは EdgeWindowMetrics.width）
struct EdgeWindow<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: EdgeWindowMetrics.radius, style: .continuous)
        content
            .fixedSize()
            .clipShape(shape)
            .background(EdgeSurface(shape: shape))
    }
}

/// 透けない地と、細い縁。影はウインドウが付ける
struct EdgeSurface<S: InsettableShape>: View {
    var shape: S
    var fill = Palette.panel
    @Environment(\.isSnapshot) private var isSnapshot

    var body: some View {
        shape.fill(fill)
            .overlay(shape.strokeBorder(Color.dynamic(0x000000, 0xffffff, lightAlpha: 0.12, darkAlpha: 0.26), lineWidth: 1))
            // ウインドウの影は画像に写らない
            .shadow(color: .black.opacity(isSnapshot ? 0.26 : 0), radius: isSnapshot ? 6 : 0, y: 3)
    }
}

// MARK: - 部品

/// 窓の中のボタン
struct EdgeButtonStyle: ButtonStyle {
    /// strong は、枠を持たず、字の色だけ濃い
    enum Kind { case plain, strong, primary, outline }
    var kind = Kind.plain

    func makeBody(configuration: Configuration) -> some View { Label(configuration: configuration, kind: kind) }

    private struct Label: View {
        let configuration: ButtonStyleConfiguration
        let kind: Kind
        @State private var hovering = false
        @Environment(\.isEnabled) private var isEnabled

        var body: some View {
            let shape = RoundedRectangle(cornerRadius: EdgeWindowMetrics.buttonRadius, style: .continuous)
            configuration.label
                .font(.ui(12.5, .medium))
                .lineLimit(1)
                .foregroundStyle(kind == .primary ? Palette.inverseText : kind != .plain || hovering ? Palette.text : Palette.textSecondary)
                .padding(.horizontal, 10)
                .frame(height: EdgeWindowMetrics.button)
                .background(shape.fill(configuration.isPressed ? Palette.selection : hovering ? Palette.hover : .clear))
                .background(shape.fill(kind == .primary ? Palette.inverse : .clear))
                .overlay(shape.strokeBorder(kind == .outline ? Palette.controlBorder : .clear, lineWidth: 1))
                .contentShape(shape)
                .opacity(isEnabled ? 1 : 0.4)
                .onHover { hovering = $0 && isEnabled }
                .motion(.hover, value: hovering)
        }
    }
}

/// 窓の中の、印だけのボタン
struct EdgeIconButton: View {
    var symbol: String
    var help: String
    /// 選んである（固定など）
    var isOn = false
    var size = EdgeWindowMetrics.button
    var action: @MainActor () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: size > 24 ? 13 : 11, weight: .medium))
                .foregroundStyle(isOn || hovering ? Palette.text : Palette.textSecondary)
                .frame(width: size, height: size)
                .background(RoundedRectangle(cornerRadius: size > 24 ? EdgeWindowMetrics.buttonRadius : 7, style: .continuous)
                    .fill(isOn ? Palette.selection : hovering ? Palette.hover : .clear))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(help)
        .accessibilityAddTraits(isOn ? .isSelected : [])
        .onHover { hovering = $0 }
        .motion(.hover, value: hovering)
    }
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

/// つまみは会議の間ずっと出ているので、SwiftUI の描き直しを通さず、Core Animation の層の高さだけを変える
struct EdgeLevelBars: NSViewRepresentable {
    /// 音の大きさ（0…1）
    var level: AnyPublisher<Float, Never>
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeNSView(context: Context) -> Bars { Bars(level) }
    func updateNSView(_ bars: Bars, context: Context) { bars.isCalm = reduceMotion }

    final class Bars: NSView {
        private let bars = (0..<3).map { _ in CALayer() }
        private(set) var heights: [CGFloat] = [4, 4, 4]
        var isCalm = false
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
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            for (i, bar) in bars.enumerated() {
                bar.position = CGPoint(x: bounds.midX + CGFloat(i - 1) * (EdgeBars.width + EdgeBars.spacing), y: bounds.midY)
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
                CATransaction.setAnimationDuration(isCalm ? 0 : 0.1)
                CATransaction.setDisableActions(isCalm)
                CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .linear))
                for (bar, (old, height)) in zip(bars, zip(heights, new)) where old != height { bar.bounds.size.height = height }
                CATransaction.commit()
                heights = new
            }
            if past.allSatisfy({ $0 <= EdgeBars.quiet }) { stop() }
        }
    }
}

// MARK: - 1 行の欄

/// 1 行の欄。端の窓では、押したときだけ、窓がキー入力を受ける。空の間は右に accessory を、文があれば送るボタンを出す
struct EdgeTextField<Accessory: View>: View {
    var placeholder: String
    /// 送るボタンの名前
    var sendTitle: String
    @Binding var text: String
    var canSend = true
    /// 渡した文を受け取ったら true。受け取られなければ、打った文を残す
    var submit: @MainActor (String) -> Bool
    @ViewBuilder var accessory: Accessory
    @State private var focused = false
    @State private var link = EdgeFieldLink()

    private var isBlank: Bool { text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: EdgeWindowMetrics.innerRadius, style: .continuous)
        HStack(spacing: 4) {
            EdgeField(placeholder: placeholder, text: $text, focused: $focused, link: link, submit: submit)
            // 入れ替わりを動かすと、消えていく途中のボタンが 0.1 秒ほど押せて、送るつもりの 1 回がそちらに渡る
            if isBlank {
                accessory.transition(.identity)
            } else {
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
                .padding(.trailing, 1)
                .transition(.identity)
            }
        }
        .animation(nil, value: isBlank)
        .padding(.leading, 9)
        .padding(.trailing, 4)
        .frame(height: 36)
        .background(shape.fill(Palette.control))
        .overlay(shape.strokeBorder(focused ? Palette.textSecondary : Palette.controlBorder, lineWidth: focused ? 1.5 : 1))
        .contentShape(shape)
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
