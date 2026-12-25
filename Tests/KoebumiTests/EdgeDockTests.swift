import AppKit
import SwiftUI
import Testing
@testable import Koebumi

/// 画面の外に、つまみを出すための作り物の画面とポインタ。使っている人の画面には何も出さず、キー入力も取らない
@MainActor
final class EdgeBench {
    nonisolated static let main = EdgeScreen(id: "main", frame: CGRect(x: -30000, y: -30000, width: 1440, height: 900), visible: CGRect(x: -30000, y: -29930, width: 1440, height: 800))
    nonisolated static let second = EdgeScreen(id: "second", frame: CGRect(x: -28560, y: -30000, width: 1920, height: 1080), visible: CGRect(x: -28560, y: -30000, width: 1920, height: 1050))
    var screens = [main]
    var pointer = CGPoint(x: -29280, y: -29500)
    var isButtonDown = false
    var now = 0.0
    var saved: EdgePosition?

    func environment() -> EdgeDock.Environment {
        var e = EdgeDock.Environment()
        e.screens = { self.screens }
        e.activeScreen = { "main" }
        e.pointer = { self.pointer }
        e.isButtonDown = { self.isButtonDown }
        e.now = { self.now }
        e.takesKeyboard = false
        e.load = { self.saved }
        e.save = { self.saved = $0 }
        return e
    }

    func dock() -> EdgeDock {
        let dock = EdgeDock(environment())
        dock.setContent(tab: Color.clear.frame(width: 20, height: 25), window: Color.clear.frame(height: 300))
        return dock
    }

    /// ポインタを動かして、s 秒たったことにする
    func point(_ dock: EdgeDock, at point: CGPoint, for s: Double = 0) {
        pointer = point
        dock.pointerMoved()
        now += s
        dock.tick()
    }

    func drag(_ dock: EdgeDock, to points: CGPoint...) {
        dock.pressed()
        for point in points {
            pointer = point
            dock.dragged()
        }
        dock.released()
    }

    static func wait(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<300 where !condition() { try? await Task.sleep(for: .milliseconds(10)) }
        return condition()
    }
}

extension EdgeDock {
    func removeFromScreen() { for panel in panels { panel.orderOut(nil) } }
}

@Suite struct EdgePlacementTests {
    private let visible = CGRect(x: -1440, y: 100, width: 1440, height: 800), tab = CGSize(width: 46, height: 66)

    @Test func theTabStartsBelowNotificationsOnTheRight() {
        let frame = EdgePlacement.tab(tab, at: nil, in: visible)
        #expect(frame.maxX == visible.maxX && frame.maxY == visible.maxY - 130)
    }

    /// 高さは割合で覚えるので、解像度や Dock が変わっても、画面の中に収まる
    @Test(arguments: [0, 0.3, 1, -4, 9]) func theTabStaysOnScreen(_ height: Double) {
        for area in [visible, CGRect(x: 0, y: 0, width: 800, height: 500), CGRect(x: 70, y: 0, width: 3000, height: 1600)] {
            for side in [EdgeSide.left, .right] {
                let frame = EdgePlacement.tab(tab, at: EdgePosition(side: side, height: height, screen: ""), in: area)
                #expect(area.contains(frame))
                #expect(side == .left ? frame.minX == area.minX : frame.maxX == area.maxX)
            }
        }
    }

    @Test func draggingFollowsThePointerAndSwitchesSidesAtTheMiddle() throws {
        let screens = [EdgeBench.main, EdgeBench.second], main = EdgeBench.main
        func place(_ x: CGFloat, _ y: CGFloat) throws -> (EdgePosition, CGRect) {
            let position = try #require(EdgePlacement.position(pointer: CGPoint(x: x, y: y), grab: 30, size: tab, screens: screens))
            return (position, EdgePlacement.tab(tab, at: position, in: screens.first { $0.id == position.screen }!.visible))
        }
        let (right, frame) = try place(main.frame.midX + 1, -29600)
        #expect(right.side == .right && abs(frame.maxY - (-29600 + 30)) < 0.001, "つかんだ所が、ポインタの下に残る")
        #expect(try place(main.frame.midX - 1, -29600).0.side == .left)
        #expect(try place(EdgeBench.second.frame.minX + 5, -29600).0 == EdgePosition(side: .left, height: right.height, screen: "second").with(height: place(EdgeBench.second.frame.minX + 5, -29600).0.height))
        #expect(EdgeBench.main.visible.contains(try place(main.frame.midX + 1, -30000).1), "Dock の上に落としても、画面の中に収まる")
    }

