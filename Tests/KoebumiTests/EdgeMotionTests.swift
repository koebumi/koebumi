import AppKit
import SwiftUI
import Testing
@testable import Koebumi

private extension EdgeTabMotion { var rested: Self? { var copy = self; return copy.rest() ? copy : nil } }
private extension EdgeWindowMotion { var rested: Self? { var copy = self; return copy.rest() ? copy : nil } }

/// 端のつまみと窓の、動きの計算。画面も時計も使わない
@Suite struct EdgeMotionTests {
    private static let goal = CGRect(x: 900, y: 200, width: 360, height: 420), anchor = 550.0

    private func step<T>(_ motion: inout T, _ seconds: Double, _ advance: (inout T, Double) -> Void, _ each: (T) -> Void = { _ in }) {
        for _ in 0..<Int((seconds * 60).rounded()) {
            advance(&motion, 1.0 / 60)
            each(motion)
        }
    }

    private func tab(_ body: (inout EdgeTabMotion) -> Void = { _ in }) -> EdgeTabMotion {
        var motion = EdgeTabMotion()
        motion.appear()
        motion.settle()
        body(&motion)
        return motion
    }

    /// 進め方が粗くても細かくても、同じ形になる
    @Test func theShapeDependsOnlyOnTime() {
        for rate in [30.0, 60, 120] {
            var spring = EdgeSpring(0, 0.34, 0.8), whole = spring
            spring.go(1)
            whole.go(1)
            for _ in 0..<Int(rate * 0.2) { EdgeEase.each(1 / rate) { spring.step($0) } }
            for _ in 0..<50 { whole.step(0.004) }
            #expect(abs(spring.value - whole.value) < 0.02, "\(rate)")
        }
    }

    @Test func theTabComesOutOfTheEdgeAndRests() {
        var motion = EdgeTabMotion()
        #expect(motion.pose(.right).opacity == 0)
        motion.appear()
        motion.advance(1.0 / 60)
        #expect(motion.pose(.right).body.width < 12 && motion.pose(.right).body.minX > 40, "しずくの形で、端の外から始まる")
        #expect(motion.rested == nil)
        var widest = 0.0, last = motion.pose(.right).body
        step(&motion, 1.5) { $0.advance($1) } _: {
            let body = $0.pose(.right).body
            widest = max(widest, body.width)
            #expect(abs(body.width - last.width) < 8 && abs(body.minX - last.minX) < 12, "跳ばない")
            last = body
        }
        #expect(widest > 36.5, "少し行き過ぎて戻る")
        #expect(motion.rested?.pose(.right) == .rest() && motion.rested?.pose(.left) == .rest(side: .left))
    }

    /// 消える途中で次の記録が始まったら、今の形から続ける。チェックを出している途中でも同じ
    @Test(arguments: [0.15, 0.35, 1.0, 1.35, 1.5]) func theNextRecordingContinuesFromHere(_ time: Double) {
        var motion = tab()
        motion.finish()
        step(&motion, time) { $0.advance($1) }
        let before = motion.pose(.right)
        motion.appear()
        motion.advance(0.004)
        let after = motion.pose(.right)
        #expect(abs(before.body.width - after.body.width) < 2 && abs(before.body.minX - after.body.minX) < 2 && abs(before.opacity - after.opacity) < 0.1)
        step(&motion, 1.5) { $0.advance($1) }
        #expect(motion.rested?.pose(.right) == .rest())
    }

