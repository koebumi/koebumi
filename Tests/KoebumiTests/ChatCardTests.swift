import AppKit
import Combine
import SwiftUI
import Testing
@testable import Koebumi

/// 答えの札と、知らせと、つまみのメニュー
@MainActor
@Suite(.serialized) struct ChatCardTests {
    init() { TestHome.use() }

    private func cue(_ id: Int, _ text: String = "", state: MeetingCue.State = .finished, completed: Double? = 1, error: String? = nil) -> MeetingCue {
        MeetingCue(id: id, utterances: [], question: "質問", place: Double(id) * 10, request: CueRequest(context: [], utterance: "質問"), state: state,
                   outcome: CueOutcome(isQuestion: true, text: text, firstLine: 0.5, completed: completed, error: error))
    }

    /// 前の質問への答えが遅れて届いたら、そちらを目立たせる
    @Test func 目立つ色は質問の順ではなく最後に届いた答えに付ける() {
        let answers = MeetingWindowAnswers(), waiting = [1, 2, 3].map { cue($0, state: .running, completed: nil) }
        answers.show(waiting, unchecked: nil)
        #expect(answers.newest == nil)
        var cues = waiting
        for id in [2, 1, 3] {
            cues[id - 1] = cue(id, "答え \(id) です。", state: .running, completed: nil)
            answers.show(cues, unchecked: nil)
            #expect(answers.newest == id)
        }
        // 先に届いた答えの続きが届いても、替えない
        cues[1] = cue(2, "答え 2 です。\n- 続きです")
        answers.show(cues, unchecked: nil)
        #expect(answers.newest == 3)
    }

    @Test func 途中でエラーになった答えには理由を残しもう一度頼める() {
        let card = ChatCard(cue(1, "500 部の予定です。\n- 去年", state: .running, completed: nil))
        #expect(card.caution == .waiting)
        card.show(cue(1, "500 部の予定です。\n- 去年", completed: nil, error: "通信が切れました"), unchecked: nil)
        #expect(card.caution == .stopped("通信が切れました"))
        guard case .answer(let answer) = card.look else { Issue.record("届いた所までは残す"); return }
        #expect(answer.headline == "500 部の予定です。")
        // 自分で止めただけなら、理由はない
        #expect(ChatCard(cue(2, "500 部の予定です。", completed: nil)).caution == .stopped(nil))
    }

    /// 理由と「もう一度」が出て、押すとその質問を送り直す
    @Test func 途中で止まった答えのもう一度を押すと送り直す() async throws {
        let card = ChatCard(cue(1, "500 部の予定です。", completed: nil, error: "通信が切れました"))
        var count = 0
        func height(_ retry: (@MainActor () -> Void)?) -> CGFloat { NSHostingView(rootView: ChatAnswer(card: card, isNewest: true, limit: 400, retry: retry).frame(width: ChatMetrics.width)).fittingSize.height }
        #expect(height { } > height(nil) + 15, "頼めるときだけ、ボタンを出す")
        let window = Self.window(ChatAnswer(card: card, isNewest: true, limit: 400, retry: { count += 1 }), size: CGSize(width: ChatMetrics.width, height: height { }))
        defer { window.orderOut(nil) }
        try await Task.sleep(for: .milliseconds(80))
        try Self.click(window, NSPoint(x: ChatMetrics.answerInset.width + 20, y: ChatMetrics.answerInset.height + 14))
        #expect(await EdgeBench.wait { count == 1 })
    }

    @Test func 見た目が同じまま書き終わっても画面に伝わる() {
        let card = ChatCard(cue(1, "500 部の予定です。", completed: nil, error: "通信が切れました"))
        #expect(card.isDone)
        card.show(cue(1, state: .running, completed: nil), unchecked: nil)
        card.show(cue(1, "資料にありません", state: .running, completed: nil), unchecked: nil)
        #expect(!card.isDone)
        var count = 0
        let watch = card.$isDone.dropFirst().sink { if $0 { count += 1 } }
        card.show(cue(1, "資料にありません"), unchecked: nil)
        #expect(card.isDone && count == 1)
        withExtendedLifetime(watch) {}
    }