    /// 上下の端では、窓だけをずらす。しっぽは、つまみを指したまま
    @Test func theWindowStaysOnScreenAndPointsAtTheTab() {
        for side in [EdgeSide.left, .right] {
            for height in stride(from: 0.0, through: 1, by: 0.05) {
                for size in [CGSize(width: 330, height: 60), CGSize(width: 330, height: 290), CGSize(width: 330, height: 560)] {
                    let tab = EdgePlacement.tab(tab, at: EdgePosition(side: side, height: height, screen: ""), in: visible)
                    let (frame, tail) = EdgePlacement.window(size, tab: tab, side: side, in: visible)
                    #expect(visible.contains(frame), "\(side) \(height) \(size)")
                    #expect(!frame.intersects(tab))
                    let tip = frame.maxY - tail
                    #expect(tab.minY < tip && tip < tab.maxY)
                    #expect(tail >= 23.9 && tail <= size.height - 23.9, "しっぽが角の丸みに掛からない")
                    #expect(side == .right ? tab.minX - frame.maxX == 14 : frame.minX - tab.maxX == 14)
                }
            }
        }
    }

    /// 答えが伸びても、読んでいる所の上の端は動かない。下に入らなくなった分だけ上がる
    @Test func theTopStaysWhileTheWindowGrows() {
        let tab = EdgePlacement.tab(tab, at: EdgePosition(side: .right, height: 0.4, screen: ""), in: visible)
        let first = EdgePlacement.window(CGSize(width: 330, height: 280), tab: tab, side: .right, in: visible).frame
        let grown = EdgePlacement.window(CGSize(width: 330, height: 360), tab: tab, side: .right, in: visible, top: first.maxY).frame
        #expect(grown.maxY == first.maxY && grown.height == 360)
        let tall = EdgePlacement.window(CGSize(width: 330, height: 700), tab: tab, side: .right, in: visible, top: first.maxY).frame
        #expect(visible.contains(tall))
    }

    @Test func theWindowAvoidsTheVoiceBarOnNarrowScreens() {
        let narrow = CGRect(x: 0, y: 0, width: 1100, height: 700), bar = CGRect(x: 290, y: 0, width: 520, height: 170)
        let tab = EdgePlacement.tab(tab, at: EdgePosition(side: .right, height: 0.75, screen: ""), in: narrow)
        #expect(!EdgePlacement.window(CGSize(width: 330, height: 290), tab: tab, side: .right, in: narrow).frame.intersects(bar))
    }
}

private extension EdgePosition {
    func with(height: Double) -> EdgePosition { EdgePosition(side: side, height: height, screen: screen) }
}

@Suite struct EdgeHoverTests {
    private func opened() -> EdgeHover {
        var hover = EdgeHover()
        hover.pointer(inside: true, buttonDown: false, at: 0)
        hover.tick(buttonDown: false, at: 0.12)
        return hover
    }

    @Test func opensAfterAShortStay() {
        var hover = EdgeHover()
        hover.pointer(inside: true, buttonDown: false, at: 10)
        hover.pointer(inside: true, buttonDown: false, at: 10.1)
        #expect(hover.nextCheck == 10.12, "動かし続けても、待ち始めた時刻は変わらない")
        hover.tick(buttonDown: false, at: 10.11)
        #expect(hover.stage == .closed)
        hover.tick(buttonDown: false, at: 10.12)
        #expect(hover.stage == .open)
        // 通り過ぎただけでは開かない
        hover = EdgeHover()
        hover.pointer(inside: true, buttonDown: false, at: 0)
        hover.pointer(inside: false, buttonDown: false, at: 0.1)
        hover.tick(buttonDown: false, at: 5)
        #expect(hover.stage == .closed && hover.nextCheck == nil)
    }