    @Test func stoppingDrawsACheckAndLeaves() {
        var motion = tab()
        motion.finish()
        step(&motion, 0.6) { $0.advance($1) }
        let pose = motion.pose(.right)
        #expect(pose.check == 1 && pose.checkOpacity == 1 && pose.barOpacity == 0 && pose.body.width == 36)
        step(&motion, 1.3) { $0.advance($1) }
        #expect(motion.isGone && motion.pose(.right).opacity == 0)
        // 止めたのでなければ、チェックは出さない
        motion = tab()
        motion.leave()
        step(&motion, 0.3) { $0.advance($1) } _: { #expect($0.pose(.right).check == 0) }
        step(&motion, 0.5) { $0.advance($1) }
        #expect(motion.isGone)
    }

    /// 手の動く向きに、最大 18% 伸びる。止まると戻る
    @Test func theTabStretchesAlongTheHand() {
        var motion = tab { $0.isLoose = true; $0.hold(true) }
        for _ in 0..<30 {
            motion.track(CGVector(dx: -200, dy: 0), 1.0 / 60)
            motion.advance(1.0 / 60)
        }
        let fast = motion.pose(.right).bounds
        #expect(fast.width > 36 * 1.07 * 1.17 && fast.width < 36 * 1.07 * 1.19 && fast.height < 66 * 1.07)
        for _ in 0..<60 {
            motion.track(.zero, 1.0 / 60)
            motion.advance(1.0 / 60)
        }
        #expect(motion.speed == .zero && abs(motion.pose(.right).bounds.width - 36 * 1.07) < 0.1)
        // 真ん中から伸びるので、つかんだ所からずれない
        #expect(abs(fast.midX - 18) < 0.01 && abs(fast.midY - 33) < 0.01)
    }

    /// 伸びても縮んでも、ウインドウの余白（つかんでいる間は 16 pt）に収まる
    @Test func nothingIsCutOff() {
        var motion = tab { $0.isLoose = true; $0.expand(true); $0.hold(true) }
        for i in 0..<200 {
            motion.track(CGVector(dx: Double((i * 37) % 400 - 200), dy: Double((i * 91) % 400 - 200)), 1.0 / 60)
            motion.advance(1.0 / 60)
            #expect(CGRect(x: 0, y: 0, width: 36, height: 80).insetBy(dx: -16, dy: -16).contains(motion.pose(.right).bounds))
        }
        // 窓の枠は、どんな順に開け閉めしても、ウインドウの中にある
        for side in [EdgeSide.left, .right] {
            var window = EdgeWindowMotion(), seed: UInt64 = 7
            window.open()
            window.aim(Self.goal)
            for i in 0..<600 {
                seed = seed &* 6364136223846793005 &+ 1442695040888963407
                if i % 7 == 0 { (seed >> 33) % 2 == 0 ? window.open() : window.close() }
                window.advance(1.0 / 60)
                let shape = window.shape(Self.goal, anchor: Self.anchor, side: side)
                #expect(window.room(Self.goal, anchor: Self.anchor, side: side).contains(shape), "\(shape)")
            }
        }
    }

    @Test func theWindowGrowsFromBehindTheTab() {
        for side in [EdgeSide.left, .right] {
            var motion = EdgeWindowMotion()
            motion.open()
            motion.aim(Self.goal)
            motion.advance(0.004)
            let first = motion.shape(Self.goal, anchor: Self.anchor, side: side)
            #expect(first.width < 32 && first.height < 32 && abs(first.midY - Self.anchor) < 1)
            #expect(side == .right ? first.maxX > Self.goal.maxX + 30 : first.minX < Self.goal.minX - 30, "つまみの陰から出る")
            step(&motion, 1) { $0.advance($1) }
            #expect(motion.rested?.shape(Self.goal, anchor: Self.anchor, side: side) == Self.goal)
        }
    }

    /// 開く途中で閉じても、閉じる途中で開いても、形が跳ばない
    @Test(arguments: [0.03, 0.08, 0.15, 0.3]) func reversingContinuesFromHere(_ time: Double) {
        var motion = EdgeWindowMotion()
        motion.open()
        motion.aim(Self.goal)
        for turn in 0..<4 {
            step(&motion, time) { $0.advance($1) }
            let before = motion.shape(Self.goal, anchor: Self.anchor, side: .right)
            turn % 2 == 0 ? motion.close() : motion.open()
            motion.advance(0.004)
            let after = motion.shape(Self.goal, anchor: Self.anchor, side: .right)
            #expect(abs(before.width - after.width) < 14 && abs(before.height - after.height) < 14)
        }
        motion.close()
        step(&motion, 0.4) { $0.advance($1) }
        #expect(motion.isGone)
    }

    /// 答えだけの窓から全体へ。大きさが変わっても、ばねで続く
    @Test func theFrameMovesToANewSize() {
        let small = CGRect(x: 900, y: 450, width: 360, height: 120)
        var motion = EdgeWindowMotion()
        motion.open()
        motion.aim(small)
        step(&motion, 1) { $0.advance($1) }
        _ = motion.rest()
        motion.aim(Self.goal)
        #expect(motion.shape(Self.goal, anchor: Self.anchor, side: .right).height == 120)
        motion.advance(0.1)
        let middle = motion.shape(Self.goal, anchor: Self.anchor, side: .right)
        #expect(middle.height > 120 && middle.height < 420 && middle.maxX == Self.goal.maxX)
        step(&motion, 1) { $0.advance($1) }
        #expect(motion.rested?.shape(Self.goal, anchor: Self.anchor, side: .right) == Self.goal)
    }

    /// 動きを減らす設定では、形を変えずに濃さだけを変える
    @Test func reducedMotionChangesOnlyOpacity() {
        var motion = EdgeWindowMotion()
        motion.isReduced = true
        motion.open()
        motion.aim(Self.goal)
        motion.advance(0.05)
        #expect(motion.shape(Self.goal, anchor: Self.anchor, side: .right) == Self.goal && motion.pose(Self.goal, anchor: Self.anchor, side: .right).opacity < 1)
        step(&motion, 0.3) { $0.advance($1) }
        #expect(motion.rested != nil)
        motion.close()
        step(&motion, 0.2) { $0.advance($1) } _: { #expect($0.shape(Self.goal, anchor: Self.anchor, side: .right) == Self.goal) }
        #expect(motion.isGone)

        var tab = EdgeTabMotion()
        tab.isReduced = true
        tab.appear()
        tab.kick(.nod, 300)
        step(&tab, 0.3) { $0.advance($1) } _: { #expect($0.pose(.right).bounds == EdgeTabPose.rest().bounds) }
        #expect(tab.rested != nil && tab.pose(.right).opacity == 1)
        tab.finish()
        step(&tab, 2) { $0.advance($1) } _: { if !$0.isGone { #expect($0.pose(.right).bounds == EdgeTabPose.rest().bounds) } }
        #expect(tab.isGone)
    }

    /// 端は壁なので行き過ぎない。強く投げると早く当たる
    @Test func aThrownTabHitsTheWall() {
        let home = CGRect(x: 1400, y: 300, width: 36, height: 80), from = CGRect(x: 700, y: 380, width: 36, height: 80)
        let slow = EdgePlacement.impact(from: from, to: home), fast = EdgePlacement.impact(from: from, to: home, speed: 4000)
        #expect(slow.time > 0.1 && slow.time < 0.25 && fast.time < slow.time && fast.speed > slow.speed)
        for speed in [-3000.0, 0, 4000] {
            var time = 0.0
            while time < EdgePlacement.settleTime {
                #expect(EdgePlacement.settling(from: from, to: home, after: time, speed: speed).maxX <= home.maxX + 0.001)
                time += 1.0 / 120
            }
        }
        #expect(EdgePlacement.impact(from: home, to: home).time == 0)
    }

    // MARK: 縁を回る光

    @Test func theLightTurnsAndLands() {
        var light = EdgeLight()
        light.turn()
        step(&light, 3.2) { $0.advance($1) }
        #expect(abs(light.head - 3.04) < 0.01 && light.tail == EdgeLight.longest)
        light.land()
        var time = 0.0, tail = light.tail
        while light.isOn, time < 2 {
            light.advance(1.0 / 120)
            #expect(light.tail <= tail)
            tail = light.tail
            time += 1.0 / 120
        }
        #expect(time < 0.65, "\(time)")
        // 取り消しでは、頭は止まり、尾だけが縮む
        light.turn()
        step(&light, 0.7) { $0.advance($1) }
        let head = light.head
        light.fade()
        light.advance(0.1)
        #expect(light.head == head && light.tail > 0)
        step(&light, 0.3) { $0.advance($1) }
        #expect(!light.isOn && light.segments.allSatisfy { $0.to == $0.from })
    }

    /// 尾は頭から切れ目なく薄くなり、濃さの段が目に付かない
    @Test func theTailFadesWithoutSeams() {
        var light = EdgeLight()
        light.turn()
        step(&light, 1) { $0.advance($1) }
        let parts = light.segments, width = light.tail / Double(EdgeLight.parts)
        #expect(parts.allSatisfy { $0.to == light.head })
        let shown = (0..<EdgeLight.parts).map { band in
            let at = light.head - (Double(band) + 0.5) * width
            return 1 - parts.filter { $0.from < at }.reduce(1) { $0 * (1 - $1.opacity) }
        }
        #expect(abs(shown[0] - 1) < 0.001 && shown.last! < 0.05)
        #expect(zip(shown, shown.dropFirst()).allSatisfy { $0 > $1 && $0 - $1 < 0.14 }, "\(shown)")
    }

    /// 窓の側の真ん中から、時計回り。左の端では左右が逆になる
    @Test func theLightStartsBesideTheWindow() {
        for side in [EdgeSide.right, .left] {
            let path = Path(EdgeLight.path(in: CGSize(width: 36, height: 66), side: side)), start = path.trimmedPath(from: 0, to: 0.001).boundingRect, early = path.trimmedPath(from: 0.05, to: 0.06).boundingRect
            #expect(abs(start.midX - (side == .right ? 1 : 35)) < 0.1 && abs(start.midY - 33) < 0.2)
            #expect(early.midY < 33, "上へ向かう")
            #expect(path.boundingRect.width.rounded() == 34 && path.boundingRect.height.rounded() == 64)
        }
    }

    /// 何時間考えても、渡す動きは増えない
    @MainActor
    @Test func theLightIsLeftToCoreAnimation() {
        let ring = EdgeLightRing.Layers()
        ring.frame = CGRect(x: 0, y: 0, width: 36, height: 66)
        ring.layoutSubtreeIfNeeded()
        for _ in 0..<50 {
            ring.follow(.turning)
            #expect(ring.isTurning)
            ring.follow(.landing)
        }
        ring.follow(.turning)
        let parts = ring.layer?.sublayers ?? []
        #expect(parts.count == EdgeLight.parts && parts.allSatisfy { ($0.animationKeys()?.count ?? 0) <= 4 })
        ring.follow(.off)
        #expect(!ring.isTurning)
        ring.isCalm = true
        ring.follow(.turning)
        #expect(!ring.isTurning && (parts[0] as? CAShapeLayer)?.opacity ?? 0 > 0.3, "動きを減らす設定では、回さずに明るくする")
    }
}

/// 動いている間に、別のことが起きる
@MainActor
@Suite(.serialized) struct EdgeInterruptionTests {
    private func pause(_ ms: Int) async { try? await Task.sleep(for: .milliseconds(ms)) }

    /// 開く途中で離れる・つかむ・消す
    @Test(arguments: ["離れる", "つかむ", "消す"], [30, 120, 260]) func openingIsInterrupted(_ event: String, _ ms: Int) async {
        let bench = EdgeBench(), dock = bench.dock()
        defer { dock.removeFromScreen() }
        dock.show()
        let onTab = CGPoint(x: dock.tabFrame.midX, y: dock.tabFrame.maxY - 20)
        bench.point(dock, at: onTab, for: 0.13)
        await pause(ms)
        switch event {
        case "離れる":
            bench.point(dock, at: .zero, for: 0.5)
            #expect(dock.hover.stage == .closed)
        case "つかむ":
            dock.pressed()
            bench.pointer.x -= 300
            dock.dragged()
            #expect(!dock.windowPanel.isVisible && dock.state.shown == .closed, "つかんだら、窓はすぐ消える")
            dock.released()
            bench.land(dock)
            #expect(dock.hover.stage == .open)
            dock.close()
        default: dock.hide(isDone: true)
        }
        #expect(await EdgeBench.wait { !dock.windowPanel.isVisible && dock.state.shown == .closed })
        if event == "消す" { #expect(await EdgeBench.wait { !dock.tabPanel.isVisible }) }
        #expect(await dock.rest(), "落ち着いたら時計を止める")
    }

    /// 閉じる途中で答えが届いたら、そこから答えの窓に変わる。もう一度載せたら、そこから開く
    @Test func closingIsInterrupted() async {
        let bench = EdgeBench(), dock = bench.dock()
        defer { dock.removeFromScreen() }
        dock.show()
        dock.setPinned(true)
        #expect(await dock.rest())
        dock.close()
        await pause(60)
        #expect(dock.state.shown == .open)
        dock.peek(for: 9)
        #expect(dock.state.shown == .peek && dock.windowPanel.isVisible)
        #expect(await dock.rest())
        #expect(dock.windowPanel.isVisible && dock.windowPanel.frame == dock.windowFrame)
        dock.endPeek()
        await pause(60)
        bench.point(dock, at: CGPoint(x: dock.tabFrame.midX, y: dock.tabFrame.maxY - 20), for: 0.13)
        #expect(await dock.rest())
        #expect(dock.state.shown == .open && dock.windowPanel.frame == dock.windowFrame)
    }

    /// つかんでいる間に、答えが届く・記録が止まる・画面が外れる
    @Test func draggingIsInterrupted() async {
        let bench = EdgeBench(), dock = bench.dock()
        defer { dock.removeFromScreen() }
        bench.screens = [EdgeBench.main, EdgeBench.second]
        dock.show()
        dock.think(true)
        bench.pointer = CGPoint(x: dock.tabFrame.midX, y: dock.tabFrame.maxY - 20)
        dock.pressed()
        bench.pointer.x -= 400
        dock.dragged()
        dock.think(false, arrived: true)
        dock.peek(for: 9)
        #expect(dock.hover.stage == .closed && dock.state.light.phase == .landing)
        bench.screens = [EdgeBench.main]
        NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.03))
        dock.dragged()
        dock.hide()
        #expect(await EdgeBench.wait { !dock.tabPanel.isVisible && !dock.isMoving })
        dock.show()
        #expect(EdgeBench.main.visible.contains(dock.tabFrame) && dock.state.light.phase == .off)
    }

    /// 光が回っている間に、答えと次の質問が続けて届く
    @Test func theLightFollowsTheQuestions() async {
        let bench = EdgeBench(), dock = bench.dock()
        defer { dock.removeFromScreen() }
        dock.show()
        dock.think(true)
        #expect(dock.state.light.phase == .turning)
        dock.think(true, arrived: true)
        #expect(dock.state.light.phase == .turning, "次の質問を考えている間は、回り続ける")
        dock.think(false, arrived: true)
        dock.think(true)
        #expect(dock.state.light.phase == .turning)
        dock.think(false)
        #expect(dock.state.light.phase == .fading)
        // つまみが見えない間は回さない。次に出たときに、まだ考えていれば回す
        dock.think(true)
        dock.hide()
        #expect(await EdgeBench.wait { !dock.tabPanel.isVisible })
        #expect(dock.state.light.phase == .off)
        dock.show()
        #expect(dock.state.light.phase == .turning)
        #expect(await dock.rest(), "回っている間も、アプリの時計は止める")
    }

    /// 枠が広がる途中では、まだ見えていないボタンは押せない
    @Test func unseenButtonsCannotBePressed() async throws {
        let bench = EdgeBench(), dock = bench.dock()
        defer { dock.removeFromScreen() }
        dock.show()
        var presses = 0
        dock.setContent(tab: Color.clear, window: Button { presses += 1 } label: { Color.red.frame(width: 360, height: 300) }.buttonStyle(.plain))
        dock.setPinned(true)
        let window = dock.windowPanel
        func click(_ point: CGPoint) throws {
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                window.sendEvent(try #require(NSEvent.mouseEvent(with: type, location: window.convertPoint(fromScreen: point), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                                 windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)))
            }
        }
        let goal = dock.windowFrame, far = CGPoint(x: goal.minX + 20, y: goal.minY + 20)
        #expect(window.frame.contains(goal), "ウインドウは、始めから最後の大きさ")
        try click(far)
        await pause(40)
        #expect(presses == 0)
        #expect(await dock.rest())
        try click(far)
        #expect(await EdgeBench.wait { presses == 1 })
    }

    /// 端へ飛んでいる途中でもう一度つかむ
    @Test func aFlyingTabIsCaught() async {
        let bench = EdgeBench(), dock = bench.dock()
        defer { dock.removeFromScreen() }
        dock.show()
        bench.pointer = CGPoint(x: dock.tabFrame.midX, y: dock.tabFrame.maxY - 20)
        bench.drag(dock, to: CGPoint(x: EdgeBench.main.frame.midX - 100, y: bench.pointer.y))
        bench.now += 0.3
        dock.settle()
        let place = dock.tabFrame
        dock.pressed()
        #expect(dock.tabFrame == place)
        await pause(60)
        #expect(dock.tabFrame == place && dock.hover.isDragging)
        dock.released()
        bench.land(dock)
        #expect(await dock.rest())
        #expect(dock.hover.stage == .open)
    }

    /// 数時間の録音で、開け閉めを繰り返しても、層も時計も増えない
    @Test func nothingPilesUp() async {
        let bench = EdgeBench(), dock = bench.dock()
        defer { dock.removeFromScreen() }
        func count(_ layer: CALayer?) -> Int { layer.map { 1 + ($0.sublayers ?? []).map(count).reduce(0, +) } ?? 0 }
        dock.show()
        var first = 0
        for i in 0..<12 {
            dock.think(true)
            dock.setPinned(true)
            await pause(30)
            dock.think(false, arrived: i % 2 == 0)
            dock.close()
            await pause(30)
            if i == 2 { first = count(dock.tabPanel.contentView?.layer) + count(dock.windowPanel.contentView?.layer) }
        }
        #expect(await EdgeBench.wait { !dock.isMoving && !dock.windowPanel.isVisible })
        #expect(count(dock.tabPanel.contentView?.layer) + count(dock.windowPanel.contentView?.layer) <= first)
    }
}

/// 窓の中の動き
@MainActor
@Suite(.serialized) struct EdgeRevealTests {
    @Test func 変わっていない字は動かさない() {
        var ink = FreshInk("来週の月曜に")
        #expect(ink.fresh(at: 0).isEmpty, "初めから出ている字は動かさない")
        ink.set("来週の火曜に送ります", at: 10)
        #expect(ink.fresh(at: 10).map(\.index).sorted() == [3, 6, 7, 8, 9])
        for i in [0, 1, 2, 4, 5] { #expect(ink.opacity(i, at: 10) == 1) }
        #expect(ink.opacity(3, at: 10) == 0 && ink.opacity(3, at: 10.12) > 0.5)
        #expect(ink.fresh(at: 10.6).isEmpty)
    }

    @Test func 途中で文が変わっても出ている字は続きから濃くなる() {
        var ink = FreshInk("")
        ink.set("あい", at: 0)
        let before = ink.opacity(0, at: 0.1)
        ink.set("ああい", at: 0.1)
        #expect(ink.opacity(0, at: 0.1) == before || ink.opacity(1, at: 0.1) == before)
        // まとめて届いても、待たせるのは 0.3 秒まで
        var many = FreshInk("")
        many.set(String(repeating: "字", count: 200), at: 0)
        #expect(many.births.max()! <= FreshInk.longest && many.fresh(at: 0.55).isEmpty)
    }

    @Test func 緑の印は出た字のすぐ後ろを進む() {
        var ink = FreshInk("では")
        ink.set("では明日まで", at: 0)
        #expect(ink.markIndex(at: -0.01) == 1)
        #expect(ink.markIndex(at: 0.05) == 3)
        #expect(ink.markIndex(at: 1) == 5)
    }

    @Test func どの動きも終わりには落ち着いた形になる() {
        #expect(EdgeReveal.openingRow(5, EdgeReveal.openingTime) == EdgeLook())
        #expect(EdgeReveal.opening(1, 0) == 0 && EdgeReveal.opening(EdgeReveal.rowOrder(9), EdgeReveal.openingTime) == 1)
        for delay in [EdgeReveal.wipeDelays.headline, EdgeReveal.wipeDelays.points] { #expect(EdgeReveal.wipe(delay + EdgeReveal.wipeTime, after: delay).wipe > 0.999 && EdgeReveal.wipe(delay, after: delay).wipe == 0) }
        #expect(EdgeReveal.flight(0).share == 0 && EdgeReveal.flight(0.38).share == 1 && EdgeReveal.flight(0.19).lift > 9)
        #expect(EdgeReveal.header(0) == EdgeLook() && EdgeReveal.header(1).opacity == 0)
        for order in 0..<2 { #expect(EdgeReveal.confirmButton(0, order).opacity == 0 && EdgeReveal.confirmButton(1, order).opacity == 1) }
        // 動きを減らす設定では、位置と大きさを変えない
        #expect(EdgeReveal.confirmButton(0.5, 0).calm.scale == 1 && EdgeReveal.openingRow(0, 0.1).calm.y == 0)
    }

    @Test func 前の行を並べ直しても動かさない() {
        func place(_ id: Int, _ speaker: Utterance.Speaker = .others) -> TranscriptPlace {
            TranscriptPlace(item: .row(TranscriptRow(utterance: Utterance(id: id, speaker: speaker, start: Double(id), end: Double(id) + 1, text: "文 \(id)"), showsSpeaker: true)))
        }
        func draft(_ id: Int, _ text: String, _ speaker: Utterance.Speaker = .others) -> TranscriptPlace {
            let drafts = MeetingDrafts()
            drafts.show([DraftSpan(id: id, start: 90, end: 91, text: text)], for: speaker)
            return TranscriptPlace(item: .draft(drafts.rows[0], showsSpeaker: false))
        }
        let arrivals = TranscriptArrivals(), old = (0..<3).map { place($0) }, line = draft(1, "途中の")
        arrivals.note(old, isStill: false)
        #expect(!arrivals.isNew(old[2].id), "窓を開いたときの行")
        arrivals.note(old + [line], isStill: false)
        #expect(arrivals.isNew(line.id))
        arrivals.note(old + [place(3)], isStill: false)
        #expect(!arrivals.isNew(place(3).id) && arrivals.draft(of: place(3).id) == "途中の", "仮の文から替わった行は、違う字だけを動かす")
        arrivals.note(old + [place(3), place(4, .me)], isStill: false)
        #expect(arrivals.isNew(place(4).id))
        arrivals.note(old + [place(3), place(4, .me), place(5)], isStill: true)
        #expect(!arrivals.isNew(place(5).id), "読み返している間")
    }

    /// 話している途中の文が出ていなかった発言には、途中の印を出さない
    @Test func 仮の文がなかった発言に途中の印を出さない() {
        func hasMark(after draft: String, isCompact: Bool = false) -> Bool {
            func veils(_ view: NSView) -> [FreshInkVeil.Veil] { ((view as? FreshInkVeil.Veil).map { [$0] } ?? []) + view.subviews.flatMap(veils) }
            let row = TranscriptRow(utterance: Utterance(id: 9, speaker: .others, start: 1, end: 2, text: "来週の火曜です。"), showsSpeaker: true)
            let host = NSHostingView(rootView: TranscriptItemView(place: TranscriptPlace(item: .row(row)), draft: draft).frame(width: 360).environment(\.isCompactTranscript, isCompact))
            let window = NSWindow(contentRect: NSRect(x: -30000, y: -30000, width: 360, height: 100), styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            defer { window.orderOut(nil) }
            window.orderFrontRegardless()
            host.layoutSubtreeIfNeeded()
            CATransaction.flush()
            return veils(host).contains { $0.layer?.sublayers?.contains { $0.zPosition == 1 && !$0.isHidden } == true }
        }
        #expect(!hasMark(after: "") && hasMark(after: "来週の"))
        #expect(!hasMark(after: "来週の", isCompact: true), "端の窓では、印を出さない")
    }

    /// 場所が足りないときは下のものから縮め、縮めない部品と、決めた 1 行目は残す
    @Test func 答えの元は長い答えと警告の下でも隠れない() {
        final class Heights { var all: [String: CGFloat] = [:] }
        func heights(warnings: CGFloat, answer: CGFloat, next: CGFloat = 0) -> [String: CGFloat] {
            let seen = Heights()
            func part(_ name: String, _ height: CGFloat) -> some View { Color.clear.frame(height: height).onGeometryChange(for: CGFloat.self) { $0.size.height } action: { seen.all[name] = $0 } }
            func scroll(_ name: String, _ height: CGFloat) -> some View {
                SqueezedScroll { Color.clear.frame(height: height) }.onGeometryChange(for: CGFloat.self) { $0.size.height } action: { seen.all[name] = $0 }.squeezes(least: 32)
            }
            let host = NSHostingView(rootView: Squeeze(limit: 204) {
                if warnings > 0 { scroll("警告", warnings) }
                AnyView(Squeeze {
                    part("質問", 28)
                    scroll("答え", answer)
                    part("元", 40)
                    if next > 0 { part("次", next) }
                }).squeezes()
            }.onGeometryChange(for: CGFloat.self) { $0.size.height } action: { seen.all["全体"] = $0 }.frame(width: 360, height: 420, alignment: .top))
            host.frame = CGRect(x: 0, y: 0, width: 360, height: 420)
            let window = NSWindow(contentRect: NSRect(x: -30000, y: -30000, width: 360, height: 420), styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            return seen.all.mapValues { $0.rounded() }
        }
        #expect(heights(warnings: 0, answer: 60) == ["質問": 28, "答え": 60, "元": 40, "全体": 128], "足りるときは縮めない")
        #expect(heights(warnings: 0, answer: 300) == ["質問": 28, "答え": 136, "元": 40, "全体": 204])
        #expect(heights(warnings: 100, answer: 300, next: 38) == ["警告": 66, "質問": 28, "答え": 32, "元": 40, "次": 38, "全体": 204], "1 行目は残す")
        #expect(heights(warnings: 40, answer: 300) == ["警告": 40, "質問": 28, "答え": 96, "元": 40, "全体": 204], "低い部品はそのまま")
        #expect(heights(warnings: 100, answer: 300, next: 90)["全体"] == 204, "残す分が多すぎても、決めた高さを超えない")
    }

    @Test func 新しい字だけを覆う() {
        let veil = FreshInkVeil.Veil("来週"), rects = (0..<4).map { CGRect(x: Double($0) * 14, y: 0, width: 14, height: 16) }
        veil.show("来週", Array(rects.prefix(2)), [], .white, isStill: false)
        #expect(veil.count == 0)
        veil.show("来週まで", rects, [], .white, isStill: false)
        #expect(veil.count == 2)
        veil.show("来週までに", rects, [], .white, isStill: true)
        #expect(veil.count == 0)
    }
}
