import SwiftUI

/// `--snapshot フォルダ --only motion` で書き出す、端のつまみと窓の、動いている途中の形。左から右へ、時刻の順に並べる。
/// 画面で動かすものと同じ計算（EdgeTabMotion など）を、決めた時刻まで進めて描く
@MainActor
enum EdgeMotionSnapshot {
    typealias Render = @MainActor (_ view: AnyView, _ name: String, _ size: NSSize) async -> Void
    private typealias Samples = SnapshotSamples.Meetings

    static func run(_ render: Render) async {
        for side in [EdgeSide.right, .left] {
            let suffix = side == .left ? "-left" : ""
            await render(tabs(appearing(), side), "motion-start" + suffix, tabSize)
            await render(tabs(finishing(), side), "motion-stop" + suffix, tabSize)
            await render(tabs(thinking(side), side), "motion-light" + suffix, tabSize)
            await render(grabbing(side), "motion-grab" + suffix, NSSize(width: 520, height: 300))
            await render(opening(side), "motion-open" + suffix, windowsSize(8))
            await render(answering(side), "motion-answer" + suffix, windowsSize(8))
            await render(confirming(side), "motion-confirm" + suffix, windowsSize(4))
        }
        await render(writing(), "motion-text", windowsSize(6))
        await render(marking(), "motion-question", windowsSize(4))
    }

    // MARK: 窓

    private struct WindowFrame {
        var time: Double
        var moments: [EdgeReveal.Kind: Double] = [:]
        var pose = EdgeWindowPose.rest
        var isConfirming = false
        var cues: [MeetingCue] = []
        /// 話している文と、その前の文
        var draft: (old: String, new: String)?
        /// 最後の発言。質問の印を見るとき
        var last: String?
    }

    private static let cell = NSSize(width: 446, height: 470)
    private static func windowsSize(_ count: Int) -> NSSize { NSSize(width: cell.width * Double(min(4, count)), height: cell.height * Double((count + 3) / 4)) }

    private static func windows(_ frames: [WindowFrame], _ side: EdgeSide) -> AnyView {
        let columns = Array(repeating: GridItem(.fixed(cell.width), spacing: 0), count: min(4, frames.count))
        return AnyView(LazyVGrid(columns: columns, spacing: 0) {
            ForEach(Array(frames.enumerated()), id: \.offset) { _, frame in window(frame, side) }
        }
        .frame(width: windowsSize(frames.count).width, height: windowsSize(frames.count).height).background(SnapshotWallpaper()))
    }

    private static func window(_ frame: WindowFrame, _ side: EdgeSide) -> some View {
        let live = Samples.meeting(stage: .recording), store = {
            var content = Samples.content(minutes: false)
            if let last = frame.last { content.utterances.append(Utterance(id: 9000, speaker: .others, start: 9000, end: 9006, text: last)) }
            return MeetingStore(preview: [(live, content)])
        }()
        let controller = MeetingController(preview: .recording, meetingID: live.id, startedAt: Date().addingTimeInterval(-754)), model = MeetingWindowModel(), answers = MeetingWindowAnswers()
        (controller.levels.me, controller.levels.others) = (0.1, 0.62)
        model.start = controller.startedAt
        model.isConfirming = frame.isConfirming
        if let draft = frame.draft { controller.drafts.show([DraftSpan(id: 1, start: 9000, end: 9002, text: draft.new)], for: .others) }
        let link = MeetingCueLink(SnapshotCues.cues(live, frame.cues), to: answers) {}
        let state = EdgeDock.State(side: side, shown: .open, isExpanded: true)
        let tab = tab(TabFrame(time: 0, motion: resting(expanded: true), isExpanded: true), side, controller, model).padding(.top, MeetingWindowView.header)
        return HStack(alignment: .top, spacing: EdgePlacement.gap) {
            if side == .left { tab }
            EdgeWindow(pose: frame.pose) { MeetingWindowView(controller: controller, model: model, answers: answers, store: { store }) }
            if side == .right { tab }
        }
        .environmentObject(state)
        .environment(\.edgeMoments, frame.moments)
        .environment(\.draftBefore, frame.draft?.old)
        .padding(.horizontal, EdgePlacement.edge)
        .padding(.top, 12)
        .frame(width: cell.width, height: cell.height, alignment: side == .right ? .topTrailing : .topLeading)
        .overlay(alignment: .bottom) { Text(String(format: "%.2f", frame.time)).font(.system(size: 12)).foregroundStyle(.white).padding(.bottom, 8) }
        // つなぎ役は、描き終わるまで残す
        .background(Color.clear.onDisappear { withExtendedLifetime(link) {} })
    }