    @Test func closesAfterLeavingButNotWhileCrossingTheGap() {
        var hover = opened()
        hover.pointer(inside: false, buttonDown: false, at: 1)
        hover.pointer(inside: false, buttonDown: false, at: 1.3)
        hover.tick(buttonDown: false, at: 1.44)
        #expect(hover.stage == .open)
        hover.pointer(inside: true, buttonDown: false, at: 1.44)
        hover.tick(buttonDown: false, at: 3)
        #expect(hover.stage == .open)
        hover.pointer(inside: false, buttonDown: false, at: 4)
        hover.tick(buttonDown: false, at: 4.45)
        #expect(hover.stage == .closed)
    }

    /// ほかのアプリでドラッグしている間に通っても開かない。乗せた後に押し始めたときも同じ
    @Test func aDragFromAnotherAppDoesNotOpenIt() {
        var hover = EdgeHover()
        hover.pointer(inside: true, buttonDown: true, at: 0)
        #expect(hover.nextCheck == nil)
        hover.pointer(inside: true, buttonDown: false, at: 1)
        hover.tick(buttonDown: true, at: 1.2)
        #expect(hover.stage == .closed)
        hover.pointer(inside: true, buttonDown: false, at: 2)
        hover.tick(buttonDown: false, at: 2.2)
        #expect(hover.stage == .open)
    }

    @Test func pressingPinsAndPressingAgainCloses() {
        var hover = opened()
        hover.press()
        hover.pointer(inside: false, buttonDown: false, at: 1)
        hover.tick(buttonDown: false, at: 60)
        #expect(hover.stage == .open && hover.isPinned)
        hover.pointer(inside: true, buttonDown: false, at: 61)
        hover.press()
        // 閉じた直後は、つまみの上でポインタが動いても開かない
        hover.pointer(inside: true, buttonDown: false, at: 61.1)
        hover.tick(buttonDown: false, at: 62)
        #expect(hover.stage == .closed && !hover.isPinned)
        hover.pointer(inside: false, buttonDown: false, at: 63)
        hover.pointer(inside: true, buttonDown: false, at: 64)
        hover.tick(buttonDown: false, at: 64.2)
        #expect(hover.stage == .open)
        // 固定のボタンで外したときは、離れるまで開いている
        hover.pin(true, at: 65)
        hover.pin(false, at: 66)
        #expect(hover.stage == .open && hover.nextCheck == nil)
    }

    @Test func staysOpenWhileTypingOrHeld() {
        var hover = opened()
        hover.type(true, at: 1)
        hover.pointer(inside: false, buttonDown: false, at: 1)
        hover.tick(buttonDown: false, at: 30)
        #expect(hover.stage == .open)
        hover.type(false, at: 31)
        hover.tick(buttonDown: false, at: 31.44)
        #expect(hover.stage == .open)
        hover.tick(buttonDown: false, at: 31.45)
        #expect(hover.stage == .closed)
        hover.hold(true, at: 40)
        hover.tick(buttonDown: false, at: 100)
        #expect(hover.stage == .open)
        hover.press()
        #expect(hover.stage == .closed, "読んだら、押して閉じられる")
    }

    @Test func draggingHidesTheWindowAndDroppingOpensIt() {
        var hover = opened()
        hover.beginDrag()
        hover.pointer(inside: false, buttonDown: false, at: 1)
        hover.peek(true)
        #expect(hover.stage == .closed && hover.nextCheck == nil)
        hover.endDrag()
        #expect(hover.stage == .open)
        hover.pointer(inside: false, buttonDown: false, at: 2)
        #expect(hover.nextCheck == 2.45)
    }

    @Test func anAnswerPeeksOnlyWhileClosed() {
        var hover = EdgeHover()
        hover.peek(true)
        #expect(hover.stage == .peek)
        hover.pointer(inside: true, buttonDown: false, at: 0)
        hover.tick(buttonDown: false, at: 0.12)
        #expect(hover.stage == .open)
        hover.peek(true)
        hover.peek(false)
        #expect(hover.stage == .open)
        hover.pointer(inside: false, buttonDown: false, at: 1)
        hover.tick(buttonDown: false, at: 2)
        #expect(hover.stage == .closed, "開いて読んだ答えを、閉じた後にもう一度出さない")
    }
}

