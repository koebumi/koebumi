import AppKit
import Combine
import SwiftUI

/// 画面の端に付くつまみと、そこから開く窓。中身のことは知らないので、会議のほかにも使える。
/// つまみの中身と窓の中身は setContent で替え、つまみは 1 つだけ出す。
/// 窓の中身は、開いている間だけ作る。閉じている間に描き直さない
@MainActor
final class EdgeDock {
    /// 画面・ポインタ・時計・覚えておく場所。テストと見本で差し替える
    struct Environment {
        var screens: @MainActor () -> [EdgeScreen] = { EdgeScreen.all }
        /// 初めて出す画面
        var activeScreen: @MainActor () -> String? = { ScreenPlacement.activeScreen.map(EdgeScreen.id) }
        var pointer: @MainActor () -> CGPoint = { NSEvent.mouseLocation }
        var isButtonDown: @MainActor () -> Bool = { NSEvent.pressedMouseButtons != 0 }
        var now: @MainActor () -> Double = { ProcessInfo.processInfo.systemUptime }
        /// 質問の欄などでキー入力を受けるか。テストでは、使っている人のキー入力を取らない
        var takesKeyboard = true
        var load: @MainActor () -> EdgePosition? = { nil }
        var save: @MainActor (EdgePosition) -> Void = { _ in }

