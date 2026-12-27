import AppKit
import SwiftUI
import Testing
@testable import Koebumi

/// 本当に窓を出し、答えを読んでいる間の字の場所を、画面の座標で確かめる
@MainActor
@Suite(.serialized) struct ChatReadingTests {
    init() { TestHome.use() }

    static let short = "500 部の予定です。\n- 去年は 300 部でした"
    static let long = "ブースと担当の割り振りは終わり、残りは印刷と電源の確認、それに会場への搬入の手配です。\n- パンフレットは月曜までに原稿をまとめ、火曜に印刷所へ送ります。届くのは金曜の午後です\n- 電源の数は、これから会場に確かめます。デモ機 2 台とモニター 1 台で、少なくとも 4 口要ります\n- 搬入は前日の 15 時から 18 時です。車は 1 台だけ入れます\n資料にないこと: 搬入の車を誰が出すか"

    @MainActor private final class Rig {
        let bench = EdgeBench(), store: MeetingStore, meeting: Meeting, controller: MeetingController, indicator: MeetingIndicatorController
        private(set) var next: Int
        private var cues: [MeetingCue] = []
        var dock: EdgeDock { indicator.dock }
        var answers: MeetingWindowAnswers { indicator.answers }

        init(_ count: Int = 59, height: Double = 0.6, side: EdgeSide = .right, visible: CGFloat = 800, warnings: [MeetingController.Warning] = []) async throws {
            bench.screens = [EdgeScreen(id: "main", frame: EdgeBench.main.frame, visible: CGRect(x: -30000, y: -29930, width: 1440, height: visible))]
            bench.saved = EdgePosition(side: side, height: height, screen: "main")
            bench.pointer = CGPoint(x: -29280, y: -29900)
            meeting = Meeting(start: Date().addingTimeInterval(-60), kind: .online, stage: .recording)
            next = count
            store = MeetingStore(preview: [(meeting, MeetingContent(utterances: (0..<count).map(Self.utterance)))])
            let store = store
            controller = MeetingController(preview: .recording, meetingID: meeting.id, startedAt: meeting.start, warnings: warnings)
            indicator = MeetingIndicatorController(controller: controller, settings: SettingsStore(preview: AppSettings()), navigation: Navigation(), store: { store },
                                                   dock: EdgeDock(bench.environment()), isPageInFront: { false }, stop: {}, open: {})
            indicator.update()
            answers.asking = .init(ask: { _ in true }, answerNow: {})
        }

        static func utterance(_ id: Int) -> Utterance {
            Utterance(id: id, speaker: id % 3 == 2 ? .me : .others, start: Double(id) * 10, end: Double(id) * 10 + 5, text: String(repeating: "会場の準備の話をしています。", count: 1 + id % 4))
        }

        func open() async throws {
            dock.setPinned(true)
            _ = await dock.rest()
        }

        /// row 番目の発言への答え。text が nil なら、考えている間
        func show(_ id: Int, after row: Int, _ text: String?) {
            let cue = MeetingCue(id: id, utterances: [], question: "質問", place: Double(row) * 10 + 5, request: CueRequest(context: [], utterance: "質問"), state: text == nil ? .running : .finished,
                                 outcome: text.map { .answered($0) } ?? CueOutcome(isQuestion: true))
            cues = (cues.filter { $0.id != id } + [cue]).sorted { $0.id < $1.id }
            answers.show(cues, unchecked: nil)
        }

        /// 窓を閉じている間に届いた答えを、答えだけの窓で出す
        func peek(_ id: Int) async throws {
            answers.answer = answers.cards[id]
            answers.peek(30)
            _ = await dock.rest()
            try await wait(0.2)
        }

        func wait(_ seconds: Double) async throws {
            try await Task.sleep(for: .seconds(seconds))
            dock.windowPanel.contentView?.layoutSubtreeIfNeeded()
        }

        /// 動きが止まるまで待つ
        func settle(_ seconds: Double = 0.5) async throws {
            try await wait(seconds)
            var last = offset, still = 0
            for _ in 0..<60 where still < 3 {
                try await Task.sleep(for: .milliseconds(60))
                still = abs(offset - last) < 0.01 ? still + 1 : 0
                last = offset
            }
        }