@MainActor
@Suite(.serialized) struct EdgeDockTests {
    @Test func opensOverTheTabAndClosesAway() async {
        let bench = EdgeBench(), dock = bench.dock()
        defer { dock.removeFromScreen() }
        dock.show()
        #expect(dock.tabPanel.isVisible && !dock.windowPanel.isVisible)
        #expect(dock.panels.allSatisfy { !$0.canBecomeKey && $0.sharingType == .none && $0.collectionBehavior.contains(.fullScreenAuxiliary) })
        let tab = CGPoint(x: dock.tabFrame.midX, y: dock.tabFrame.maxY - 10)
        bench.point(dock, at: tab, for: 0.13)
        #expect(dock.state.shown == .open && dock.windowPanel.isVisible)
        // 滑って出てくる動きが終わるまで待つ
        #expect(await EdgeBench.wait { dock.windowPanel.frame.maxX < dock.tabFrame.minX })
        try? await Task.sleep(for: .milliseconds(300))
        let window = dock.windowPanel.frame
        #expect(window.width == 339)
        // 窓の中と、つまみとの間では閉じない
        bench.point(dock, at: CGPoint(x: window.minX + 5, y: window.minY + 5), for: 2)
        #expect(dock.state.isPointerInWindow)
        bench.point(dock, at: CGPoint(x: dock.tabFrame.minX - 2, y: dock.tabFrame.maxY - 5), for: 2)
        #expect(dock.hover.stage == .open)
        // しっぽの高さから外れたすき間は、離れたとみなす
        bench.point(dock, at: CGPoint(x: dock.tabFrame.minX - 2, y: window.minY + 5), for: 0.4)
        #expect(dock.hover.stage == .open)
        bench.now += 0.06
        dock.tick()
        #expect(dock.hover.stage == .closed)
        #expect(await EdgeBench.wait { !dock.windowPanel.isVisible && dock.state.shown == .closed })
    }

    @Test func aClickPinsAndADragMovesAndIsRemembered() async throws {
        let bench = EdgeBench(), dock = bench.dock()
        defer { dock.removeFromScreen() }
        dock.show()
        let start = CGPoint(x: dock.tabFrame.midX, y: dock.tabFrame.maxY - 12), before = dock.tabFrame
        bench.pointer = start
        bench.drag(dock, to: CGPoint(x: start.x - 2, y: start.y + 2))
        #expect(dock.hover.isPinned && dock.tabFrame == before && bench.saved == nil, "3 pt までの手のぶれは、押したことにする")
        dock.setPinned(false)

        dock.pressed()
        bench.pointer = CGPoint(x: EdgeBench.main.frame.midX - 50, y: start.y - 200)
        dock.dragged()
        #expect(dock.hover.stage == .closed && dock.state.side == .left)
        #expect(dock.tabFrame.minX == EdgeBench.main.visible.minX && abs(dock.tabFrame.maxY - (before.maxY - 202)) < 0.001)
        #expect(bench.saved == nil, "離すまで覚えない")
        dock.released()
        #expect(dock.hover.stage == .open && bench.saved?.side == .left)
        #expect(await EdgeBench.wait { dock.windowPanel.frame.minX > dock.tabFrame.maxX })

        // 次の会議と、アプリを開き直した後も同じ所に出す
        let place = dock.tabFrame
        dock.hide()
        dock.show()
        #expect(dock.tabFrame == place && dock.state.side == .left && dock.hover.stage == .closed)
        let next = bench.dock()
        defer { next.removeFromScreen() }
        next.show()
        #expect(next.tabFrame == place)
    }

