import AppKit
import Combine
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
    var isMotionReduced = false
    var saved: EdgePosition?
    /// Esc を待っている数
    var escapes = 0

    func environment() -> EdgeDock.Environment {
        var e = EdgeDock.Environment()
        e.screens = { self.screens }
        e.activeScreen = { "main" }
        e.pointer = { self.pointer }
        e.isButtonDown = { self.isButtonDown }
        e.now = { self.now }
        e.isMotionReduced = { self.isMotionReduced }
        e.takesKeyboard = false
        e.monitorEscape = { _ in
            self.escapes += 1
            return { self.escapes -= 1 }
        }
        e.load = { self.saved }
        e.save = { self.saved = $0 }
        return e
    }

    func dock() -> EdgeDock {
        let dock = EdgeDock(environment())
        dock.setContent(tab: Color.clear.frame(width: 20, height: 25), window: Color.clear.frame(width: EdgeWindowMetrics.width, height: 300))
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

    /// 離したつまみが、端に着くまで進める
    func land(_ dock: EdgeDock) {
        now += EdgePlacement.settleTime + 0.001
        dock.settle()
    }

    static func wait(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<300 where !condition() { try? await Task.sleep(for: .milliseconds(10)) }
        return condition()
    }
}

extension EdgeDock {
    /// 開閉の動きが終わり、ウインドウが窓の大きさに縮むまで待つ
    func rest() async -> Bool { await EdgeBench.wait { !isMoving } }
    func removeFromScreen() { for panel in panels { panel.orderOut(nil) } }
}

@Suite struct EdgePlacementTests {
    private let visible = CGRect(x: -1440, y: 100, width: 1440, height: 800), tab = CGSize(width: 36, height: 80)

    @Test func theTabStartsBelowNotificationsOnTheRight() {
        let frame = EdgePlacement.tab(tab, at: nil, in: visible)
        #expect(frame.maxX == visible.maxX - 4 && frame.maxY == visible.maxY - 130)
    }

    /// 高さは割合で覚えるので、解像度や Dock が変わっても、画面の中に収まる
    @Test(arguments: [0, 0.3, 1, -4, 9]) func theTabStaysOnScreen(_ height: Double) {
        for area in [visible, CGRect(x: 0, y: 0, width: 800, height: 500), CGRect(x: 70, y: 0, width: 3000, height: 1600)] {
            for side in [EdgeSide.left, .right] {
                let frame = EdgePlacement.tab(tab, at: EdgePosition(side: side, height: height, screen: ""), in: area)
                #expect(area.contains(frame))
                #expect(side == .left ? frame.minX == area.minX + 4 : frame.maxX == area.maxX - 4)
            }
        }
    }