        func say(_ count: Int = 1) async throws {
            for _ in 0..<count { store.append(Self.utterance(next), to: meeting.id); next += 1 }
            try await settle()
        }

        func pointer(inside: Bool) async throws {
            bench.point(dock, at: inside ? CGPoint(x: dock.windowPanel.frame.midX, y: dock.windowPanel.frame.maxY - 3) : CGPoint(x: -29280, y: -29900))
            try await wait(0.45)
        }

        private var scrolls: [NSScrollView] { dock.windowPanel.contentView!.nestedScrolls }
        private var chat: NSScrollView? { scrolls.filter { $0.superview?.enclosingScrollView == nil }.max { ($0.documentView?.frame.height ?? 0) < ($1.documentView?.frame.height ?? 0) } }
        var offset: CGFloat { chat?.contentView.bounds.minY ?? 0 }
        /// 会話の下の余白
        var space: CGFloat {
            guard let chat, let document = chat.documentView else { return .nan }
            return offset + chat.contentView.bounds.height - (document.frame.height - ChatFollow.reserve)
        }
        /// 答えの吹き出しの上下の端（画面の座標。上が大きい）。吹き出しの字は、どれも小さなスクロールの中にある
        var bubble: ClosedRange<CGFloat>? {
            let isOpen = dock.state.shown == .open
            let boxes = scrolls.filter { !isOpen || $0.superview?.enclosingScrollView != nil }.map { dock.windowPanel.convertToScreen($0.convert($0.bounds, to: nil)) }.filter { $0.height > 1 }
            guard let top = boxes.map(\.maxY).max(), let bottom = boxes.map(\.minY).min() else { return nil }
            return bottom - ChatMetrics.answerInset.height...top + ChatMetrics.answerInset.height
        }