    /// 外した画面の場所は消さない。つなぎ直したら戻る
    @Test func aMissingScreenIsReplacedButNotForgotten() {
        let bench = EdgeBench(), dock = bench.dock()
        defer { dock.removeFromScreen() }
        let saved = EdgePosition(side: .left, height: 0.5, screen: "second")
        bench.saved = saved
        bench.screens = [EdgeBench.main, EdgeBench.second]
        let second = bench.dock()
        defer { second.removeFromScreen() }
        second.show()
        #expect(EdgeBench.second.visible.contains(second.tabFrame))
        bench.screens = [EdgeBench.main]
        NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        #expect(EdgeBench.main.visible.contains(second.tabFrame) && bench.saved == saved)
        bench.screens = [EdgeBench.main, EdgeBench.second]
        NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        #expect(EdgeBench.second.visible.contains(second.tabFrame))
    }

    @Test func thePositionSurvivesARestart() throws {
        let name = "koebumi-edge-\(UUID().uuidString)", defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        #expect(EdgeDock.Environment.remembering("p", in: defaults).load() == nil)
        let position = EdgePosition(side: .left, height: 0.25, screen: "x")
        EdgeDock.Environment.remembering("p", in: defaults).save(position)
        #expect(EdgeDock.Environment.remembering("p", in: defaults).load() == position)
    }

    /// 丸い角の外、しまっている取っ手、窓の角では、下のアプリがクリックを受ける。
    /// どの窓が受けるかを決めるウインドウサーバーは、画面の外を調べられない。壁紙より下の、誰にも見えずクリックも届かない層に置いて聞く
    @Test func clicksPassThroughTheTransparentParts() async throws {
        guard let real = NSScreen.main?.visibleFrame else { return }
        let bench = EdgeBench(), dock = bench.dock()
        defer { dock.removeFromScreen() }
        dock.show()
        dock.setPinned(true)
        #expect(await EdgeBench.wait { dock.windowPanel.alphaValue == 1 && dock.tabPanel.alphaValue == 1 })
        try await Task.sleep(for: .milliseconds(400))
        let bottom = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.minimumWindow)) + 1)
        let shift = CGPoint(x: real.midX - dock.tabFrame.minX, y: real.midY - dock.tabFrame.midY)
        for panel in dock.panels {
            panel.level = bottom
            panel.setFrameOrigin(NSPoint(x: panel.frame.minX + shift.x, y: panel.frame.minY + shift.y))
        }
        let lid = NSPanel(contentRect: real, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        lid.isReleasedWhenClosed = false
        lid.level = NSWindow.Level(rawValue: bottom.rawValue + 1)
        lid.ignoresMouseEvents = true
        lid.orderFrontRegardless()
        defer { lid.orderOut(nil) }
        try await Task.sleep(for: .milliseconds(200))
        func hit(_ x: CGFloat, _ y: CGFloat) -> Int { NSWindow.windowNumber(at: CGPoint(x: x, y: y), belowWindowWithWindowNumber: lid.windowNumber) }
        let tab = dock.tabFrame.offsetBy(dx: shift.x, dy: shift.y), window = dock.windowPanel.frame
        #expect(hit(tab.midX, tab.midY) == dock.tabPanel.windowNumber)
        #expect(hit(window.midX, window.midY) == dock.windowPanel.windowNumber)
        let mine = dock.panels.map(\.windowNumber)
        #expect(!mine.contains(hit(tab.minX + 2, tab.maxY + 6)), "外側の丸みの外")
        #expect(!mine.contains(hit(tab.minX + 1, tab.maxY - 1)), "つまみの角")
        #expect(!mine.contains(hit(window.minX + 1, window.maxY - 1)), "窓の角")
        #expect(!mine.contains(hit(window.maxX - 3, window.minY + 5)), "しっぽの横")
        dock.close()
        #expect(await EdgeBench.wait { !dock.windowPanel.isVisible })
        dock.tabPanel.setFrameOrigin(NSPoint(x: tab.minX, y: tab.minY - EdgeTabMetrics.flare))
        try await Task.sleep(for: .milliseconds(400))
        #expect(hit(tab.midX, tab.midY + 10) == dock.tabPanel.windowNumber)
        #expect(!mine.contains(hit(tab.midX, tab.minY + 5)), "しまっている取っ手")
    }
}

// MARK: - 会議の窓

