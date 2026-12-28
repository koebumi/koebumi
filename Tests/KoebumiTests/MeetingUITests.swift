import AppKit
import SwiftUI
import Testing
@testable import Koebumi

@MainActor
@Suite struct MeetingUITests {
    private func utterance(_ id: Int, _ speaker: Utterance.Speaker = .others, at start: TimeInterval? = nil, _ text: String = "発言") -> Utterance {
        Utterance(id: id, speaker: speaker, start: start ?? Double(id) * 5, end: (start ?? Double(id) * 5) + 4, text: text)
    }

    private func meeting(title: String = "定例", stage: Meeting.Stage = .finished, problem: String? = nil) -> Meeting {
        Meeting(title: title, duration: 2530, kind: .online, stage: stage, problem: problem)
    }

    // MARK: 書き起こしの追いかけ

    @Test func followingStopsOnlyWhenTheReaderScrollsUp() {
        typealias G = TranscriptFollow.Geometry
        var follow = TranscriptFollow()
        let bottom = G(offset: 600, contentHeight: 1000, viewHeight: 400)
        let grown = G(offset: 600, contentHeight: 1100, viewHeight: 400)
        follow.scrolled(from: bottom, to: grown)
        #expect(follow.isFollowing, "発言が増えただけなら、追いかけ続ける")
        follow.scrolled(from: grown, to: G(offset: 600, contentHeight: 1100, viewHeight: 300))
        #expect(follow.isFollowing, "警告が出て見える高さが縮んだだけなら、追いかけ続ける")
        let reading = G(offset: 300, contentHeight: 1100, viewHeight: 400)
        follow.scrolled(from: grown, to: reading)
        #expect(!follow.isFollowing)
        let down = G(offset: 500, contentHeight: 1100, viewHeight: 400)
        follow.scrolled(from: reading, to: down)
        #expect(!follow.isFollowing, "下へ動かしても、いちばん下に着くまでは読み返している")
        follow.scrolled(from: down, to: G(offset: 690, contentHeight: 1100, viewHeight: 400))
        #expect(follow.isFollowing)
    }

    // MARK: メモ

    private final class Saved { var notes: [String] = [] }

    @Test func notesAreSavedOnceAfterTypingStops() async {
        let saved = Saved()
        let draft = MeetingNotesDraft("", delay: .milliseconds(60)) { saved.notes.append($0) }
        for text in ["あ", "あい", "あいう"] { draft.text = text }
        #expect(saved.notes.isEmpty)
        for _ in 0..<200 where saved.notes.isEmpty { try? await Task.sleep(for: .milliseconds(10)) }
        #expect(saved.notes == ["あいう"])
        draft.flush()
        #expect(saved.notes == ["あいう"], "変わっていなければ、離れるときに書き直さない")
    }

    @Test func notesAreNotLostWhenLeavingOrQuitting() {
        let saved = Saved()
        let draft = MeetingNotesDraft("", delay: .seconds(60)) { saved.notes.append($0) }
        draft.text = "離れる直前"
        draft.flush()
        draft.text = "終わる直前"
        NotificationCenter.default.post(name: NSApplication.willTerminateNotification, object: nil)
        #expect(saved.notes == ["離れる直前", "終わる直前"])
    }

    /// 会議を消した後に、待っていたメモがフォルダを作り直さない
    @Test func discardedNotesAreNeverSaved() async {
        let saved = Saved()
        let draft = MeetingNotesDraft("", delay: .milliseconds(20)) { saved.notes.append($0) }
        draft.text = "消した会議のメモ"
        draft.discard()
        try? await Task.sleep(for: .milliseconds(80))
        draft.flush()
        #expect(saved.notes.isEmpty)
    }

    // MARK: 中身

