import AppKit
import Combine
import SwiftUI

/// 画面の端に付くつまみと、そこから開く窓。中身のことは知らないので、会議のほかにも使える。
/// つまみの中身と窓の中身は setContent で替え、つまみは 1 つだけ出す。
/// 窓の中身は、開いている間と、つまみに載せて開くのを待つ間だけ作る。閉じている間に描き直さない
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
        @Published fileprivate(set) var touch = Touch.none
        /// 出ている窓か、そのつまみに載せているか。つまみを押して閉じるまでは、窓から離れたことにしない
        @Published fileprivate(set) var isPointerInside = false
        /// 窓の上に、ポインタがあるか。閉じていく間は変えない
        @Published fileprivate(set) var isOverWindow = false
        /// つまみに触れているか
        enum Touch { case none, over, pressed }
        /// 自分で窓を閉じた
        let closed = PassthroughSubject<Void, Never>()
        /// 考えている間に縁を回る光。変わるのは、回り始めと終わりだけ
        @Published fileprivate(set) var light = EdgeLight()
        /// 窓が出た回数。中身を順に見せるのに使う
        @Published fileprivate(set) var opening = EdgeOpening()
        /// 今の画面で、窓に使える高さ
        @Published fileprivate(set) var room = CGFloat.infinity

        init() {}
        /// `--snapshot` で、決まった状態を描く
        init(side: EdgeSide, shown: EdgeHover.Stage, isPinned: Bool = false, isExpanded: Bool = false, touch: Touch = .none, light: EdgeLight = EdgeLight(), room: CGFloat = .infinity,
             isOverWindow: Bool = false, isTyping: Bool = false) {
            (self.side, self.shown, self.isPinned, self.isExpanded, self.touch, self.light, self.room) = (side, shown, isPinned, isExpanded, touch, light, room)
            (self.isOverWindow, self.isTyping) = (isOverWindow, isTyping)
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
    /// 離したつまみが、端へ動いている。始めの場所と時刻、手の速さ、端に当たったか
    private var settling: (from: CGRect, began: Double, speed: Double, hasHit: Bool)?
    /// 開いた窓の高さ。下の端がつまみより少し下に来るように置き、答えだけの窓も、それを元に置く。nil なら、真ん中をつまみにそろえる
    var height: @MainActor (EdgeHover.Stage) -> CGFloat? = { _ in nil }
    /// その大きさの答えだけの窓を、開いた窓の下の端より、どれだけ上に置くか
    var lift: @MainActor (CGSize) -> CGFloat = { _ in 0 }
    /// 画面に出す前に、中身を並べるたびに呼ぶ
    var arranged: @MainActor () -> Void = {}
    /// 押したときの、ポインタの位置と、つまみの左上の角までの長さ
    private var press: (pointer: CGPoint, grab: CGVector, moved: Bool)?
    /// つまみと窓の形。中身を描く SwiftUI には poses で渡す
    private(set) var tabMotion = EdgeTabMotion()
    private var windowMotion = EdgeWindowMotion()
    private let poses = EdgePoses(), windowPoses = EdgeWindowPoses()
    /// 窓が落ち着く範囲と、もう落ち着いたか
    private(set) var windowFrame = CGRect.zero
    private(set) var isWindowSettled = true
    /// 前のコマの、つまみの場所。手の速さを測る
    private var lastTab = CGPoint.zero
    /// 止めた後、窓が閉じてからチェックを出すまでの残りの秒数
    private var finishing: Double?
    private var isThinking = false
    /// 形が変わっている間だけ動く時計
    private let clock = EdgeClock()
    /// 1 コマを作るのにかかった秒数を受け取る（`--edge-demo --measure frames`）
    var onFrame: ((Double) -> Void)?
    private var timer: Timer?
    private var watch: Timer?
    private var cancellables: Set<AnyCancellable> = []

    init(_ environment: Environment = Environment()) {
        self.environment = environment
        position = environment.load()
        tabHosting = FirstMouseHostingView(rootView: EdgeTabRoot(state: state, content: content, poses: poses))
        windowHosting = FirstMouseHostingView(rootView: EdgeWindowRoot(state: state, content: content, poses: windowPoses))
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
        // 伸びたり行き過ぎたりする間はウインドウを広げるので、中身の場所は自分で決める
        for (panel, hosting) in [(tabPanel, tabHosting as NSView), (windowPanel, windowHosting)] {
            let place = NSView()
            place.addSubview(hosting)
            panel.contentView = place
        }
        windowPanel.isShowing = { [weak self] in self?.visibleWindow.contains($0) ?? false }
        clock.tick = { [weak self] dt in
            guard let self else { return false }
            let start = CACurrentMediaTime()
            step(dt)
            onFrame?(CACurrentMediaTime() - start)
            return true
        }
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
        if !tabPanel.isVisible { substitute = nil }
        finishing = nil
        tabMotion.appear()
        if isThinking { light { $0.turn() } }
        layout()
        run()
        tabPanel.orderFrontRegardless()
        // 出た所に、もうポインタがあることがある
        pointerMoved()
    }

    /// 開いている窓ごと消す。固定も外し、次に出すときは閉じた所から始める。
    /// isDone なら、窓が閉じた後に、棒がチェックに変わってから消える（消えるのを待たずに、次を出せる）
    func hide(isDone: Bool = false) {
        guard isShown else { return }
        isShown = false
        // つかんでいる途中や、端へ動いている途中なら、その場で消す。次は、動かした先の端に出す
        if press?.moved == true { remember() }
        press = nil
        stopSettling()
        windowPanel.endTyping()
        let wasOpen = state.shown != .closed
        hover = EdgeHover()
        tabMotion.hold(false)
        light { $0.fade() }
        apply()
        if isDone { finishing = wasOpen ? 0.3 : 0 } else { tabMotion.leave() }
        run()
    }

    /// 質問に答えを考えている間、縁に光を回す。arrived は、答えが届いて終わったか
    func think(_ on: Bool, arrived: Bool = false) {
        guard on != isThinking else {
            // 次の質問を考えている間に、前の答えが届いた
            if on, arrived { pulse(10) }
            return
        }
        isThinking = on
        guard isShown else { return }
        if on {
            tabMotion.kick(.nod, -340)
            tabMotion.shut()
            light { $0.turn() }
        } else {
            light { arrived ? $0.land() : $0.fade() }
            if arrived { tabMotion.kick(.pop, 10) }
        }
        run()
    }

    /// つまみを小さく脈打たせる
    private func pulse(_ speed: Double) {
        guard isShown else { return }
        tabMotion.kick(.pop, speed)
        run()
    }

    private func light(_ change: (inout EdgeLight) -> Void) {
        var new = state.light
        change(&new)
        if new != state.light { state.light = new }
    }

    /// 窓を開いたままにするか。つまみを押すのと同じ
    func setPinned(_ on: Bool) { change { $0.pin(on, at: environment.now()) } }
    /// 読んでほしいことがある間、窓を閉じずに出す
    func setHeld(_ on: Bool) { change { $0.hold(on, at: environment.now()) } }
    /// 理由がある間、ポインタが離れても窓を閉じない。なくなったら、今のポインタの場所から決め直す。
    /// メニューを開いている間に窓が消えても、残さない
    func keepOpen(_ reason: EdgeHover.Keep, _ on: Bool) {
        guard hover.keeps.contains(reason) != on else { return }
        hover.keep(reason, on, at: environment.now())
        pointerMoved()
    }
    /// 閉じていれば、窓の一部だけを出す。何を出すかは、窓の中身が State.shown で決める
    func peek(for seconds: Double) { change { $0.peek(for: seconds, at: environment.now()) } }
    func endPeek() { change { $0.endPeek() } }
    /// 窓を閉じる。固定も外す
    func close() {
        guard hover.stage != .closed else { return }
        windowPanel.endTyping()
        state.closed.send()
        change { if $0.isOpen { $0.pin(true, at: 0); $0.press() } else { $0.endPeek() } }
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
        let pointer = environment.pointer(), window = state.shown == .closed || isClosing ? .null : windowFrame
        let inTab = tabReach.contains(pointer)
        var inside = window.contains(pointer) || inTab
        // つまみと窓の間を、ゆっくり通る間も、離れたことにしない
        if !window.isNull {
            let between = tabBody.union(window)
            inside = inside || (between.contains(pointer) && (tabBody.minY...tabBody.maxY).contains(pointer.y))
        }
        let isReading = inside && !window.isNull
        if state.isPointerInside != isReading { state.isPointerInside = isReading }
        if !window.isNull, state.isOverWindow != window.contains(pointer) { state.isOverWindow = !state.isOverWindow }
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
        if settling != nil { (tabMotion.isLoose, lastTab) = (true, tabFrame.origin) }
        stopSettling()
        if press?.moved == true { tabMotion.hold(true) }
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
            tabMotion.hold(true)
            tabMotion.isLoose = true
            lastTab = tabFrame.origin
            apply()
        }
        loose = CGRect(x: pointer.x - start.grab.dx, y: pointer.y + start.grab.dy - tabFrame.height, width: tabFrame.width, height: tabFrame.height)
        layout()
        run()
    }

    func released() {
        guard let end = press else { return }
        press = nil
        guard end.moved else {
            windowPanel.endTyping()
            hover.press()
            // 窓が閉じ始めると次の答えに替わるので、その前に知らせる
            if !hover.isOpen { state.closed.send() }
            apply()
            return pointerMoved()
        }
        remember()
        tabMotion.hold(false)
        guard !environment.isMotionReduced() else { return land() }
        settling = (tabFrame, environment.now(), tabMotion.speed.dx, false)
        run()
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
        let time = environment.now() - settling.began, home = EdgePlacement.tab(tabFrame.size, at: position, in: screen.visible)
        let impact = EdgePlacement.impact(from: settling.from, to: home, speed: settling.speed)
        if !settling.hasHit, time >= impact.time {
            self.settling?.hasHit = true
            tabMotion.isLoose = false
            tabMotion.hit(impact.speed)
        }
        guard time < EdgePlacement.settleTime else { return land() }
        loose = EdgePlacement.settling(from: settling.from, to: home, after: time, speed: settling.speed)
        layout()
    }

    private func land() {
        stopSettling()
        loose = nil
        tabMotion.isLoose = false
        layout()
        run()
        hover.endDrag(at: environment.now())
        apply()
        pointerMoved()
    }

    private func stopSettling() { settling = nil }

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

        // つまみが動き出す前に作る
        let isOpening = isShown && hover.isOpening
        if isOpening { prepare() }
        let expanded = isShown && (hover.isInside || hover.isDragging || hover.stage == .open)
        if state.isExpanded != expanded {
            state.isExpanded = expanded
            tabMotion.expand(expanded)
            // 乗せたことに気付いて、まばたきする
            if expanded, isOverTab { tabMotion.shut(after: 0.1) }
            layout()
            run()
        }
        let touch: State.Touch = !isShown ? .none : press?.moved == false ? .pressed : isOverTab || hover.isDragging ? .over : .none
        if state.touch != touch { state.touch = touch }
        if state.isPinned != hover.isPinned { state.isPinned = hover.isPinned }
        let stage = isShown ? hover.stage : .closed
        if stage == .closed { closeWindow() } else if stage != state.shown || isClosing { openWindow(stage) }
        // 開かずに離れた
        if !isOpening, windowHosting.rootView.isPrepared { windowHosting.rootView.isPrepared = false }
    }

    /// 開くまでの 0.12 秒の始めに、窓の中身を作って並べておく。開くときに作ると、つまみと窓の動きが 2〜3 コマ止まる
    private func prepare() {
        guard state.shown == .closed, !windowHosting.rootView.isPrepared, let screen else { return }
        windowHosting.rootView.isPrepared = true
        windowHosting.setFrameSize(measureWindow(in: screen))
        windowHosting.layoutSubtreeIfNeeded()
    }

    private var isClosing = false

    private func openWindow(_ stage: EdgeHover.Stage) {
        let isNew = state.shown == .closed
        isClosing = false
        windowPanel.isLeaving = false
        if state.shown != stage {
            // 閉じた所からなら全部を、答えだけの窓からなら、足す部品だけを順に見せる
            state.opening = EdgeOpening(count: state.opening.count + (isNew ? 1 : 0), at: Date())
            state.shown = stage
            // 入れ直すと、次の描画を待たずに、新しい中身で並ぶ。待つと、前の中身の大きさで置き、読んでいる答えが 1 コマ跳ねる
            var root = windowHosting.rootView
            root.isPrepared = false
            windowHosting.rootView = root
            arrange()
        }
        if isNew {
            // つまみは窓の反対側へ少し押され、鳥がうなずく
            tabMotion.kick(.push, -260)
            tabMotion.kick(.nod, stage == .peek ? -300 : -190)
        }
        windowMotion.open()
        isWindowSettled = false
        layout()
        run()
        clock.skip()
        windowPanel.orderFrontRegardless()
        // 窓は、つまみの陰から出て、陰へ戻る
        tabPanel.orderFrontRegardless()
    }

    /// 画面に出す前に、中身を並べ終える。会話の行の高さは並べるまで分からず、読む答えの場所は、何度か並べて決まる
    private func arrange() {
        guard let screen else { return }
        let size = measureWindow(in: screen)
        if size.width > 0, size.height > 0 { windowHosting.setFrameSize(size) }
        for _ in 0..<Self.passes {
            windowHosting.needsLayout = true
            windowHosting.layoutSubtreeIfNeeded()
            arranged()
        }
    }
    private static let passes = 6

    private func closeWindow() {
        // 閉じる途中でつかまれたら、続きを待たずに消す
        guard state.shown != .closed, !isClosing || hover.isDragging else { return }
        isClosing = true
        windowPanel.isLeaving = true
        windowPanel.endTyping()
        if state.isPointerInside { state.isPointerInside = false }
        // 動かしている間は、つまみだけにする
        guard !hover.isDragging else { return finishClosing() }
        windowMotion.close()
        isWindowSettled = false
        if tabPanel.isVisible { tabPanel.orderFrontRegardless() }
        run()
    }

    private func finishClosing() {
        isClosing = false
        isWindowSettled = true
        // 残すと、別の場所で開いたときに、前の場所まで届く大きさになる
        windowRoom = nil
        windowMotion.vanish()
        windowPanel.orderOut(nil)
        // 閉じる途中で、また載せた。作り直さずに、次に開くときに使う
        if isShown, hover.isOpening { windowHosting.rootView.isPrepared = true }
        state.shown = .closed
        if state.isOverWindow { state.isOverWindow = false }
        // つまみにしまわれた
        if !hover.isDragging { pulse(22) }
    }

    // MARK: 動き

    /// 形が変わっている途中か
    var isMoving: Bool { clock.isRunning }

    /// 形が変わり始めた。落ち着くまで時計を回す
    private func run() {
        (tabMotion.isReduced, windowMotion.isReduced) = (environment.isMotionReduced(), environment.isMotionReduced())
        show(tabMotion.pose(state.side))
        clock.run(on: screen?.id)
    }

    /// dt 秒進めて、ウインドウと影に写す
    private func step(_ dt: Double) {
        if settling != nil { settle() }
        if let left = finishing {
            finishing = left > dt ? left - dt : nil
            if finishing == nil { tabMotion.finish() }
        }
        // 端から離れている間だけ、手の速さを測る。画面の座標は上が大きい
        tabMotion.track(loose == nil ? .zero : CGVector(dx: tabFrame.minX - lastTab.x, dy: lastTab.y - tabFrame.minY), dt)
        lastTab = tabFrame.origin
        tabMotion.advance(dt)
        if tabMotion.isGone, !isShown, tabPanel.isVisible {
            tabPanel.orderOut(nil)
            loose = nil
            light { $0 = EdgeLight() }
        }
        if state.shown != .closed {
            windowMotion.advance(dt)
            if windowMotion.isGone { finishClosing() } else if windowMotion.rest() { isWindowSettled = true }
        }
        let isTabResting = tabMotion.rest()
        layout()
        if isTabResting, isWindowSettled, settling == nil, finishing == nil {
            clock.stop()
            // 最後の形が画面に出た後の影にする
            DispatchQueue.main.async { [weak self] in self?.panels.forEach { if $0.isVisible { $0.invalidateShadow() } } }
        }
    }

    /// つまみの形を渡す
    private func show(_ pose: EdgeTabPose) {
        if poses.side != state.side { poses.side = state.side }
        if poses.tab != pose { poses.tab = pose }
    }

    /// 今見えている窓の範囲（画面の座標）
    private var visibleWindow: CGRect {
        state.shown == .closed ? .null : isWindowSettled ? windowFrame : windowMotion.shape(windowFrame, anchor: anchor, side: position?.side ?? .right)
    }
    /// 取っ手をしまったつまみの、真ん中の高さ
    private var anchor: Double { tabFrame.maxY - EdgeTabMetrics.height / 2 }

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

    // MARK: 場所

    private func screensChanged() {
        guard isShown else { return }
        windowRoom = nil
        // 動かしている間に画面が変わったら、すぐ端に置く
        if settling != nil { land() } else { layout() }
        lastTab = tabFrame.origin
        // 窓は、新しい場所へ滑らせずに置き直す
        if state.shown != .closed { windowMotion.aim(windowFrame, at: true) }
        run()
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
        placeTab()

        guard state.shown != .closed else { return }
        let size = measureWindow(in: screen)
        guard size.width > 0, size.height > 0 else { return }
        let goal = Self.snap(EdgePlacement.window(size, tab: tabFrame, side: side, in: screen.visible, full: height(state.shown), lift: state.shown == .peek ? lift(size) : nil))
        if goal != windowFrame || windowMotion.isUnplaced {
            windowFrame = goal
            windowMotion.aim(goal)
            if isWindowSettled {
                isWindowSettled = false
                run()
            }
        }
        placeWindow(side)
    }

    /// 開いたときの、窓の範囲。開く前にも分かる
    var openFrame: CGRect? {
        guard let screen, let full = height(.open) else { return nil }
        let size = CGSize(width: EdgeWindowMetrics.width, height: min(full, screen.visible.height - EdgePlacement.windowMargin * 2))
        return Self.snap(EdgePlacement.window(size, tab: tabFrame, side: position?.side ?? .right, in: screen.visible, full: full))
    }

    /// 窓の中身を今の状態で並べて、大きさを測る
    private func measureWindow(in screen: EdgeScreen) -> CGSize {
        let room = screen.visible.height - EdgePlacement.windowMargin * 2
        if state.room != room { state.room = room }
        windowHosting.layoutSubtreeIfNeeded()
        return windowHosting.fittingSize
    }

    private func placeTab() {
        let pose = tabMotion.pose(state.side), box = Self.snap(tabFrame), reach = EdgeTabMetrics.reach
        var frame = box
        if !state.isExpanded, pose.body.height <= EdgeTabMetrics.height { frame.origin.y += EdgeTabMetrics.grip; frame.size.height -= EdgeTabMetrics.grip }
        frame = frame.insetBy(dx: -reach, dy: -reach)
        if loose != nil {
            // 伸びる分。つかんでいる間なので、下のアプリのクリックは取らない
            frame = box.insetBy(dx: -16, dy: -16)
        } else {
            // 行き過ぎた分だけ広げる。画面の端の側は広げず、そこから出入りして見えるようにする
            let seen = pose.bounds.insetBy(dx: -1, dy: -1), shape = CGRect(x: box.minX + seen.minX, y: box.maxY - seen.maxY, width: seen.width, height: seen.height)
            let low = state.side == .left ? frame.minX : min(frame.minX, shape.minX.rounded(.down)), high = state.side == .right ? frame.maxX : max(frame.maxX, shape.maxX.rounded(.up))
            let bottom = min(frame.minY, frame.minY - (frame.minY - shape.minY).rounded(.up)), top = max(frame.maxY, frame.maxY + (shape.maxY - frame.maxY).rounded(.up))
            frame = CGRect(x: low, y: bottom, width: high - low, height: top - bottom)
        }
        let isChanged = poses.tab != pose || tabPanel.frame.size != frame.size
        show(pose)
        put(tabPanel, tabHosting, at: box.insetBy(dx: -reach, dy: -reach), in: frame, redraws: isChanged)
    }

    private func placeWindow(_ side: EdgeSide) {
        var frame = windowFrame
        if !isWindowSettled {
            let room = windowMotion.room(windowFrame, anchor: anchor, side: side)
            // 動いている間に何度も変えないように、広げるだけにする
            frame = windowRoom.map { $0.contains(room) ? $0 : $0.union(room).integral } ?? room.integral
        }
        windowRoom = isWindowSettled ? nil : frame
        let pose = isWindowSettled ? .rest : windowMotion.pose(windowFrame, anchor: anchor, side: side), isChanged = windowPoses.pose != pose || windowPanel.frame.size != frame.size
        if isChanged { windowPoses.pose = pose }
        put(windowPanel, windowHosting, at: windowFrame, in: frame, redraws: isChanged)
    }

    /// 動いている間の、窓のウインドウの範囲
    private var windowRoom: CGRect?

    /// ウインドウを frame に、中身を place に置く（どちらも画面の座標）。
    /// ウインドウの影は、中身の形が変わっても作り直されない。中身を描き終えてから作り直すと、影が 1 コマ遅れない
    private func put(_ panel: FloatingPanel, _ hosting: NSView, at place: CGRect, in frame: CGRect, redraws: Bool) {
        let inside = CGRect(origin: CGPoint(x: place.minX - frame.minX, y: place.minY - frame.minY), size: place.size)
        if panel.frame != frame { panel.place(frame) }
        if hosting.frame != inside { hosting.frame = inside }
        guard redraws, panel.isVisible else { return }
        hosting.layoutSubtreeIfNeeded()
        CATransaction.flush()
        panel.invalidateShadow()
    }

    /// 高さは割合で覚えるので、場所に端数が出る。字がにじまないように、0.5 pt の刻みにそろえる
    private static func snap(_ exact: CGRect) -> CGRect {
        func snap(_ value: CGFloat) -> CGFloat { (value * 2).rounded() / 2 }
        let height = snap(exact.height)
        return CGRect(x: snap(exact.minX), y: snap(exact.maxY) - height, width: snap(exact.width), height: height)
    }
}

