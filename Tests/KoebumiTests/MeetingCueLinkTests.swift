import AppKit
import SwiftUI
import Testing
@testable import Koebumi

/// 質問に答える部品を、端の窓と右の列につなぐ所
@MainActor
@Suite(.serialized) struct MeetingCueLinkTests {
    init() { TestHome.use() }

    private typealias Stage = MeetingCuesTests.Stage

    private func make(_ bench: EdgeBench, _ cues: MeetingCues) -> (MeetingIndicatorController, MeetingController) {
        let meeting = Meeting(start: Date().addingTimeInterval(-60), kind: .online, stage: .recording)
        let store = MeetingStore(preview: [(meeting, MeetingContent(utterances: EdgeDemo.utterances(3)))])
        let controller = MeetingController(preview: .recording, meetingID: meeting.id, startedAt: meeting.start)
        let indicator = MeetingIndicatorController(controller: controller, settings: SettingsStore(preview: AppSettings()), navigation: Navigation(), store: { store },
                                                   dock: EdgeDock(bench.environment()), isPageInFront: { false }, stop: {}, open: {})
        indicator.update()
        indicator.connect(cues)
        return (indicator, controller)
    }

    /// つなぎ役は、変わった次の回で窓に渡す
    private func settle() async throws { try await Task.sleep(for: .milliseconds(80)) }

    @Test func オンとオフで窓の中身と送信が合う() async throws {
        let stage = try await Stage(isOn: false), (indicator, _) = make(EdgeBench(), stage.cues), answers = indicator.answers
        defer { indicator.dock.removeFromScreen() }
        await stage.begin()
        stage.say("月額はいくらですか", at: 0)
        try await settle()
        #expect(answers.asking == nil && answers.notice == nil && answers.answer == nil && stage.answers.requests.isEmpty, "オフなら書き起こしだけ")

        stage.cues.setOn(true)
        await MeetingCuesTests.wait { stage.cues.preparation == .ready && answers.asking?.problem == nil && answers.asking != nil }
        stage.say("月額はいくらですか", at: 10)
        try await stage.sent(1)
        stage.answers.answer(0, .answered("1,200 円です。"))
        #expect(await EdgeBench.wait { answers.answer != nil && indicator.dock.state.shown == .peek }, "閉じていれば、答えだけの窓が出る")

        stage.cues.setOn(false)
        #expect(await EdgeBench.wait { answers.asking == nil && answers.answer == nil && indicator.dock.state.shown == .closed })
        stage.say("初期費用はいくらですか", at: 20)
        try await settle()
        #expect(stage.answers.requests.count == 1, "オフにした後は送らない")

        stage.cues.setOn(true)
        #expect(await EdgeBench.wait { answers.asking != nil })
        try await settle()
        #expect(answers.answer == nil, "オンに戻しても、前の答えをまた出さない")
    }

    @Test func 次の会議に前の答えを混ぜない() async throws {
        let stage = try await Stage(), (indicator, _) = make(EdgeBench(), stage.cues), answers = indicator.answers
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
        let stage = try await Stage(), (indicator, _) = make(EdgeBench(), stage.cues)
        defer { indicator.dock.removeFromScreen() }
        stage.settings.settings.meetingCueGlance = false
        await stage.begin()
        stage.say("月額はいくらですか", at: 0)
        try await stage.sent(1)
        stage.answers.answer(0, .answered("1,200 円です。"))
        #expect(await EdgeBench.wait { indicator.answers.answer != nil })
        #expect(indicator.dock.state.shown == .closed, "開いた窓でだけ読める")
    }

    @Test func 送れない理由は欄を止めて伝える() async throws {
        let stage = try await Stage(hasMaterials: false), (indicator, _) = make(EdgeBench(), stage.cues)
        defer { indicator.dock.removeFromScreen() }
        await stage.begin()
        #expect(await EdgeBench.wait { indicator.answers.asking?.problem != nil })
        let asking = try #require(indicator.answers.asking)
        #expect(!asking.ask("月額は") && asking.note == stage.cues.status && indicator.answers.notice != nil)
        #expect(stage.answers.requests.isEmpty)
    }

    /// ポインタを載せている間は、CueGlance の時間も止まる。窓と別々に数えると、読んでいる途中で答えが替わる
    @Test func ポインタを載せている間は残り時間が減らない() async throws {
        var now = ContinuousClock.now
        let cues = SnapshotCues.cues(Meeting(start: Date(), kind: .online, stage: .recording), [SnapshotCues.booth]), glance = CueGlance(cues, now: { now })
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
        let bench = EdgeBench(), (indicator, controller) = make(bench, SnapshotCues.cues(Meeting(start: Date(), kind: .online, stage: .recording)))
        let dock = indicator.dock
        defer { dock.removeFromScreen() }
        func all(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(all) }
        func probes() -> [NSView] { dock.windowPanel.contentView.map(all)?.filter { $0 is WindowVisibility.Probe } ?? [] }
        try await settle()
        #expect(probes().isEmpty, "答えだけの窓や閉じた窓には、書き起こしがない")
        dock.setPinned(true)
        #expect(await EdgeBench.wait { probes().count == 1 })
        weak var probe = probes().first
        dock.setPinned(false)
        bench.point(dock, at: .zero, for: 1)
        #expect(await EdgeBench.wait { probe?.window == nil && probes().isEmpty })
        #expect(!controller.drafts.isNeeded)
    }

    /// 右の列の欄は、ふつうの窓に載る
    @Test func ふつうの窓でもEnterで送りEscで打つのをやめる() async throws {
        final class Log: ObservableObject { @Published var question = ""; var asked: [String] = [] }
        struct Host: View {
            @ObservedObject var log: Log
            var body: some View { MeetingAskBox(asking: .init(ask: { log.asked.append($0); return true }, answerNow: {}), question: $log.question).frame(width: 340) }
        }
        let log = Log(), window = NSWindow(contentRect: NSRect(x: -30000, y: -30000, width: 340, height: 60), styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: Host(log: log))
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