        /// 置いた場所を、アプリを終えても覚えておく
        static func remembering(_ key: String, in defaults: UserDefaults = .standard) -> Environment {
            var environment = Environment()
            environment.load = { defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(EdgePosition.self, from: $0) } }
            environment.save = { defaults.set(try? JSONEncoder().encode($0), forKey: key) }
            return environment
        }
    }

    /// つまみと窓の中身が読む、今の状態
    @MainActor
    final class State: ObservableObject {
        @Published fileprivate(set) var side = EdgeSide.right
        /// 窓に出しているもの。閉じる動きの間は、閉じる前のまま
        @Published fileprivate(set) var shown = EdgeHover.Stage.closed
        @Published fileprivate(set) var isPinned = false
        @Published fileprivate(set) var isTyping = false
        /// 取っ手を見せるか
        @Published fileprivate(set) var isExpanded = false
        /// 窓の上の端から、しっぽの真ん中まで
        @Published fileprivate(set) var tail: CGFloat = EdgePlacement.tailInset
        @Published fileprivate(set) var isPointerInWindow = false
        /// Esc が押された
        let escaped = PassthroughSubject<Void, Never>()

        init() {}
        /// `--snapshot` で、決まった状態を描く
        init(side: EdgeSide, shown: EdgeHover.Stage, isPinned: Bool = false, isExpanded: Bool = false, tail: CGFloat = 60) {
            (self.side, self.shown, self.isPinned, self.isExpanded, self.tail) = (side, shown, isPinned, isExpanded, tail)
        }
    }

    let state = State()
    let tabPanel = FloatingPanel()
    let windowPanel = EdgeWindowPanel()
    private let environment: Environment
    private let content = EdgeContent()
    private let tabHosting: FirstMouseHostingView<EdgeTabRoot>
    private let windowHosting: FirstMouseHostingView<EdgeWindowRoot>
    private(set) var hover = EdgeHover()
    private(set) var isShown = false
    private var position: EdgePosition?
    /// 覚えた画面がないときに、代わりに出している画面
    private var substitute: String?
    /// つまみ（取っ手まで出した大きさ）の、画面での範囲
    private(set) var tabFrame = CGRect.zero
    /// 窓を開いたときの、上の端
    private var windowTop: CGFloat?
    /// 押したときの、ポインタの位置と、つまみの上の端からの長さ
    private var press: (pointer: CGPoint, grab: CGFloat, moved: Bool)?
    /// 窓が出てくる動きで、つまみの側へずらす長さ
    private var slide: CGFloat = 0
    private var timer: Timer?
    private var watch: Timer?
    private var slideTimer: Timer?
    private var escapeMonitor: Any?
    private var cancellables: Set<AnyCancellable> = []

    init(_ environment: Environment = Environment()) {
        self.environment = environment
        position = environment.load()
        tabHosting = FirstMouseHostingView(rootView: EdgeTabRoot(state: state, content: content))
        windowHosting = FirstMouseHostingView(rootView: EdgeWindowRoot(state: state, content: content))
        for panel in panels {
            // 影は、透明な余白を持たないウインドウの影にする。自分で描くと、影の上のクリックが下のアプリに届かない
            panel.hasShadow = true
            panel.animationBehavior = .none
            // 画面共有に映りにくくする。macOS 15 以降は映ることがあるので、画面の文では約束しない
            panel.sharingType = .none
        }
        tabPanel.contentView = tabHosting
        windowPanel.contentView = windowHosting
        tabHosting.rootView.handle = EdgeHandle(down: { [weak self] in self?.pressed() }, dragged: { [weak self] in self?.dragged() },
                                                up: { [weak self] in self?.released() }, hover: { [weak self] in self?.pointerMoved() })
        tabHosting.rootView.onResize = { [weak self] in DispatchQueue.main.async { self?.layout() } }
        windowHosting.rootView.onHover = { [weak self] in self?.pointerMoved() }
        windowHosting.rootView.onResize = { [weak self] in DispatchQueue.main.async { self?.layout() } }
        windowPanel.takesKeyboard = environment.takesKeyboard
        windowPanel.onTyping = { [weak self] typing in
            guard let self else { return }
            state.isTyping = typing
            hover.type(typing, at: self.environment.now())
            apply()
        }
        windowPanel.onEscape = { [weak self] in self?.state.escaped.send() }

        // 画面の並べ方・解像度・Dock の位置が変わったとき。フルスクリーンの画面へ移ると、メニューバーと Dock の分だけ広くなる
        NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .merge(with: NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.activeSpaceDidChangeNotification))
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.screensChanged() }
            .store(in: &cancellables)
    }

    var panels: [FloatingPanel] { [tabPanel, windowPanel] }
    var appearance: NSAppearance? {
        didSet { for panel in panels { panel.appearance = appearance } }
    }

    /// つまみと窓の中身を替える。中身は、EdgeDock.State を環境から読める
    func setContent(tab: some View, window: some View) {
        content.tab = AnyView(tab)
        content.window = AnyView(window)
    }

    // MARK: 出す・消す

    func show() {
        guard !isShown else { return }
        isShown = true
        if !tabPanel.isVisible {
            tabPanel.alphaValue = 0
            substitute = nil
        }
        layout()
        tabPanel.orderFrontRegardless()
        fade(tabPanel, to: 1, Motion.fade.duration)
        refreshShadow()
        // 出た所に、もうポインタがあることがある
        pointerMoved()
    }

    /// 開いている窓ごと消す。固定も外し、次に出すときは閉じた所から始める
    func hide() {
        guard isShown else { return }
        isShown = false
        press = nil
        windowPanel.endTyping()
        hover = EdgeHover()
        apply()
        fade(tabPanel, to: 0, Motion.fade.duration) { [weak self] in
            if self?.isShown == false { self?.tabPanel.orderOut(nil) }
        }
    }

    /// 窓を開いたままにするか。つまみを押すのと同じ
    func setPinned(_ on: Bool) { change { $0.pin(on, at: environment.now()) } }
    /// 読んでほしいことがある間、窓を閉じずに出す
    func setHeld(_ on: Bool) { change { $0.hold(on, at: environment.now()) } }
    /// 閉じていれば、窓の一部だけを出す。何を出すかは、窓の中身が State.shown で決める
    func setPeeking(_ on: Bool) { change { $0.peek(on) } }
    /// 窓を閉じる。固定も外す
    func close() {
        windowPanel.endTyping()
        change { if $0.isOpen { $0.pin(true, at: 0); $0.press() } else { $0.peek(false) } }
    }

    /// Esc を待つ。ほかのアプリがキー入力を受けている間も気付けるようにする（キーは、そのアプリにもそのまま届く）
    func watchEscape(_ on: Bool) {
        if let escapeMonitor { NSEvent.removeMonitor(escapeMonitor) }
        escapeMonitor = nil
        guard on, environment.takesKeyboard, AXIsProcessTrusted() else { return }
        escapeMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard event.keyCode == KeyNames.escape else { return }
            MainActor.assumeIsolated { self?.state.escaped.send() }
        }
    }

    private func change(_ body: (inout EdgeHover) -> Void) {
        guard isShown else { return }
        body(&hover)
        apply()
    }

    // MARK: ポインタ

    /// つまみの見えている範囲。取っ手をしまっている間は、その分だけ短い
    private var tabBody: CGRect {
        var frame = tabFrame
        if !state.isExpanded { frame.origin.y += EdgeTabMetrics.grip; frame.size.height -= EdgeTabMetrics.grip }
        return frame
    }

    /// 出入りの知らせは届かないことがあるので、知らせはきっかけにだけ使い、今の位置から決める
    func pointerMoved() {
        guard isShown else { return }
        let pointer = environment.pointer(), window = state.shown == .closed ? .null : windowPanel.frame
        let inWindow = window.contains(pointer)
        // 端に付いているので、画面のいちばん端の 1 列も入れる
        var inside = inWindow || tabBody.insetBy(dx: -1, dy: 0).contains(pointer)
        // つまみと窓の間を、しっぽに沿ってゆっくり通る間も、離れたことにしない
        if !window.isNull {
            let between = tabBody.union(window)
            inside = inside || (between.contains(pointer) && (tabBody.minY...tabBody.maxY).contains(pointer.y))
        }
        if state.isPointerInWindow != inWindow { state.isPointerInWindow = inWindow }
        hover.pointer(inside: inside, buttonDown: press == nil && environment.isButtonDown(), at: environment.now())
        apply()
    }

    func pressed() {
        let pointer = environment.pointer()
        press = (pointer, tabFrame.maxY - pointer.y, false)
    }

    func dragged() {
        guard let start = press else { return }
        let pointer = environment.pointer()
        if !start.moved {
            guard hypot(pointer.x - start.pointer.x, pointer.y - start.pointer.y) > EdgeHover.slop else { return }
            press?.moved = true
            windowPanel.endTyping()
            hover.beginDrag()
            apply()
        }
        guard let new = EdgePlacement.position(pointer: pointer, grab: start.grab, size: tabFrame.size, screens: environment.screens()) else { return }
        position = new
        layout()
    }

    func released() {
        guard let end = press else { return }
        press = nil
        if end.moved {
            if let position { environment.save(position) }
            hover.endDrag()
        } else {
            windowPanel.endTyping()
            hover.press()
        }
        apply()
        pointerMoved()
    }

    /// 決めた時刻が来たか
    func tick() {
        hover.tick(buttonDown: press == nil && environment.isButtonDown(), at: environment.now())
        apply()
    }

    // MARK: 状態を画面に反映する

    private func apply() {
        timer?.invalidate()
        timer = nil
        if isShown, let next = hover.nextCheck { timer = schedule(after: max(0.005, next - environment.now()), repeats: false) { $0.tick() } }

        let expanded = isShown && (hover.isInside || hover.isDragging || hover.stage == .open)
        if state.isExpanded != expanded {
            state.isExpanded = expanded
            refreshShadow()
        }
        if state.isPinned != hover.isPinned { state.isPinned = hover.isPinned }
        let stage = isShown ? hover.stage : .closed
        if stage == .closed { closeWindow() } else if stage != state.shown || isClosing { openWindow(stage) }
    }

    private var isClosing = false

    private func openWindow(_ stage: EdgeHover.Stage) {
        let isNew = state.shown == .closed
        isClosing = false
        if state.shown != stage {
            state.shown = stage
            windowTop = nil
        }
        if isNew {
            windowPanel.alphaValue = 0
            startSlide()
        }
        layout()
        windowPanel.orderFrontRegardless()
        fade(windowPanel, to: 1, 0.16)
        refreshShadow()
        // 離れたことの知らせを受け取れなくても、閉じられるようにする
        if watch == nil { watch = schedule(after: 0.15, repeats: true) { $0.pointerMoved() } }
    }

    private func closeWindow() {
        guard state.shown != .closed, !isClosing else { return }
        isClosing = true
        watch?.invalidate()
        watch = nil
        watchEscape(false)
        windowPanel.endTyping()
        if state.isPointerInWindow { state.isPointerInWindow = false }
        // 動かしている間は、つまみだけにする
        let end: @MainActor () -> Void = { [weak self] in
            guard let self, isClosing else { return }
            isClosing = false
            windowPanel.orderOut(nil)
            windowTop = nil
            state.shown = .closed
        }
        if hover.isDragging {
            windowPanel.alphaValue = 0
            end()
        } else {
            fade(windowPanel, to: 0, 0.16, then: end)
        }
    }

    private func fade(_ panel: NSPanel, to alpha: CGFloat, _ duration: Double, then end: @escaping @MainActor () -> Void = {}) {
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = duration
            panel.animator().alphaValue = alpha
        }, completionHandler: { MainActor.assumeIsolated { end() } })
    }

    /// つまみの側から 12pt だけ滑らせて出す。位置は layout がいつも計算するので、途中で中身の大きさが変わってもずれない
    private func startSlide() {
        slideTimer?.invalidate()
        guard !Motion.isReduced else { return slide = 0 }
        slide = 12
        let began = ContinuousClock.now
        slideTimer = schedule(after: 1 / 120, repeats: true) { dock in
            let left = max(0, 1 - (.now - began) / .seconds(0.22))
            dock.slide = 12 * left * left * left
            if left == 0 { dock.slideTimer?.invalidate() }
            dock.layout()
        }
    }

    private func schedule(after interval: Double, repeats: Bool, _ body: @escaping @MainActor (EdgeDock) -> Void) -> Timer {
        let timer = Timer(timeInterval: interval, repeats: repeats) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self else { return timer.invalidate() }
                body(self)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        return timer
    }

    /// ウインドウの影は、中身の形が変わっても作り直されない。動き終わった後にも作り直す
    private func refreshShadow() {
        for delay in [0.05, 0.3] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in self?.panels.forEach { if $0.isVisible { $0.invalidateShadow() } } }
        }
    }

    // MARK: 場所

    private func screensChanged() {
        guard isShown else { return }
        windowTop = nil
        layout()
    }

    /// 覚えた画面が外れていれば、ある画面に出す。覚えた場所は消さず、つなぎ直したら戻る
    private var screen: EdgeScreen? {
        let screens = environment.screens()
        if let saved = screens.first(where: { $0.id == position?.screen }) { return saved }
        if let same = screens.first(where: { $0.id == substitute }) { return same }
        let active = environment.activeScreen()
        let screen = screens.first { $0.id == active } ?? screens.first
        substitute = screen?.id
        return screen
    }

    private func layout() {
        guard isShown || tabPanel.isVisible, let screen else { return }
        tabHosting.layoutSubtreeIfNeeded()
        var size = tabHosting.fittingSize
        guard size.width > 0 else { return }
        // つまみの上下には、画面の端へつながる丸みの分がある
        size.height -= EdgeTabMetrics.flare * 2
        let side = position?.side ?? .right
        if state.side != side { state.side = side }
        tabFrame = EdgePlacement.tab(size, at: position, in: screen.visible)
        move(tabPanel, tabFrame.insetBy(dx: 0, dy: -EdgeTabMetrics.flare))

        guard state.shown != .closed else { return }
        windowHosting.layoutSubtreeIfNeeded()
        var body = windowHosting.fittingSize
        let tail = EdgePlacement.tail.width
        body.width -= tail
        guard body.width > 0, body.height > 0 else { return }
        let place = EdgePlacement.window(body, tab: tabFrame, side: side, in: screen.visible, top: windowTop)
        if windowTop == nil { windowTop = place.frame.maxY }
        if state.tail != place.tail { state.tail = place.tail }
        var frame = place.frame
        frame.size.width += tail
        if side == .left { frame.origin.x -= tail }
        frame.origin.x += side == .right ? slide : -slide
        let grew = windowPanel.frame.size != frame.size
        move(windowPanel, frame)
        if grew { refreshShadow() }
    }

    private func move(_ panel: FloatingPanel, _ frame: CGRect) {
        if panel.frame != frame { panel.place(frame) }
    }
}