    @Test func theOpenDocumentFollowsItsOwnMeetingOnly() {
        let mine = meeting(), other = meeting()
        let store = MeetingStore(preview: [(mine, MeetingContent(utterances: [utterance(0, .me)])), (other, MeetingContent())])
        let document = MeetingDocument(mine.id, store: store)
        document.notes.text = "打っている途中"
        store.append(utterance(1, .me), to: mine.id)
        store.append(utterance(7), to: other.id)
        #expect(document.rows.map(\.id) == [0, 1])
        #expect(document.rows.map(\.showsSpeaker) == [true, false], "同じ人が続けて話したら、名前は 1 回だけ")
        #expect(document.notes.text == "打っている途中", "発言が増えても、打っているメモを戻さない")
        store.saveMinutes(Minutes(title: "題"), for: mine.id)
        #expect(document.minutes?.title == "題")
        #expect(document.exported().notes == "打っている途中")
    }

    @Test func sourcesAreInSpokenOrderWithoutMissingOnes() {
        let one = meeting()
        // 番号は書き起こせた順なので、話した順とは違うことがある
        let store = MeetingStore(preview: [(one, MeetingContent(utterances: [utterance(4, at: 3), utterance(2, at: 9), utterance(3, at: 12)]))])
        #expect(MeetingDocument(one.id, store: store).sources([3, 2, 99, 4, 2]).map(\.id) == [4, 2, 3])
    }

    @Test func statusShowsWhatMattersMost() {
        let done = meeting(), waiting = meeting(stage: .transcribing), stuck = meeting(stage: .transcribing, problem: "理由")
        #expect(MeetingStatus(done, recording: nil, minutes: nil) == .idle)
        #expect(MeetingStatus(meeting(stage: .recording, problem: "理由"), recording: nil, minutes: nil) == .stopped("理由"))
        #expect(MeetingStatus(stuck, recording: stuck.id, minutes: nil) == .recording, "録音中の問題は警告で出す")
        #expect(MeetingStatus(waiting, recording: nil, minutes: .failed("前の失敗")) == .transcribing)
        let new = meeting(stage: .recording)
        #expect(MeetingStatus(new, recording: nil, opening: [new.id], minutes: nil) == .preparing, "まだ録れていないので、書き起こし中とは出さない")
        #expect(MeetingStatus(new, recording: new.id, opening: [new.id], minutes: nil) == .recording)
        #expect(MeetingStatus(done, recording: UUID(), minutes: .failed("失敗")) == .failed("失敗"))
        #expect(MeetingStatus(done, recording: nil, minutes: .writing) == .writing)
        #expect(MeetingStatus(meeting(stage: .recording), recording: nil, minutes: nil) == .transcribing, "途中で終わった録音は、残りを書き起こす")
    }

    // MARK: Markdown

    @Test func markdownLeavesOutEmptySections() {
        let content = MeetingContent(utterances: [utterance(0, .me, at: 65, "始めます")], notes: "  \n", minutes: Minutes(
            title: "", decisions: [.init(text: "500 部\n印刷する", sources: [0])], actions: [.init(task: "原稿", owner: "佐藤", due: "金曜", sources: [0]), .init(task: "連絡", fromNotes: true)],
            topics: [.init(heading: "空の話題", points: [])]))
        let text = MeetingMarkdown.text(meeting(title: "定例\n会議"), content, includesTranscript: false)
        #expect(text.hasPrefix("# 定例 会議\n"))
        #expect(text.contains("## \(MinutesSection.decisions.title)\n\n- 500 部 印刷する\n"))
        #expect(text.contains("- [ ] 原稿" + t("（担当: 佐藤、期限: 金曜）", " (Owner: 佐藤, Due: 金曜)")))
        #expect(text.contains("\n- [ ] 連絡\n"))
        for title in [MinutesSection.summary.title, MinutesSection.openQuestions.title, MinutesSection.topics.title, t("メモ", "Notes"), t("書き起こし", "Transcript")] {
            #expect(!text.contains("## " + title), "\(title) は空なので出さない")
        }
        #expect(!text.contains("空の話題"))
        let full = MeetingMarkdown.text(meeting(), content, includesTranscript: true)
        #expect(full.hasSuffix("**\(Utterance.Speaker.me.title) 1:05** 始めます\n"))
    }