    private static func opening(_ side: EdgeSide) -> AnyView {
        let goal = CGRect(x: 0, y: 0, width: EdgeWindowMetrics.width, height: MeetingWindowView.height), anchor = goal.maxY - MeetingWindowView.header - EdgeTabMetrics.height / 2
        return windows([0.03, 0.07, 0.12, 0.18, 0.25, 0.33, 0.45, 0.8].map { time in
            var motion = EdgeWindowMotion()
            motion.open()
            motion.aim(goal)
            for _ in 0..<Int((time / EdgeEase.tick).rounded()) { motion.advance(EdgeEase.tick) }
            return WindowFrame(time: time, moments: [.opening: time], pose: motion.pose(goal, anchor: anchor, side: side), cues: [SnapshotCues.brochures])
        }, side)
    }

    /// 質問を送って、答えが届くまで
    private static func answering(_ side: EdgeSide) -> AnyView {
        var asked = SnapshotCues.thinking
        asked.question = SnapshotCues.brochures.question
        func height(_ time: Double, from: Double, to: Double) -> Double {
            var spring = EdgeSpring(from, 0.36, 0.86)
            spring.go(to)
            for _ in 0..<Int((time / EdgeEase.tick).rounded()) { spring.step(EdgeEase.tick) }
            return spring.value
        }
        return windows([0.08, 0.2, 0.32].map { WindowFrame(time: $0, moments: [.sending: $0, .thinking: $0, .place: height($0, from: 38, to: 64)], cues: [asked]) }
            + [0.06, 0.18, 0.3, 0.42, 0.8].map { WindowFrame(time: $0, moments: [.answer: $0, .place: height($0, from: 64, to: 116)], cues: [SnapshotCues.brochures]) }, side)
    }

    private static func confirming(_ side: EdgeSide) -> AnyView {
        windows([0.05, 0.12, 0.2, 0.5].map { time in
            var share = EdgeSpring(0, 0.3, 0.82)
            share.go(1)
            for _ in 0..<Int((time / EdgeEase.tick).rounded()) { share.step(EdgeEase.tick) }
            return WindowFrame(time: time, moments: [.confirming: share.value], isConfirming: true, cues: [SnapshotCues.brochures])
        }, side)
    }

    private static func writing() -> AnyView {
        let old = t("では、来週の月曜までに", "Then by next Monday"), new = t("では、来週の月曜までに原稿をまとめて、火曜に印刷所へ", "Then by next Monday I’ll finish the copy and send it to")
        return windows([0.03, 0.09, 0.15, 0.24, 0.35, 0.6].map { WindowFrame(time: $0, moments: [.ink: $0], draft: (old, new)) }, .right)
    }

    /// 答えた質問に、緑の地が付くまで
    private static func marking() -> AnyView {
        let question = SnapshotCues.brochures.question, said = t("ありがとうございます。" + question, "Thank you. " + question)
        return windows([0.05, 0.12, 0.25, 0.5].map { WindowFrame(time: $0, moments: [.answer: $0], cues: [SnapshotCues.brochures], last: said) }, .right)
    }

    // MARK: つまみ

    private struct TabFrame {
        var time: Double
        var motion: EdgeTabMotion
        var light = EdgeLight()
        var isExpanded = false
    }

    private static let tabSize = NSSize(width: 8 * 84, height: 130)

    private static func meeting(voice: Bool = true) -> (MeetingController, MeetingWindowModel) {
        let controller = MeetingController(preview: .recording, meetingID: UUID(), startedAt: Date().addingTimeInterval(-754)), model = MeetingWindowModel()
        (controller.levels.me, controller.levels.others) = (0.1, voice ? 0.62 : 0)
        model.start = controller.startedAt
        return (controller, model)
    }

    /// times の時刻まで進めた形。events は、その時刻に起きること
    private static func film(_ start: EdgeTabMotion, _ times: [Double], events: [(at: Double, change: (inout EdgeTabMotion) -> Void)] = []) -> [TabFrame] {
        var motion = start, time = 0.0, left = events
        return times.map { goal in
            while time < goal - 0.0001 {
                while let next = left.first, next.at <= time { next.change(&motion); left.removeFirst() }
                motion.advance(EdgeEase.tick)
                time += EdgeEase.tick
            }
            return TabFrame(time: goal, motion: motion)
        }
    }

    private static func resting(expanded: Bool = false) -> EdgeTabMotion {
        var motion = EdgeTabMotion()
        motion.appear()
        motion.expand(expanded)
        motion.settle()
        return motion
    }

    private static func appearing() -> [TabFrame] {
        var motion = EdgeTabMotion()
        motion.appear()
        return film(motion, [0.03, 0.07, 0.12, 0.18, 0.26, 0.34, 0.46, 0.8])
    }

    private static func finishing() -> [TabFrame] {
        film(resting(expanded: true), [0.04, 0.12, 0.22, 0.32, 0.5, 1.3, 1.42, 1.55], events: [(0, { $0.finish() })])
    }