// MARK: - 窓

/// つまみから開く窓。ふだんはキー入力を受けず、文字を打つ欄を押したときだけ受ける。
/// 前面のアプリは変えない（nonactivatingPanel）ので、終えたらキー入力は元のアプリへ戻る
final class EdgeWindowPanel: FloatingPanel {
    private(set) var isTyping = false
    var takesKeyboard = true
    var onTyping: @MainActor (Bool) -> Void = { _ in }
    var onEscape: @MainActor () -> Void = {}

    override var canBecomeKey: Bool { isTyping && takesKeyboard }

    func beginTyping() {
        guard !isTyping else { return }
        isTyping = true
        onTyping(true)
        if takesKeyboard { makeKey() }
    }

    /// 打つのをやめて、キー入力を元のアプリへ戻す
    func endTyping() {
        guard isTyping else { return }
        isTyping = false
        makeFirstResponder(nil)
        // キー入力を受けている窓は、いったん引っ込めたときに、受ける相手を前面のアプリへ戻す。resignKey を呼ぶだけでは戻らない
        if isKeyWindow {
            orderOut(nil)
            orderFrontRegardless()
        }
        onTyping(false)
    }

    /// 会議のアプリを押すなどして、キー入力がほかへ移った
    override func resignKey() {
        super.resignKey()
        guard isTyping else { return }
        isTyping = false
        makeFirstResponder(nil)
        onTyping(false)
    }