        /// seconds の間、画面に出すたびに、答えの字の上の端を集める。画面に出す前の、並べている途中の位置は数えない
        func tops(for seconds: Double) async throws -> [CGFloat] {
            var tops: [CGFloat] = []
            // 描いたものは、2,000,000 番の観察者が画面へ送る。そのすぐ後に調べる
            let observer = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue, true, 2_000_001) { _, _ in
                MainActor.assumeIsolated {
                    if let bubble = self.bubble { tops.append(bubble.upperBound) }
                }
            }
            CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
            defer { CFRunLoopRemoveObserver(CFRunLoopGetMain(), observer, .commonModes) }
            let end = CACurrentMediaTime() + seconds
            while CACurrentMediaTime() < end { try await Task.sleep(for: .milliseconds(8)) }
            return tops
        }
    }

    /// 画素の丸めは 0.5pt まで
    private func isStill(_ tops: [CGFloat], at top: CGFloat? = nil) -> Bool {
        guard let first = top ?? tops.first else { return false }
        return tops.allSatisfy { abs($0 - first) <= 0.51 }
    }

    enum Way: String, CaseIterable { case 開いている間に届く, 閉じている間に届いてから開く, 答えだけの窓から開く }

    /// 答えの全体（長い答えは上の端から）が見え、読む時間の後に最新へ戻り、次の発言についていく
    @Test(arguments: Way.allCases, [short, long]) func 質問の後に会話が進んでから届いた答えも見せて最新へ戻る(way: Way, text: String) async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            for distance in 1...12 {
                group.addTask { @MainActor in
                    let rig = try await Rig(), row = 58 - distance, name = "\(distance) 件後"
                    defer { rig.dock.removeFromScreen() }
                    if way == .開いている間に届く { try await rig.open(); try await rig.settle() }
                    rig.show(1, after: row, nil)
                    try await rig.wait(0.2)
                    rig.show(1, after: row, text)
                    var offsets: [CGFloat] = [rig.offset]
                    switch way {
                    case .開いている間に届く:
                        rig.answers.reading = 1
                        for _ in 0..<90 { try await Task.sleep(for: .milliseconds(10)); offsets.append(rig.offset) }
                        let steps = zip(offsets, offsets.dropFirst()).map { $1 - $0 }
                        #expect(!steps.contains { $0 > 4 } || !steps.contains { $0 < -4 }, "\(name): 行き過ぎて戻らない \(steps.filter { abs($0) > 1 })")
                    case .閉じている間に届いてから開く, .答えだけの窓から開く:
                        if way == .答えだけの窓から開く { try await rig.peek(1) }
                        rig.answers.reading = 1
                        rig.dock.setPinned(true)
                        let tops = try await rig.tops(for: 0.8)
                        #expect(isStill(tops), "\(name): 開くときに往復しない \(Set(tops))")
                    }
                    try await rig.settle()
                    let window = rig.dock.windowFrame, bubble = try #require(rig.bubble, "\(name): 答えが並んでいない")
                    #expect(bubble.upperBound <= window.maxY - ChatFollow.leastFade + 0.51 && bubble.lowerBound >= window.minY + ChatFollow.below - 0.51, "\(name): \(bubble) \(window)")
                    rig.answers.reading = nil
                    try await rig.settle()
                    #expect(abs(rig.space - ChatFollow.rest) < 1, "\(name): 最新へ戻らない \(rig.space)")
                    try await rig.say()
                    #expect(abs(rig.space - ChatFollow.rest) < 1, "\(name): 次の発言について行かない \(rig.space)")
                }
            }
            try await group.waitForAll()
        }
    }

    /// 答えだけの窓から開く間も、開いた後も、読んでいる字は動かない
    @Test(arguments: [EdgeSide.left, .right], [false, true]) func 答えだけの窓から開いても読んでいる字は動かない(side: EdgeSide, warns: Bool) async throws {
        // つまみの高さ、答え、その後の発言の数、始めからある発言の数
        let cases: [(Double, String, Int, Int)] = [(0.6, Self.short, 0, 59), (0.6, Self.long, 0, 59), (0.6, Self.short, 7, 59), (0.6, Self.short, 2, 4), (0.6, Self.short, 0, 1),
                                                   (110.0 / 694, Self.short, 0, 59), (110.0 / 694, Self.long, 3, 59), (0.9, Self.short, 0, 59)]
        try await withThrowingTaskGroup(of: Void.self) { group in
            for (height, text, after, count) in cases {
                group.addTask { @MainActor in
                    let rig = try await Rig(count, height: height, side: side, warnings: warns ? [.lowDisk] : []), name = "高さ \(height) 後 \(after) 件 全部で \(count) 件 \(text.count) 字"
                    defer { rig.dock.removeFromScreen() }
                    rig.show(1, after: count - 1 - after, text)
                    try await rig.peek(1)
                    let before = try #require(rig.bubble)
                    rig.answers.reading = 1
                    rig.dock.setPinned(true)
                    let tops = try await rig.tops(for: 0.9)
                    #expect(!tops.isEmpty && isStill(tops, at: before.upperBound), "\(name): \(before.upperBound) \(Set(tops))")
                    #expect(rig.dock.state.shown == .open)
                    let after = try #require(rig.bubble)
                    #expect(abs(after.lowerBound - before.lowerBound) <= 1.01, "\(name): 折り返しも長さも変わらない \(before) \(after)")
                }
            }
            try await group.waitForAll()
        }
    }

    /// 窓に載せても、離しても、読んでいる字は動かない。低い画面では、上の端を止めたまま、下から縮める
    @Test(arguments: [800.0, 230], [short, long]) func 窓に載せても離しても読んでいる字は動かない(visible: Double, text: String) async throws {
        let rig = try await Rig(visible: visible)
        defer { rig.dock.removeFromScreen() }
        try await rig.open()
        rig.show(1, after: 58, text)
        rig.answers.reading = 1
        try await rig.settle()
        let before = try #require(rig.bubble)
        for isInside in [true, false, true, false] {
            rig.bench.point(rig.dock, at: isInside ? CGPoint(x: rig.dock.windowPanel.frame.midX, y: rig.dock.windowPanel.frame.maxY - 3) : CGPoint(x: -29280, y: -29900))
            let tops = try await rig.tops(for: 0.5)
            #expect(rig.dock.state.isOverWindow == isInside && isStill(tops, at: before.upperBound), "\(isInside) \(before.upperBound) \(Set(tops))")
            let now = try #require(rig.bubble), foot = rig.dock.windowFrame.minY
            #expect(now.lowerBound >= foot + (!isInside ? ChatFollow.lowBelow : visible > 400 ? ChatFollow.below : ChatFollow.lowFootBelow) - 0.51, "\(now) \(foot)")
            if visible > 400 || !isInside { #expect(abs(now.lowerBound - before.lowerBound) <= 0.51) }
        }
    }

    /// 答えが伸び縮みしても、その上の端も、下に出した欄も、読み返している会話も動かない
    @Test(arguments: [false, true]) func 答えが伸びても会話と欄は動かない(isReadingBack: Bool) async throws {
        let rig = try await Rig()
        defer { rig.dock.removeFromScreen() }
        try await rig.open()
        rig.show(1, after: 58, "500 部の予定です。")
        rig.answers.reading = 1
        try await rig.settle()
        if isReadingBack {
            let scroll = try #require(rig.dock.windowPanel.contentView!.nestedScrolls.first { $0.superview?.enclosingScrollView == nil && ($0.documentView?.frame.height ?? 0) > 1000 })
            // 利用者が動かすと、AppKit がこの知らせを出す
            NotificationCenter.default.post(name: NSScrollView.didLiveScrollNotification, object: scroll)
            scroll.contentView.scroll(to: NSPoint(x: 0, y: rig.offset - 700))
            scroll.reflectScrolledClipView(scroll.contentView)
            try await rig.settle()
        }
        try await rig.pointer(inside: true)
        let field = try #require(rig.dock.windowPanel.contentView!.nested.compactMap { $0 as? NSTextField }.first { $0.isEditable })
        func place() -> CGRect { rig.dock.windowPanel.convertToScreen(field.convert(field.bounds, to: nil)) }
        let box = place(), offset = rig.offset, top = rig.bubble?.upperBound
        // 上に空きがある間は、下へ伸びる
        for text in ["500 部の予定です。\n- 去年は 300 部でした", "500 部の予定です。", "500 部です。\n- 去年は 300 部でした"] {
            rig.show(1, after: 58, text)
            for _ in 0..<12 {
                try await Task.sleep(for: .milliseconds(15))
                #expect(place() == box, "欄も動かない")
                if isReadingBack { #expect(abs(rig.offset - offset) < 1, "\(rig.offset) \(offset)") }
            }
        }
        // 縮んだ後に同じ高さまで戻っても、初めに伸びた所より上へは動かない
        if !isReadingBack {
            let grown = try #require(rig.bubble?.upperBound)
            #expect(grown >= top! - 0.51 && rig.bubble!.lowerBound >= rig.dock.windowFrame.minY + ChatFollow.below - 0.51)
            rig.show(1, after: 58, "500 部です。")
            #expect(isStill(try await rig.tops(for: 0.2), at: grown), "縮んでも、上の端は動かない")
        }
    }

    /// 話し終えた後に音の知らせが来なくても、点は消える
    @Test func 相手が黙ったら点が消える() async throws {
        let rig = try await Rig()
        defer { rig.dock.removeFromScreen() }
        try await rig.open()
        func dots() -> Int { rig.dock.windowPanel.contentView!.nested.count { $0 is ChatDots.Dots && !$0.isHiddenOrHasHiddenAncestor } }
        for i in 0..<8 {
            rig.controller.levels.others = 0.5 + Float(i) * 0.01
            try await Task.sleep(for: .milliseconds(100))
        }
        #expect(dots() == 1)
        rig.controller.levels.others = 0
        #expect(await EdgeBench.wait { dots() == 0 }, "黙ったまま 3 秒たっても残る")
    }

    /// 続けて届いた答えのうち、上に離れた答えから次の答えへ移っても、最新へ戻れる
    @Test func 離れた答えから次の答えへ移れる() async throws {
        let rig = try await Rig()
        defer { rig.dock.removeFromScreen() }
        try await rig.open()
        for (id, row) in [(1, 40), (2, 56), (3, 45)] {
            rig.show(id, after: row, Self.short)
            rig.answers.reading = id
            try await rig.settle(1)
            #expect(rig.space < 0, "\(id)")
            #expect(rig.answers.newest == id)
        }
        rig.answers.reading = nil
        try await rig.settle(1)
        #expect(abs(rig.space - ChatFollow.rest) < 1, "\(rig.space)")
    }
}

private extension NSView {
    var nested: [NSView] { [self] + subviews.flatMap(\.nested) }
    var nestedScrolls: [NSScrollView] { nested.compactMap { $0 as? NSScrollView } }
}
