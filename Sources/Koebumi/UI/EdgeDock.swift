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
        var isMotionReduced: @MainActor () -> Bool = { Motion.isReduced }
        /// 質問の欄などでキー入力を受けるか。テストでは、使っている人のキー入力を取らない
        var takesKeyboard = true
        /// Esc を待つ。押されたら escaped を呼ぶ。返すものを呼ぶと、待つのをやめる
        var monitorEscape: @MainActor (_ escaped: @escaping @MainActor () -> Void) -> @MainActor () -> Void = Environment.monitorEscape
        var load: @MainActor () -> EdgePosition? = { nil }
        var save: @MainActor (EdgePosition) -> Void = { _ in }

        /// 置いた場所を、アプリを終えても覚えておく
        static func remembering(_ key: String, in defaults: UserDefaults = .standard) -> Environment {
            var environment = Environment()
            environment.load = { defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(EdgePosition.self, from: $0) } }
            environment.save = { defaults.set(try? JSONEncoder().encode($0), forKey: key) }
            return environment
        }

        /// ほかのアプリがキー入力を受けている間も気付けるようにする（キーは、そのアプリにもそのまま届く）。
        /// 全体の監視は自分のアプリのキーを受け取らないので、Koebumi で別の会議を読んでいる間のために、アプリの中の監視も付ける
        static func monitorEscape(_ escaped: @escaping @MainActor () -> Void) -> @MainActor () -> Void {
            let check: (NSEvent) -> Void = { event in
                if event.keyCode == KeyNames.escape { MainActor.assumeIsolated { escaped() } }
            }
            var monitors = [NSEvent.addLocalMonitorForEvents(matching: .keyDown) { check($0); return $0 }]
            if AXIsProcessTrusted() { monitors.append(NSEvent.addGlobalMonitorForEvents(matching: .keyDown, handler: check)) }
            return { for monitor in monitors.compactMap({ $0 }) { NSEvent.removeMonitor(monitor) } }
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
        @Published fileprivate(set) var touch = Touch.none
        @Published fileprivate(set) var isPointerInWindow = false
        /// 窓を出せるか。隠れている間と、つまみをつかんでいる間は出せない
        @Published fileprivate(set) var canShowWindow = false
        /// つまみに触れているか
        enum Touch { case none, over, pressed }
        /// Esc が押された
        let escaped = PassthroughSubject<Void, Never>()

        init() {}
        /// `--snapshot` で、決まった状態を描く
        init(side: EdgeSide, shown: EdgeHover.Stage, isPinned: Bool = false, isExpanded: Bool = false, touch: Touch = .none) {
            (self.side, self.shown, self.isPinned, self.isExpanded, self.touch) = (side, shown, isPinned, isExpanded, touch)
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
    /// 端から離れている間の場所。つかんでいる間と、離してから端に着くまで
    private var loose: CGRect?
    /// 離したつまみが、端へ動いている。始めの場所と時刻
    private var settling: (from: CGRect, began: Double)?
    /// 取っ手をしまう動きの間。つまみのウインドウは、しまい終わってから縮める
    private var isFolding = false
    /// 窓を開いたときの、上の端
    private var windowTop: CGFloat?
    /// 開いたまま中身を替えたときの、前の中身の大きさ。新しい中身が並ぶまでは前の大きさが返るので、変わってから上の端を決め直す
    private var staleSize: CGSize?
    /// 押したときの、ポインタの位置と、つまみの左上の角までの長さ
    private var press: (pointer: CGPoint, grab: CGVector, moved: Bool)?
    /// 窓が出てくる動きで、つまみの側へずらす長さ
    private var slide: CGFloat = 0
    private var timer: Timer?
    private var watch: Timer?
    private var slideTimer: Timer?
    private var settleTimer: Timer?
    private var shadowTimer: Timer?
    private var endEscape: (@MainActor () -> Void)?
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
            // 「Koebumi を隠す」（⌘H）でも、録音中の印は隠さない
            panel.canHide = false
        }
        // 透明な所のクリックは、ふつうは下のアプリへ通る。はっきり false にすると、ウインドウの四角の全部で受ける。
        // つまみと画面の端とのすき間でも、乗せる・押す・つかむができる
        tabPanel.ignoresMouseEvents = false
        // 大きさは layout が決める。取っ手をしまっている間は、その分の場所を覆わない
        tabHosting.sizingOptions = []
        tabPanel.contentView = tabHosting
        windowPanel.contentView = windowHosting
        tabHosting.rootView.handle = EdgeHandle(down: { [weak self] in self?.pressed() }, dragged: { [weak self] in self?.dragged() },
                                                up: { [weak self] in self?.released() }, hover: { [weak self] in self?.pointerMoved() })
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
        loose = nil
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
        // つかんでいる途中や、端へ動いている途中なら、その場で消す。次は、動かした先の端に出す
        if press?.moved == true { remember() }
        press = nil
        stopSettling()
        windowPanel.endTyping()
        hover = EdgeHover()
        apply()
        fade(tabPanel, to: 0, Motion.fade.duration) { [weak self] in
            guard let self, !isShown else { return }
            tabPanel.orderOut(nil)
            loose = nil
        }
    }

    /// 窓を開いたままにするか。つまみを押すのと同じ
    func setPinned(_ on: Bool) { change { $0.pin(on, at: environment.now()) } }
    /// 読んでほしいことがある間、窓を閉じずに出す
    func setHeld(_ on: Bool) { change { $0.hold(on, at: environment.now()) } }
    /// 閉じていれば、窓の一部だけを出す。何を出すかは、窓の中身が State.shown で決める
    func peek(for seconds: Double) { change { $0.peek(for: seconds, at: environment.now()) } }
    /// 一部だけを出しているか、出すのを待っていれば、時間を数え直す
    func extendPeek(for seconds: Double) { change { $0.extendPeek(for: seconds, at: environment.now()) } }
    func endPeek() { change { $0.endPeek() } }
    /// 窓を閉じる。固定も外す
    func close() {
        windowPanel.endTyping()
        change { if $0.isOpen { $0.pin(true, at: 0); $0.press() } else { $0.endPeek() } }
    }

    /// Esc を待つ。押されたら State.escaped で知らせる
    func watchEscape(_ on: Bool) {
        endEscape?()
        endEscape = on ? environment.monitorEscape { [weak self] in self?.state.escaped.send() } : nil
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

    /// つまみとして反応する範囲。見えている形より少し広く、画面のいちばん端まで届く
    var tabReach: CGRect {
        var reach = tabBody.insetBy(dx: -EdgeTabMetrics.reach, dy: -EdgeTabMetrics.reach)
        // ポインタは、画面のいちばん端の 1 列にも止まる。内側は広げない。つまみのウインドウより広いと、出たときの知らせを「まだ中」と読む
        reach.size.width += 1
        if state.side == .left { reach.origin.x -= 1 }
        return reach
    }

    /// 出入りの知らせは届かないことがあるので、知らせはきっかけにだけ使い、今の位置から決める
    func pointerMoved() {
        guard isShown else { return }
        readPointer()
        apply()
    }

    private func readPointer() {
        // 閉じかけの窓には、載らない
        let pointer = environment.pointer(), window = state.shown == .closed || isClosing ? .null : windowPanel.frame
        let inWindow = window.contains(pointer), inTab = tabReach.contains(pointer)
        var inside = inWindow || inTab
        // つまみと窓の間を、ゆっくり通る間も、離れたことにしない
        if !window.isNull {
            let between = tabBody.union(window)
            inside = inside || (between.contains(pointer) && (tabBody.minY...tabBody.maxY).contains(pointer.y))
        }
        if state.isPointerInWindow != inWindow { state.isPointerInWindow = inWindow }
        isOverTab = inTab
        hover.pointer(inside: inside, onTab: inTab, buttonDown: press == nil && environment.isButtonDown(), at: environment.now())
    }

    private var isOverTab = false

    func pressed() {
        // 消えかけのつまみ
        guard isShown else { return }
        let pointer = environment.pointer()
        // 端へ動いている途中でつかんだら、そこから続ける
        press = (pointer, CGVector(dx: pointer.x - tabFrame.minX, dy: tabFrame.maxY - pointer.y), settling != nil)
        stopSettling()
        apply()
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
        loose = CGRect(x: pointer.x - start.grab.dx, y: pointer.y + start.grab.dy - tabFrame.height, width: tabFrame.width, height: tabFrame.height)
        layout()
    }

    func released() {
        guard let end = press else { return }
        press = nil
        guard end.moved else {
            windowPanel.endTyping()
            hover.press()
            apply()
            return pointerMoved()
        }
        remember()
        guard !environment.isMotionReduced() else { return land() }
        settling = (tabFrame, environment.now())
        settleTimer = schedule(after: 1 / 120, repeats: true) { $0.settle() }
    }

    /// つまみを離した場所を覚える
    private func remember() {
        guard let new = EdgePlacement.position(dropping: tabFrame, pointer: environment.pointer(), screens: environment.screens()) else { return }
        position = new
        environment.save(new)
    }

    /// 離したつまみを、端へ進める。着いたら窓を開く
    func settle() {
        guard let settling, let screen else { return }
        let time = environment.now() - settling.began
        guard time < EdgePlacement.settleTime else { return land() }
        loose = EdgePlacement.settling(from: settling.from, to: EdgePlacement.tab(tabFrame.size, at: position, in: screen.visible), after: time, in: screen.visible)
        layout()
    }

    private func land() {
        stopSettling()
        loose = nil
        layout()
        hover.endDrag(at: environment.now())
        apply()
        pointerMoved()
    }

    private func stopSettling() {
        settleTimer?.invalidate()
        (settleTimer, settling) = (nil, nil)
    }

    /// 決めた時刻が来たか
    func tick() {
        guard isShown else { return }
        // 離れた知らせが届いていないことがある
        readPointer()
        hover.tick(buttonDown: press == nil && environment.isButtonDown(), at: environment.now())
        apply()
    }

    // MARK: 状態を画面に反映する

    private func apply() {
        timer?.invalidate()
        timer = nil
        if isShown, let next = hover.nextCheck { timer = schedule(after: max(0.005, next - environment.now()), repeats: false) { $0.tick() } }
        // 離れた知らせは届かないことがある（ゆっくり離れた、載せていた窓が閉じた）。離れるまで、位置を読み続ける
        if !isShown || (!hover.isInside && hover.stage == .closed) {
            watch?.invalidate()
            watch = nil
        } else if watch == nil {
            watch = schedule(after: 0.15, repeats: true) { $0.pointerMoved() }
        }

        let expanded = isShown && (hover.isInside || hover.isDragging || hover.stage == .open)
        if state.isExpanded != expanded {
            state.isExpanded = expanded
            isFolding = !expanded
            layout()
            refreshShadow()
        }
        let touch: State.Touch = !isShown ? .none : press?.moved == false ? .pressed : isOverTab || hover.isDragging ? .over : .none
        if state.touch != touch { state.touch = touch }
        if state.isPinned != hover.isPinned { state.isPinned = hover.isPinned }
        let stage = isShown ? hover.stage : .closed
        if stage == .closed { closeWindow() } else if stage != state.shown || isClosing { openWindow(stage) }
        let canShow = isShown && !hover.isDragging
        if state.canShowWindow != canShow { state.canShowWindow = canShow }
    }

    private var isClosing = false
    /// 濃くなる時間と、薄くなる時間。消えるほうを短くする
    private static let appearing = 0.16, leaving = 0.12

    private func openWindow(_ stage: EdgeHover.Stage) {
        let isNew = state.shown == .closed
        isClosing = false
        windowPanel.isLeaving = false
        if state.shown != stage {
            staleSize = isNew ? nil : windowHosting.fittingSize
            state.shown = stage
            windowTop = nil
        }
        if isNew {
            windowPanel.alphaValue = 0
            startSlide()
        }
        layout()
        windowPanel.orderFrontRegardless()
        fade(windowPanel, to: 1, Self.appearing)
        refreshShadow()
    }

    private func closeWindow() {
        guard state.shown != .closed, !isClosing else { return }
        isClosing = true
        windowPanel.isLeaving = true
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
            fade(windowPanel, to: 0, Self.leaving, then: end)
        }
    }

    private func fade(_ panel: NSPanel, to alpha: CGFloat, _ duration: Double, then end: @escaping @MainActor () -> Void = {}) {
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = duration
            panel.animator().alphaValue = alpha
        }, completionHandler: { MainActor.assumeIsolated { end() } })
    }

    /// つまみの側から 8pt だけ滑らせて出す。大きさは変えない（ウインドウの影が遅れ、字がにじむ）。位置は layout がいつも計算するので、途中で中身の大きさが変わってもずれない
    private func startSlide() {
        slideTimer?.invalidate()
        guard !environment.isMotionReduced() else { return slide = 0 }
        slide = 8
        let began = ContinuousClock.now
        slideTimer = schedule(after: 1 / 120, repeats: true) { dock in
            let left = max(0, 1 - (.now - began) / .seconds(0.22))
            dock.slide = 8 * left * left * left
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

    /// ウインドウの影は、中身の形が変わっても作り直されない。取っ手が伸び縮みする間は続けて作り直し、動き終わった後にも作り直す
    private func refreshShadow() {
        shadowTimer?.invalidate()
        let began = ContinuousClock.now
        shadowTimer = schedule(after: 1 / 30, repeats: true) { dock in
            for panel in dock.panels where panel.isVisible { panel.invalidateShadow() }
            guard .now - began > .seconds(0.35) else { return }
            dock.shadowTimer?.invalidate()
            if dock.isFolding {
                dock.isFolding = false
                dock.layout()
            }
        }
    }

    // MARK: 場所

    private func screensChanged() {
        guard isShown else { return }
        windowTop = nil
        // 動かしている間に画面が変わったら、すぐ端に置く
        if settling != nil { land() } else { layout() }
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
        let side = position?.side ?? .right
        if loose == nil, state.side != side { state.side = side }
        tabFrame = loose ?? EdgePlacement.tab(CGSize(width: EdgeTabMetrics.width, height: EdgeTabMetrics.height + EdgeTabMetrics.grip), at: position, in: screen.visible)
        var tab = tabFrame
        if !state.isExpanded, !isFolding { tab.origin.y += EdgeTabMetrics.grip; tab.size.height -= EdgeTabMetrics.grip }
        move(tabPanel, tab.insetBy(dx: -EdgeTabMetrics.reach, dy: -EdgeTabMetrics.reach))

        guard state.shown != .closed else { return }
        windowHosting.layoutSubtreeIfNeeded()
        let size = windowHosting.fittingSize
        guard size.width > 0, size.height > 0 else { return }
        if let stale = staleSize {
            windowTop = nil
            if size != stale { staleSize = nil }
        }
        var frame = EdgePlacement.window(size, tab: tabFrame, side: side, in: screen.visible, top: windowTop)
        // 小さい中身では、つまみから離れないように端が動くことがある。計算した高さではなく、置いた高さを保つ
        windowTop = frame.maxY
        frame.origin.x += side == .right ? slide : -slide
        let grew = windowPanel.frame.size != frame.size
        move(windowPanel, frame)
        if grew { refreshShadow() }
    }

    /// 高さは割合で覚えるので、場所に端数が出る。字がにじまないように、0.5 pt の刻みにそろえる
    private func move(_ panel: FloatingPanel, _ exact: CGRect) {
        func snap(_ value: CGFloat) -> CGFloat { (value * 2).rounded() / 2 }
        let height = snap(exact.height), frame = CGRect(x: snap(exact.minX), y: snap(exact.maxY) - height, width: snap(exact.width), height: height)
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

    /// 消えていく間。ignoresMouseEvents は、一度変えると、透明な角を下のアプリへ通す元の状態に戻せない
    var isLeaving = false

    override var canBecomeKey: Bool { isTyping && takesKeyboard }

    override func sendEvent(_ event: NSEvent) {
        if isLeaving, [.leftMouseDown, .rightMouseDown, .otherMouseDown].contains(event.type) { return }
        super.sendEvent(event)
    }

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
