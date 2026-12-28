import AppKit
import SwiftUI
import Testing
@testable import Koebumi

/// 音を出さない装置。録音を始める・止める流れだけを、本物の MeetingController で動かす
private final class SilentCapture: MeetingCapture, @unchecked Sendable {
    var now: TimeInterval { 5 }
    var isOtherAppPlaying: Bool { false }
    func selectMicrophone(_ uid: String?) {}
    func start(_ kind: Meeting.Kind, deliver: @escaping @Sendable (MeetingChannel, [Float], TimeInterval) -> Void) async throws {}
    func stop() async {}
}

@MainActor
@Suite(.serialized) struct MeetingScreenTests {
    init() { TestHome.use() }

    private func all(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(all) }

    private func utterance(_ id: Int, _ speaker: Utterance.Speaker, _ start: Double) -> Utterance {
        Utterance(id: id, speaker: speaker, start: start, end: start + 4, text: "発言 \(id)。" + String(repeating: "長い文です。", count: 12))
    }

    private func window(_ view: some View, _ size: NSSize = NSSize(width: 860, height: 700)) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: view.frame(width: size.width, height: size.height))
        return window
    }

    private func settle(_ window: NSWindow, _ milliseconds: Int = 500) async throws {
        for _ in 0..<(milliseconds / 20) {
            try await Task.sleep(for: .milliseconds(20))
            window.contentView?.layoutSubtreeIfNeeded()
        }
    }

    /// 2 つの音声を別々に書き起こすので、最後の発言より前に入ることがある。一度読み返してから下へ戻した後でも、下へ進む
    @Test(arguments: [true, false]) func followsUtterancesInsertedBeforeTheLast(_ before: Bool) async throws {
        let meeting = Meeting(start: Date().addingTimeInterval(-900), kind: .online, stage: .recording)
        let store = MeetingStore(preview: [(meeting, MeetingContent(utterances: (0..<60).map { utterance($0, .others, Double($0) * 10) }))])
        let document = MeetingDocument(meeting.id, store: store)
        let window = window(LiveTranscriptView(document: document, drafts: MeetingDrafts()))
        try await settle(window)
        let scroll = try #require(all(window.contentView!).compactMap { $0 as? NSScrollView }.first)
        func remaining() -> CGFloat { (scroll.documentView?.frame.height ?? 0) - scroll.contentView.bounds.maxY }
        /// このウインドウの中だけに、ホイールの操作を渡す
        func wheel(_ dy: Int32, times: Int) async throws {
            for _ in 0..<times {
                let event = try #require(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: dy, wheel2: 0, wheel3: 0))
                scroll.scrollWheel(with: try #require(NSEvent(cgEvent: event)))
                try await settle(window, 40)
            }
        }
        try await wheel(100, times: 10)
        #expect(remaining() > 500)
        try await wheel(-100, times: 30)
        try await settle(window)
        for i in 0..<4 {
            store.append(utterance(60 + i, .me, before ? 585 + Double(i) : 600 + Double(i)), to: meeting.id)
            try await settle(window, 200)
        }
        try await settle(window, 800)
        #expect(remaining() <= TranscriptFollow.slack)
    }

    /// 名前を打っている間に録音が止まっても、打った名前が残る
    @Test func theNameBeingTypedSurvivesTheEndOfRecording() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("koebumi-name-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MeetingStore(root: root), settings = SettingsStore(preview: AppSettings())
        var dependencies = MeetingController.Dependencies()
        dependencies.store = { store }
        dependencies.settings = { settings }
        dependencies.makeCapture = { SilentCapture() }
        dependencies.obstacle = { _ in "まだ" }
        dependencies.isDictating = { false }
        dependencies.requestMicrophone = { true }
        dependencies.freeSpace = { _ in 10_000_000_000 }
        dependencies.onFinished = { _, _ in }
        let controller = MeetingController(dependencies)
        controller.start(.online)
        for _ in 0..<300 where controller.phase != .recording { try await Task.sleep(for: .milliseconds(10)) }
        let id = try #require(controller.meetingID)
        let navigation = Navigation()
        navigation.open(meeting: id)
        let window = window(MeetingsView()
            .environment(\.meetingsPreview, MeetingsPreview(store: store, controller: controller, minutes: MinutesCoordinator(preview: [:])))
            .environmentObject(navigation).environmentObject(settings))
        window.orderBack(nil)
        defer { window.orderOut(nil) }
        try await settle(window)
        let content = try #require(window.contentView)
        func field() -> NSTextField? { all(content).compactMap { $0 as? NSTextField }.first { $0.isEditable } }
        // 鉛筆のボタンは NSView にならないので、名前の行を順に押して探す
        search: for y in stride(from: 60.0, through: 110, by: 10) {
            for x in stride(from: 40.0, through: 600, by: 10) {
                for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                    window.sendEvent(try #require(NSEvent.mouseEvent(with: type, location: NSPoint(x: x, y: content.bounds.height - y), modifierFlags: [],
                        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)))
                }
                try await Task.sleep(for: .milliseconds(5))
                content.layoutSubtreeIfNeeded()
                if field() != nil { break search }
            }
        }
        try await settle(window)
        let typing = try #require(field())
        window.makeFirstResponder(typing)
        try #require(typing.currentEditor() as? NSTextView).insertText("来期の相談", replacementRange: NSRange(location: NSNotFound, length: 0))
        try await settle(window)
        controller.stop()
        try await settle(window, 800)
        #expect(field()?.stringValue == "来期の相談")
    }

    /// 消え始めた直後に出すことになっても、透明のまま残らない
    @Test func theIndicatorComesBackWhileFadingOut() async throws {
        final class Front { var value = false }
        let front = Front()
        let indicator = MeetingIndicatorController(controller: MeetingController(preview: .recording, meetingID: UUID(), startedAt: Date()),
                                                   settings: SettingsStore(preview: AppSettings()), navigation: Navigation(), dock: EdgeBench().dock(),
                                                   isPageInFront: { front.value }, open: {})
        defer { indicator.dock.removeFromScreen() }
        func shown() async throws -> Bool {
            for _ in 0..<300 {
                if indicator.dock.tabPanel.isVisible, indicator.dock.tabPanel.alphaValue == 1 { return true }
                try await Task.sleep(for: .milliseconds(10))
            }
            return false
        }
        indicator.update()
        #expect(try await shown())
        front.value = true
        indicator.update()
        front.value = false
        indicator.update()
        try await Task.sleep(for: .milliseconds(600))
        #expect(try await shown())
    }

    /// 書き出した文を Markdown として読むと、元の文に戻る
    @Test(arguments: ["1. 受付を決める", "2) 受付", "---", "* * *", "型は List<String> と __init__", "5 * 3 * 2 と `code`", "[社内](秘)", "- 項目", "# 見出し", "a\\_b", "&amp; と &lt;", "~~消す~~"])
    func markdownKeepsTheTextAsIs(_ text: String) throws {
        let meeting = Meeting(title: "題", kind: .online, stage: .finished)
        let content = MeetingContent(utterances: [Utterance(id: 0, speaker: .me, start: 0, end: 1, text: text)],
                                     minutes: Minutes(title: "", summary: [.init(text: text, sources: [0])]))
        let markdown = MeetingMarkdown.text(meeting, content, includesTranscript: true)
        let read = try AttributedString(markdown: markdown, options: .init(interpretedSyntax: .full))
        var paragraphs: [String] = []
        for (block, range) in read.runs[\.presentationIntent] {
            // 見出し・箇条書き 1 つ・段落のどれか。中に別の箇条書きや引用ができていれば、部品が増える
            #expect((block?.components.count ?? 0) <= 3)
            paragraphs.append(String(read[range].characters))
        }
        #expect(paragraphs.filter { $0 == text }.count == 1, "箇条書き: \(markdown)")
        #expect(paragraphs.contains { $0.hasSuffix(text) && $0 != text }, "書き起こし: \(markdown)")
    }

    // MARK: 小さな窓

    private func indicator(_ controller: MeetingController, _ navigation: Navigation, front: @escaping @MainActor () -> Bool) -> MeetingIndicatorController {
        MeetingIndicatorController(controller: controller, settings: SettingsStore(preview: AppSettings()), navigation: navigation, dock: EdgeBench().dock(), isPageInFront: front, open: {})
    }

    private func wait(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<300 where !condition() { try? await Task.sleep(for: .milliseconds(10)) }
        return condition()
    }

    /// 録音中に別の会議を読んでいると、画面のどこにも止めるボタンがない
    @Test func theIndicatorShowsWhileReadingAnotherMeeting() async {
        let recording = UUID(), navigation = Navigation()
        let indicator = indicator(MeetingController(preview: .recording, meetingID: recording, startedAt: Date()), navigation) { true }
        defer { indicator.dock.removeFromScreen() }
        navigation.open(meeting: UUID())
        #expect(await wait { indicator.dock.tabPanel.isVisible && indicator.dock.tabPanel.alphaValue == 1 })
        navigation.open(meeting: recording)
        #expect(await wait { !indicator.dock.tabPanel.isVisible })
    }

    /// 自分で止めていないときの理由は、閉じるか、議事録の画面を開くまで残る。一度開いたら、離れてもまた出さない
    @Test func theReasonStaysUntilItIsRead() async throws {
        final class Front { var value = false }
        let front = Front()
        let indicator = indicator(MeetingController(preview: .idle), Navigation()) { front.value }
        defer { indicator.dock.removeFromScreen() }
        indicator.show(stopReason: "Mac がスリープしたので録音を止めました。ここまでの録音は残っています。")
        #expect(await wait { indicator.dock.tabPanel.isVisible && indicator.dock.tabPanel.alphaValue == 1 })
        #expect(!indicator.dock.tabPanel.isKeyWindow && indicator.dock.state.shown == .open, "窓を開いたまま出す")
        indicator.update()
        #expect(indicator.dock.tabPanel.isVisible && indicator.dock.windowPanel.isVisible)
        front.value = true
        indicator.update()
        #expect(await wait { !indicator.dock.tabPanel.isVisible })
        front.value = false
        indicator.update()
        try await Task.sleep(for: .milliseconds(100))
        #expect(!indicator.dock.tabPanel.isVisible)

        indicator.show(stopReason: "理由")
        #expect(await wait { indicator.dock.tabPanel.isVisible && indicator.dock.tabPanel.alphaValue == 1 })
        indicator.show(stopReason: nil)
        #expect(await wait { !indicator.dock.tabPanel.isVisible })
    }

    /// チェックは、自分で止めたときだけ見せる。勝手に止まったときは、理由の窓を出す
    @Test(arguments: [true, false]) func theCheckShowsOnlyWhenStoppedByHand(_ isByHand: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("koebumi-check-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MeetingStore(root: root), settings = SettingsStore(preview: AppSettings())
        var dependencies = MeetingController.Dependencies()
        dependencies.store = { store }
        dependencies.settings = { settings }
        dependencies.makeCapture = { SilentCapture() }
        dependencies.obstacle = { _ in "まだ" }
        dependencies.isDictating = { false }
        dependencies.requestMicrophone = { true }
        dependencies.freeSpace = { _ in 10_000_000_000 }
        dependencies.onFinished = { _, _ in }
        let controller = MeetingController(dependencies), indicator = indicator(controller, Navigation()) { false }
        defer { indicator.dock.removeFromScreen() }
        controller.start(.online)
        #expect(await wait { indicator.dock.tabMotion.phase == .recording && !indicator.dock.isMoving })
        if isByHand { controller.stop() } else { controller.stop(because: "理由") }
        #expect(await wait { indicator.dock.tabMotion.phase != .recording })
        #expect(indicator.dock.tabMotion.phase == (isByHand ? .done : .leaving))
        #expect(await wait { !indicator.dock.tabPanel.isVisible })
    }

    // MARK: 名前

    @Test func theNameIsKeptWhenLeavingButNotErased() {
        var saved: [String] = []
        let draft = MeetingTitleDraft { saved.append($0) }
        draft.leave()
        draft.text = " 打った名前 "
        draft.leave()
        draft.text = "  "
        draft.leave()
        #expect(saved == ["打った名前"] && draft.text == nil)
        draft.text = "やめた名前"
        draft.discard()
        draft.leave()
        #expect(saved == ["打った名前"])
        draft.text = ""
        draft.commit()
        #expect(saved == ["打った名前", ""], "自分で保存を押したなら、名前なしに戻せる")
    }

    /// 名前のない会議の日付は、Mac の言語ではなくアプリの言語で書く
    @Test func theDateInAnUntitledNameFollowsTheApp() {
        let meeting = Meeting(start: Date().addingTimeInterval(-60), kind: .online)
        #expect(meeting.displayTitle.contains(relativeDate(meeting.start, now: .distantPast)))
        #expect(!meeting.displayTitle.contains(t("今日", "Today")), "明日には違う名前になる")
    }

    // MARK: 議事録のところに出すもの

    @Test func minutesCanBeMadeFromAStoppedTranscript() {
        let stopped = MeetingStatus.stopped("理由")
        #expect(stopped.offer(hasContent: true, choosingEngine: false) == .write)
        #expect(stopped.offer(hasContent: true, choosingEngine: true) == .chooseEngine)
        #expect(MeetingStatus.failed("理由").offer(hasContent: true, choosingEngine: true) == .chooseEngine)
        // 送るものがない会議では、送り先を選ばせない
        for status in [stopped, .failed("理由"), .idle] {
            for choosing in [true, false] {
                #expect(status.offer(hasContent: false, choosingEngine: choosing) == (status == .idle ? .noSpeech : .nothing))
            }
        }
        #expect(MeetingStatus.transcribing.offer(hasContent: false, choosingEngine: true) == .chooseEngine, "これから文が届く")
    }

    // MARK: 書き起こせなかったところ

    @Test func missedPartsAppearAtTheirTime() {
        let rows = TranscriptRow.rows([utterance(0, .others, 0), utterance(1, .others, 100), utterance(2, .others, 200)])
        let missed: [Meeting.Missed] = [.init(speaker: .me, start: 300, end: 330), .init(speaker: .others, start: 50, end: 80)]
        let items = TranscriptItem.items(rows, missed: missed)
        #expect(items.map { if case .row(let row) = $0 { return row.id } else { return -1 } } == [0, -1, 1, 2, -1])
        #expect(items.map { if case .row(let row) = $0 { return row.showsSpeaker } else { return false } } == [true, false, true, false, false])
        #expect(Set(items.map(\.id)).count == 5)
        #expect(items[0].id == rows[0].anchor, "根拠から飛ぶときの目印と同じ値")
    }

    @Test func markdownTellsWhatIsMissingOrUnsupported() {
        var meeting = Meeting(title: "題", kind: .online, stage: .finished)
        meeting.missed = [.init(speaker: .others, start: 50, end: 80)]
        let minutes = Minutes(title: "", summary: [.init(text: "根拠あり", sources: [0]), .init(text: "メモ", fromNotes: true), .init(text: "推測"), .init(text: "消えた", sources: [9])],
                              actions: [.init(task: "連絡")])
        let content = MeetingContent(utterances: [utterance(0, .me, 0), utterance(1, .me, 100)], minutes: minutes)
        let mark = t("（根拠なし）", " (no source)")
        let short = MeetingMarkdown.text(meeting, content, includesTranscript: false)
        #expect(short.contains("- 根拠あり\n- メモ\n- 推測\(mark)\n- 消えた\(mark)\n") && short.contains("- [ ] 連絡\(mark)\n"))
        #expect(short.contains(meeting.missed[0].label), "書き起こしを付けなくても、抜けがあると分かる")
        let full = MeetingMarkdown.text(meeting, content, includesTranscript: true)
        let transcript = full.components(separatedBy: "## " + t("書き起こし", "Transcript"))[1]
        #expect(transcript.components(separatedBy: "\n\n").filter { !$0.isEmpty }.map { $0.contains(meeting.missed[0].label) } == [false, true, false])
    }

    /// 「要確認」は、書き出した先でも、担当と期限のどちらに付いているか分かる
    @Test func markdownMarksWhatCouldNotBeConfirmed() {
        let minutes = Minutes(title: "", actions: [.init(task: "連絡", owner: "佐藤", due: "金曜", sources: [0], isDueUnconfirmed: true), .init(task: "印刷", owner: "田村", sources: [0], isOwnerUnconfirmed: true)])
        let text = MeetingMarkdown.text(Meeting(title: "題", kind: .online, stage: .finished), MeetingContent(utterances: [utterance(0, .me, 0)], minutes: minutes), includesTranscript: false)
        #expect(text.contains(t("- [ ] 連絡（担当: 佐藤、期限: 金曜〔要確認〕）", "- [ ] 連絡 (Owner: 佐藤, Due: 金曜 [unconfirmed])")))
        #expect(text.contains(t("- [ ] 印刷（担当: 田村〔要確認〕）", "- [ ] 印刷 (Owner: 田村 [unconfirmed])")))
    }

    // MARK: すべて消す

    /// 一覧に出ない会議（途中で切れた meeting.json）も残さない。ほかのデータには触らない
    @Test func deletingEverythingLeavesNoMeetingFolder() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("koebumi-delete-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let broken = root.appendingPathComponent("Meetings/\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: broken, withIntermediateDirectories: true)
        try Data("{\"id\":".utf8).write(to: broken.appendingPathComponent("meeting.json"))
        try Data("a".utf8).write(to: root.appendingPathComponent("history.json"))
        let store = MeetingStore(root: root), meeting = Meeting(title: "題", kind: .online)
        store.save(meeting)
        store.saveNotes("メモ", for: meeting.id)
        store.deleteAll()
        #expect(store.meetings.isEmpty && store.content(meeting.id) == MeetingContent())
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path) == ["history.json"])
        // 消した後も、続けて使える
        store.save(meeting)
        store.saveNotes("次のメモ", for: meeting.id)
        #expect(MeetingStore(root: root).content(meeting.id).notes == "次のメモ")
    }
}