@MainActor
@Suite(.serialized) struct MeetingWindowTests {
    init() { TestHome.use() }

    private final class Log { var stops = 0; var opens = 0; var asked: [String] = []; var isFront = false }

    private func make(_ bench: EdgeBench, _ log: Log, controller: MeetingController? = nil, utterances: Int = 3) -> (MeetingIndicatorController, MeetingController) {
        let meeting = Meeting(start: Date().addingTimeInterval(-60), kind: .online, stage: .recording)
        let store = MeetingStore(preview: [(meeting, MeetingContent(utterances: EdgeDemo.utterances(utterances)))])
        let controller = controller ?? MeetingController(preview: .recording, meetingID: meeting.id, startedAt: meeting.start)
        let indicator = MeetingIndicatorController(controller: controller, settings: SettingsStore(preview: AppSettings()), navigation: Navigation(), store: { store },
                                                   dock: EdgeDock(bench.environment()), isPageInFront: { log.isFront }, stop: { log.stops += 1 }, open: { log.opens += 1 })
        indicator.update()
        return (indicator, controller)
    }

    private func all(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(all) }
    private func views(_ dock: EdgeDock) -> [NSView] { all(dock.windowPanel.contentView!) }

    private func click(_ window: NSWindow, _ x: CGFloat, top: CGFloat) async throws {
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            window.sendEvent(try #require(NSEvent.mouseEvent(with: type, location: NSPoint(x: x, y: window.frame.height - top), modifierFlags: [],
                                                             timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                                                             eventNumber: 0, clickCount: 1, pressure: 1)))
        }
        try await Task.sleep(for: .milliseconds(60))
        window.contentView?.layoutSubtreeIfNeeded()
    }

    private func open(_ indicator: MeetingIndicatorController) async throws {
        indicator.dock.setPinned(true)
        #expect(await EdgeBench.wait { indicator.dock.windowPanel.alphaValue == 1 })
        try await Task.sleep(for: .milliseconds(400))
    }

    /// 続けて 2 回押しても止まらない。日本語でも英語でも、左右のどちらの端でも
    @Test(arguments: [(UILanguage.ja, EdgeSide.right), (.en, .right), (.ja, .left), (.en, .left)])
    func pressingStopTwiceInTheSamePlaceNeverStops(_ language: UILanguage, _ side: EdgeSide) async throws {
        let old = L10n.current
        L10n.current = language
        defer { L10n.current = old }
        let bench = EdgeBench(), log = Log()
        bench.saved = EdgePosition(side: side, height: 0.4, screen: "main")
        let (indicator, _) = make(bench, log)
        defer { indicator.dock.removeFromScreen() }
        try await open(indicator)
        let window = indicator.dock.windowPanel, model = indicator.dock
        // 「記録を止める」がある、つまみから遠い側の 130pt
        for offset in stride(from: 12.0, through: 130, by: 14) {
            let x = side == .right ? offset : window.frame.width - offset
            try await click(window, x, top: 22)
            try await click(window, x, top: 22)
            #expect(log.stops == 0, "\(offset)")
            model.state.escaped.send()
            try await Task.sleep(for: .milliseconds(30))
        }
        #expect(log.opens == 0)
        // 確かめた後の「止める」で止まる
        try await click(window, side == .right ? 40 : window.frame.width - 40, top: 22)
        for offset in stride(from: 14.0, through: 60, by: 8) where log.stops == 0 {
            try await click(window, side == .right ? window.frame.width - 9 - offset : 9 + offset, top: 22)
        }
        #expect(log.stops == 1)
    }

    /// 確かめている間にポインタが離れるか Esc を押すと、元に戻る
    @Test func leavingOrEscapeCancelsTheQuestion() async throws {
        let bench = EdgeBench(), log = Log(), (indicator, _) = make(bench, log)
        let dock = indicator.dock, window = dock.windowPanel
        defer { dock.removeFromScreen() }
        try await open(indicator)
        /// 「止める」のある所を押しても止まらなければ、元に戻っている（元の所には「議事録の画面を開く」がある）
        func isBack() async throws -> Bool {
            let (stops, opens) = (log.stops, log.opens)
            try await click(window, window.frame.width - 9 - 22, top: 22)
            return log.stops == stops && log.opens == opens + 1
        }
        let inside = CGPoint(x: window.frame.midX, y: window.frame.midY)
        bench.point(dock, at: inside)
        try await click(window, 40, top: 22)
        bench.point(dock, at: CGPoint(x: inside.x - 500, y: inside.y))
        try await Task.sleep(for: .milliseconds(60))
        #expect(try await isBack())
        try await open(indicator)
        bench.point(dock, at: CGPoint(x: window.frame.midX, y: window.frame.midY))
        try await click(window, 40, top: 22)
        window.cancelOperation(nil)
        try await Task.sleep(for: .milliseconds(60))
        #expect(try await isBack())
        #expect(log.stops == 0)
    }

    /// 閉じている間は、書き起こしの画面を作らない
    @Test func theTranscriptExistsOnlyWhileOpen() async throws {
        let bench = EdgeBench(), (indicator, _) = make(bench, Log())
        let dock = indicator.dock
        defer { dock.removeFromScreen() }
        try await Task.sleep(for: .milliseconds(100))
        #expect(!views(dock).contains { $0 is NSScrollView })
        try await open(indicator)
        #expect(views(dock).contains { $0 is NSScrollView })
        dock.setPinned(false)
        bench.point(dock, at: .zero, for: 1)
        #expect(await EdgeBench.wait { !dock.windowPanel.isVisible })
        try await Task.sleep(for: .milliseconds(100))
        dock.windowPanel.contentView?.layoutSubtreeIfNeeded()
        #expect(!views(dock).contains { $0 is NSScrollView })
    }

    /// 答えと質問の欄は、渡されたときだけ出す。答えは、閉じていれば答えだけで開く
    @Test func answersAppearOnlyWhenGiven() async throws {
        let bench = EdgeBench(), (indicator, _) = make(bench, Log())
        let dock = indicator.dock, answers = indicator.answers
        defer { dock.removeFromScreen() }
        try await open(indicator)
        let plain = dock.windowPanel.frame.height
        #expect(!views(dock).contains { $0 is NSTextField })
        answers.show(Text("500 部の予定です。"))
        #expect(await EdgeBench.wait { dock.windowPanel.frame.height > plain + 20 })
        #expect(dock.state.shown == .open)
        dock.close()
        #expect(await EdgeBench.wait { !dock.windowPanel.isVisible })
        answers.show(Text("電源は 4 つです。"))
        #expect(dock.state.shown == .peek)
        #expect(await EdgeBench.wait { dock.windowPanel.frame.height < 80 })
        bench.pointer = CGPoint(x: dock.windowPanel.frame.midX, y: dock.windowPanel.frame.midY)
        dock.pointerMoved()
        #expect(answers.isPointerInside)
        bench.pointer = .zero
        dock.pointerMoved()
        #expect(!answers.isPointerInside)
        answers.lower()
        #expect(await EdgeBench.wait { !dock.windowPanel.isVisible })
        #expect(answers.answer != nil, "開いた窓には残る")
    }

    /// キー入力を受けるのは、質問の欄を押したときだけ。送るか Esc で返す
    @Test func onlyTheQuestionFieldTakesKeys() async throws {
        let bench = EdgeBench(), log = Log(), (indicator, _) = make(bench, log)
        let dock = indicator.dock, panel = dock.windowPanel
        defer { dock.removeFromScreen() }
        var accepts = false
        indicator.answers.asking = .init(ask: { log.asked.append($0); return accepts }, answerNow: {})
        try await open(indicator)
        for top in [22.0, 60, 120, 200] {
            try await click(panel, panel.frame.midX, top: top)
            #expect(!panel.isTyping && !panel.canBecomeKey, "\(top)")
        }
        let field = try #require(views(dock).compactMap { $0 as? NSTextField }.first { $0.isEditable })
        #expect(!field.acceptsFirstResponder)
        dock.setPinned(false)
        panel.beginTyping()
        panel.makeFirstResponder(field)
        bench.point(dock, at: .zero, for: 60)
        #expect(dock.hover.stage == .open, "打っている間は、離れても閉じない")
        let editor = try #require(field.currentEditor() as? NSTextView)
        editor.insertText("ブースは", replacementRange: NSRange(location: NSNotFound, length: 0))
        // 変換中の Enter では送らない
        editor.setMarkedText("どこ", selectedRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        #expect(log.asked.isEmpty)
        editor.unmarkText()
        editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        #expect(log.asked == ["ブースはどこ"] && panel.isTyping, "受け取られなければ、文を残して打ち続けられる")
        #expect(field.stringValue == "ブースはどこ")
        accepts = true
        editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        #expect(log.asked.count == 2 && !panel.isTyping && field.stringValue.isEmpty)
        bench.now += 0.5
        dock.tick()
        #expect(dock.hover.stage == .closed)

        // Esc では、打ちかけの文を残す
        try await open(indicator)
        let again = try #require(views(dock).compactMap { $0 as? NSTextField }.first { $0.isEditable })
        panel.beginTyping()
        panel.makeFirstResponder(again)
        let second = try #require(again.currentEditor() as? NSTextView)
        second.insertText("途中", replacementRange: NSRange(location: NSNotFound, length: 0))
        second.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
        #expect(!panel.isTyping && !panel.canBecomeKey && again.stringValue == "途中")
    }

    /// ⌘A などは、前面のアプリのメニューに頼らずに効く。音声入力の貼り付け（⌘V）と同じ道を通る
    @Test func shortcutsWorkInTheField() async throws {
        let bench = EdgeBench(), (indicator, _) = make(bench, Log())
        let dock = indicator.dock, panel = dock.windowPanel
        defer { dock.removeFromScreen() }
        indicator.answers.asking = .init(ask: { _ in true }, answerNow: {})
        try await open(indicator)
        let field = try #require(views(dock).compactMap { $0 as? NSTextField }.first { $0.isEditable })
        panel.beginTyping()
        panel.makeFirstResponder(field)
        let editor = try #require(field.currentEditor() as? NSTextView)
        editor.insertText("abc", replacementRange: NSRange(location: NSNotFound, length: 0))
        let key = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: panel.windowNumber, context: nil,
                                                characters: "a", charactersIgnoringModifiers: "a", isARepeat: false, keyCode: 0))
        #expect(panel.performKeyEquivalent(with: key))
        #expect(editor.selectedRange() == NSRange(location: 0, length: 3))
    }

    /// 長い警告や大きな答えがあっても、窓は画面に収まる
    @Test func theWindowFitsWithEverythingInIt() async throws {
        let bench = EdgeBench(), id = UUID()
        let warnings: [MeetingController.Warning] = [.noMicrophone, .noSystemAudio, .lowDisk, .transcription(SnapshotSamples.Meetings.failure)]
        let (indicator, _) = make(bench, Log(), controller: MeetingController(preview: .recording, meetingID: id, startedAt: Date(), warnings: warnings))
        defer { indicator.dock.removeFromScreen() }
        indicator.answers.asking = .init(problem: "理由", ask: { _ in true }, answerNow: {})
        indicator.answers.show(Text(String(repeating: "長い答えです。", count: 200)).fixedSize(horizontal: false, vertical: true))
        try await open(indicator)
        let frame = indicator.dock.windowPanel.frame
        #expect(frame.height < 640 && EdgeBench.main.visible.contains(frame), "\(frame)")
    }

    /// 1,000 発言ある会議でも、開くのに待たせない
    @Test func openingALongMeetingIsFast() async throws {
        let bench = EdgeBench(), (indicator, _) = make(bench, Log(), utterances: 1000)
        let dock = indicator.dock
        defer { dock.removeFromScreen() }
        try await Task.sleep(for: .milliseconds(200))
        let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        dock.setPinned(true)
        dock.windowPanel.contentView?.layoutSubtreeIfNeeded()
        dock.windowPanel.displayIfNeeded()
        let seconds = Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - start) / 1e9
        print("1,000 発言の窓を開く: \(Int(seconds * 1000)) ミリ秒")
        #expect(seconds < 0.5)
    }
}