    override func cancelOperation(_ sender: Any?) {
        onEscape()
        endTyping()
    }

    /// 前面のアプリではないので、メニューのショートカットに頼らない。音声入力の貼り付け（⌘V）もここを通る
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
        if isTyping, let editor = firstResponder as? NSTextView {
            switch (modifiers, event.charactersIgnoringModifiers?.lowercased()) {
            case (.command, "v"): editor.paste(nil); return true
            case (.command, "c"): editor.copy(nil); return true
            case (.command, "x"): editor.cut(nil); return true
            case (.command, "a"): editor.selectAll(nil); return true
            case (.command, "z"): editor.undoManager?.undo(); return true
            case ([.command, .shift], "z"): editor.undoManager?.redo(); return true
            default: break
            }
        }
        return super.performKeyEquivalent(with: event)
    }
}

/// 窓の中の、1 行の欄。押したときだけ、窓がキー入力を受ける
struct EdgeTextField: View {
    var placeholder: String
    @Binding var text: String
    /// 渡した文を受け取ったら true。受け取られなければ、打った文を残す
    var submit: @MainActor (String) -> Bool
    @State private var focused = false

    var body: some View {
        Field(placeholder: placeholder, text: $text, focused: $focused, submit: submit)
            .modifier(FieldChrome(focused: focused))
    }

