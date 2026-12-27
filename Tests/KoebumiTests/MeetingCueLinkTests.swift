import AppKit
import Combine
import SwiftUI
import Testing
@testable import Koebumi

/// 質問に答える部品を、端の窓と右の列につなぐ所
@MainActor
@Suite(.serialized) struct MeetingCueLinkTests {
    init() { TestHome.use() }

    private typealias Stage = MeetingCuesTests.Stage

    static func make(_ bench: EdgeBench, _ cues: MeetingCues, front: @escaping @MainActor () -> Bool = { false }) -> (MeetingIndicatorController, MeetingController) {
        let meeting = Meeting(start: Date().addingTimeInterval(-60), kind: .online, stage: .recording)
        let store = MeetingStore(preview: [(meeting, MeetingContent(utterances: EdgeDemo.utterances(3)))])
        let controller = MeetingController(preview: .recording, meetingID: meeting.id, startedAt: meeting.start)
        let indicator = MeetingIndicatorController(controller: controller, settings: SettingsStore(preview: AppSettings()), navigation: Navigation(), store: { store },
                                                   dock: EdgeDock(bench.environment()), isPageInFront: front, stop: {}, open: {})
        indicator.update()
        let start = ContinuousClock.now
        indicator.connect(cues, now: { start + .seconds(bench.now) })
        return (indicator, controller)
    }

    /// つなぎ役は、変わった次の回で窓に渡す
    private func settle() async throws { try await Task.sleep(for: .milliseconds(80)) }

    @Test func オンとオフで窓の中身と送信が合う() async throws {
        let stage = try await Stage(isOn: false), (indicator, _) = Self.make(EdgeBench(), stage.cues), answers = indicator.answers
        defer { indicator.dock.removeFromScreen() }
        await stage.begin()
        stage.say("月額はいくらですか", at: 0)
        try await settle()
        #expect(answers.asking == nil && answers.notice == nil && answers.answer == nil && stage.answers.requests.isEmpty, "オフなら書き起こしだけ")
        #expect(answers.chat.isEmpty && !answers.isSending)

        stage.cues.setOn(true)
        await MeetingCuesTests.wait { stage.cues.preparation == .ready && answers.asking?.problem == nil && answers.asking != nil }
        #expect(await EdgeBench.wait { answers.isSending && answers.chat.isEmpty }, "送っているだけの間は、待っているとは出さない")
        stage.say("月額はいくらですか", at: 10)
        try await stage.sent(1)
        stage.answers.answer(0, .answered("1,200 円です。"))
        #expect(await EdgeBench.wait { answers.answer != nil && indicator.dock.state.shown == .peek }, "閉じていれば、答えだけの窓が出る")

        stage.cues.setOn(false)
        #expect(await EdgeBench.wait { answers.asking == nil && answers.answer == nil && answers.chat.isEmpty && indicator.dock.state.shown == .closed })
        #expect(!answers.isSending)
        stage.say("初期費用はいくらですか", at: 20)
        try await settle()
        #expect(stage.answers.requests.count == 1, "オフにした後は送らない")

        stage.cues.setOn(true)
        #expect(await EdgeBench.wait { answers.asking != nil })
        try await settle()
        #expect(answers.answer == nil, "オンに戻しても、前の答えをまた出さない")
    }

    @Test func 次の会議に前の答えを混ぜない() async throws {
        let stage = try await Stage(), (indicator, _) = Self.make(EdgeBench(), stage.cues), answers = indicator.answers
        defer { indicator.dock.removeFromScreen() }
        await stage.begin()
        stage.say("月額はいくらですか", at: 0)
        try await stage.sent(1)
        stage.answers.answer(0, .answered("1,200 円です。"))
        #expect(await EdgeBench.wait { answers.answer != nil })
        stage.say("解約はいつまでですか", at: 10)
        try await stage.sent(2)
        stage.cues.end()
        try await settle()
        #expect(answers.answer != nil, "窓が消えていく間は、そのまま見せる")
        await stage.begin()
        stage.answers.answer(1, .answered("月末までです。"))
        #expect(await EdgeBench.wait { answers.answer == nil })
        try await settle()
        #expect(answers.answer == nil && stage.cues.shown.isEmpty)
    }

    @Test func 設定で消すと閉じた窓に答えを出さない() async throws {
        let stage = try await Stage(), (indicator, _) = Self.make(EdgeBench(), stage.cues)
        defer { indicator.dock.removeFromScreen() }
        stage.settings.settings.meetingCueGlance = false
        await stage.begin()
        stage.say("月額はいくらですか", at: 0)
        try await stage.sent(1)
        stage.answers.answer(0, .answered("1,200 円です。"))
        #expect(await EdgeBench.wait { indicator.answers.answer != nil })
        #expect(indicator.dock.state.shown == .closed, "開いた窓でだけ読める")
    }

    static func partial(_ text: String, error: String? = nil) -> CueOutcome {
        CueOutcome(isQuestion: true, text: text, firstLine: 0.5, completed: error == nil ? nil : 1, error: error)
    }