    /// 折るのは、1 行目と同じく、言葉の切れ目だけ。写し取る文は変えない
    @Test func 補足と資料にないことも言葉の切れ目で折る() throws {
        let points = ["パンフレットは月曜までに原稿をまとめ、火曜に印刷所へ送ります。届くのは金曜の午後です", "電源の数は、これから会場に確かめます。デモ機 2 台とモニター 1 台で、少なくとも 4 口要ります"], missing = "搬入の車を誰が出すかと、駐車の場所と、鍵を返す時刻"
        for count in [1, 2] {
            let card = ChatCard(cue(1, "準備は終わりました。\n" + points.prefix(count).map { "- " + $0 }.joined(separator: "\n") + "\n資料にないこと: " + missing))
            guard case .answer(let answer) = card.look else { Issue.record("答えになる"); return }
            #expect(answer.points == Array(points.prefix(count)) && answer.missing == missing)
            let folded = zip(card.points, answer.points).map { ($0, $1, ChatMetrics.size, ChatMetrics.answerWidth - (count > 1 ? ChatMetrics.bullet : 0)) }
                + [(try #require(card.missing), ChatCard.missing(missing), ChatMetrics.caution, ChatMetrics.answerWidth)]
            for (text, whole, size, width) in folded {
                let lines = text.components(separatedBy: "\n")
                #expect(lines.count > 1 && lines.allSatisfy { ChatMetrics.measure($0, size) <= width }, "\(lines)")
                #expect(text.filter { !$0.isWhitespace } == whole.filter { !$0.isWhitespace })
                // 行の境は、まとまりの境のどれか
                var ends = Set<Int>(), end = 0
                for phrase in ChatHeadline.phrases(whole) { end += phrase.count { !$0.isWhitespace }; ends.insert(end) }
                var place = 0
                for line in lines { place += line.count { !$0.isWhitespace }; #expect(ends.contains(place), "\(lines)") }
            }
        }
    }

    /// 広げた知らせが直って、別の知らせが出たら、短い 1 行に戻る
    @Test func 知らせが替わったら広げた状態を引き継がない() async throws {
        @MainActor final class Box: ObservableObject { @Published var notices = [MeetingWindowAnswers.Notice(text: String(repeating: "マイクの音が届いていません。", count: 4))] }
        struct Bar: View {
            @ObservedObject var box: Box
            var body: some View { VStack(spacing: 0) { ChatNoticeBar(notices: box.notices, limit: 200).layoutPriority(1); Color.clear.background(Probe()) } }
        }
        struct Probe: NSViewRepresentable {
            final class Space: NSView {}
            func makeNSView(context: Context) -> Space { Space() }
            func updateNSView(_ view: Space, context: Context) {}
        }
        let box = Box(), window = Self.window(Bar(box: box), size: CGSize(width: 292, height: 300))
        defer { window.orderOut(nil) }
        func space(_ view: NSView? = nil) -> CGFloat {
            let view = view ?? window.contentView!
            return view is Probe.Space ? view.frame.height : view.subviews.map { space($0) }.max() ?? 0
        }
        #expect(await EdgeBench.wait { space() == 300 - ChatMetrics.notice })
        try Self.click(window, NSPoint(x: 100, y: 300 - ChatMetrics.notice / 2))
        #expect(await EdgeBench.wait { space() < 300 - ChatMetrics.notice - 30 }, "押すと全文が出る")
        box.notices = [.init(text: String(repeating: "ディスクの空きが少なくなっています。", count: 4))]
        #expect(await EdgeBench.wait { space() == 300 - ChatMetrics.notice }, "次の知らせは、1 行から始める")
    }

    /// つまみの VoiceOver の操作は、メニューを出すだけ。録音は、メニューの中で選ぶまで止まらない
    @Test func つまみのメニューの操作だけでは録音は止まらない() async throws {
        let bench = EdgeBench(), meeting = Meeting(start: Date(), kind: .online, stage: .recording), store = MeetingStore(preview: [(meeting, MeetingContent())])
        let controller = MeetingController(preview: .recording, meetingID: meeting.id, startedAt: meeting.start)
        var stops = 0, opened: [CGRect] = []
        let indicator = MeetingIndicatorController(controller: controller, settings: SettingsStore(preview: AppSettings()), navigation: Navigation(), store: { store },
                                                   dock: EdgeDock(bench.environment()), isPageInFront: { false }, stop: { stops += 1 }, open: {})
        defer { indicator.dock.removeFromScreen() }
        indicator.update()
        indicator.popUp = { button, _, _ in opened.append(button) }
        for i in 1...2 {
            indicator.model.actions.menu()
            #expect(await EdgeBench.wait { opened.count == i })
        }
        #expect(stops == 0 && opened.allSatisfy { $0 == indicator.dock.tabFrame })
    }

    private static func window(_ view: some View, size: CGSize) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(origin: CGPoint(x: -30000, y: -30000), size: size), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: view.frame(width: size.width, height: size.height))
        window.orderBack(nil)
        window.contentView?.layoutSubtreeIfNeeded()
        return window
    }

    private static func click(_ window: NSWindow, _ point: NSPoint) throws {
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            window.sendEvent(try #require(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                                             context: nil, eventNumber: 0, clickCount: 1, pressure: 1)))
        }
    }
}