    private static func thinking(_ side: EdgeSide) -> [TabFrame] {
        var light = EdgeLight(), time = 0.0
        light.turn()
        return film(resting(), [0.06, 0.2, 0.4, 0.7, 1.0, 1.3, 1.42, 1.56], events: [
            (0, { $0.kick(.nod, -340); $0.shut() }), (1.3, { $0.kick(.pop, 10) }),
        ]).map { frame in
            while time < frame.time - 0.0001 {
                if time >= 1.3 { light.land() }
                light.advance(EdgeEase.tick)
                time += EdgeEase.tick
            }
            var frame = frame
            frame.light = light
            return frame
        }
    }

    private static func tabs(_ frames: [TabFrame], _ side: EdgeSide) -> AnyView {
        let (controller, model) = meeting()
        return AnyView(HStack(spacing: 0) {
            ForEach(Array(frames.enumerated()), id: \.offset) { _, frame in
                VStack(spacing: 6) {
                    tab(frame, side, controller, model).padding(side == .right ? .trailing : .leading, EdgePlacement.edge)
                        .padding(.top, 8).frame(width: 80, height: 104, alignment: side == .right ? .topTrailing : .topLeading)
                    Text(String(format: "%.2f", frame.time)).font(.system(size: 10)).foregroundStyle(.white)
                }
                .frame(width: 84)
                // 画面の端
                .clipped()
                .overlay(alignment: side == .right ? .trailing : .leading) { Rectangle().fill(.black.opacity(0.4)).frame(width: 1) }
            }
        }
        .frame(width: tabSize.width, height: tabSize.height).background(SnapshotWallpaper()))
    }

    private static func tab(_ frame: TabFrame, _ side: EdgeSide, _ controller: MeetingController, _ model: MeetingWindowModel) -> some View {
        let state = EdgeDock.State(side: side, shown: .closed, isExpanded: frame.isExpanded, touch: .none, light: frame.light)
        return EdgeTab(state: state, pose: frame.motion.pose(side), side: side) { MeetingTabContent(controller: controller, model: model) }.environmentObject(state)
    }

    /// つかんで、向かいの端の近くで離す
    private static func grabbing(_ side: EdgeSide) -> AnyView {
        let (controller, model) = meeting(), width = 520.0, size = CGSize(width: 36, height: 80), dir = side == .right ? 1.0 : -1
        let start = CGRect(origin: CGPoint(x: side == .right ? width - 40 : 4, y: 200), size: size)
        // 手の動き。0.35 秒で、向かいの端の近くまで
        func hand(_ t: Double) -> CGRect { start.offsetBy(dx: -dir * 380 * EdgeEase.clamp(t / 0.35), dy: -90 * sin(EdgeEase.clamp(t / 0.35) * .pi / 2)) }
        var motion = resting(expanded: true), place = start, time = 0.0, hasHit = false, frames: [(Double, EdgeTabMotion, CGRect)] = []
        motion.hold(true)
        motion.isLoose = true
        let home = CGRect(x: side == .right ? 4 : width - 40, y: 110, width: 36, height: 80), let_go = 0.35
        var speed = 0.0
        for goal in [0.04, 0.12, 0.22, 0.34, 0.39, 0.45, 0.5, 0.62] {
            while time < goal - 0.0001 {
                let old = place
                time += EdgeEase.tick
                if time < let_go {
                    place = hand(time)
                    speed = motion.speed.dx
                } else {
                    motion.hold(false)
                    let from = hand(let_go), impact = EdgePlacement.impact(from: from, to: home, speed: speed)
                    place = EdgePlacement.settling(from: from, to: home, after: time - let_go, speed: speed)
                    if !hasHit, time - let_go >= impact.time {
                        hasHit = true
                        motion.isLoose = false
                        motion.hit(impact.speed)
                    }
                }
                motion.track(CGVector(dx: place.minX - old.minX, dy: place.minY - old.minY), EdgeEase.tick)
                motion.advance(EdgeEase.tick)
            }
            frames.append((goal, motion, place))
        }
        let landing = side == .right ? EdgeSide.left : .right
        return AnyView(ZStack(alignment: .topLeading) {
            SnapshotWallpaper()
            // 重なるので、離すまでと離した後を、上下の段に分ける
            ForEach(Array(frames.enumerated()), id: \.offset) { i, frame in
                let row = i < 4 ? -100.0 : 40.0, spread = i < 4 ? 0 : dir * 50 * Double(i - 4)
                tab(TabFrame(time: frame.0, motion: frame.1, isExpanded: true), frame.0 < let_go ? side : landing, controller, model)
                    .overlay(alignment: .bottom) { Text(String(format: "%.2f", frame.0)).font(.system(size: 10)).foregroundStyle(.white).fixedSize().offset(y: 16) }
                    .offset(x: frame.2.minX + spread, y: frame.2.minY + row)
            }
        }
        .frame(width: width, height: 300))
    }
}