    /// 途中まで出ていた答えを送り直すと、番号は同じでも、また端の窓に出す
    @Test(arguments: [false, true]) func 送り直した答えも窓に出す(isByRetry: Bool) async throws {
        let stage = try await Stage(), (indicator, _) = Self.make(EdgeBench(), stage.cues), answers = indicator.answers
        defer { indicator.dock.removeFromScreen() }
        await stage.begin()
        stage.say("月額はいくらですか", at: 0)
        try await stage.sent(1)
        stage.answers.progress(0, Self.partial("1,200 円です。\n初期費用は"))
        #expect(await EdgeBench.wait { answers.answer != nil })
        if isByRetry {
            stage.answers.answer(0, Self.partial("1,200 円です。\n初期費用は", error: "通信が切れました"))
            await MeetingCuesTests.wait { stage.cues.shown.first?.state == .finished }
            stage.cues.retry(try #require(stage.cues.shown.first).id)
        } else {
            stage.settings.settings.meetingCueGeneral = true
        }
        try await stage.sent(2)
        #expect(await EdgeBench.wait { answers.answer == nil && indicator.dock.state.shown == .closed })
        stage.answers.answer(1, .answered("1,200 円です。"))
        #expect(await EdgeBench.wait { answers.answer != nil && indicator.dock.state.shown == .peek })
    }

    /// 議事録の一覧などを見ていて、端の窓が隠れていた
    @Test func 隠れている間に届いた答えは窓が出たときに出す() async throws {
        var isFront = true
        let bench = EdgeBench(), stage = try await Stage(), (indicator, _) = Self.make(bench, stage.cues) { isFront }
        defer { indicator.dock.removeFromScreen() }
        await stage.begin()
        for (index, text) in ["1,200 円です。", "月末までです。"].enumerated() {
            stage.say("質問 \(index) です", at: Double(index) * 10)
            try await stage.sent(index + 1)
            stage.answers.answer(index, .answered(text))
        }
        await MeetingCuesTests.wait { stage.cues.shown.count == 2 && stage.cues.shown.allSatisfy(\.isComplete) }
        try await settle()
        isFront = false
        indicator.update()
        #expect(await EdgeBench.wait { indicator.dock.state.shown == .peek })
        #expect(stage.cues.shown.first?.answer?.headline == "月末までです。" && indicator.dock.hover.nextCheck.map { $0 > bench.now + 7 } == true, "いちばん新しいものだけを、読める秒数だけ")
        bench.now += 9
        indicator.dock.tick()
        #expect(await EdgeBench.wait { indicator.dock.state.shown == .closed })
    }

    @Test func つかんでいる間に届いた答えは放したときに出す() async throws {
        let bench = EdgeBench(), stage = try await Stage(), (indicator, _) = Self.make(bench, stage.cues), dock = indicator.dock
        bench.isMotionReduced = true
        defer { dock.removeFromScreen() }
        await stage.begin()
        let tab = CGPoint(x: dock.tabFrame.midX, y: dock.tabFrame.midY)
        bench.pointer = tab
        dock.pressed()
        bench.pointer = CGPoint(x: tab.x - 60, y: tab.y - 60)
        dock.dragged()
        stage.say("月額はいくらですか", at: 0)
        try await stage.sent(1)
        stage.answers.answer(0, .answered("1,200 円です。"))
        await MeetingCuesTests.wait { stage.cues.shown.first?.isComplete == true }
        try await settle()
        #expect(dock.state.shown == .closed)
        dock.released()
        bench.point(dock, at: CGPoint(x: -29280, y: -29900))
        try await settle()
        #expect(dock.state.shown == .open)
        bench.now += EdgeHover.landedDelay + 0.1
        dock.tick()
        #expect(dock.hover.stage == .peek && dock.hover.nextCheck.map { $0 > bench.now + 5 } == true, "着いて開いた窓が閉じた後も、残りの秒数だけ出す")
    }

    /// 右の列で読めた答えは、端の窓が出ても出し直さない
    @Test func 右の列で読めた答えは窓に出し直さない() async throws {
        var isFront = true
        let bench = EdgeBench(), stage = try await Stage(), (indicator, _) = Self.make(bench, stage.cues) { isFront }, answers = indicator.answers
        defer { indicator.dock.removeFromScreen() }
        await stage.begin()
        stage.say("月額はいくらですか", at: 0)
        try await stage.sent(1)
        stage.answers.answer(0, .answered("1,200 円です。"))
        await MeetingCuesTests.wait { stage.cues.shown.first?.isComplete == true }
        stage.cues.desk.listed = stage.cues.shown.first?.id
        try await settle()
        bench.now += 20
        stage.cues.desk.listed = nil
        isFront = false
        indicator.update()
        try await settle()
        #expect(indicator.dock.state.shown == .closed && answers.answer != nil, "開けば、最後の答えは読める")
    }

    /// 右の列は、見えていて、いちばん新しい答えを見ている間だけ「読める」と伝える
    @Test func 右の列は見えている答えだけを読めると伝える() async throws {
        let stage = try await Stage(), desk = stage.cues.desk
        await stage.begin()
        for index in 0..<4 {
            stage.say("質問 \(index) です", at: Double(index) * 10)
            try await stage.sent(index + 1)
            stage.answers.answer(index, .answered("答え \(index)。" + String(repeating: "長い答えです。", count: 12)))
            await MeetingCuesTests.wait { stage.cues.shown.count == index + 1 && stage.cues.shown[0].isComplete }
        }
        let newest = try #require(stage.cues.shown.first).id
        let window = WindowVisibilityTests.FakeWindow(contentRect: NSRect(x: -30000, y: -30000, width: 300, height: 320), styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: CueList(cues: stage.cues) { EmptyView() }.frame(width: 300, height: 320))
        func all(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(all) }
        func reaches(_ id: Int?) async -> Bool {
            await EdgeBench.wait {
                window.contentView?.layoutSubtreeIfNeeded()
                return desk.listed == id
            }
        }
        try await settle()
        #expect(desk.listed == nil, "見えていない")
        window.show(true)
        #expect(await reaches(newest))
        let scroll = try #require(all(window.contentView!).compactMap { $0 as? NSScrollView }.first)
        scroll.contentView.scroll(to: CGPoint(x: 0, y: 150))
        scroll.reflectScrolledClipView(scroll.contentView)
        #expect(await reaches(nil), "古い答えを読んでいる")
        scroll.contentView.scroll(to: .zero)
        scroll.reflectScrolledClipView(scroll.contentView)
        #expect(await reaches(newest))
        window.show(false)
        #expect(await reaches(nil))
        window.show(true)
        #expect(await reaches(newest))
        // ほかのページへ移った
        window.contentView = NSView()
        #expect(await reaches(nil))
    }

    /// 端の窓の中身を入れ直すと、窓全体を描き直す
    @Test func 同じ答えの続きでは窓の中身を入れ直さない() async throws {
        let bench = EdgeBench(), stage = try await Stage(), (indicator, _) = Self.make(bench, stage.cues), answers = indicator.answers
        defer { indicator.dock.removeFromScreen() }
        await stage.begin()
        stage.say("月額はいくらですか", at: 0)
        try await stage.sent(1)
        stage.answers.progress(0, Self.partial("1,200 円です。\n"))
        #expect(await EdgeBench.wait { indicator.dock.state.shown == .peek })
        try await settle()
        var count = 0
        let first = try #require(indicator.dock.hover.nextCheck), watch = answers.$answer.dropFirst().sink { _ in count += 1 }
        for index in 1...40 {
            stage.answers.progress(0, Self.partial("1,200 円です。\n" + String(repeating: "続き", count: index * 2)))
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await EdgeBench.wait { indicator.dock.hover.nextCheck.map { $0 > first + 5 } == true }, "伸びた分だけ、長く出す")
        #expect(count == 0)
        watch.cancel()
    }

    @Test func 答えられないときはメモを見ていても分かる() async throws {
        let stage = try await Stage(hasMaterials: false)
        await stage.begin()
        #expect(stage.cues.needsAttention)
        stage.cues.setOn(false)
        #expect(!stage.cues.needsAttention, "オフなら、答えないのがふつう")
        let good = try await Stage()
        await good.begin()
        #expect(!good.cues.needsAttention)
        good.cues.ask("月額は")
        try await good.sent(1)
        good.answers.answer(0, .failed("通信が切れました", isQuestion: true))
        await MeetingCuesTests.wait { good.cues.shown.first?.state == .finished }
        #expect(good.cues.needsAttention)
        good.cues.dismissFailures()
        #expect(!good.cues.needsAttention, "閉じた失敗は、もう知らせない")
        // 自動で答えようとした失敗は、次の質問に答えたら知らせない。自分で頼んだものは残す
        for (index, isAsked) in [(1, false), (3, true)] {
            if isAsked { good.cues.ask("何部") } else { good.say("何部ですか", at: Double(index) * 10) }
            try await good.sent(index + 1)
            good.answers.answer(index, .failed("通信が切れました", isQuestion: true))
            await MeetingCuesTests.wait { good.cues.shown.first?.outcome.error != nil && good.cues.shown.first?.state == .finished }
            #expect(good.cues.needsAttention)
            good.say("いつですか", at: Double(index) * 10 + 10)
            try await good.sent(index + 2)
            good.answers.answer(index + 1, .answered("5 日です。"))
            await MeetingCuesTests.wait { good.cues.shown.first?.isComplete == true }
            #expect(good.cues.needsAttention == isAsked)
        }
    }

    @Test func 資料を読み終わるまで料金を出さない() {
        #expect(!SnapshotCues.unread.isMeasured)
        #expect(CueMaterialStore(preview: []).isMeasured, "資料がなければ、量は決まっている")
        #expect(CueMaterialStore(preview: [("a", .ready(tokens: 10)), ("b", .problem("壊れている"))]).isMeasured)
    }

    private static let away = CGPoint(x: -29280, y: -29900)

    private func answer(_ stage: Stage, _ index: Int, _ text: String) async throws {
        stage.say("質問 \(index) です", at: Double(index) * 10)
        try await stage.sent(index + 1)
        stage.answers.answer(index, .answered(text))
        await MeetingCuesTests.wait { stage.cues.shown.count == index + 1 && stage.cues.shown[0].isComplete }
        try await settle()
    }

    /// 答えが出て 1 秒後に、ポインタがつまみの上を 0.2 秒通る
    @Test func つまみの上を通って開いた窓が閉じたら残りの時間だけ出す() async throws {
        let bench = EdgeBench(), stage = try await Stage(), (indicator, _) = Self.make(bench, stage.cues), dock = indicator.dock
        defer { dock.removeFromScreen() }
        await stage.begin()
        try await answer(stage, 0, "1,200 円です。")
        #expect(dock.hover.stage == .peek)
        func pass(open seconds: Double) async throws {
            bench.point(dock, at: CGPoint(x: dock.tabFrame.midX, y: dock.tabFrame.midY), for: 0.2)
            try await settle()
            #expect(dock.hover.stage == .open)
            bench.now += seconds
            dock.tick()
            bench.point(dock, at: Self.away, for: 0.6)
            try await settle()
        }
        bench.now += 1
        dock.tick()
        try await pass(open: 0)
        #expect(dock.hover.stage == .peek)
        // 開いた窓で読み終えたら、もう出さない
        try await pass(open: 8)
        #expect(await EdgeBench.wait { dock.state.shown == .closed })
        #expect(indicator.link?.glance.remaining == 0)
    }

    /// 開いていた窓を押して閉じた直後に、次の答えが届く。画面には何も出ていない
    @Test func 自分で閉じた後は次の答えをすぐ出す() async throws {
        let bench = EdgeBench(), stage = try await Stage(), (indicator, _) = Self.make(bench, stage.cues), dock = indicator.dock
        defer { dock.removeFromScreen() }
        await stage.begin()
        dock.setPinned(true)
        try await answer(stage, 0, "1,200 円です。" + String(repeating: "長い説明です。", count: 15))
        bench.now += 1
        dock.tick()
        dock.close()
        try await settle()
        #expect(dock.hover.stage == .closed, "読み終わりとみなし、残りを出さない")
        try await answer(stage, 1, "月末までです。")
        #expect(dock.hover.stage == .peek && indicator.link?.glance.shown?.answer?.headline == "月末までです。")
    }

    /// つまみへ動かす間や押した瞬間に次の答えへ替わると、見ていない答えまで読み終わりになる
    @Test func つまみを押して閉じても次の答えは読み終わりにしない() async throws {
        let bench = EdgeBench(), stage = try await Stage(), (indicator, _) = Self.make(bench, stage.cues), dock = indicator.dock, glance = try #require(indicator.link?.glance)
        defer { dock.removeFromScreen() }
        await stage.begin()
        dock.setPinned(true)
        try await answer(stage, 0, "1,200 円です。")
        indicator.answers.pointed = glance.shown?.id
        try await answer(stage, 1, "月末までです。")
        bench.now += 60
        glance.refresh()
        // 答えから離れて、つまみに載る
        bench.point(dock, at: CGPoint(x: dock.tabFrame.midX, y: dock.tabFrame.midY))
        indicator.answers.pointed = nil
        #expect(glance.shown?.answer?.headline == "1,200 円です。" && glance.hasNext, "つまみに載せている間は替えない")
        dock.pressed()
        dock.released()
        // 窓が消えるまで、読んでいた答えを残す
        #expect(glance.shown?.answer?.headline == "1,200 円です。")
        #expect(await EdgeBench.wait { glance.shown?.answer?.headline == "月末までです。" })
        #expect(glance.remaining == 8)
    }

    /// 1 行目だけ先に届き、10 秒後に残りが届く
    @Test(arguments: [false, true]) func 遅れて伸びた答えは自分で閉じていなければ残りを出す(isClosed: Bool) async throws {
        let bench = EdgeBench(), stage = try await Stage(), (indicator, _) = Self.make(bench, stage.cues), dock = indicator.dock
        defer { dock.removeFromScreen() }
        await stage.begin()
        stage.say("月額はいくらですか", at: 0)
        try await stage.sent(1)
        stage.answers.progress(0, Self.partial("1,200 円です。\n"))
        #expect(await EdgeBench.wait { dock.hover.stage == .peek })
        try await settle()
        if isClosed { dock.close() }
        bench.now += 10
        dock.tick()
        try await settle()
        #expect(dock.hover.stage == .closed)
        stage.answers.answer(0, .answered("1,200 円です。\n" + String(repeating: "ただし条件があります。", count: 8)))
        await MeetingCuesTests.wait { stage.cues.shown.first?.isComplete == true }
        try await settle()
        #expect(dock.hover.stage == (isClosed ? .closed : .peek))
    }

    /// 前の答えが出ている窓にポインタを載せたまま、質問を送る
    @Test func 自分で頼んだ答えは載せていても替える() async throws {
        let bench = EdgeBench(), stage = try await Stage(), (indicator, _) = Self.make(bench, stage.cues), dock = indicator.dock
        defer { dock.removeFromScreen() }
        await stage.begin()
        dock.setPinned(true)
        try await answer(stage, 0, "1,200 円です。")
        let glance = try #require(indicator.link).glance
        /// 答えに載せる。nil なら離す
        func point(_ id: Int?) { indicator.answers.pointed = id }
        point(glance.shown?.id)
        bench.now += 60
        dock.tick()
        try await settle()
        #expect(indicator.answers.isHeld && glance.isHovering)
        stage.cues.ask("解約はいつまでですか")
        try await stage.sent(2)
        stage.answers.answer(1, .answered("月末までです。"))
        #expect(await EdgeBench.wait { glance.shown?.answer?.headline == "月末までです。" })
        point(glance.shown?.id)
        try await answer(stage, 2, "3 台です。")
        #expect(glance.shown?.answer?.headline == "月末までです。" && glance.hasNext, "自動の答えは待たせる")
        // 読みかけの答えは、頼んだ答えの後でまた出す
        bench.now += 9
        glance.refresh()
        #expect(glance.shown?.answer?.headline == "月末までです。", "載せている間は替えない")
        point(nil)
        #expect(glance.shown?.answer?.headline == "3 台です。")
        stage.cues.ask("電源はありますか")
        try await stage.sent(4)
        stage.answers.answer(3, .answered("4 つあります。"))
        #expect(await EdgeBench.wait { glance.shown?.answer?.headline == "4 つあります。" })
        #expect(!glance.hasNext, "開いた窓では、譲った答えは会話の中に残っているので、戻らない")
        bench.now += 9
        glance.refresh()
        #expect(glance.shown?.answer?.headline == "4 つあります。" && glance.reading == nil)
    }

    /// 答えだけの窓で、答えごとに読めた秒数
    private func read(_ bench: EdgeBench, _ indicator: MeetingIndicatorController, for seconds: Double, into read: inout [Int: Double]) async {
        for _ in 0..<Int(seconds * 2) {
            if let id = indicator.link?.glance.shown?.id, indicator.dock.state.shown != .closed { read[id, default: 0] += 0.5 }
            bench.now += 0.5
            indicator.dock.tick()
            indicator.link?.glance.refresh()
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    /// 答えが 2 秒おきに届く。a は自動の答え、q は自分で頼んだ答え
    @Test(arguments: ["qqq", "aqq", "aqa", "aaq"]) func 頼んだ答えに譲った答えも待っていた答えも後で読める(order: String) async throws {
        let bench = EdgeBench(), stage = try await Stage(), (indicator, _) = Self.make(bench, stage.cues)
        defer { indicator.dock.removeFromScreen() }
        await stage.begin()
        var seconds: [Int: Double] = [:]
        for (index, kind) in order.enumerated() {
            if kind == "a" { stage.say("質問\(index)です", at: Double(index) * 10) } else { stage.cues.ask("質問\(index)") }
            try await stage.sent(index + 1)
            stage.answers.answer(index, .answered("答え\(index)です。"))
            try await settle()
            await read(bench, indicator, for: 2, into: &seconds)
        }
        await read(bench, indicator, for: 40, into: &seconds)
        #expect((0..<3).allSatisfy { seconds[$0, default: 0] >= 8 } && indicator.dock.state.shown == .closed, "\(seconds)")
    }

    @Test func 次に替わった後に届いた続きも読める() async throws {
        let bench = EdgeBench(), stage = try await Stage(), (indicator, _) = Self.make(bench, stage.cues)
        defer { indicator.dock.removeFromScreen() }
        await stage.begin()
        var seconds: [Int: Double] = [:]
        for index in 0..<2 {
            stage.say("質問\(index)です", at: Double(index) * 10)
            try await stage.sent(index + 1)
            if index == 0 { stage.answers.progress(0, Self.partial("できます。\n")) } else { stage.answers.answer(1, .answered("次の答えです。")) }
            try await settle()
            await read(bench, indicator, for: 5, into: &seconds)
        }
        #expect(indicator.link?.glance.shown?.id == 1)
        stage.answers.answer(0, .answered("できます。\n" + String(repeating: "ただし条件があります。", count: 8)))
        try await settle()
        await read(bench, indicator, for: 40, into: &seconds)
        #expect(seconds[0, default: 0] >= CueGlance.holding(stage.cues.shown.last?.answer) && seconds[1] == 8, "\(seconds)")
    }

    @Test func 読み終わる直前につまみの上を通っても答えが出直さない() async throws {
        let bench = EdgeBench(), stage = try await Stage(), (indicator, _) = Self.make(bench, stage.cues), dock = indicator.dock
        defer { dock.removeFromScreen() }
        await stage.begin()
        stage.say("質問です", at: 0)
        try await stage.sent(1)
        stage.answers.answer(0, .answered("答えです。"))
        try await settle()
        var seconds: [Int: Double] = [:]
        await read(bench, indicator, for: 7.5, into: &seconds)
        bench.point(dock, at: CGPoint(x: dock.tabFrame.midX, y: dock.tabFrame.midY), for: 0.2)
        try await settle()
        #expect(dock.state.shown == .open)
        bench.point(dock, at: CGPoint(x: -29280, y: -29900), for: 0.6)
        #expect(await EdgeBench.wait { dock.state.shown == .closed })
    }

    /// 答えだけの窓を出さない設定・議事録の一覧を開いている間・つまみをつかんでいる間は、窓が見えない。読は、1 秒だけ読んだところで隠れる
    @Test(arguments: [("qq", "設定"), ("qa", "設定"), ("qq", "一覧"), ("qa", "一覧"), ("q読a", "一覧"), ("qq", "つかむ"), ("qa", "つかむ"), ("q読a", "つかむ")]) func 見えない間に届いた頼んだ答えも後で読める(order: String, hiding: String) async throws {
        var isFront = false
        let bench = EdgeBench(), stage = try await Stage(), (indicator, _) = Self.make(bench, stage.cues) { isFront }, dock = indicator.dock
        bench.isMotionReduced = true
        defer { dock.removeFromScreen() }
        await stage.begin()
        var seconds: [Int: Double] = [:]
        func hide() async throws {
            switch hiding {
            case "設定": stage.settings.settings.meetingCueGlance = false
            case "一覧": isFront = true; indicator.update()
            default:
                bench.pointer = CGPoint(x: dock.tabFrame.midX, y: dock.tabFrame.midY)
                dock.pressed()
                bench.pointer.x -= 60
                dock.dragged()
            }
            #expect(await EdgeBench.wait { dock.state.shown == .closed })
        }
        let isStarted = order.contains("読")
        if !isStarted { try await hide() }
        for (index, kind) in order.filter({ $0 != "読" }).enumerated() {
            if kind == "a" { stage.say("質問\(index)です", at: Double(index) * 10) } else { stage.cues.ask("質問\(index)") }
            try await stage.sent(index + 1)
            stage.answers.answer(index, .answered("答え\(index)です。"))
            try await settle()
            if index == 0, isStarted {
                await read(bench, indicator, for: 1, into: &seconds)
                try await hide()
            }
        }
        #expect(indicator.link?.glance.hasNext == true, "待っている答えがあることを知らせる")
        switch hiding {
        case "設定": dock.setPinned(true)
        case "一覧": isFront = false; indicator.update()
        default:
            dock.released()
            bench.land(dock)
            bench.point(dock, at: Self.away)
        }
        try await settle()
        await read(bench, indicator, for: 40, into: &seconds)
        // 会話の窓が開いた後は、先に頼んだ答えへは戻らない。会話の中に並んでいる
        let isPassed = order == "qq" && hiding != "一覧"
        #expect(((isPassed ? 1 : 0)..<2).allSatisfy { seconds[$0, default: 0] >= 8 }, "\(seconds)")
        #expect(indicator.answers.chat.count == 2)
    }

    /// 1 行目だけが長く出ていても、後から届いた続きは、まだ読めていない
    @Test(arguments: [false, true]) func 長く出ていた答えの続きも読める(isReplaced: Bool) async throws {
        let bench = EdgeBench(), stage = try await Stage(), (indicator, _) = Self.make(bench, stage.cues), dock = indicator.dock
        defer { dock.removeFromScreen() }
        await stage.begin()
        dock.setPinned(true)
        var seconds: [Int: Double] = [:]
        stage.say("質問0です", at: 0)
        try await stage.sent(1)
        stage.answers.progress(0, Self.partial("できます。\n"))
        try await settle()
        await read(bench, indicator, for: 25, into: &seconds)
        if isReplaced {
            stage.cues.ask("質問1")
            try await stage.sent(2)
            stage.answers.answer(1, .answered("次の答えです。"))
            try await settle()
        }
        dock.setPinned(false)
        await read(bench, indicator, for: 12, into: &seconds)
        #expect(await EdgeBench.wait { dock.state.shown == .closed })
        seconds = [:]
        stage.answers.answer(0, .answered("できます。\n" + String(repeating: "ただし条件があります。", count: 6)))
        try await settle()
        await read(bench, indicator, for: 30, into: &seconds)
        #expect(seconds[0, default: 0] >= CueGlance.holding(stage.cues.shown.last?.answer) - 8 && dock.state.shown == .closed, "\(seconds)")
    }

    @Test func 案内を閉じたことが列に伝わる() async throws {
        let stage = try await Stage()
        await stage.begin()
        stage.cues.ask("月額は")
        try await stage.sent(1)
        stage.answers.answer(0, .failed("通信が切れました", isQuestion: true))
        await MeetingCuesTests.wait { stage.cues.shown.first?.state == .finished }
        #expect(stage.cues.needsAttention)
        var count = 0
        let watch = stage.cues.objectWillChange.sink { count += 1 }
        stage.cues.dismissFailures()
        #expect(!stage.cues.needsAttention && count > 0)
        watch.cancel()
    }

    /// 札の失敗は、開いたタブの中で読めるので、タブを開いたら見たことにする
    @Test func 答えのタブを開くと印が消える() async throws {
        let stage = try await Stage()
        await stage.begin()
        stage.cues.ask("月額は")
        try await stage.sent(1)
        let window = NSWindow(contentRect: NSRect(x: -30000, y: -30000, width: 380, height: 600), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: MeetingSideColumn(meeting: try #require(stage.cues.meetingID)) { Color.clear }
            .environment(\.meetingCues, stage.cues).environment(\.cuePreview, CuePreview(tab: .notes)).environmentObject(Navigation()).frame(width: 380, height: 600, alignment: .topLeading))
        try await settle()
        stage.answers.answer(0, .failed("通信が切れました", isQuestion: true))
        await MeetingCuesTests.wait { stage.cues.shown.first?.state == .finished }
        window.orderBack(nil)
        defer { window.orderOut(nil) }
        try await settle()
        window.contentView?.layoutSubtreeIfNeeded()
        #expect(stage.cues.needsAttention, "メモを開いている間は残す")
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            window.sendEvent(try #require(NSEvent.mouseEvent(with: type, location: NSPoint(x: 110, y: 586), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                                             context: nil, eventNumber: 0, clickCount: 1, pressure: 1)))
        }
        #expect(await EdgeBench.wait { !stage.cues.needsAttention })
    }

    /// 1 件ごとの失敗は、窓の上の知らせにせず、会話の中の質問の下に出す
    @Test func 作れなかった理由は質問の下に出し送り直せる() async throws {
        let bench = EdgeBench(), stage = try await Stage(), (indicator, _) = Self.make(bench, stage.cues), dock = indicator.dock, answers = indicator.answers
        defer { dock.removeFromScreen() }
        await stage.begin()
        stage.cues.ask("月額は")
        try await stage.sent(1)
        dock.setPinned(true)
        #expect(await dock.rest())
        let size = dock.windowPanel.frame.size, id = try #require(answers.chat.last?.id), card = try #require(answers.cards[id])
        #expect(card.look == .thinking && answers.chat.last?.typed == "月額は")
        stage.answers.answer(0, .failed("通信が切れました", isQuestion: true))
        #expect(await EdgeBench.wait { card.look == .failed("通信が切れました") })
        #expect(answers.notice == nil && answers.newest == nil && answers.reading == nil)
        // 窓を開き直しても、理由は残る。窓の大きさは変わらない
        dock.close()
        #expect(await EdgeBench.wait { !dock.windowPanel.isVisible })
        dock.setPinned(true)
        #expect(await dock.rest())
        #expect(answers.cards[id]?.look == .failed("通信が切れました") && dock.windowPanel.frame.size == size)
        answers.actions.retry(id)
        #expect(answers.cards[id]?.look == .thinking, "押したら、すぐ点に替わる")
        try await stage.sent(2)
        stage.answers.answer(1, .answered("1,200 円です。"))
        #expect(await EdgeBench.wait { answers.newest == id && answers.reading == id })
        #expect(answers.chat.count == 1, "質問を 2 つに増やさない")
    }

    /// 右の列で打ちかけた文は、別のページへ移って戻っても、端の窓でも続けられる。次の会議には持ち越さない
    @Test func 打ちかけの質問は会議の間だけ残す() async throws {
        final class Page: ObservableObject { @Published var isOpen = true }
        struct Host: View {
            @ObservedObject var page: Page
            @ObservedObject var cues: MeetingCues
            var body: some View {
                Group { if page.isOpen, let id = cues.meetingID { MeetingSideColumn(meeting: id) { Color.clear } } }
                    .environment(\.meetingCues, cues).environmentObject(Navigation()).frame(width: 380, height: 600)
            }
        }
        let stage = try await Stage(), (indicator, _) = Self.make(EdgeBench(), stage.cues), page = Page()
        defer { indicator.dock.removeFromScreen() }
        await stage.begin()
        let window = NSWindow(contentRect: NSRect(x: -30000, y: -30000, width: 380, height: 600), styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: Host(page: page, cues: stage.cues))
        func all(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(all) }
        func field(_ window: NSWindow) -> EdgeFieldInput? { window.contentView.map(all)?.compactMap { $0 as? EdgeFieldInput }.first }
        #expect(await EdgeBench.wait { field(window) != nil })
        let input = try #require(field(window))
        window.makeFirstResponder(input)
        try #require(input.currentEditor() as? NSTextView).insertText("打ちかけ", replacementRange: NSRange(location: NSNotFound, length: 0))
        try await settle()
        page.isOpen = false
        #expect(await EdgeBench.wait { field(window) == nil })
        page.isOpen = true
        #expect(await EdgeBench.wait { field(window)?.stringValue == "打ちかけ" })
        indicator.dock.setPinned(true)
        #expect(await EdgeBench.wait { field(indicator.dock.windowPanel)?.stringValue == "打ちかけ" })
        stage.cues.end()
        await stage.begin()
        #expect(await EdgeBench.wait { field(window)?.stringValue == "" && field(indicator.dock.windowPanel)?.stringValue == "" })
    }

    @Test func 送れない理由は欄を止めて伝える() async throws {
        let stage = try await Stage(hasMaterials: false), (indicator, _) = Self.make(EdgeBench(), stage.cues)
        defer { indicator.dock.removeFromScreen() }
        await stage.begin()
        #expect(await EdgeBench.wait { indicator.answers.asking?.problem != nil })
        let asking = try #require(indicator.answers.asking)
        #expect(!asking.ask("月額は") && asking.note == nil && indicator.answers.notice != nil && !indicator.answers.isSending)
        #expect(stage.answers.requests.isEmpty)
    }

    /// ポインタを載せている間は、CueGlance の時間も止まる。窓と別々に数えると、読んでいる途中で答えが替わる
    @Test func ポインタを載せている間は残り時間が減らない() async throws {
        var now = ContinuousClock.now
        let cues = SnapshotCues.cues(Meeting(start: Date(), kind: .online, stage: .recording), [SnapshotCues.booth]), glance = CueGlance(cues, now: { now })
        glance.window = .peek
        let whole = glance.remaining
        #expect(whole >= 8)
        now += .seconds(3)
        #expect(abs(glance.remaining - (whole - 3)) < 0.01)
        glance.isHovering = true
        now += .seconds(60)
        #expect(abs(glance.remaining - (whole - 3)) < 0.01)
        glance.receive([SnapshotCues.booth, SnapshotCues.brochures])
        glance.isHovering = false
        #expect(glance.shown?.id == SnapshotCues.booth.id && glance.hasNext && abs(glance.remaining - (whole - 3)) < 0.01)
        now += .seconds(whole)
        glance.refresh()
        #expect(glance.shown?.id == SnapshotCues.brochures.id)
    }

    /// 端の窓を閉じると、見えているかを伝える部品ごと外れて、仮の文を作るのをやめる。
    /// 画面の外の窓は見えている扱いにならないので、隠れたときと外れたときの動きは WindowVisibilityTests で確かめる
    @Test func 端の窓を閉じたら仮の文を作るのが止まる() async throws {
        let bench = EdgeBench(), (indicator, controller) = Self.make(bench, SnapshotCues.cues(Meeting(start: Date(), kind: .online, stage: .recording)))
        let dock = indicator.dock
        defer { dock.removeFromScreen() }
        func all(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(all) }
        func probes() -> [NSView] { dock.windowPanel.contentView.map(all)?.filter { $0 is WindowVisibility.Probe } ?? [] }
        try await settle()
        #expect(probes().isEmpty, "答えだけの窓や閉じた窓には、書き起こしがない")
        dock.setPinned(true)
        #expect(await EdgeBench.wait { probes().count == 1 })
        weak let probe = probes().first
        dock.setPinned(false)
        bench.point(dock, at: .zero, for: 1)
        #expect(await EdgeBench.wait { probe?.window == nil && probes().isEmpty })
        #expect(!controller.drafts.isNeeded)
    }

    /// 右の列の欄は、ふつうの窓に載る
    @Test func ふつうの窓でもEnterで送りEscで打つのをやめる() async throws {
        @MainActor final class Log { let desk = CueDesk(); var asked: [String] = []; var question: String { desk.question } }
        let log = Log(), window = NSWindow(contentRect: NSRect(x: -30000, y: -30000, width: 340, height: 60), styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: MeetingAskBox(asking: .init(desk: log.desk, ask: { log.asked.append($0); return true }, answerNow: {})).frame(width: 340))
        window.contentView?.layoutSubtreeIfNeeded()
        func all(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(all) }
        let field = try #require(all(window.contentView!).compactMap { $0 as? EdgeFieldInput }.first)
        #expect(field.acceptsFirstResponder && window.makeFirstResponder(field), "Tab で入れる")
        let editor = try #require(field.currentEditor() as? NSTextView), end = NSRange(location: NSNotFound, length: 0)
        editor.insertText("ブースは", replacementRange: end)
        editor.setMarkedText("どこ", selectedRange: NSRange(location: 2, length: 0), replacementRange: end)
        editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        #expect(log.asked.isEmpty, "変換中の Enter では送らない")
        editor.unmarkText()
        editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        try await settle()
        #expect(log.asked == ["ブースはどこ"])
        #expect(log.question.isEmpty)
        #expect(field.stringValue.isEmpty)
        // ふつうの窓では、続けて打てる
        let next = try #require(field.currentEditor() as? NSTextView)
        next.insertText("何部", replacementRange: end)
        next.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
        try await settle()
        #expect(field.currentEditor() == nil && log.question == "何部" && log.asked.count == 1, "打ちかけの文は残す")
    }

    @Test func 質問の欄に話すときは会議アプリの文体にしない() {
        let own = AppContext.own(overrides: [:])
        #expect(own.pid == getpid() && own.category == .other && own.windowTitle == nil && !TextInserter.isTypingInPanel)
    }
}

/// 種ごとに同時に流す
@MainActor
@Suite struct MeetingCueShuffleTests {
    init() { TestHome.use() }

    private typealias Stage = MeetingCuesTests.Stage

    /// 答えの届く順・窓を隠す・つまみをつかむ・送り直しなどをばらばらに混ぜる。
    /// 届いた答えは、端の窓か右の列で、必ず 1 度は読めるだけの時間出る。
    /// 例外は、利用者が閉じたもの、オフにしたもの、見えていない間にもっと新しい答えが来た自動のもの、開いた窓で一度見せた後に頼んだ答えへ譲ったもの。読み終わった答えは、もう出ない
    @Test(arguments: 0..<8) func ばらばらに操作しても答えを読み逃さない(seed: Int) async throws {
        var g = SplitMix(state: UInt64(seed) &* 7919 &+ 3), isFront = false, isListing = false
        let bench = EdgeBench()
        bench.isMotionReduced = seed % 2 == 0
        let stage = try await Stage(answers: FakeCueAnswers(ignoresCancel: seed % 3 == 0)), cues = stage.cues!
        let (indicator, _) = MeetingCueLinkTests.make(bench, cues) { isFront }, dock = indicator.dock, answers = indicator.answers, glance = try #require(indicator.link?.glance)
        defer { dock.removeFromScreen() }
        await stage.begin()
        let away = CGPoint(x: -29280, y: -29900)
        var time = 0.0, trail: [String] = [], open: Set<Int> = [], count = 0
        /// 答えごとの、読めた秒数と、もう出さなくてよいもの
        var readable: [Int: Double] = [:], excused: Set<Int> = [], started: Set<Int> = [], previous: Int?, wasShown = EdgeHover.Stage.closed
        let asked: () -> Set<Int> = { Set(cues.shown.filter { !$0.isAutomatic }.map(\.id)) }
        /// 右の列に並んでいる間に替わった答え。そこで読めるので、窓には出し直さない。一瞬で 2 回替わることもあるので、替わるたびに見る
        var listed: Set<Int> = [], latest: Int?
        /// 開いた窓で隠れている間に替わった答え。替わると、窓は新しい答えで隠れているかを見直す
        var covered: Set<Int> = []
        let watch = glance.$shown.map { $0?.id }.removeDuplicates().sink { id in
            if let latest, glance.window == .closed, latest <= glance.listed ?? -1 { listed.insert(latest) }
            if let latest, glance.window == .open, glance.isCovered { covered.insert(latest) }
            latest = id
        }
        defer { watch.cancel() }
        func check(_ ok: Bool, _ what: String) { if !ok { Issue.record("seed \(seed) \(what): \(trail.suffix(16).joined(separator: " "))") } }
        func answered() -> [MeetingCue] { cues.shown.filter { $0.answer != nil } }
        func isRead(_ cue: MeetingCue) -> Bool { excused.contains(cue.id) || readable[cue.id, default: 0] >= CueGlance.holding(cue.answer) - 0.6 }
        func observe() async {
            try? await Task.sleep(for: .milliseconds(12))
            let now = answered()
            if isListing, isFront { cues.desk.listed = now.first?.id } else { cues.desk.listed = nil }
            // 送り直して消えた答えは、初めから数える
            for id in readable.keys where !now.contains(where: { $0.id == id }) { readable[id] = nil }
            started.formIntersection(now.map(\.id))
            excused.formIntersection(now.map(\.id))
            try? await Task.sleep(for: .milliseconds(6))
            excused.formUnion(listed)
            listed = []
            let shown = glance.shown?.id
            let window = dock.state.shown
            if let shown, shown != previous {
                let old = now.first { $0.id == previous }, isUnread = old.map { !isRead($0) && wasShown != .closed && window != .closed && !covered.contains($0.id) } ?? false
                // 見えている間は、自分で頼んだ答えにだけ、途中で替わる。そのときは、前の答えを後でまた出す
                check(!isUnread || asked().contains(shown), "読み終わる前に替わった \(previous ?? -1)→\(shown)（\(readable[previous ?? -1, default: 0]) 秒）")
                // 自分で頼んだ答えは、見えないまま替わっても、後で出す
                let isKept = old.map { !$0.isAutomatic && !isRead($0) } ?? false
                check(!isKept || asked().contains(shown), "頼んだ答えを読む前に、自動の答えに替わった \(previous ?? -1)→\(shown)")
                // 見えないまま替わった自動の答えと、もっと新しい自動の答えを出すまでに 1 度も出なかった自動の答えは、もう出さない
                if let previous, !isUnread, !isKept { excused.insert(previous) }
                // 開いた窓では、一度見せた答えは、後から頼んだ答えに譲ったら戻らない。会話の中には残っている
                if let previous, isUnread, window == .open, previous < shown { excused.insert(previous) }
                if !asked().contains(shown) { excused.formUnion(now.filter { $0.id < shown && $0.isAutomatic && !started.contains($0.id) }.map(\.id)) }
                // また出すときは、少なくとも 5 秒は出す
                if let cue = now.first(where: { $0.id == shown }) { readable[shown] = min(readable[shown, default: 0], CueGlance.holding(cue.answer) - 5) }
                started.insert(shown)
            }
            if wasShown == .closed, window == .peek, let cue = now.first(where: { $0.id == shown }) {
                check(readable[cue.id, default: 0] < CueGlance.holding(cue.answer), "読み終わった答えがまた出た \(cue.id)")
            }
            wasShown = window
            previous = shown
            covered = []
            check((answers.asking != nil) == cues.isOn, "オンと質問の欄が合わない")
            // 答えだけの窓が消えていく間は、中身を残す
            // 窓が閉じ終わってから片付けるまで、1 回分遅れる
            if (answers.answer != nil) != (shown != nil) { try? await Task.sleep(for: .milliseconds(30)) }
            let isFading = shown == nil && window == .peek && dock.hover.stage != .peek
            check((answers.answer != nil) == (glance.shown != nil) || isFading, "窓の答えと CueGlance が合わない")
            check(!glance.isCovered || window == .open, "閉じた窓で、隠れたままになった")
            check(answers.reading == glance.reading && (glance.reading == nil || glance.reading == glance.shown?.id && window == .open), "会話を止める答えのつなぎ")
            if let shown { check(answers.chat.contains { $0.id == shown }, "会話の中に、今の答えがない") }
            if !cues.isOn { check((answers.answer == nil || isFading) && answers.notice == nil && answers.chat.isEmpty, "オフなのに残る") }
            if let shown { check(cues.cues.contains { $0.id == shown }, "前の会議の答え") }
            if dock.hover.stage == .peek { check(answers.answer != nil, "空の答えだけの窓") }
            check(glance.window == dock.state.shown, "窓の状態のつなぎ")
            check(glance.isHovering == answers.isHeld, "ポインタのつなぎ")
        }
        /// 今出ている答えを、seconds の間読めたことにする
        func credit(_ seconds: Double) {
            guard let shown = glance.shown else { return }
            // 答えだけの窓に載せている間は、時間を止める。右の列に答えが並んでいても、読めるのは 1 つずつ
            guard dock.state.shown == .closed ? shown.id <= cues.desk.listed ?? -1 : dock.state.shown == .open ? !glance.isCovered : !answers.isHeld else { return }
            // 今の文が長く出ていても、後から伸びる分は読めていない。自分で閉じたもの（100）は、伸びても出さない
            let old = readable[shown.id, default: 0]
            readable[shown.id] = max(old, min(old + seconds, CueGlance.holding(shown.answer)))
        }
        func pass(_ seconds: Int) async {
            for _ in 0..<seconds {
                credit(1)
                bench.now += 1
                dock.tick()
                glance.refresh()
                await observe()
            }
        }
        /// ポインタを動かしてから、seconds の間そのままにする。載っているかは、動かした後で決まる
        func stay(at point: CGPoint, for seconds: Double) {
            bench.point(dock, at: point)
            credit(seconds)
            bench.point(dock, at: point, for: seconds)
        }
        func release() {
            guard dock.hover.isDragging else { return }
            dock.released()
            bench.land(dock)
            bench.point(dock, at: away)
        }
        /// 答える質問。たいていは今待っているもので、たまに、取り消した後で遅れて届くもの
        func pick() -> Int? {
            let live = open.sorted().filter { !stage.answers.cancelled[$0] }
            return Int.random(in: 0..<5, using: &g) > 0 ? live.last : open.sorted().randomElement(using: &g)
        }
        for _ in 0..<60 {
            time += 5
            // オフのままや、答えるものがないままの時間を長くしない
            var move = Int.random(in: 0..<36, using: &g)
            if Int.random(in: 0..<3, using: &g) == 0 {
                if !cues.isOn { move = 8 } else if dock.hover.isDragging { move = 17 } else if cues.shown.first?.outcome.error != nil { move = 13 } else if pick() == nil { move = 0 }
            }
            switch move {
            case 0, 1, 2: trail.append("say"); stage.say("質問\(time)", at: time)
            case 3, 4: if let i = pick() { trail.append("answer\(i)"); stage.answers.answer(i, .answered("答え\(i)です。")); open.remove(i) }
            case 20, 21: if let i = pick() { trail.append("long\(i)"); stage.answers.answer(i, .answered("答え\(i)です。\n" + String(repeating: "ただし条件があります。", count: 6))); open.remove(i) }
            case 26, 27: if let i = pick() { trail.append("first\(i)"); stage.answers.progress(i, MeetingCueLinkTests.partial("答え\(i)です。\n")) }
            case 28: trail.append("ask"); for i in 0..<Int.random(in: 1...3, using: &g) { cues.ask("頼んだ\(time)-\(i)") }
            case 29:
                // つまみの上を通る
                trail.append("pass")
                if dock.isShown, !dock.hover.isDragging {
                    stay(at: CGPoint(x: dock.tabFrame.midX, y: dock.tabFrame.midY), for: 0.2)
                    await observe()
                    stay(at: away, for: 0.6)
                }
            case 30, 31:
                // つまみを押す。開いたままにしていれば、閉じる
                trail.append("press")
                if dock.isShown, !dock.hover.isDragging {
                    if dock.hover.isPinned, let id = glance.shown?.id { excused.insert(id); readable[id] = 100 }
                    bench.point(dock, at: CGPoint(x: dock.tabFrame.midX, y: dock.tabFrame.midY))
                    dock.pressed()
                    dock.released()
                }
            case 33:
                // 会話を読み返して、答えが隠れる。また見える
                trail.append("cover")
                if dock.state.shown == .open { answers.actions.cover(!glance.isCovered) }
            case 34: trail.append("point"); if dock.state.shown == .open { answers.pointed = glance.shown?.id }
            case 35: trail.append("leave"); answers.pointed = nil
            case 32: trail.append("read"); if dock.state.shown != .closed { bench.point(dock, at: CGPoint(x: dock.windowPanel.frame.midX, y: dock.windowPanel.frame.midY)) }
            case 5, 22, 23: if let i = pick() { trail.append("progress\(i)"); stage.answers.progress(i, MeetingCueLinkTests.partial("答え\(i)です。\n続き")) }
            case 6:
                if let i = pick() {
                    // 途中まで届いてから切れることもある
                    let isCut = Bool.random(using: &g)
                    trail.append(isCut ? "cut\(i)" : "fail\(i)")
                    stage.answers.answer(i, isCut ? MeetingCueLinkTests.partial("答え\(i)です。\n続き", error: "だめ") : .failed("だめ", isQuestion: true))
                    open.remove(i)
                }
            case 7: trail.append("off"); cues.setOn(false); excused.formUnion(answered().map(\.id))
            case 8, 9, 24: trail.append("on"); cues.setOn(true)
            case 10: trail.append("next"); cues.end(); await stage.begin(); (readable, excused, started, previous) = ([:], [], [], nil)
            case 11: trail.append("tab"); if dock.isShown, !dock.hover.isDragging { stay(at: CGPoint(x: dock.tabFrame.midX, y: dock.tabFrame.midY), for: 0.2) }
            case 12: trail.append("out"); if !dock.hover.isDragging { stay(at: away, for: 0.6) }
            case 13, 25: trail.append("retry"); if let cue = cues.shown.first(where: { $0.outcome.error != nil }) { cues.retry(cue.id) }
            // 答えている途中の質問を、新しい設定で送り直す
            case 19: trail.append("general"); stage.settings.settings.meetingCueGeneral.toggle()
            case 14: trail.append("hide"); release(); isFront = true; isListing = Bool.random(using: &g); indicator.update()
            case 15: trail.append("show"); isFront = false; indicator.update()
            case 16:
                trail.append("grab")
                if dock.isShown, !dock.hover.isDragging {
                    bench.pointer = CGPoint(x: dock.tabFrame.midX, y: dock.tabFrame.midY)
                    dock.pressed()
                    bench.pointer.x -= 60
                    dock.dragged()
                }
            case 17: trail.append("drop"); release()
            case 18:
                trail.append("close")
                if let id = glance.shown?.id, dock.state.shown == .open, !dock.hover.isDragging {
                    excused.insert(id)
                    readable[id] = 100
                    dock.close()
                }
            default: break
            }
            await observe()
            await pass(Int.random(in: 0..<5, using: &g))
            let sent = stage.answers.requests.count
            for index in count..<max(count, sent) { open.insert(index) }
            count = sent
        }
        // 最後に窓を出し、待っていれば全部読める
        trail.append("end")
        release()
        isFront = false
        indicator.update()
        dock.setPinned(false)
        answers.pointed = nil
        answers.actions.cover(false)
        bench.point(dock, at: away)
        await observe()
        // 見えない間に溜まった、頼んだ答えの数だけかかる
        for _ in 0..<12 where answered().contains(where: { !isRead($0) }) { await pass(30) }
        await pass(30)
        for cue in answered() where cues.isOn { check(isRead(cue), "読めなかった \(cue.id)（\(readable[cue.id, default: 0]) 秒）") }
    }
}

/// 種を決めて、同じ順番をもう一度作れる乱数
private struct SplitMix: RandomNumberGenerator {
    var state: UInt64

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