/// 形が変わっている間だけ動く時計。画面の書き換えに合わせて呼ぶ。
/// 画面が外れたり消えたりして呼ばれなくなっても、動きが途中で止まらないように、タイマーが代わりに進める
@MainActor
final class EdgeClock: NSObject {
    /// 進める秒数を渡す。false を返したら止める
    var tick: (Double) -> Bool = { _ in false }
    private var timer: Timer?
    private var link: CADisplayLink?
    private var last = 0.0
    var isRunning: Bool { timer != nil }

    func run(on screen: String?) {
        guard timer == nil else { return }
        last = CACurrentMediaTime()
        link = NSScreen.screens.first { EdgeScreen.id($0) == screen }?.displayLink(target: self, selector: #selector(drawn))
        link?.add(to: .main, forMode: .common)
        let timer = Timer(timeInterval: 1 / 120, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self else { return timer.invalidate() }
                if self.link == nil || CACurrentMediaTime() - self.last > 0.034 { self.fire() }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    /// ここまでにたった時間を、動きに数えない。中身を作るのに時間がかかっても、出だしを飛ばさずに始める
    func skip() { last = CACurrentMediaTime() }

    func stop() {
        timer?.invalidate()
        link?.invalidate()
        (timer, link) = (nil, nil)
    }

    @objc private func drawn() { fire() }

    private func fire() {
        let now = CACurrentMediaTime(), dt = now - last
        guard dt > 0.001 else { return }
        last = now
        if !tick(dt) { stop() }
    }
}

// MARK: - 窓

/// つまみから開く窓。ふだんはキー入力を受けず、文字を打つ欄を押したときだけ受ける。
/// 前面のアプリは変えない（nonactivatingPanel）ので、終えたらキー入力は元のアプリへ戻る
final class EdgeWindowPanel: FloatingPanel {
    private(set) var isTyping = false
    var takesKeyboard = true
    var onTyping: @MainActor (Bool) -> Void = { _ in }

    /// 消えていく間。ignoresMouseEvents は、一度変えると、透明な角を下のアプリへ通す元の状態に戻せない
    var isLeaving = false

    override var canBecomeKey: Bool { isTyping && takesKeyboard }

    /// 画面のその点に、窓が見えているか。枠が広がる途中では、まだ見えていないボタンを押せなくする
    var isShowing: @MainActor (NSPoint) -> Bool = { _ in true }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .leftMouseDown, !isShowing(convertPoint(toScreen: event.locationInWindow)) { return }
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