    /// 離すと、つまみの真ん中から近いほうの端に付く。高さは、離した所のまま
    @Test func droppingChoosesTheNearerEdge() throws {
        let screens = [EdgeBench.main, EdgeBench.second], main = EdgeBench.main, second = EdgeBench.second
        func drop(_ midX: CGFloat, top: CGFloat) throws -> (EdgePosition, CGRect) {
            let dropped = CGRect(x: midX - tab.width / 2, y: top - tab.height, width: tab.width, height: tab.height)
            let position = try #require(EdgePlacement.position(dropping: dropped, pointer: CGPoint(x: midX, y: top - 20), screens: screens))
            return (position, EdgePlacement.tab(tab, at: position, in: screens.first { $0.id == position.screen }!.visible))
        }
        let (right, frame) = try drop(main.frame.midX + 1, top: -29600)
        #expect(right.side == .right && right.screen == "main" && abs(frame.maxY + 29600) < 0.001)
        #expect(try drop(main.frame.midX - 1, top: -29600).0.side == .left)
        let (other, place) = try drop(second.frame.minX + 40, top: -29600)
        #expect(other.side == .left && other.screen == "second" && place.minX == second.visible.minX + 4 && abs(place.maxY + 29600) < 0.001)
        for top in [-29990.0, -29110] { #expect(main.visible.contains(try drop(main.frame.midX, top: top).1), "Dock やメニューバーの上に落としても、画面の中に収まる") }
    }

    /// 端へ動く間は、少し行き過ぎて戻る。画面からは出ず、はみ出した所で離したときも跳ばない
    @Test func settlingEndsAtTheEdgeWithoutLeavingTheScreen() {
        for side in [EdgeSide.left, .right] {
            let end = EdgePlacement.tab(tab, at: EdgePosition(side: side, height: 0, screen: ""), in: visible)
            for from in [CGPoint(x: visible.midX, y: visible.midY), CGPoint(x: visible.maxX - 10, y: visible.minY - 30), CGPoint(x: visible.minX - 20, y: visible.maxY - 20)] {
                let start = CGRect(origin: from, size: tab)
                #expect(EdgePlacement.settling(from: start, to: end, after: 0) == start)
                #expect(EdgePlacement.settling(from: start, to: end, after: EdgePlacement.settleTime) == end)
                var last = start
                for i in 1...50 {
                    let frame = EdgePlacement.settling(from: start, to: end, after: EdgePlacement.settleTime * Double(i) / 50)
                    #expect(visible.union(start).contains(frame) && frame.size == tab)
                    #expect(hypot(frame.minX - last.minX, frame.minY - last.minY) < 0.2 * hypot(end.minX - start.minX, end.minY - start.minY) + 1, "1 回で大きく跳ばない")
                    last = frame
                }
                #expect(hypot(last.minX - end.minX, last.minY - end.minY) < 0.01)
            }
        }
    }

    /// 上下の端では、窓だけをずらす。窓は、つまみの横から離れない
    @Test func theWindowStaysOnScreenBesideTheTab() {
        for side in [EdgeSide.left, .right] {
            for height in stride(from: 0.0, through: 1, by: 0.05) {
                for size in [CGSize(width: 230, height: 58), CGSize(width: 340, height: 60), CGSize(width: 340, height: 310), CGSize(width: 340, height: 560)] {
                    let tab = EdgePlacement.tab(tab, at: EdgePosition(side: side, height: height, screen: ""), in: visible)
                    let frame = EdgePlacement.window(size, tab: tab, side: side, in: visible)
                    #expect(visible.contains(frame), "\(side) \(height) \(size)")
                    // 取っ手をしまったつまみ（上から 66pt）の真ん中が、窓の高さの中にある
                    let middle = tab.maxY - 33
                    #expect(frame.minY + 23.9 < middle && middle < frame.maxY - 23.9)
                    #expect(side == .right ? tab.minX - frame.maxX == 8 : frame.minX - tab.maxX == 8)
                }
            }
        }
    }

    /// 答えの場所の上の端は、答えだけの窓でも全体の窓でも、つまみの上の端にそろう。下に入らなくなった分だけ上がる
    @Test func theTopStaysWhileTheWindowGrows() {
        let tab = EdgePlacement.tab(tab, at: EdgePosition(side: .right, height: 0.4, screen: ""), in: visible)
        func window(_ height: CGFloat, lead: CGFloat) -> CGRect { EdgePlacement.window(CGSize(width: 360, height: height), tab: tab, side: .right, in: visible, lead: lead) }
        for height in [38.0, 97, 240] { #expect(window(height, lead: 0).maxY == tab.maxY) }
        #expect(window(420, lead: 44).maxY == tab.maxY + 44)
        #expect(visible.contains(window(700, lead: 44)))
        // 画面の隅でも、窓は画面の中にあり、つまみの横にある
        for height in stride(from: 0.0, through: 1, by: 0.05) {
            let tab = EdgePlacement.tab(self.tab, at: EdgePosition(side: .right, height: height, screen: ""), in: visible)
            for (size, lead) in [(38.0, 0.0), (240, 0), (300, 44), (420, 44)] {
                let frame = EdgePlacement.window(CGSize(width: 360, height: size), tab: tab, side: .right, in: visible, lead: lead)
                #expect(visible.contains(frame) && frame.minY < tab.maxY && frame.maxY > tab.minY, "\(height) \(size)")
            }
        }
    }

    @Test func theWindowAvoidsTheVoiceBarOnNarrowScreens() {
        let narrow = CGRect(x: 0, y: 0, width: 1100, height: 700), bar = CGRect(x: 290, y: 0, width: 520, height: 170)
        let tab = EdgePlacement.tab(tab, at: EdgePosition(side: .right, height: 0.75, screen: ""), in: narrow)
        #expect(!EdgePlacement.window(CGSize(width: 340, height: 310), tab: tab, side: .right, in: narrow).intersects(bar))
    }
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

    @Test func draggingHidesTheWindowAndLandingOpensIt() {
        var hover = opened()
        hover.beginDrag()
        hover.pointer(inside: false, buttonDown: false, at: 1)
        hover.peek(for: 9, at: 1)
        #expect(hover.stage == .closed && hover.nextCheck == nil)
        // 着いた所にポインタがなくても、少しの間は出しておく
        hover.endDrag(at: 2)
        hover.pointer(inside: false, buttonDown: false, at: 2)
        #expect(hover.stage == .open && hover.nextCheck == 4)
        hover.pointer(inside: true, buttonDown: false, at: 3)
        #expect(hover.nextCheck == nil)
        hover.pointer(inside: false, buttonDown: false, at: 5)
        #expect(hover.nextCheck == 5.45)
        // 開いたままにしていたら、動かした後も開いたまま
        hover.pin(true, at: 6)
        hover.beginDrag()
        hover.endDrag(at: 7)
        #expect(hover.stage == .open && hover.isPinned && hover.nextCheck == nil)
    }

    @Test func anAnswerPeeksForAWhile() {
        var hover = EdgeHover()
        hover.peek(for: 9, at: 0)
        #expect(hover.stage == .peek && hover.nextCheck == 9)
        hover.peek(for: 9, at: 5)
        hover.tick(buttonDown: false, at: 13.9)
        #expect(hover.stage == .peek, "続きが届いたら、時間を数え直す")
        hover.tick(buttonDown: false, at: 14)
        #expect(hover.stage == .closed && hover.nextCheck == nil)
        // つまみに載せて開いたら、頼み直されなければ、閉じた後にもう一度出さない
        hover.peek(for: 9, at: 20)
        hover.pointer(inside: true, buttonDown: false, at: 21)
        hover.tick(buttonDown: false, at: 21.12)
        #expect(hover.stage == .open)
        hover.pointer(inside: false, buttonDown: false, at: 22)
        hover.tick(buttonDown: false, at: 22.45)
        #expect(hover.stage == .closed)
    }

    /// 窓が閉じるのを待つ間に届いた答えは、閉じる代わりに出す
    @Test func anAnswerArrivingBeforeTheWindowClosesIsShown() {
        var hover = opened()
        hover.pointer(inside: false, buttonDown: false, at: 1)
        hover.peek(for: 9, at: 1.3)
        #expect(hover.stage == .open)
        hover.tick(buttonDown: false, at: 1.45)
        #expect(hover.stage == .peek && hover.nextCheck == 10.3)
        hover.tick(buttonDown: false, at: 10.3)
        #expect(hover.stage == .closed)
        // 残りがわずかなら、読める長さにする
        hover = opened()
        hover.peek(for: 9, at: 1)
        hover.pointer(inside: false, buttonDown: false, at: 9)
        hover.tick(buttonDown: false, at: 9.45)
        #expect(hover.stage == .peek && hover.nextCheck == 11.45)
        // 時間が過ぎていれば、そのまま閉じる。押して閉じたときも出さない
        hover = opened()
        hover.peek(for: 9, at: 1)
        hover.pointer(inside: false, buttonDown: false, at: 20)
        hover.tick(buttonDown: false, at: 20.45)
        #expect(hover.stage == .closed)
        hover = opened()
        hover.press()
        hover.peek(for: 9, at: 1)
        hover.press()
        #expect(hover.stage == .closed)
    }

    /// 答えだけの窓に載せても、全体は開かない。載せている間は時間を止める
    @Test func readingAnAnswerStopsItsTime() {
        var hover = EdgeHover()
        hover.peek(for: 9, at: 0)
        hover.pointer(inside: true, onTab: false, buttonDown: false, at: 3)
        #expect(hover.nextCheck == nil)
        hover.tick(buttonDown: false, at: 60)
        #expect(hover.stage == .peek)
        hover.pointer(inside: false, buttonDown: false, at: 60)
        #expect(hover.nextCheck == 66, "離れたら、残りの 6 秒を続ける")
        hover.pointer(inside: true, onTab: false, buttonDown: false, at: 65.5)
        hover.pointer(inside: false, buttonDown: false, at: 70)
        #expect(hover.nextCheck == 72, "残りが短ければ 2 秒")
        // つまみに載せると、全体を開く
        hover.pointer(inside: true, onTab: true, buttonDown: false, at: 71)
        hover.tick(buttonDown: false, at: 71.12)
        #expect(hover.stage == .open)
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
        // 広がって出てくる動きが終わるまで待つ
        #expect(await dock.rest() && dock.windowPanel.frame.maxX < dock.tabFrame.minX)
        let window = dock.windowPanel.frame
        #expect(window.width == EdgeWindowMetrics.width && dock.tabFrame.minX - window.maxX == 8)
        // 窓の中と、つまみとの間では閉じない
        bench.point(dock, at: CGPoint(x: window.minX + 5, y: window.minY + 5), for: 2)
        #expect(dock.state.isPointerInside)
        bench.point(dock, at: CGPoint(x: dock.tabFrame.minX - 2, y: dock.tabFrame.maxY - 5), for: 2)
        #expect(dock.hover.stage == .open)
        // つまみの横から外れたすき間は、離れたとみなす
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

        // つかんでいる間は、縦にも横にも手についてくる
        dock.pressed()
        #expect(dock.state.touch == .pressed)
        for by in [CGVector(dx: -300, dy: -100), CGVector(dx: EdgeBench.main.frame.midX - 50 - start.x, dy: -200)] {
            bench.pointer = CGPoint(x: start.x + by.dx, y: start.y + by.dy)
            dock.dragged()
            #expect(dock.hover.stage == .closed && dock.state.touch == .over)
            #expect(abs(dock.tabFrame.minX - (before.minX + 2 + by.dx)) < 0.001 && abs(dock.tabFrame.maxY - (before.maxY - 2 + by.dy)) < 0.001, "つかんだ所が、ポインタの下に残る")
        }
        #expect(bench.saved == nil, "離すまで覚えない")
        // 離すと、近いほうの端へ動き、着いてから窓を開く
        let dropped = dock.tabFrame
        dock.released()
        #expect(bench.saved?.side == .left && dock.tabFrame == dropped && dock.hover.stage == .closed)
        bench.now += 0.1
        dock.settle()
        #expect(dock.tabFrame.minX < dropped.minX && dock.hover.stage == .closed)
        bench.land(dock)
        #expect(dock.tabFrame.minX == EdgeBench.main.visible.minX + 4 && abs(dock.tabFrame.maxY - dropped.maxY) < 0.001)
        #expect(dock.hover.stage == .open && dock.state.side == .left)
        #expect(await EdgeBench.wait { dock.windowPanel.frame.minX == dock.tabFrame.maxX + 8 })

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

    /// 端に着く前に、もう一度つかめる。着く前に録音が終わっても、画面の途中に残らない
    @Test func aMovingTabCanBeCaughtOrHidden() async {
        let bench = EdgeBench(), dock = bench.dock()
        defer { dock.removeFromScreen() }
        dock.show()
        let home = dock.tabFrame, start = CGPoint(x: home.midX, y: home.maxY - 20), middle = CGPoint(x: EdgeBench.main.frame.midX - 100, y: start.y - 100)
        bench.pointer = start
        bench.drag(dock, to: middle)
        bench.now += 0.1
        dock.settle()
        let caught = dock.tabFrame
        bench.pointer = CGPoint(x: caught.midX, y: caught.maxY - 20)
        dock.pressed()
        bench.now += 5
        dock.settle()
        #expect(dock.tabFrame == caught && dock.hover.isDragging, "つかんだら止まる")
        bench.pointer.x += 700
        dock.dragged()
        #expect(abs(dock.tabFrame.minX - caught.minX - 700) < 0.001)
        dock.released()
        bench.land(dock)
        #expect(bench.saved?.side == .right && dock.tabFrame.maxX == EdgeBench.main.visible.maxX - 4)

        // 動いている途中と、つかんでいる途中に、録音が終わる
        for lets in [true, false] {
            dock.close()
            bench.pointer = CGPoint(x: dock.tabFrame.midX, y: dock.tabFrame.maxY - 20)
            dock.pressed()
            bench.pointer = middle
            dock.dragged()
            if lets { dock.released() }
            dock.hide()
            #expect(await EdgeBench.wait { !dock.tabPanel.isVisible })
            // 遅れて届いた手の動きでは、動かない
            dock.dragged()
            dock.released()
            dock.show()
            let visible = EdgeBench.main.visible
            #expect([visible.minX + 4, visible.maxX - 40].contains(dock.tabFrame.minX) && dock.hover.stage == .closed && !dock.hover.isDragging)
        }
    }

    /// 動きを減らす設定では、離したらすぐ端に置く
    @Test func reducedMotionPlacesTheTabAtOnce() {
        let bench = EdgeBench(), dock = bench.dock()
        defer { dock.removeFromScreen() }
        bench.isMotionReduced = true
        dock.show()
        bench.pointer = CGPoint(x: dock.tabFrame.midX, y: dock.tabFrame.maxY - 20)
        bench.drag(dock, to: CGPoint(x: EdgeBench.main.frame.minX + 300, y: -29500))
        #expect(dock.tabFrame.minX == EdgeBench.main.visible.minX + 4 && dock.hover.stage == .open)
    }

    /// マウスを画面の端に当てたままでも、つまみに届く。しまっている取っ手の所では反応しない
    @Test(arguments: [EdgeSide.left, .right]) func theTabIsReachableFromTheVeryEdge(_ side: EdgeSide) {
        let bench = EdgeBench()
        bench.saved = EdgePosition(side: side, height: 0.4, screen: "main")
        let dock = bench.dock()
        defer { dock.removeFromScreen() }
        dock.show()
        let visible = EdgeBench.main.visible, edge = side == .left ? visible.minX : visible.maxX - 0.01
        #expect(side == .left ? dock.tabPanel.frame.minX == visible.minX : dock.tabPanel.frame.maxX == visible.maxX, "ウインドウも、画面の端まである")
        #expect(abs(dock.tabPanel.frame.height - 74) < 0.01)
        bench.point(dock, at: CGPoint(x: edge, y: dock.tabFrame.minY + 5), for: 0.2)
        #expect(dock.hover.stage == .closed && dock.state.touch == .none)
        bench.point(dock, at: CGPoint(x: edge, y: dock.tabFrame.maxY - 33))
        #expect(dock.state.touch == .over && dock.state.isExpanded && abs(dock.tabPanel.frame.height - 88) < 0.01)
        bench.now += 0.12
        dock.tick()
        #expect(dock.hover.stage == .open)
    }

    /// 閉じるときと、消えかけのとき
    @Test func aLeavingDockIgnoresTheHand() async {
        let bench = EdgeBench(), dock = bench.dock()
        defer { dock.removeFromScreen() }
        #expect(dock.panels.allSatisfy { !$0.canHide }, "⌘H で隠れない")
        dock.show()
        dock.setPinned(true)
        dock.watchEscape(true)
        #expect(bench.escapes == 1)
        dock.close()
        #expect(bench.escapes == 0, "閉じるときに、Esc を待つのをやめる")
        // 閉じかけの窓に入った直後に消す
        bench.pointer = CGPoint(x: dock.windowPanel.frame.midX, y: dock.windowPanel.frame.midY)
        dock.pointerMoved()
        #expect(!dock.state.isPointerInside)
        dock.hide()
        #expect(!dock.state.isPointerInside)
        // 消えかけのつまみを押しても、次に固定で開かない
        bench.pointer = CGPoint(x: dock.tabFrame.midX, y: dock.tabFrame.maxY - 20)
        dock.pressed()
        dock.released()
        bench.pointer = .zero
        dock.show()
        dock.released()
        #expect(!dock.hover.isPinned && dock.hover.stage == .closed)
    }

    /// 離れた知らせが届かなくても、ポインタのない所では開かない
    @Test func aMissedExitDoesNotOpenTheWindow() {
        let bench = EdgeBench(), dock = bench.dock()
        defer { dock.removeFromScreen() }
        dock.show()
        bench.point(dock, at: CGPoint(x: dock.tabFrame.midX, y: dock.tabFrame.maxY - 20))
        bench.pointer = .zero
        bench.now += 0.2
        dock.tick()
        #expect(dock.hover.stage == .closed && dock.hover.nextCheck == nil)
    }

    /// 押して閉じた後、つまみからゆっくり離れても、次に載せたら開く。知らせは、つまみのウインドウの中と、出たときの 1 回だけ届く
    @Test(arguments: [EdgeSide.right, .left], [0.25, 1, 2]) func leavingSlowlyIsNoticed(_ side: EdgeSide, _ step: Double) async {
        let bench = EdgeBench()
        bench.saved = EdgePosition(side: side, height: 0.4, screen: "main")
        let dock = bench.dock()
        defer { dock.removeFromScreen() }
        dock.show()
        let inward: Double = side == .right ? -1 : 1, onTab = CGPoint(x: dock.tabFrame.midX, y: dock.tabFrame.maxY - 20)
        bench.pointer = onTab
        dock.pointerMoved()
        dock.setPinned(true)
        dock.pressed()
        dock.released()
        #expect(await EdgeBench.wait { !dock.windowPanel.isVisible })
        var wasInside = true
        while abs(bench.pointer.x - onTab.x) < 60 {
            bench.pointer.x += step * inward
            let isInside = dock.tabPanel.frame.contains(bench.pointer)
            if isInside || wasInside { dock.pointerMoved() }
            wasInside = isInside
        }
        #expect(!dock.hover.isInside && !dock.state.isExpanded)
        bench.point(dock, at: onTab, for: 0.2)
        #expect(dock.hover.stage == .open)
    }

    /// 窓の「×」を押して手を止めていても、窓が消えたら取っ手をしまう。ポインタは動かないので、知らせは来ない
    @Test func aWindowClosingUnderTheHandFoldsTheGrip() async {
        let bench = EdgeBench(), dock = bench.dock()
        defer { dock.removeFromScreen() }
        dock.show()
        dock.peek(for: 9)
        bench.pointer = CGPoint(x: dock.windowPanel.frame.midX, y: dock.windowPanel.frame.midY)
        dock.pointerMoved()
        #expect(dock.state.isExpanded)
        dock.endPeek()
        #expect(await EdgeBench.wait { !dock.windowPanel.isVisible && !dock.state.isExpanded })
        #expect(!dock.hover.isInside)
    }

    /// つかんで動かしている途中で録音が終わっても、動かした先を覚える
    @Test func hidingWhileDraggingRemembersThePlace() {
        let bench = EdgeBench(), dock = bench.dock()
        defer { dock.removeFromScreen() }
        dock.show()
        bench.pointer = CGPoint(x: dock.tabFrame.midX, y: dock.tabFrame.maxY - 20)
        dock.pressed()
        bench.pointer = CGPoint(x: EdgeBench.main.frame.minX + 200, y: -29500)
        dock.dragged()
        dock.hide()
        #expect(bench.saved?.side == .left)
        dock.show()
        #expect(dock.state.side == .left && dock.tabFrame.minX == EdgeBench.main.visible.minX + 4)
    }

    /// Koebumi が前面のときも、Esc に気付く。キーは、そのまま届く
    @Test func escapeIsNoticedInsideTheApp() throws {
        var count = 0
        let end = EdgeDock.Environment.monitorEscape { count += 1 }
        func press(_ code: UInt16) throws {
            NSApplication.shared.sendEvent(try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
                                                                        characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: code)))
        }
        try press(53)
        try press(0)
        #expect(count == 1)
        end()
        try press(53)
        #expect(count == 1)
    }

    /// 外した画面の場所は消さない。つなぎ直したら戻る
    /// 閉じた後に反対の端へ動かして開いても、ウインドウは前の場所まで広がらない
    @Test func aClosedWindowForgetsItsOldPlace() async {
        let bench = EdgeBench(), dock = bench.dock()
        defer { dock.removeFromScreen() }
        dock.show()
        dock.setPinned(true)
        #expect(await dock.rest())
        dock.close()
        #expect(await EdgeBench.wait { !dock.windowPanel.isVisible && !dock.isMoving })
        bench.pointer = CGPoint(x: dock.tabFrame.midX, y: dock.tabFrame.maxY - 20)
        bench.drag(dock, to: CGPoint(x: EdgeBench.main.frame.minX + 60, y: bench.pointer.y - 200))
        bench.land(dock)
        dock.setPinned(true)
        var widest = 0.0
        while dock.isMoving {
            widest = max(widest, dock.windowPanel.frame.width)
            try? await Task.sleep(for: .milliseconds(5))
        }
        #expect(dock.state.side == .left && widest > 0 && widest < EdgeWindowMetrics.width + 120, "\(widest)")
    }

    /// つかんだら、閉じる途中の窓は手に付いてこない
    @Test func grabbingWhileClosingHidesTheWindowAtOnce() async {
        let bench = EdgeBench(), dock = bench.dock()
        defer { dock.removeFromScreen() }
        dock.show()
        dock.setPinned(true)
        #expect(await dock.rest())
        bench.pointer = CGPoint(x: dock.tabFrame.midX, y: dock.tabFrame.maxY - 20)
        dock.close()
        #expect(dock.windowPanel.isVisible)
        dock.pressed()
        bench.pointer.x -= 300
        dock.dragged()
        #expect(!dock.windowPanel.isVisible && dock.state.shown == .closed)
        dock.released()
        bench.land(dock)
        #expect(await dock.rest())
    }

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

    /// つまみと画面の端とのすき間は、透明でもつまみが受ける。しまっている取っ手の所と、窓の角では、下のアプリがクリックを受ける。
    /// どの窓が受けるかを決めるウインドウサーバーは、画面の外を調べられない。壁紙より下の、誰にも見えずクリックも届かない層に置いて聞く
    @Test func theWindowServerSendsEdgeClicksToTheTab() async throws {
        guard let real = NSScreen.main?.visibleFrame else { return }
        let bench = EdgeBench(), dock = bench.dock()
        defer { dock.removeFromScreen() }
        dock.show()
        dock.setPinned(true)
        #expect(await dock.rest())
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
        #expect(hit(tab.maxX + 3.5, tab.midY) == dock.tabPanel.windowNumber, "画面の端とのすき間")
        #expect(hit(tab.minX - 3, tab.midY) == dock.tabPanel.windowNumber && hit(tab.midX, tab.maxY + 3) == dock.tabPanel.windowNumber)
        #expect(!mine.contains(hit(tab.midX, tab.maxY + 7)), "つまみの上")
        #expect(!mine.contains(hit(window.minX + 1, window.maxY - 1)), "窓の角")
        #expect(!mine.contains(hit(window.maxX + 2, window.minY + 5)), "窓とつまみのすき間")
        dock.close()
        bench.point(dock, at: .zero)
        #expect(await EdgeBench.wait { !dock.windowPanel.isVisible && abs(dock.tabPanel.frame.height - 74) < 0.01 && !dock.isMoving })
        dock.tabPanel.setFrameOrigin(NSPoint(x: tab.minX - 4, y: tab.minY + 14 - 4))
        try await Task.sleep(for: .milliseconds(400))
        #expect(hit(tab.midX, tab.midY + 10) == dock.tabPanel.windowNumber)
        #expect(!mine.contains(hit(tab.midX, tab.minY + 5)), "しまっている取っ手")
    }
}

/// つまみの、音の大きさの棒
@MainActor
@Suite struct EdgeBarsTests {
    @Test func noiseStaysFlatAndVoicesRise() {
        for level: Float in [0, 0.1, 0.18, 0.22] { #expect(EdgeBars.heights([level, level, level]) == [4, 4, 4]) }
        // -34 dB から -18 dB の声
        for level: Float in [0.36, 0.5, 0.62, 0.71] { #expect((8...14).contains(EdgeBars.height(level)), "\(level)") }
        #expect(EdgeBars.height(1) == 14)
        // 両わきは、まん中より遅れて、低い
        #expect(EdgeBars.heights([0.7, 0, 0]) == [4, 14, 4])
        #expect(EdgeBars.heights([0, 0.7, 0.7]) == [12, 4, 12])
        #expect(Set(EdgeBars.calmHeights([0, 0, 0.6, 0, 0])) == [10] && Set(EdgeBars.calmHeights([0.2, 0, 0, 0, 0])) == [4])
    }

    @Test func theBarsFollowTheVoiceAndRestInSilence() {
        let level = CurrentValueSubject<Float, Never>(0.1), bars = EdgeLevelBars.Bars(level.eraseToAnyPublisher())
        #expect(!bars.isRunning, "部屋の雑音では動き出さない")
        level.send(0.7)
        #expect(bars.isRunning)
        bars.step()
        #expect(bars.heights == [4, 14, 4])
        level.send(0.05)
        for _ in 0..<5 { bars.step() }
        #expect(bars.heights == [4, 4, 4] && !bars.isRunning)
    }
}


// MARK: - 会議の窓

@MainActor
@Suite(.serialized) struct MeetingWindowTests {
    init() { TestHome.use() }

    private final class Log { var stops = 0; var opens = 0; var asked: [String] = []; var isFront = false }

    private func make(_ bench: EdgeBench, _ log: Log, controller: MeetingController? = nil, utterances: Int = 3, guide: MeetingIndicatorController.Guide? = nil) -> (MeetingIndicatorController, MeetingController) {
        let meeting = Meeting(start: Date().addingTimeInterval(-60), kind: .online, stage: .recording)
        let store = MeetingStore(preview: [(meeting, MeetingContent(utterances: EdgeDemo.utterances(utterances)))])
        let controller = controller ?? MeetingController(preview: .recording, meetingID: meeting.id, startedAt: meeting.start)
        let indicator = MeetingIndicatorController(controller: controller, settings: SettingsStore(preview: AppSettings()), navigation: Navigation(), store: { store },
                                                   dock: EdgeDock(bench.environment()), guide: guide, isPageInFront: { log.isFront }, stop: { log.stops += 1 }, open: { log.opens += 1 })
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
        #expect(await indicator.dock.rest())
        try await Task.sleep(for: .milliseconds(60))
    }

    /// 「止める」のある所。日本語でも英語でも、左右のどちらの端でも同じ
    private static let stopX: CGFloat = 295

    /// 1 回目に押す「止める」の範囲と、確認のボタンの範囲が重ならないので、続けて何回押しても止まらない
    @Test(arguments: [(UILanguage.ja, EdgeSide.right), (.en, .left)])
    func pressingStopTwiceInTheSamePlaceNeverStops(_ language: UILanguage, _ side: EdgeSide) async throws {
        let old = L10n.current
        L10n.current = language
        defer { L10n.current = old }
        let bench = EdgeBench(), log = Log()
        bench.saved = EdgePosition(side: side, height: 0.4, screen: "main")
        let (indicator, _) = make(bench, log), window = indicator.dock.windowPanel
        defer { indicator.dock.removeFromScreen() }
        try await open(indicator)
        /// 確かめている間だけ、Esc を待つ。Mac が混んでいると、押せるようになるまでに時間がかかるので、3 回まで押す
        func press(_ x: CGFloat, until count: Int, tries: Int = 3) async throws -> Bool {
            for _ in 0..<tries where bench.escapes != count { try await click(window, x, top: 22) }
            return bench.escapes == count
        }
        func cancel() async {
            indicator.dock.state.escaped.send()
            #expect(await EdgeBench.wait { bench.escapes == 0 })
        }
        // 右の端の「…」は、押すとメニューが出るので押さない
        let places = Array(stride(from: CGFloat(10), to: EdgeWindowMetrics.width - 36, by: 11))
        var stops: [CGFloat] = [], choices: [CGFloat] = [], ends: [CGFloat] = []
        for x in places {
            if try await press(x, until: 1) { stops.append(x) }
            await cancel()
            #expect(try await press(Self.stopX, until: 1, tries: 20))
            let before = log.stops
            if try await press(x, until: 0) { choices.append(x) }
            if log.stops > before { ends.append(x) }
            await cancel()
        }
        #expect(stops.contains { abs($0 - Self.stopX) < 11 } && stops.count >= 4 && ends.count >= 4 && choices.count >= ends.count + 4, "\(stops) \(choices) \(ends)")
        #expect(try #require(choices.max()) + 60 < #require(stops.min()), "\(stops) \(choices)")
        #expect(log.opens == 0)
    }

    /// 確かめている間に、会話と答えが入れ替わっても、見出しが変わっても、確認の行は変わらない
    @Test func aNewAnswerDoesNotTouchTheQuestion() async throws {
        let bench = EdgeBench(), log = Log(), (indicator, _) = make(bench, log), window = indicator.dock.windowPanel, answers = indicator.answers
        defer { indicator.dock.removeFromScreen() }
        answers.asking = .init(ask: { _ in true }, answerNow: {})
        try await open(indicator)
        try await click(window, Self.stopX, top: 22)
        answers.show(Text("500 部の予定です。"))
        for status in [CueFace.Status.next, .thinking, nil] {
            answers.status = status
            try await Task.sleep(for: .milliseconds(60))
            #expect(bench.escapes == 1)
        }
        try await click(window, Self.stopX, top: 22)
        #expect(log.stops == 0 && bench.escapes == 1)
        // 「続ける」の隣の「止める」で止まる
        for x in stride(from: CGFloat(80), to: 170, by: 10) where log.stops == 0 { try await click(window, x, top: 22) }
        #expect(log.stops == 1 && bench.escapes == 0)
    }

    /// 確かめている間にポインタが離れるか Esc を押すと、元に戻る
    @Test func leavingOrEscapeCancelsTheQuestion() async throws {
        let bench = EdgeBench(), log = Log(), (indicator, _) = make(bench, log)
        let dock = indicator.dock, window = dock.windowPanel
        defer { dock.removeFromScreen() }
        try await open(indicator)
        let inside = CGPoint(x: window.frame.midX, y: window.frame.midY)
        bench.point(dock, at: inside)
        try await click(window, Self.stopX, top: 22)
        #expect(bench.escapes == 1)
        bench.point(dock, at: CGPoint(x: inside.x - 500, y: inside.y))
        #expect(await EdgeBench.wait { bench.escapes == 0 })
        try await Task.sleep(for: .milliseconds(120))
        bench.point(dock, at: inside)
        try await click(window, Self.stopX, top: 22)
        #expect(bench.escapes == 1, "元に戻っているので、また確かめるところから始まる")
        window.cancelOperation(nil)
        #expect(await EdgeBench.wait { bench.escapes == 0 })
        #expect(log.stops == 0)
    }

    /// 見出しの 1 か所に出るボタンは、続けて押しても 1 回しか効かない。「続ける」を続けて押しても、そこに出るボタンを押さない
    @Test func theHeaderButtonIgnoresTheSecondPress() async throws {
        let bench = EdgeBench(), (indicator, _) = make(bench, Log()), window = indicator.dock.windowPanel, answers = indicator.answers
        defer { indicator.dock.removeFromScreen() }
        var looks = 0, nexts = 0
        answers.actions.look = { looks += 1; answers.status = .next }
        answers.actions.next = { nexts += 1 }
        answers.status = .answer
        try await open(indicator)
        let settled = Duration.seconds(EdgeSettling.length + 0.1), x: CGFloat = 110
        try await Task.sleep(for: settled)
        try await click(window, x, top: 22)
        try await click(window, x, top: 22)
        #expect(looks == 1 && nexts == 0)
        try await Task.sleep(for: settled)
        try await click(window, x, top: 22)
        #expect(nexts == 1)
        try await Task.sleep(for: settled)
        try await click(window, Self.stopX, top: 22)
        try await click(window, 45, top: 22)
        #expect(bench.escapes == 0)
        for place in stride(from: CGFloat(20), through: 160, by: 20) { try await click(window, place, top: 22) }
        #expect(looks == 1 && nexts == 1)
    }

    private func titles(_ entries: [MenuEntry]) -> [String] {
        entries.map {
            switch $0 {
            case let .item(title, _, checked, _, _, _): (checked ? "✓" : "") + title
            case .header(let title), .note(let title): title
            case .separator: "-"
            }
        }
    }

    /// 「…」の中身。前の答えは、あるときだけ。送っていることは、いつも確かめられる
    @Test func theMenuTellsWhatIsSent() async throws {
        let old = L10n.current
        L10n.current = .ja
        defer { L10n.current = old }
        let model = MeetingWindowModel(), answers = MeetingWindowAnswers()
        func menu(isPinned: Bool = false) -> [String] {
            titles(MeetingWindowHeader.entries(model: model, answers: answers, isPinned: isPinned))
        }
        #expect(menu() == ["議事録の画面を開く", "開いたままにする", "-", "質問に答える機能はオフです。", "音は送りません。"])
        answers.asking = .init(ask: { _ in true }, answerNow: {})
        #expect(menu()[3] == "会議の文字は、答えを頼んだときに OpenAI に送ります。")
        (answers.isSending, answers.hasPrevious, model.audioDestination) = (true, true, "Groq")
        #expect(menu(isPinned: true) == ["議事録の画面を開く", "前の答えを見る", "✓開いたままにする", "-", "質問に答えるため、質問や直近の会話、資料の文字を OpenAI に送ります。", "音は、書き起こしのために Groq に送ります。"])
        L10n.current = .en
        #expect(menu()[4] == "To answer questions, the question, the recent conversation and the text of your documents are sent to OpenAI. ")
    }

    /// 押せない説明は、メニューの幅で折り返す。読み上げは 1 つの文のまま
    @Test func menuNotesWrap() {
        for text in ["質問に答えるため、質問や直近の会話、資料の文字を OpenAI に送ります。", "To answer questions, the question, the recent conversation and the text of your documents are sent to OpenAI. ",
                     "Meeting text is sent to OpenAI when you ask for an answer. "] {
            let item = MenuPresenter.note(text), title = item.attributedTitle!
            #expect(title.string.contains("\n") && title.size().width <= 232 && !item.isEnabled)
            #expect(title.string.filter { !$0.isWhitespace } == text.filter { !$0.isWhitespace } && item.accessibilityLabel() == text)
        }
        #expect(MenuPresenter.note("音は送りません。").attributedTitle?.string == "音は送りません。")
    }

    /// 「…」を押している間とメニューが出ている間は、ポインタが窓の外へ出ても閉じない
    @Test func theWindowStaysOpenUnderItsMenu() async throws {
        let bench = EdgeBench(), (indicator, _) = make(bench, Log()), dock = indicator.dock
        defer { dock.removeFromScreen() }
        try await open(indicator)
        dock.setPinned(false)
        bench.point(dock, at: CGPoint(x: dock.windowPanel.frame.midX, y: dock.windowPanel.frame.midY))
        dock.keepOpen(.press, true)
        dock.keepOpen(.menu, true)
        dock.keepOpen(.press, false)
        bench.point(dock, at: .zero, for: 60)
        #expect(dock.hover.stage == .open)
        dock.keepOpen(.menu, false)
        bench.point(dock, at: .zero, for: 0.6)
        #expect(dock.hover.stage == .closed)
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

    /// 開く前に作った中身を、そのまま使う。開かずに離れたら捨てる
    @Test func hoveringPreparesTheWindowBeforeItOpens() async throws {
        let bench = EdgeBench(), (indicator, _) = make(bench, Log())
        let dock = indicator.dock
        defer { dock.removeFromScreen() }
        let tab = CGPoint(x: dock.tabFrame.midX, y: dock.tabFrame.midY), away = CGPoint(x: -29280, y: -29500)
        func transcript() -> NSView? { views(dock).first { $0 is NSScrollView } }
        #expect(transcript() == nil)

        bench.point(dock, at: tab)
        #expect(transcript() != nil && !dock.windowPanel.isVisible && dock.state.shown == .closed)
        bench.point(dock, at: away)
        #expect(await EdgeBench.wait { dock.windowPanel.contentView?.layoutSubtreeIfNeeded(); return transcript() == nil })
        #expect(!dock.windowPanel.isVisible)

        bench.point(dock, at: tab)
        let prepared = try #require(transcript())
        bench.point(dock, at: tab, for: 0.2)
        #expect(dock.windowPanel.isVisible && transcript() === prepared)
        #expect(await dock.rest())
        #expect(transcript() === prepared)

        // 閉じる途中で、また載せる。閉じ終わっても、作り直さない
        bench.point(dock, at: away, for: 0.5)
        bench.point(dock, at: tab)
        #expect(await EdgeBench.wait { !dock.windowPanel.isVisible })
        dock.windowPanel.contentView?.layoutSubtreeIfNeeded()
        #expect(transcript() === prepared)
        bench.point(dock, at: away)
        #expect(await EdgeBench.wait { dock.windowPanel.contentView?.layoutSubtreeIfNeeded(); return transcript() == nil })
    }

    /// つまみを隠している間は、声が続いても棒を動かさない
    @Test func theBarsRestWhileTheTabIsHidden() async throws {
        let bench = EdgeBench(), log = Log(), (indicator, controller) = make(bench, log)
        let dock = indicator.dock
        defer { dock.removeFromScreen() }
        let bars = try #require(all(dock.tabPanel.contentView!).compactMap { $0 as? EdgeLevelBars.Bars }.first)
        controller.levels.others = 0.7
        #expect(bars.isRunning)
        log.isFront = true
        indicator.update()
        #expect(await EdgeBench.wait { !dock.tabPanel.isVisible && !bars.isRunning })
        controller.levels.others = 0.8
        #expect(!bars.isRunning)
        log.isFront = false
        indicator.update()
        controller.levels.others = 0.7
        #expect(bars.isRunning)
    }

    /// 答えと質問の欄は、渡されたときだけ出す。答えは、閉じていれば答えだけで開く
    @Test func answersAppearOnlyWhenGiven() async throws {
        let bench = EdgeBench(), (indicator, _) = make(bench, Log())
        let dock = indicator.dock, answers = indicator.answers
        defer { dock.removeFromScreen() }
        try await open(indicator)
        // 質問の欄がなくても、窓の大きさは同じ。その分、会話を多く見せる
        let plain = dock.windowPanel.frame
        #expect(plain.height == MeetingWindowView.height && plain.maxY == dock.tabFrame.maxY + MeetingWindowView.header)
        #expect(!views(dock).contains { $0 is NSTextField })
        answers.asking = .init(ask: { _ in true }, answerNow: {})
        #expect(await EdgeBench.wait { views(dock).contains { $0 is NSTextField } && dock.windowPanel.frame.height == MeetingWindowView.height })
        #expect(await dock.rest())
        let whole = dock.windowPanel.frame
        #expect(whole == plain)
        // 答えが届いても伸びても、窓の大きさは変わらない
        answers.show(Text("500 部の予定です。"))
        try await Task.sleep(for: .milliseconds(80))
        answers.answer = AnyView(Text(String(repeating: "長い答えです。", count: 100)).fixedSize(horizontal: false, vertical: true))
        try await Task.sleep(for: .milliseconds(80))
        #expect(dock.windowPanel.frame == whole && dock.state.shown == .open)
        dock.close()
        #expect(await EdgeBench.wait { !dock.windowPanel.isVisible })
        answers.show(Text("電源は 4 つです。"))
        #expect(dock.state.shown == .peek)
        #expect(await dock.rest())
        #expect(dock.windowPanel.frame.height < 80 && dock.windowPanel.frame.maxY == dock.tabFrame.maxY)
        bench.pointer = CGPoint(x: dock.windowPanel.frame.midX, y: dock.windowPanel.frame.midY)
        dock.pointerMoved()
        #expect(answers.isPointerInside)
        // 読んでいる間は、全体を開かず、消えもしない
        #expect(await dock.rest())
        let reading = dock.windowPanel.frame
        bench.now += 60
        dock.tick()
        try await Task.sleep(for: .milliseconds(60))
        #expect(dock.state.shown == .peek && dock.hover.stage == .peek && dock.windowPanel.frame == reading)
        bench.pointer = .zero
        dock.pointerMoved()
        #expect(!answers.isPointerInside)
        answers.lower()
        #expect(await EdgeBench.wait { !dock.windowPanel.isVisible })
        #expect(answers.answer != nil, "開いた窓には残る")
    }

    /// 答えの場所を知る印
    private struct Marker: NSViewRepresentable {
        let view = NSView()
        func makeNSView(context: Context) -> NSView { view }
        func updateNSView(_ view: NSView, context: Context) {}
        /// 画面の上での、左上の角
        @MainActor var corner: CGPoint? {
            guard let window = view.window else { return nil }
            let frame = window.convertToScreen(view.convert(view.bounds, to: nil))
            return CGPoint(x: frame.minX, y: frame.maxY)
        }
    }

    /// 答えだけの窓から全体へ開いても、読んでいる答えは、途中のコマでも動かない。警告が出ていても同じ
    @Test(arguments: [EdgeSide.right, .left], [false, true])
    func theAnswerStaysPutWhileTheWindowOpens(_ side: EdgeSide, _ warns: Bool) async throws {
        let bench = EdgeBench()
        bench.saved = EdgePosition(side: side, height: 0.4, screen: "main")
        let warned = warns ? MeetingController(preview: .recording, meetingID: UUID(), startedAt: Date(), warnings: [.lowDisk]) : nil
        let (indicator, _) = make(bench, Log(), controller: warned)
        let dock = indicator.dock, marker = Marker()
        defer { dock.removeFromScreen() }
        indicator.answers.asking = .init(ask: { _ in true }, answerNow: {})
        indicator.answers.show(marker.frame(height: 80))
        #expect(await dock.rest())
        let before = try #require(marker.corner)
        #expect(warns || before.y == dock.tabFrame.maxY)
        dock.setPinned(true)
        var corners: Set<String> = [], frames = 0
        for _ in 0..<60 {
            if let corner = marker.corner { corners.insert("\(corner)"); frames += 1 }
            try await Task.sleep(for: .milliseconds(12))
        }
        #expect(frames > 40 && corners == ["\(before)"], "\(corners)")
        #expect(dock.state.shown == .open)
    }

    /// 答えの場所が伸び縮みしても、下に見えている発言も、読み返している発言も動かない
    @Test(arguments: [false, true])
    func theTranscriptStaysPutWhileTheAnswerGrows(_ isReadingBack: Bool) async throws {
        let bench = EdgeBench(), (indicator, _) = make(bench, Log(), utterances: 60), dock = indicator.dock
        defer { dock.removeFromScreen() }
        indicator.answers.asking = .init(ask: { _ in true }, answerNow: {})
        try await open(indicator)
        /// 書き起こしは、いちばん背の高い中身を持つスクロール
        func transcript() throws -> NSScrollView {
            try #require(views(dock).compactMap { $0 as? NSScrollView }.max { ($0.documentView?.frame.height ?? 0) < ($1.documentView?.frame.height ?? 0) })
        }
        let scroll = try transcript()
        if isReadingBack {
            scroll.contentView.scroll(to: NSPoint(x: 0, y: scroll.contentView.bounds.minY - 700))
            scroll.reflectScrolledClipView(scroll.contentView)
            try await Task.sleep(for: .milliseconds(200))
        }
        let before = scroll.contentView.bounds.minY, field = try #require(views(dock).compactMap { $0 as? NSTextField }.first { $0.isEditable })
        func place() -> CGRect { field.convert(field.bounds, to: nil) }
        let box = place()
        for height in [90.0, 200, 60, 140] {
            indicator.answers.face = .answer
            indicator.answers.answer = AnyView(Color.clear.frame(height: height))
            for _ in 0..<12 {
                try await Task.sleep(for: .milliseconds(15))
                #expect(abs(scroll.contentView.bounds.minY - before) < 1, "\(height) \(before) → \(scroll.contentView.bounds.minY) \(scroll.documentView!.frame.height) \(scroll.contentInsets.top)")
                #expect(place() == box, "欄も動かない")
            }
        }
        (indicator.answers.face, indicator.answers.answer) = (.talk, nil)
        try await Task.sleep(for: .milliseconds(200))
        #expect(abs(try transcript().contentView.bounds.minY - before) < 1)
    }

    /// 質問を送った後、窓が閉じるのを待つ間に「考えています」が出て、続きが後から届く
    @Test func theAnswerToAQuestionIsShownAfterTheWindowCloses() async throws {
        let bench = EdgeBench(), (indicator, _) = make(bench, Log())
        let dock = indicator.dock, answers = indicator.answers
        defer { dock.removeFromScreen() }
        try await open(indicator)
        dock.setPinned(false)
        bench.point(dock, at: .zero, for: 0.3)
        #expect(dock.state.shown == .open)
        answers.show(Text("考えています"))
        answers.answer = AnyView(Text("500 部の予定です。"))
        bench.now += 0.2
        dock.tick()
        #expect(dock.state.shown == .peek)
        #expect(await EdgeBench.wait { dock.windowPanel.frame.height < 80 })
        // 答えが伸びても、上の端は動かない
        #expect(await dock.rest())
        let first = dock.windowPanel.frame
        answers.answer = AnyView(Text("500 部の予定です。\n印刷に 5 日かかります。\n原稿は金曜までに要ります。\n部数は後から変えられます。"))
        #expect(await EdgeBench.wait { dock.windowPanel.frame.height > first.height + 30 && !dock.isMoving })
        #expect(dock.windowPanel.frame.maxY == first.maxY)
        bench.now += 9
        dock.tick()
        #expect(await EdgeBench.wait { !dock.windowPanel.isVisible })
    }

    /// 閉じかけの「記録を止める」は押せず、Esc を待つものも残らない
    @Test func aClosingWindowCannotBePressed() async throws {
        let bench = EdgeBench(), (indicator, _) = make(bench, Log())
        let dock = indicator.dock, window = dock.windowPanel
        defer { dock.removeFromScreen() }
        try await open(indicator)
        try await click(window, Self.stopX, top: 22)
        #expect(bench.escapes == 1)
        dock.state.escaped.send()
        try await Task.sleep(for: .milliseconds(60))
        #expect(bench.escapes == 0)
        dock.close()
        try await click(window, Self.stopX, top: 22)
        #expect(bench.escapes == 0)
        #expect(await EdgeBench.wait { !window.isVisible })
        try await Task.sleep(for: .milliseconds(100))
        #expect(bench.escapes == 0)
    }

    /// 打っている間に、質問の欄がなくなる
    @Test func losingTheFieldEndsTyping() async throws {
        let bench = EdgeBench(), (indicator, _) = make(bench, Log())
        let dock = indicator.dock, panel = dock.windowPanel
        defer { dock.removeFromScreen() }
        indicator.answers.asking = .init(ask: { _ in true }, answerNow: {})
        try await open(indicator)
        dock.setPinned(false)
        panel.beginTyping()
        panel.makeFirstResponder(try #require(views(dock).compactMap { $0 as? NSTextField }.first { $0.isEditable }))
        bench.point(dock, at: .zero, for: 60)
        #expect(panel.isTyping && dock.hover.stage == .open)
        indicator.answers.asking = nil
        #expect(await EdgeBench.wait { !panel.isTyping })
        bench.now += 0.5
        dock.tick()
        #expect(dock.hover.stage == .closed)
    }

    /// 打っている途中で、窓が欄ごと解放されても落ちない（解放中の窓に弱参照を作ると、実行時に止まる）
    @Test func aWindowReleasedWhileTypingDoesNotCrash() async throws {
        weak var gone: EdgeWindowPanel?
        autoreleasepool {
            let panel = EdgeWindowPanel()
            panel.takesKeyboard = false
            panel.contentView = EdgeFieldInput()
            panel.beginTyping()
            #expect(panel.isTyping)
            gone = panel
        }
        #expect(await EdgeBench.wait { gone == nil })
    }

    /// 変換している途中で、質問の欄の状態が変わっても、変換は決まらない
    @Test func composingSurvivesAnUpdate() async throws {
        let bench = EdgeBench(), (indicator, _) = make(bench, Log())
        let dock = indicator.dock, panel = dock.windowPanel
        defer { dock.removeFromScreen() }
        indicator.answers.asking = .init(ask: { _ in true }, answerNow: {})
        try await open(indicator)
        let field = try #require(views(dock).compactMap { $0 as? NSTextField }.first { $0.isEditable })
        panel.beginTyping()
        panel.makeFirstResponder(field)
        let editor = try #require(field.currentEditor() as? NSTextView)
        editor.insertText("ブースは", replacementRange: NSRange(location: NSNotFound, length: 0))
        editor.setMarkedText("どこ", selectedRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        for (problem, can) in [(nil, false), ("資料を読んでいます", false), (nil, true)] as [(String?, Bool)] {
            indicator.answers.asking = .init(problem: problem, canAnswerNow: can, ask: { _ in true }, answerNow: {})
            try await Task.sleep(for: .milliseconds(60))
            panel.contentView?.layoutSubtreeIfNeeded()
            #expect(editor.hasMarkedText() && editor.string == "ブースはどこ")
        }
    }

    /// 打ちかけの質問は、同じ会議の間は残し、次の会議には持ち越さない
    @Test func theDraftQuestionEndsWithTheMeeting() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("koebumi-ask-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MeetingStore(root: root)
        var dependencies = MeetingController.Dependencies()
        dependencies.store = { store }
        dependencies.settings = { SettingsStore(preview: AppSettings()) }
        dependencies.makeCapture = { QuietCapture() }
        dependencies.obstacle = { _ in "まだ" }
        dependencies.isDictating = { false }
        dependencies.requestMicrophone = { true }
        dependencies.freeSpace = { _ in 10_000_000_000 }
        dependencies.onFinished = { _, _ in }
        let controller = MeetingController(dependencies)
        // 文は質問に答える部品が持ち、次の会議を始めるときに消す
        let cues = MeetingCues(preview: [], settings: SettingsStore(preview: AppSettings()), materials: CueMaterialStore(preview: []))
        func record() async throws {
            controller.start(.online)
            #expect(await EdgeBench.wait { controller.phase == .recording })
            cues.begin(meeting: UUID(), kind: .online)
            try await Task.sleep(for: .milliseconds(100))
        }
        let bench = EdgeBench(), indicator = MeetingIndicatorController(controller: controller, settings: SettingsStore(preview: AppSettings()), navigation: Navigation(), store: { store },
                                                                        dock: EdgeDock(bench.environment()), isPageInFront: { false }, open: {})
        let dock = indicator.dock
        defer { dock.removeFromScreen() }
        indicator.answers.asking = .init(desk: cues.desk, ask: { _ in true }, answerNow: {})
        func field() throws -> NSTextField { try #require(views(dock).compactMap { $0 as? NSTextField }.first { $0.isEditable }) }
        try await record()
        try await open(indicator)
        dock.windowPanel.beginTyping()
        dock.windowPanel.makeFirstResponder(try field())
        try #require(try field().currentEditor() as? NSTextView).insertText("途中", replacementRange: NSRange(location: NSNotFound, length: 0))
        dock.close()
        #expect(await EdgeBench.wait { !dock.windowPanel.isVisible })
        try await open(indicator)
        #expect(try field().stringValue == "途中")
        controller.stop()
        #expect(await EdgeBench.wait { !dock.tabPanel.isVisible })
        try await record()
        try await open(indicator)
        #expect(try field().stringValue.isEmpty)
        controller.stop()
        #expect(await EdgeBench.wait { !dock.isShown })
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
        // 「直前の話に答える」より左なら、行のどこを押しても打ち始められる。欄そのものに当たる所は、押すとマウスを離すまで戻らないので、当たることだけを見る
        let content = try #require(panel.contentView), box = field.convert(field.bounds, to: nil)
        #expect(box.maxX > 200)
        for x in [3, 8, box.minX + 4, box.midX, box.maxX - 4] {
            for y in [4.0, 24, 44] {
                let point = NSPoint(x: x, y: y)
                if box.contains(point), let hit = content.hitTest(content.superview?.convert(point, from: nil) ?? point) {
                    #expect(hit === field || hit.isDescendant(of: field), "\(point) \(hit)")
                } else {
                    try await click(panel, x, top: panel.frame.height - y)
                    #expect(panel.isTyping && field.currentEditor() != nil, "\(point)")
                    panel.cancelOperation(nil)
                    panel.endTyping()
                    #expect(!panel.isTyping)
                }
            }
        }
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

    /// 送るボタンは、Enter と同じ。変換の途中で押しても、見えている字を 1 回だけ送る
    @Test func theSendButtonActsLikeEnter() async throws {
        let bench = EdgeBench(), log = Log(), (indicator, _) = make(bench, log)
        let dock = indicator.dock, panel = dock.windowPanel
        defer { dock.removeFromScreen() }
        var accepts = false, answers = 0
        indicator.answers.asking = .init(ask: { log.asked.append($0); return accepts }, answerNow: { answers += 1 })
        try await open(indicator)
        let field = try #require(views(dock).compactMap { $0 as? NSTextField }.first { $0.isEditable })
        // 欄の右の端にある、送るボタンか「直前の話に答える」を押す
        func press() async throws { try await click(panel, panel.frame.width - 8 - 18, top: panel.frame.height - 8 - 18) }
        try await press()
        #expect(answers == 1 && log.asked.isEmpty && !panel.isTyping)
        panel.beginTyping()
        panel.makeFirstResponder(field)
        let editor = try #require(field.currentEditor() as? NSTextView)
        let narrow = field.frame.width
        editor.insertText("ブースは", replacementRange: NSRange(location: NSNotFound, length: 0))
        editor.setMarkedText("どこ", selectedRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        // 幅の狭い送るボタンに替わると、欄が広がる
        #expect(await EdgeBench.wait { panel.contentView?.layoutSubtreeIfNeeded(); return field.frame.width > narrow + 20 })
        try await press()
        #expect(log.asked == ["ブースはどこ"] && !editor.hasMarkedText())
        #expect(field.stringValue == "ブースはどこ" && panel.isTyping, "受け取られなければ、文を残して打ち続けられる")
        accepts = true
        try await press()
        #expect(log.asked == ["ブースはどこ", "ブースはどこ"] && field.stringValue.isEmpty && !panel.isTyping)
        // 続けてもう一度押しても、別の質問を送らない
        try await press()
        #expect(log.asked.count == 2 && answers == 1)
    }

    /// 初めての案内は 1 回だけ出す。触れると、すぐ消す
    @Test func theGuideAppearsOnce() async throws {
        final class Memory { var isDone = false }
        let memory = Memory()
        func guide(_ duration: Double = 60) -> MeetingIndicatorController.Guide {
            .init(isDone: { memory.isDone }, finish: { memory.isDone = true }, delay: 0.02, duration: duration)
        }
        let bench = EdgeBench(), log = Log(), (indicator, _) = make(bench, log, guide: guide())
        let dock = indicator.dock
        defer { dock.removeFromScreen() }
        #expect(await EdgeBench.wait { dock.state.shown == .peek && dock.windowPanel.frame.width > 150 })
        #expect(memory.isDone && dock.windowPanel.frame.width < 300 && dock.windowPanel.frame.height < 70)
        bench.point(dock, at: CGPoint(x: dock.tabFrame.midX, y: dock.tabFrame.maxY - 20))
        #expect(await EdgeBench.wait { dock.state.shown == .closed }, "開く 0.12 秒を待たずに消す")
        bench.point(dock, at: .zero)
        // 議事録の画面から戻っても、もう出さない
        log.isFront = true
        indicator.update()
        #expect(await EdgeBench.wait { !dock.tabPanel.isVisible })
        log.isFront = false
        indicator.update()
        try await Task.sleep(for: .milliseconds(150))
        #expect(dock.state.shown == .closed)

        // 時間が来たら、自分で消える
        memory.isDone = false
        let next = make(EdgeBench(), Log(), guide: guide(0.2)).0
        defer { next.dock.removeFromScreen() }
        #expect(await EdgeBench.wait { next.dock.state.shown == .peek })
        #expect(await EdgeBench.wait { next.dock.state.shown == .closed })
    }

    /// 先に自分で窓を開いたら、案内は要らない。警告があるときは次に回し、答えが届いたら答えに替える
    @Test func theGuideGivesWay() async throws {
        final class Memory { var isDone = false }
        func guide(_ memory: Memory, delay: Double = 0.02) -> MeetingIndicatorController.Guide {
            .init(isDone: { memory.isDone }, finish: { memory.isDone = true }, delay: delay, duration: 60)
        }
        let opened = Memory(), first = make(EdgeBench(), Log(), guide: guide(opened, delay: 0.2)).0
        defer { first.dock.removeFromScreen() }
        first.dock.setPinned(true)
        try await Task.sleep(for: .milliseconds(300))
        #expect(opened.isDone && first.dock.state.shown == .open)

        let warned = Memory(), second = make(EdgeBench(), Log(), controller: MeetingController(preview: .recording, meetingID: UUID(), startedAt: Date(), warnings: [.lowDisk]), guide: guide(warned)).0
        defer { second.dock.removeFromScreen() }
        try await Task.sleep(for: .milliseconds(150))
        #expect(!warned.isDone && second.dock.state.shown == .closed)

        let third = make(EdgeBench(), Log(), guide: guide(Memory())).0
        defer { third.dock.removeFromScreen() }
        #expect(await EdgeBench.wait { third.dock.state.shown == .peek && third.dock.windowPanel.frame.width > 150 })
        third.answers.show(Text("500 部の予定です。"))
        #expect(await EdgeBench.wait { third.dock.windowPanel.frame.width == EdgeWindowMetrics.width })
        #expect(third.dock.state.shown == .peek)
        third.answers.lower()
        #expect(await EdgeBench.wait { third.dock.state.shown == .closed })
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

/// 音を出さない装置
private final class QuietCapture: MeetingCapture, @unchecked Sendable {
    var now: TimeInterval { 5 }
    var isOtherAppPlaying: Bool { false }
    func selectMicrophone(_ uid: String?) {}
    func start(_ kind: Meeting.Kind, deliver: @escaping @Sendable (MeetingChannel, [Float], TimeInterval) -> Void) async throws {}
    func stop() async {}
}

private extension MeetingWindowAnswers {
    func show(_ view: some View) {
        face = .answer
        answer = AnyView(view)
        peek(9)
    }
}
