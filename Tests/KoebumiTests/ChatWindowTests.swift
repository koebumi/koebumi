import AppKit
import SwiftUI
import Testing
@testable import Koebumi

/// 描いた画像の、答えの吹き出しの場所と、中の字のある行で、答えと注意が見えているかを確かめる
@MainActor
@Suite(.serialized) struct ChatInkTests {
    init() { TestHome.use() }

    private struct Ink {
        /// いちばん新しい答えの吹き出しの、上下の端（上から、pt）
        var top = 0.0, bottom = 0.0
        /// 吹き出しの中で、字のある範囲と、その中に注意の色があるか
        var rows: [(top: Double, height: Double, warns: Bool)] = []
        /// 吹き出しの画素。文が違うのに同じなら、その文は見えていない
        var body: [UInt8] = []
        /// 会話の上の知らせの印
        var hasNotice = false
        var headline: Double { rows.first?.height ?? 0 }
    }

    /// 端の窓を、画面の外で描く。time は、答えが届いてからの秒数。isOver なら、欄と「…」が出ている
    private func ink(_ cue: MeetingCue, room: CGFloat = .infinity, shown: EdgeHover.Stage = .open, warnings: [MeetingController.Warning] = [], isOver: Bool = false, next: MeetingCue? = nil,
                     time: Double = 5, scrollsToEnd: Bool = false) async throws -> Ink {
        let size = CGSize(width: EdgeWindowMetrics.width, height: MeetingWindowView.height)
        let meeting = Meeting(start: Date().addingTimeInterval(-60), kind: .online, stage: .recording)
        let store = MeetingStore(preview: [(meeting, MeetingContent(utterances: [Utterance(id: 1, speaker: .others, start: 1, end: 2, text: "OK")]))])
        let controller = MeetingController(preview: .recording, meetingID: meeting.id, startedAt: meeting.start, warnings: warnings)
        let model = MeetingWindowModel(), answers = MeetingWindowAnswers(), cues = SnapshotCues.cues(meeting, [cue]), link = MeetingCueLink(cues, to: answers) {}
        model.start = meeting.start
        link.glance.window = shown
        if let next { link.glance.receive([cue, next]) }
        link.update()
        let state = EdgeDock.State(side: .right, shown: shown, room: room, isOverWindow: isOver)
        let host = NSHostingView(rootView: MeetingWindowView(controller: controller, model: model, answers: answers, store: { store }).environmentObject(state)
            .environment(\.isSnapshot, true).environment(\.edgeMoments, [.answer: time]).frame(height: size.height, alignment: .top).background(ChatPalette.ground))
        host.frame = CGRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: NSRect(origin: CGPoint(x: -30000, y: -30000), size: size), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .aqua)
        window.contentView = host
        window.orderBack(nil)
        defer { window.orderOut(nil) }
        // 高さを測ってから並べ直すので、何回か回す
        for _ in 0..<4 {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(60))
            guard scrollsToEnd else { continue }
            for scroll in host.scrolls where scroll.superview?.enclosingScrollView != nil {
                guard let document = scroll.documentView else { continue }
                scroll.contentView.scroll(to: NSPoint(x: 0, y: document.isFlipped ? max(0, document.frame.height - scroll.contentView.bounds.height) : 0))
                scroll.reflectScrolledClipView(scroll.contentView)
            }
        }
        withExtendedLifetime(link) {}
        // 混んでいると、まだ並び終わっていない。続けて同じ絵になるまで待つ
        var image = try Pixels(host), still = 0
        for _ in 0..<40 where still < 2 {
            try await Task.sleep(for: .milliseconds(30))
            let next = try Pixels(host)
            (still, image) = (next.data == image.data ? still + 1 : 0, next)
        }
        let scale = image.scale
        func isGround(_ x: Double, _ y: Int) -> Bool { image[Int(x * scale), y].max()! < 70 }
        // 字のない左の余白で、地の続く、いちばん長い所を探す
        var ink = Ink(), run = 0, best = 0..<0
        for y in 0...image.height {
            if y < image.height, isGround(24, y) { run += 1; continue }
            if run > best.count { best = y - run..<y }
            run = 0
        }
        (ink.top, ink.bottom) = (Double(best.lowerBound) / scale, Double(best.upperBound) / scale)
        func warns(_ c: [Int]) -> Bool { c[0] > 170 && c[0] - c[2] > 100 && c[1] > 110 }
        ink.hasNotice = (0..<Int(34 * scale)).contains { y in (0..<image.width).contains { warns(image[$0, y]) } }
        var start: Int?, isWarning = false
        for y in best {
            var hasInk = false
            for x in Int(28 * scale)..<Int(264 * scale) {
                let c = image[x, y]
                ink.body += c.map(UInt8.init)
                if c.max()! > 120 { hasInk = true }
                if warns(c) { isWarning = true }
            }
            if hasInk { if start == nil { start = y } } else {
                if let from = start { ink.rows.append((Double(from) / scale, Double(y - from) / scale, isWarning)) }
                (start, isWarning) = (nil, false)
            }
        }
        return ink
    }

    /// 1 行目が 52 字、補足が 3 つ、資料にないことも、資料にない答えの注意もある
    private func long(missing: String) -> MeetingCue {
        let headline = "ブースと担当の割り振りは終わっていて、残りは印刷と電源の確認、それから会場へ荷物を運び込む車の手配です。"
        #expect(headline.count == 52)
        var cue = SnapshotCues.long
        let points = cue.outcome.text.components(separatedBy: "\n").filter { $0.hasPrefix("- ") }
        #expect(points.count == 3)
        cue.outcome = CueOutcome(isQuestion: true, text: ([headline] + points + ["資料にないこと: " + missing, "出典: 一般知識"]).joined(separator: "\n"), citations: [], firstLine: 1.2, completed: 2.4)
        return cue
    }

    private static let wordy = String(repeating: "搬入の車を誰が出すかと、駐車の場所と、鍵を返す時刻。", count: 6)

    /// 低い画面で録音の警告が出ていても、欄を出していても、答えの 1 行目と注意が、欠けずに見える
    @Test(arguments: ["資料にない", "書きかけ", "ふつう"], [false, true]) func 低い画面で警告が出ても答えの1行目と注意が切れない(kind: String, isOver: Bool) async throws {
        let cue = kind == "ふつう" ? SnapshotCues.brochures : kind == "資料にない" ? SnapshotCues.invoice : SnapshotCues.writing
        let whole = try await ink(cue), low = try await ink(cue, room: 210, warnings: [.noMicrophone], isOver: isOver)
        #expect(low.hasNotice && !whole.hasNotice)
        // 窓の中での場所が半画素ずれると、縁のぼけ方で 0.5pt まで違って見える。上が欠けると、答えの上の端から字までの長さも変わる
        let first = try #require(low.rows.first), start = try #require(whole.rows.first)
        #expect(abs(low.headline - whole.headline) <= 0.5 && abs((first.top - low.top) - (start.top - whole.top)) <= 0.5 && low.headline > 12, "\(low.rows) \(whole.rows)")
        #expect(low.top >= ChatMetrics.notice && low.bottom <= 210 - (isOver ? ChatFollow.lowFootBelow : ChatFollow.lowBelow), "欄にも知らせにも重ならない \(low.top) \(low.bottom)")
        // 注意は答えの最後の行にある
        let last = try #require(low.rows.last), end = try #require(whole.rows.last)
        if kind != "ふつう" { #expect(abs(last.height - end.height) <= 0.5 && last.warns == end.warns && abs((low.bottom - last.top) - (whole.bottom - end.top)) <= 0.5, "\(low.rows) \(whole.rows)") }
        #expect(whole.rows.filter(\.warns).count == (kind == "資料にない" ? 1 : 0))
    }

    /// 口に出す前に知らないと困ることは、答えと同じときから見せる
    @Test(arguments: [0.05, 0.12, 0.28]) func 注意の文は答えの動きを待たない(time: Double) async throws {
        for cue in [SnapshotCues.invoice, SnapshotCues.writing] {
            let ended = try await ink(cue), playing = try await ink(cue, time: time), words = try #require(ended.rows.last)
            #expect(playing.rows.contains { $0.top == words.top && $0.height == words.height && $0.warns == words.warns }, "\(playing.rows) \(ended.rows)")
        }
    }

    /// 長い答えでも、スクロールせず、答えの動きも待たずに読める。文を替えて画像が変われば、見えている
    @Test(arguments: [0.05, 5]) func 資料にないことはスクロールしなくても初めから見える(time: Double) async throws {
        let one = try await ink(long(missing: "車を出す人"), time: time), other = try await ink(long(missing: "鍵を返す人"), time: time)
        #expect(one.body != other.body, "\(one.rows)")
    }

    /// 低い画面・長い文・警告・欄が重なっても、答えの 1 行目と、資料にないことと、注意は隠れない
    @Test(arguments: [(342, false), (300, true), (210, false), (210, true)], [false, true]) func 長い答えでも注意は隠れない(place: (room: Int, warns: Bool), isOver: Bool) async throws {
        let room = CGFloat(place.room), warnings: [MeetingController.Warning] = place.warns ? [.noMicrophone] : []
        func draw(_ missing: String, scrollsToEnd: Bool = false) async throws -> Ink { try await ink(long(missing: missing), room: room, warnings: warnings, isOver: isOver, scrollsToEnd: scrollsToEnd) }
        let low = try await draw(Self.wordy)
        #expect(low.headline > 12, "\(low.rows)")
        // 注意は 2 行に折り返す
        #expect(low.rows.dropLast().last.map { $0.warns && $0.height > 12 } == true && low.rows.last.map { $0.height > 9 } == true, "\(low.rows)")
        // 欄が出ていなければ、下を空けずに使う
        #expect(low.bottom <= room - (isOver ? ChatFollow.lowFootBelow : room < MeetingWindowView.height ? ChatFollow.lowBelow : ChatFollow.below), "\(low.bottom)")
        if room < MeetingWindowView.height, !isOver { #expect(low.bottom > room - ChatFollow.footRest, "空きを残さない \(low.bottom)") }
        // 「資料にないこと」の冒頭は、スクロールせずに読める
        let other = try await draw("鍵" + Self.wordy.dropFirst())
        #expect(low.body != other.body, "\(low.rows)")
        // 終わりまでスクロールできる
        let end = try await draw(Self.wordy + "以上", scrollsToEnd: true), otherEnd = try await draw(Self.wordy + "未定", scrollsToEnd: true)
        #expect(end.body != otherEnd.body, "\(end.rows)")
    }

    @Test func 答えだけの窓でも注意は隠れない() async throws {
        let whole = try await ink(SnapshotCues.invoice)
        for cue in [SnapshotCues.invoice, long(missing: Self.wordy)] {
            let alone = try await ink(cue, room: 210, shown: .peek, next: SnapshotCues.booth)
            #expect(alone.rows.dropLast().last?.warns == true && alone.rows.suffix(2).map(\.height) == whole.rows.suffix(2).map(\.height) && alone.bottom <= ChatPeek.inset(isLow: true) + ChatFollow.limit(210, isLow: true), "\(alone.rows)")
        }
    }
}

private extension NSView {
    var scrolls: [NSScrollView] { ((self as? NSScrollView).map { [$0] } ?? []) + subviews.flatMap(\.scrolls) }
}

/// 描いた画像の画素
@MainActor
private struct Pixels {
    let width: Int, height: Int, scale: Double
    let data: [UInt8]

    init(_ view: NSView) throws {
        let rep = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: rep)
        let image = try #require(rep.cgImage)
        (width, height, scale) = (image.width, image.height, Double(image.height) / view.bounds.height)
        let context = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        data = Array(UnsafeBufferPointer(start: try #require(context.data).assumingMemoryBound(to: UInt8.self), count: width * height * 4))
    }

    subscript(x: Int, y: Int) -> [Int] { (0..<3).map { Int(data[(y * width + x) * 4 + $0]) } }
}

/// 本当に窓を出し、発言を足して、会話が動く所と動かない所を確かめる
@MainActor
@Suite(.serialized) struct ChatScrollTests {
    init() { TestHome.use() }

    @MainActor private final class Rig {
        let bench = EdgeBench(), store: MeetingStore, meeting: Meeting, indicator: MeetingIndicatorController
        private var next: Int
        var dock: EdgeDock { indicator.dock }
        var answers: MeetingWindowAnswers { indicator.answers }

        init(_ count: Int = 59, asked: Int = 0) async throws {
            meeting = Meeting(start: Date().addingTimeInterval(-60), kind: .online, stage: .recording)
            next = count
            store = MeetingStore(preview: [(meeting, MeetingContent(utterances: (0..<count).map(Self.utterance)))])
            let store = store, controller = MeetingController(preview: .recording, meetingID: meeting.id, startedAt: meeting.start)
            indicator = MeetingIndicatorController(controller: controller, settings: SettingsStore(preview: AppSettings()), navigation: Navigation(), store: { store },
                                                   dock: EdgeDock(bench.environment()), isPageInFront: { false }, stop: {}, open: {})
            indicator.update()
            answers.asking = .init(ask: { _ in true }, answerNow: {})
            if asked > 0 { ask(asked) }
            dock.setPinned(true)
            _ = await dock.rest()
            try await settle()
        }

        static func utterance(_ id: Int) -> Utterance {
            Utterance(id: id, speaker: id % 3 == 2 ? .me : .others, start: Double(id) * 10, end: Double(id) * 10 + 5, text: String(repeating: "会場の準備の話をしています。", count: 1 + id % 4))
        }

        func settle(_ seconds: Double = 0.7) async throws {
            try await Task.sleep(for: .seconds(seconds))
            dock.windowPanel.contentView?.layoutSubtreeIfNeeded()
            // 混んでいると、最新へ寄せる動きがまだ続いている
            var last = offset
            for _ in 0..<20 {
                try await Task.sleep(for: .milliseconds(100))
                if offset == last { return }
                last = offset
            }
        }

        func say(_ count: Int = 1) async throws {
            for _ in 0..<count { store.append(Self.utterance(next), to: meeting.id); next += 1 }
            try await settle()
        }

        /// 最後の発言への答え
        func answer(_ id: Int, _ text: String = "500 部の予定です。\n- 去年は 300 部でした") {
            answers.show([cue(id, text)], unchecked: nil)
            answers.reading = id
        }

        /// 打った質問が、答えを待っている
        private func ask(_ count: Int) {
            answers.notice = .init(text: "3 件が順番を待っています")
            answers.show((1...count).map { id in
                MeetingCue(id: id, utterances: [], question: "質問 \(id) の答えは", place: Double(next) * 10, request: CueRequest(kind: .typed, context: [], utterance: "質問"), state: .waiting, outcome: CueOutcome())
            }, unchecked: nil)
        }

        private var places: [Int: Double] = [:]
        private func cue(_ id: Int, _ text: String) -> MeetingCue {
            places[id] = places[id] ?? Double(next - 1) * 10 + 5
            return MeetingCue(id: id, utterances: [], question: "質問", place: places[id], request: CueRequest(context: [], utterance: "質問"), state: .finished, outcome: .answered(text))
        }

        var scroll: NSScrollView { dock.windowPanel.contentView!.scrolls.max { ($0.documentView?.frame.height ?? 0) < ($1.documentView?.frame.height ?? 0) }! }
        var offset: CGFloat { scroll.contentView.bounds.minY }
        /// 会話の下の余白
        var space: CGFloat { offset + scroll.contentView.bounds.height - (scroll.documentView!.frame.height - ChatFollow.reserve) }

        func move(_ distance: CGFloat) async throws {
            // 利用者が動かすと、AppKit がこの知らせを出す
            NotificationCenter.default.post(name: NSScrollView.didLiveScrollNotification, object: scroll)
            scroll.contentView.scroll(to: NSPoint(x: 0, y: offset + distance))
            scroll.reflectScrolledClipView(scroll.contentView)
            try await settle()
        }
    }

    @Test func 最新を追い載せたら欄の分だけ上へずらす() async throws {
        let rig = try await Rig()
        defer { rig.dock.removeFromScreen() }
        #expect(abs(rig.space - ChatFollow.rest) < 1, "\(rig.space)")
        try await rig.say()
        #expect(abs(rig.space - ChatFollow.rest) < 1, "\(rig.space)")
        try await rig.say(5)
        try await rig.settle()
        #expect(abs(rig.space - ChatFollow.rest) < 1, "\(rig.space)")
        rig.bench.point(rig.dock, at: CGPoint(x: rig.dock.windowPanel.frame.midX, y: rig.dock.windowPanel.frame.maxY - 20))
        try await rig.settle()
        #expect(abs(rig.space - ChatFollow.footRest) < 1, "\(rig.space)")
        rig.bench.point(rig.dock, at: CGPoint(x: -29280, y: -29900))
        try await rig.settle()
        #expect(abs(rig.space - ChatFollow.rest) < 1, "\(rig.space)")
    }

    @Test func 読んでいる答えは新しい発言で動かず時間が過ぎたら最新へ戻る() async throws {
        let rig = try await Rig()
        defer { rig.dock.removeFromScreen() }
        rig.answer(1)
        try await rig.settle()
        // 会話の行の下の余白（4.8pt）も入る。答えそのものの場所は ChatReadingTests で確かめる
        #expect(abs(rig.space - ChatFollow.below) <= 6, "答えの下を空けて止める \(rig.space)")
        let offset = rig.offset
        for _ in 0..<6 {
            try await rig.say()
            #expect(abs(rig.offset - offset) < 1, "\(rig.offset) \(offset)")
        }
        // なめらかに戻る。行き過ぎて戻ることも、終わりに跳ぶこともない
        var offsets = [rig.offset], moves = 0
        // 混むと、画面に出るコマは減る。動かした回数は減らないので、跳ばないことは回数で確かめる
        let watch = NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification, object: rig.scroll.contentView, queue: nil) { _ in MainActor.assumeIsolated { moves += 1 } }
        rig.scroll.contentView.postsBoundsChangedNotifications = true
        defer { NotificationCenter.default.removeObserver(watch) }
        rig.answers.reading = nil
        try await eachFrame(for: 1.4) { if abs(rig.offset - offsets.last!) > 0.01 { offsets.append(rig.offset) } }
        try await rig.settle()
        #expect(abs(rig.space - ChatFollow.rest) < 1, "\(rig.space)")
        #expect(moves > 8 && zip(offsets, offsets.dropFirst()).allSatisfy { $1 - $0 > -4 }, "\(moves) \(offsets)")
    }

    /// 並ぶ前の行の高さは見積もりなので、窓が出た後に、会話の高さが大きく縮むことがある
    @Test(arguments: [6, 9, 12, 16, 20, 30]) func 質問が続いても下に余分な空きを残さない(count: Int) async throws {
        let rig = try await Rig(count, asked: 3)
        defer { rig.dock.removeFromScreen() }
        #expect(abs(rig.space - ChatFollow.rest) < 1, "\(rig.space)")
    }

    @Test func 読み返している間は発言でも答えでも動かない() async throws {
        let rig = try await Rig()
        defer { rig.dock.removeFromScreen() }
        try await rig.move(-700)
        let offset = rig.offset
        try await rig.say(3)
        rig.answer(1)
        try await rig.settle()
        try await rig.say(2)
        #expect(abs(rig.offset - offset) < 1, "\(rig.offset) \(offset)")
        #expect(rig.indicator.dock.state.shown == .open)
    }

    /// 並ぶ前の行の高さは見積もりなので、飛んだ先に何も並ばないことがないか、描いて確かめる
    @Test func 途中へ動かしても空白にならない() async throws {
        let rig = try await Rig(400)
        defer { rig.dock.removeFromScreen() }
        for distance in [-3000.0, -900, 400, -5000, 2500] {
            try await rig.move(distance)
            try await rig.settle(0.3)
            let image = try Pixels(rig.dock.windowPanel.contentView!)
            // 吹き出しか字のある行が、窓の上から下まで、途切れずに並んでいる
            var blank = 0, longest = 0
            for y in Int(50 * image.scale)..<Int(330 * image.scale) {
                let first = image[Int(6 * image.scale), y]
                let isBlank = stride(from: Int(16 * image.scale), to: Int(276 * image.scale), by: 2).allSatisfy { x in zip(image[x, y], first).allSatisfy { abs($0 - $1) < 5 } }
                blank = isBlank ? blank + 1 : 0
                longest = max(longest, blank)
            }
            #expect(Double(longest) / image.scale < 40, "\(distance): \(Double(longest) / image.scale)")
        }
    }
}