    fileprivate struct Field: NSViewRepresentable {
        var placeholder: String
        @Binding var text: String
        @Binding var focused: Bool
        var submit: @MainActor (String) -> Bool

        func makeCoordinator() -> Coordinator { Coordinator(self) }

        func makeNSView(context: Context) -> Input {
            let field = Input()
            field.isBordered = false
            field.drawsBackground = false
            field.focusRingType = .none
            field.font = .systemFont(ofSize: 13)
            field.textColor = NSColor(Palette.text)
            field.placeholderAttributedString = NSAttributedString(string: placeholder, attributes: [
                .foregroundColor: NSColor(Palette.textTertiary), .font: NSFont.systemFont(ofSize: 13)])
            field.cell?.usesSingleLineMode = true
            field.cell?.isScrollable = true
            field.setAccessibilityLabel(placeholder)
            field.setContentHuggingPriority(.defaultLow, for: .horizontal)
            field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            field.delegate = context.coordinator
            return field
        }

        func updateNSView(_ field: Input, context: Context) {
            context.coordinator.field = self
            if field.stringValue != text { field.stringValue = text }
        }
    }

    final class Input: NSTextField {
        private var panel: EdgeWindowPanel? { window as? EdgeWindowPanel }

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        /// 窓を出しただけで、欄が選ばれないようにする
        override var acceptsFirstResponder: Bool { panel?.isTyping ?? super.acceptsFirstResponder }