    /// 受け取った人にも、まとめきれなかった議事録だと分かるようにする
    @Test func joinedMinutesSaySoInMarkdown() {
        var minutes = Minutes(title: "", summary: [.init(text: "要点", sources: [])])
        #expect(!MeetingMarkdown.text(meeting(), MeetingContent(minutes: minutes), includesTranscript: false).contains("つないだだけ"))
        minutes.isJoinedOnly = true
        #expect(MeetingMarkdown.text(meeting(), MeetingContent(minutes: minutes), includesTranscript: false).contains("つないだだけ"))
    }

    @Test func markdownItemsDoNotTurnIntoOtherMarkup() {
        let minutes = Minutes(title: "", summary: [.init(text: "# 見出しではない", fromNotes: true), .init(text: "-5 度", fromNotes: true), .init(text: "- 項目", fromNotes: true)])
        let text = MeetingMarkdown.text(meeting(), MeetingContent(minutes: minutes), includesTranscript: false)
        #expect(text.contains("- \\# 見出しではない\n- -5 度\n- \\- 項目"))
    }

    @Test func fileNamesAreSafe() {
        #expect(MeetingMarkdown.fileName(meeting(title: "../A/B: 案")) == "-A-B- 案.md")
        #expect(MeetingMarkdown.fileName(meeting(title: "...")) == "Koebumi.md")
        #expect(MeetingMarkdown.fileName(meeting(title: String(repeating: "長", count: 300))).utf8.count <= 255, "macOS で保存できる長さ")
    }

    // MARK: ⌘K

    @Test func paletteOffersStartOrStopButNotBoth() {
        func actions(_ phase: MeetingController.Phase) -> Set<String> {
            let state = SettingsScreenState(settings: AppSettings(), meetingPhase: phase)
            return Set(CommandCatalog.fixedItems(state, lastOutput: nil).map(\.id))
                .intersection([CommandAction.meetingOnline, .meetingInPerson, .meetingStop].map(\.id))
        }
        #expect(actions(.idle) == [CommandAction.meetingOnline.id, CommandAction.meetingInPerson.id])
        #expect(actions(.starting).isEmpty)
        #expect(actions(.recording) == [CommandAction.meetingStop.id])
    }

    // MARK: 小さな窓

    @Test func noticeStaysOnScreenAndOffTheVoiceBar() {
        let screen = CGRect(x: -1440, y: 100, width: 1440, height: 800), size = CGSize(width: 130, height: 60)
        let place = { MeetingNoticePlacement.frame(size: size, in: screen, moved: $0, avoiding: []) }
        #expect(MeetingNoticePlacement.body(of: place(nil)).maxX == screen.maxX - 16)
        for point in [CGPoint(x: -9999, y: -9999), CGPoint(x: 9999, y: 9999), CGPoint(x: -720, y: 100), CGPoint(x: -980, y: 260)] {
            let frame = place(point)
            #expect(screen.contains(frame))
            let bar = CGRect(x: screen.midX - 260, y: screen.minY, width: 520, height: 170)
            #expect(!frame.intersects(bar), "\(point)")
        }
        #expect(place(CGPoint(x: -1300, y: 500)).origin == CGPoint(x: -1300, y: 500), "空いている所なら、置いた所のまま")
    }

    private func wait(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<300 where !condition() { try? await Task.sleep(for: .milliseconds(10)) }
        return condition()
    }

    @Test func indicatorHidesWhileThePageIsInFront() async {
        final class Front { var value = true }
        let front = Front()
        let indicator = MeetingIndicatorController(controller: MeetingController(preview: .recording, meetingID: UUID(), startedAt: Date()),
                                                   settings: SettingsStore(preview: AppSettings()), navigation: Navigation(), dock: EdgeBench().dock(),
                                                   isPageInFront: { front.value }, open: {})
        defer { indicator.dock.removeFromScreen() }
        indicator.update()
        #expect(!indicator.dock.tabPanel.isVisible)
        front.value = false
        indicator.update()
        #expect(await wait { indicator.dock.tabPanel.isVisible && indicator.dock.tabPanel.alphaValue == 1 })
        #expect(!indicator.dock.tabPanel.isKeyWindow && !indicator.dock.tabPanel.canBecomeKey, "打っているアプリからフォーカスを奪わない")
        #expect(indicator.dock.tabPanel.sharingType == .none)
        front.value = true
        indicator.update()
        #expect(await wait { !indicator.dock.tabPanel.isVisible })
    }

    @Test func indicatorNeverShowsWithoutARecording() async {
        for phase in [MeetingController.Phase.idle, .starting] {
            let indicator = MeetingIndicatorController(controller: MeetingController(preview: phase), settings: SettingsStore(preview: AppSettings()),
                                                       navigation: Navigation(), dock: EdgeBench().dock(), isPageInFront: { false }, open: {})
            indicator.update()
            try? await Task.sleep(for: .milliseconds(50))
            #expect(!indicator.dock.tabPanel.isVisible)
        }
    }

    /// 押すと開き、ドラッグすると動く。片方の操作で両方が起きない
    @Test func handleTellsAClickFromADrag() throws {
        let window = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 120, height: 40), styleMask: .borderless, backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let handle = PanelHandle.HandleView(frame: NSRect(x: 0, y: 0, width: 120, height: 40))
        window.contentView = handle
        var log: [String] = []
        handle.click = { log.append("click") }
        handle.moved = { log.append("moved") }
        func event(_ type: NSEvent.EventType, _ x: CGFloat, _ y: CGFloat) throws -> NSEvent {
            try #require(NSEvent.mouseEvent(with: type, location: NSPoint(x: x, y: y), modifierFlags: [], timestamp: 0, windowNumber: 0,
                                            context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        }
        handle.mouseDown(with: try event(.leftMouseDown, 20, 20))
        handle.mouseDragged(with: try event(.leftMouseDragged, 22, 21))
        handle.mouseUp(with: try event(.leftMouseUp, 22, 21))
        #expect(log == ["click"], "手のぶれは、押したことにする")
        #expect(window.frame.origin == NSPoint(x: 200, y: 200))
        handle.mouseDown(with: try event(.leftMouseDown, 20, 20))
        handle.mouseDragged(with: try event(.leftMouseDragged, 60, 5))
        #expect(window.frame.origin == NSPoint(x: 240, y: 185))
        // パネルが動いた後は、同じ画面上の位置でも、窓の中の座標は変わる
        handle.mouseDragged(with: try event(.leftMouseDragged, 20, 20))
        #expect(window.frame.origin == NSPoint(x: 240, y: 185))
        handle.mouseUp(with: try event(.leftMouseUp, 20, 20))
        #expect(log == ["click", "moved"])
    }
}

/// 1,000 発言の会議を、本物の画面と同じ部品で動かす
@MainActor
@Suite(.serialized) struct LongMeetingTests {
    init() { TestHome.use() }

    private static func utterance(_ i: Int) -> Utterance {
        Utterance(id: i, speaker: i / 3 % 2 == 0 ? .me : .others, start: Double(i) * 7, end: Double(i) * 7 + 6,
                  text: "発言 \(i)。" + String(repeating: "長さをそろえない文です。", count: i % 7))
    }

    @MainActor private final class Screen {
        let meeting = Meeting(start: Date().addingTimeInterval(-7000), kind: .online, stage: .recording)
        let store: MeetingStore
        let controller: MeetingController
        let document: MeetingDocument
        let window: NSWindow
        let host: NSView
        private(set) var openingTime = 0.0

        init(_ count: Int) {
            store = MeetingStore(preview: [(meeting, MeetingContent(utterances: (0..<count).map(LongMeetingTests.utterance)))])
            controller = MeetingController(preview: .recording, meetingID: meeting.id, startedAt: meeting.start)
            let start = clock()
            document = MeetingDocument(meeting.id, store: store)
            let view = MeetingRecordingView(meeting: meeting, document: document, controller: controller, title: MeetingTitle(meeting: meeting, draft: document.title))
                .environmentObject(Navigation())
                .frame(width: 860, height: 700)
            host = NSHostingView(rootView: view)
            window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 860, height: 700), styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            openingTime = Double(clock() - start) / Double(CLOCKS_PER_SEC)
            pump(0.3)
        }