        override func mouseDown(with event: NSEvent) {
            panel?.beginTyping()
            super.mouseDown(with: event)
        }

        /// VoiceOver で欄を選んだとき
        override func setAccessibilityFocused(_ focused: Bool) {
            if focused {
                panel?.beginTyping()
                window?.makeFirstResponder(self)
            }
            super.setAccessibilityFocused(focused)
        }

        override func becomeFirstResponder() -> Bool {
            let became = super.becomeFirstResponder()
            if became { (delegate as? Coordinator)?.focus(true) }
            return became
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextFieldDelegate {
        fileprivate var field: Field
        fileprivate init(_ field: Field) { self.field = field }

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
            case #selector(NSResponder.insertNewline(_:)):
                let text = textView.string.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty, field.submit(text) else { return true }
                field.text = ""
                control.stringValue = ""
                // 送ったら会議へ戻る。続けて聞くときは、もう一度押す
                (control.window as? EdgeWindowPanel)?.endTyping()
            case #selector(NSResponder.cancelOperation(_:)):
                // 打ちかけの文は残す
                control.window?.cancelOperation(nil)
            default: return false
            }
            return true
        }
    }
}

// MARK: - 見た目

enum EdgeTabMetrics {
    static let width: CGFloat = 50
    static let radius: CGFloat = 13
    /// 画面の端へつながる、上下の外側の丸み
    static let flare: CGFloat = 11
    /// 点々の取っ手と、その上の余白
    static let grip: CGFloat = 20
}

@MainActor
private final class EdgeContent: ObservableObject {
    @Published var tab = AnyView(EmptyView())
    @Published var window = AnyView(EmptyView())
}

/// つまみ。取っ手の分の場所はいつも取っておき、形だけを伸ばす
struct EdgeTab<Content: View>: View {
    @ObservedObject var state: EdgeDock.State
    @ViewBuilder var content: Content

    var body: some View {
        VStack(spacing: 0) {
            content.padding(.top, 11).padding(.bottom, 8)
            EdgeGrip()
                .frame(height: EdgeTabMetrics.grip, alignment: .top)
                .opacity(state.isExpanded ? 0.55 : 0)
                .accessibilityHidden(true)
        }
        .frame(width: EdgeTabMetrics.width)
        .padding(.vertical, EdgeTabMetrics.flare)
        // 画面の端の側には縁を見せない。1pt だけ外へ出し、ウインドウの端で切る
        .background(EdgeSurface(shape: EdgeTabShape(side: state.side, hidden: state.isExpanded ? 0 : EdgeTabMetrics.grip))
            .padding(state.side == .right ? .trailing : .leading, -1))
        .motion(.reveal, value: state.isExpanded)
        .fixedSize()
    }
}

private struct EdgeGrip: View {
    var body: some View {
        VStack(spacing: 3) {
            ForEach(0..<2, id: \.self) { _ in
                HStack(spacing: 3) { ForEach(0..<3, id: \.self) { _ in Circle().frame(width: 3, height: 3) } }
            }
        }
        .foregroundStyle(Palette.text)
    }
}

/// 窓。つまみの側に、しっぽの分の余白を空ける
struct EdgeWindow<Content: View>: View {
    @ObservedObject var state: EdgeDock.State
    @ViewBuilder var content: Content
    static var width: CGFloat { 330 }

    var body: some View {
        content
            .frame(width: Self.width)
            .fixedSize(horizontal: false, vertical: true)
            .padding(state.side == .right ? .trailing : .leading, EdgePlacement.tail.width)
            .background(EdgeSurface(shape: EdgeWindowShape(side: state.side, tail: state.tail)))
    }
}

private struct EdgeTabRoot: View {
    @ObservedObject var state: EdgeDock.State
    @ObservedObject var content: EdgeContent
    var handle = EdgeHandle()
    var onResize: @MainActor () -> Void = {}