        func pump(_ seconds: TimeInterval) {
            RunLoop.main.run(until: Date().addingTimeInterval(seconds))
            host.layoutSubtreeIfNeeded()
        }

        /// CPU 時間（ほかのテストと同時に動くと増えるので、上限はゆるめに使う）
        func cost(_ times: Int, _ body: (Int) -> Void) -> Double {
            let start = clock()
            for i in 0..<times { body(i); pump(0.001) }
            return Double(clock() - start) / Double(CLOCKS_PER_SEC) / Double(times)
        }

        /// 書き起こしのスクロール（メモ欄の NSScrollView と区別するため、いちばん中身が高いものを選ぶ）
        var scroll: NSScrollView? {
            func all(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(all) }
            return all(host).compactMap { $0 as? NSScrollView }.max { ($0.documentView?.frame.height ?? 0) < ($1.documentView?.frame.height ?? 0) }
        }

        /// いちばん下までの残り
        var remaining: CGFloat {
            guard let scroll, let content = scroll.documentView else { return .infinity }
            return content.frame.height - scroll.contentView.bounds.maxY
        }

        func scroll(to y: CGFloat) {
            guard let scroll else { return }
            scroll.contentView.scroll(to: NSPoint(x: 0, y: y))
            scroll.reflectScrolledClipView(scroll.contentView)
        }
    }

    @Test func staysAtTheLatestUnlessReadingBack() throws {
        let screen = Screen(200)
        _ = try #require(screen.scroll)
        #expect(screen.remaining <= TranscriptFollow.slack, "開いたら最新の発言が見える")
        for i in 200..<215 { screen.store.append(Self.utterance(i), to: screen.meeting.id); screen.pump(0.05) }
        screen.pump(0.8)
        #expect(screen.remaining <= TranscriptFollow.slack, "新しい発言に合わせて下へ進む（残り \(screen.remaining)）")
        let y = max(0, (screen.scroll?.contentView.bounds.minY ?? 0) - 1500)
        screen.scroll(to: y)
        screen.pump(0.3)
        let before = screen.scroll?.contentView.bounds.minY ?? -1
        for i in 215..<225 { screen.store.append(Self.utterance(i), to: screen.meeting.id); screen.pump(0.05) }
        screen.pump(0.5)
        #expect(abs((screen.scroll?.contentView.bounds.minY ?? 0) - before) < 1, "読み返している間は動かさない")
        #expect(screen.remaining > 1000)
    }

    @Test func aThousandUtterancesStayCheap() throws {
        let small = Screen(20), screen = Screen(1000)
        _ = try #require(screen.scroll)
        func levels(_ s: Screen) -> Double { s.cost(100) { s.controller.levels.me = Float($0 % 10) / 10; s.controller.levels.others = Float($0 % 7) / 7 } }
        let level20 = levels(small), level1000 = levels(screen)
        let append = screen.cost(30) { screen.store.append(Self.utterance(1000 + $0), to: screen.meeting.id) }
        screen.pump(0.5)
        let height = screen.scroll?.documentView?.frame.height ?? 0
        let step = screen.cost(100) { screen.scroll(to: height - 700 - CGFloat($0) * 120) }
        func ms(_ s: Double) -> String { String(format: "%.1f ms", s * 1000) }
        print("1,000 発言の会議: 開く \(ms(screen.openingTime))、音量の更新 \(ms(level1000))（20 発言なら \(ms(level20))）、発言の追加 \(ms(append))、スクロール 120pt \(ms(step))")
        #expect(screen.openingTime < 1.5)
        #expect(append < 0.1)
        #expect(level1000 < 0.05)
        #expect(step < 0.05)
    }

    /// 話している途中の文は 1 秒に何度も変わる。文が伸びるだけなら、1,000 発言の行を描き直さない
    @Test func draftsStayCheapInALongMeeting() throws {
        let small = Screen(20), screen = Screen(1000)
        _ = try #require(screen.scroll)
        func grow(_ s: Screen) -> Double {
            s.cost(100) { s.controller.drafts.show([DraftSpan(id: 1, start: 8000, end: 8010, text: String(repeating: "話している途中の文", count: 1 + $0 / 10))], for: .others) }
        }
        let grow20 = grow(small), grow1000 = grow(screen)
        let rows = screen.cost(50) { screen.controller.drafts.show((0...($0 % 3)).map { DraftSpan(id: $0, start: 8000 + Double($0), end: 8010, text: "行\($0)") }, for: .others) }
        func ms(_ s: Double) -> String { String(format: "%.1f ms", s * 1000) }
        print("1,000 発言の会議の仮の文: 文が伸びる \(ms(grow1000))（20 発言なら \(ms(grow20))）、行が増減する \(ms(rows))")
        #expect(grow1000 < 0.05)
        #expect(rows < 0.1)
    }

    /// 下まで見ているときは、仮の文が伸びても最新が見え続ける。読み返しているときは動かさない
    @Test func followsAGrowingDraftUnlessReadingBack() throws {
        let screen = Screen(200)
        _ = try #require(screen.scroll)
        func say(_ count: Int) { screen.controller.drafts.show([DraftSpan(id: 1, start: 8000, end: 8010, text: String(repeating: "話している途中の文です。", count: count))], for: .others) }
        for i in 1..<30 { say(i); screen.pump(0.04) }
        screen.pump(0.8)
        #expect(screen.remaining <= TranscriptFollow.slack, "残り \(screen.remaining)")
        // 確定して縮んでも、下に付いたまま
        screen.store.append(Self.utterance(200), to: screen.meeting.id)
        say(2)
        screen.pump(0.5)
        for i in 2..<20 { say(i); screen.pump(0.04) }
        screen.pump(0.8)
        #expect(screen.remaining <= TranscriptFollow.slack, "残り \(screen.remaining)")
        screen.scroll(to: max(0, (screen.scroll?.contentView.bounds.minY ?? 0) - 1500))
        screen.pump(0.3)
        let before = screen.scroll?.contentView.bounds.minY ?? -1
        for i in 20..<40 { say(i); screen.pump(0.04) }
        screen.controller.drafts.clear()
        screen.pump(0.5)
        #expect(abs((screen.scroll?.contentView.bounds.minY ?? 0) - before) < 1, "読み返している間は動かさない")
    }

    /// 根拠から飛ぶと、離れた発言でも画面の中に出る
    @Test func jumpsToAFarUtterance() async throws {
        final class Frames { var shown: [Int: CGRect] = [:] }
        let frames = Frames()
        let rows = TranscriptRow.rows((0..<1000).map(Self.utterance))
        for id in [900, 3, 999] {
            frames.shown = [:]
            let view = Page(top: 18) {
                TranscriptList(rows: rows)
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frames.shown[-1] = $0 }
            }
            .environment(\.pageTarget, PageTarget(page: .meetings, place: .utterance(id)))
            .frame(width: 860, height: 600)
            let host = NSHostingView(rootView: view)
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 860, height: 600), styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            // 飛ぶのは .task の中なので、メインスレッドを空けて待つ（RunLoop を回すだけでは動かない）
            for _ in 0..<60 { try await Task.sleep(for: .milliseconds(20)); host.layoutSubtreeIfNeeded() }
            func all(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(all) }
            let scroll = try #require(all(host).compactMap { $0 as? NSScrollView }.first)
            let list = try #require(frames.shown[-1]), visible = scroll.contentView.bounds
            // 見積もりの高さは行ごとにずれるので、同じ割合の所に来たかをゆるく見る
            let place = (visible.midY / list.height) * 1000
            print("発言 \(id) へ飛んだ後の中央は、およそ \(Int(place)) 番目")
            #expect(abs(place - Double(id)) < 25)
        }
    }
}