    var body: some View {
        EdgeTab(state: state) { content.tab }
            .overlay(handle.accessibilityHidden(true))
            .environmentObject(state)
            .onGeometryChange(for: CGSize.self, of: \.size) { _ in onResize() }
    }
}

private struct EdgeWindowRoot: View {
    @ObservedObject var state: EdgeDock.State
    @ObservedObject var content: EdgeContent
    var onHover: @MainActor () -> Void = {}
    var onResize: @MainActor () -> Void = {}

    var body: some View {
        // 閉じている間は、中身を作らない
        if state.shown != .closed {
            EdgeWindow(state: state) { content.window }
                .background(PointerTracker { _ in onHover() }.accessibilityHidden(true))
                .environmentObject(state)
                .onGeometryChange(for: CGSize.self, of: \.size) { _ in onResize() }
        }
    }
}

/// 透けない地と、細い縁。影はウインドウが付ける
private struct EdgeSurface<S: Shape>: View {
    var shape: S
    @Environment(\.isSnapshot) private var isSnapshot

    var body: some View {
        shape.fill(Palette.panel)
            .overlay(shape.stroke(Color.dynamic(0x000000, 0xffffff, lightAlpha: 0.12, darkAlpha: 0.2), lineWidth: 1).clipShape(shape))
            // ウインドウの影は画像に写らない
            .shadow(color: .black.opacity(isSnapshot ? 0.24 : 0), radius: isSnapshot ? 6 : 0, y: 2)
    }
}

/// 画面の端につながるつまみの形
struct EdgeTabShape: Shape {
    var side: EdgeSide
    /// しまっている取っ手の分だけ、下を短くする
    var hidden: CGFloat
    var animatableData: CGFloat {
        get { hidden }
        set { hidden = newValue }
    }

    func path(in rect: CGRect) -> Path {
        let flare = EdgeTabMetrics.flare, radius = EdgeTabMetrics.radius
        let top = rect.minY + flare, bottom = rect.maxY - flare - hidden
        var path = Path()
        path.move(to: CGPoint(x: rect.maxX, y: rect.minY))
        path.addArc(tangent1End: CGPoint(x: rect.maxX, y: top), tangent2End: CGPoint(x: rect.minX, y: top), radius: flare)
        path.addArc(tangent1End: CGPoint(x: rect.minX, y: top), tangent2End: CGPoint(x: rect.minX, y: bottom), radius: radius)
        path.addArc(tangent1End: CGPoint(x: rect.minX, y: bottom), tangent2End: CGPoint(x: rect.maxX, y: bottom), radius: radius)
        path.addArc(tangent1End: CGPoint(x: rect.maxX, y: bottom), tangent2End: CGPoint(x: rect.maxX, y: bottom + flare), radius: flare)
        path.addLine(to: CGPoint(x: rect.maxX, y: bottom + flare))
        path.closeSubpath()
        return side == .right ? path : path.applying(CGAffineTransform(translationX: rect.minX + rect.maxX, y: 0).scaledBy(x: -1, y: 1))
    }
}

/// しっぽの付いた窓の形
struct EdgeWindowShape: Shape {
    var side: EdgeSide
    /// 上の端から、しっぽの真ん中まで
    var tail: CGFloat

    func path(in rect: CGRect) -> Path {
        let size = EdgePlacement.tail
        let body = CGRect(x: rect.minX, y: rect.minY, width: rect.width - size.width, height: rect.height)
        var path = Path()
        path.move(to: CGPoint(x: body.maxX - 1, y: rect.minY + tail - size.height / 2))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY + tail))
        path.addLine(to: CGPoint(x: body.maxX - 1, y: rect.minY + tail + size.height / 2))
        path.closeSubpath()
        path = RoundedRectangle(cornerRadius: 15, style: .continuous).path(in: body).union(path)
        return side == .right ? path : path.applying(CGAffineTransform(translationX: rect.minX + rect.maxX, y: 0).scaledBy(x: -1, y: 1))
    }
}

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
