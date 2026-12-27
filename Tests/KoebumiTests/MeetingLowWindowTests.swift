import AppKit
import SwiftUI
import Testing
@testable import Koebumi

/// 描いた画像の、字のある行の並びで、答えの場所を確かめる
@MainActor
@Suite(.serialized) struct MeetingAnswerInkTests {
    init() { TestHome.use() }

    private struct Ink {
        /// 字のある範囲（上から、pt）と、その中に注意の色があるか
        var rows: [(top: Double, height: Double, warns: Bool)] = []
        /// 見出し（時計）より下の画素。文が違うのに同じなら、その文は見えていない
        var body: [UInt8] = []
        /// 答えの 1 行目の高さ。ほかの行は 15pt までなので、欠けていれば 0
        var headline: Double { rows.first { $0.height > 16 }?.height ?? 0 }
    }

    /// 端の窓を、画面の外で描く。time は、答えが届いてからの秒数
    private func ink(_ cue: MeetingCue, room: CGFloat, shown: EdgeHover.Stage = .open, warnings: [MeetingController.Warning] = [.noMicrophone], notice: Bool = false, next: MeetingCue? = nil,
                     time: Double = 5, scrollsToEnd: Bool = false) async throws -> Ink {
        let meeting = Meeting(start: Date().addingTimeInterval(-60), kind: .online, stage: .recording)
        let store = MeetingStore(preview: [(meeting, MeetingContent(utterances: [Utterance(id: 1, speaker: .others, start: 1, end: 2, text: "OK")]))])
        let controller = MeetingController(preview: .recording, meetingID: meeting.id, startedAt: meeting.start, warnings: warnings)
        let model = MeetingWindowModel(), answers = MeetingWindowAnswers(), cues = SnapshotCues.cues(meeting, [cue]), link = MeetingCueLink(cues, to: answers) {}
        model.start = meeting.start
        link.glance.window = shown
        if let next { link.glance.receive([cue, next]) }
        link.update()
        let state = EdgeDock.State(side: .right, shown: shown, room: room)
        let host = NSHostingView(rootView: MeetingWindowView(controller: controller, model: model, answers: answers, store: { store }).environmentObject(state)
            .environment(\.isSnapshot, true).environment(\.edgeMoments, [.answer: time]).environment(\.hoversAnswer, scrollsToEnd).frame(height: 320, alignment: .top).background(Color.white))
        host.frame = CGRect(x: 0, y: 0, width: EdgeWindowMetrics.width, height: 320)
        let window = NSWindow(contentRect: NSRect(x: -30000, y: -30000, width: host.frame.width, height: 320), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .aqua)
        window.contentView = host
        window.orderBack(nil)
        defer { window.orderOut(nil) }
        // 高さを測ってから並べ直すので、何回か回す
        for _ in 0..<4 {
            // つないだ部品が、送れる状態に合わせて消すので、入れ直す
            if notice { answers.notice = AnyView(EdgeAlertLine(text: "OpenAI")) }
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(60))
            guard scrollsToEnd else { continue }
            var views: [NSView] = [host]
            while let view = views.popLast() {
                views += view.subviews
                guard let scroll = view as? NSScrollView, let document = scroll.documentView else { continue }
                scroll.contentView.scroll(to: NSPoint(x: 0, y: document.isFlipped ? max(0, document.frame.height - scroll.contentView.bounds.height) : 0))
                scroll.reflectScrolledClipView(scroll.contentView)
            }
        }
        let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        withExtendedLifetime(link) {}
        let image = try #require(rep.cgImage), width = image.width, height = image.height, scale = Double(height) / 320
        let context = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        let pixels = try #require(context.data).assumingMemoryBound(to: UInt8.self)
        var ink = Ink(), start: Int?, warns = false
        ink.body = Array(UnsafeBufferPointer(start: pixels + Int(44 * scale) * width * 4, count: (height - Int(44 * scale)) * width * 4))
        for y in 0..<height {
            var hasInk = false
            // 右の × は見ない
            for x in Int(14 * scale)..<Int(325 * scale) {
                let at = (y * width + x) * 4, (r, g, b) = (Int(pixels[at]), Int(pixels[at + 1]), Int(pixels[at + 2]))
                if min(r, g, b) < 150 { hasInk = true }
                // 録音中の赤い丸（緑が 100 より小さい）は数えない
                if r > 170, r - b > 100, g > 110 { warns = true }
            }
            if hasInk {
                if start == nil { start = y }
            } else {
                if let from = start { ink.rows.append((Double(from) / scale, Double(y - from) / scale, warns)) }
                (start, warns) = (nil, false)
            }
        }
        return ink
    }

    /// 低い画面で録音の警告が出ていても、答えの 1 行目・注意・最新の 1 行・質問の欄が、欠けずに別々の行で見える
    @Test(arguments: ["資料にない", "書きかけ", "ふつう"]) func 低い画面で警告が出ても答えの1行目が切れない(kind: String) async throws {
        let cue = kind == "ふつう" ? SnapshotCues.brochures : kind == "資料にない" ? SnapshotCues.invoice : SnapshotCues.writing
        let whole = try await ink(cue, room: .infinity, warnings: []), low = try await ink(cue, room: 210)
        #expect(low.headline == whole.headline, "\(low.rows) \(whole.rows)")
        // 見出し・警告・質問・答えの 1 行目・注意か要点・最新の 1 行・欄
        #expect(low.rows.count == 7, "\(low.rows)")
        // 警告の長さと答えの中身が違っても、答えの場所は同じ
        #expect(low.rows.first { $0.height > 16 }.map (\.top) == 95.5, "\(low.rows)")
        #expect(low.rows.filter(\.warns).count == (kind == "資料にない" ? 2 : 1), "\(low.rows)")
        #expect(low.rows.allSatisfy { $0.height >= 6 } && (low.rows.last.map { $0.top + $0.height } ?? 300) < 208, "\(low.rows)")
    }

    @Test func 低い画面でも足りなければ質問の行だけを省く() async throws {
        let whole = try await ink(SnapshotCues.invoice, room: .infinity, warnings: [])
        let both = try await ink(SnapshotCues.invoice, room: 210, notice: true)
        #expect(both.headline == whole.headline && both.rows.count == 7 && both.rows.filter(\.warns).count == 3, "\(both.rows)")
        let alone = try await ink(SnapshotCues.invoice, room: 210, shown: .peek, next: SnapshotCues.long)
        #expect(alone.headline == whole.headline && alone.rows.filter(\.warns).count == 2, "\(alone.rows)")
    }

    @Test func ふだんの高さでは余白を詰めない() {
        for notes in 0...2 { #expect(EdgeFit(height: MeetingWindowView.height, notes: notes, hasField: true) == .regular) }
        #expect((0...2).map { EdgeFit(height: 210, notes: $0, hasField: true) } == [.tight, .tight, .tightest])
    }

    /// 口に出す前に知らないと困ることは、答えと同じときから見せる
    @Test(arguments: [0.05, 0.12, 0.28]) func 注意の文は答えの動きを待たない(time: Double) async throws {
        let ended = try await ink(SnapshotCues.invoice, room: .infinity, warnings: []), playing = try await ink(SnapshotCues.invoice, room: .infinity, warnings: [], time: time)
        let first = ended.rows.first { $0.warns }, mark = try #require(first)
        #expect(playing.rows.contains { $0.warns && $0.top == mark.top && $0.height == mark.height }, "\(playing.rows)")
        let writing = try await ink(SnapshotCues.writing, room: .infinity, warnings: []), early = try await ink(SnapshotCues.writing, room: .infinity, warnings: [], time: time)
        // 下から、欄・最新の 1 行・待っている文
        let words = writing.rows[writing.rows.count - 3]
        #expect(early.rows.contains { $0.top == words.top && $0.height == words.height }, "\(early.rows) \(writing.rows)")
    }

    // MARK: 資料にないこと

    /// 長い答えの「資料にないこと」と出典を差し替える
    private func long(missing: String, isOutside: Bool = false) -> MeetingCue {
        var cue = SnapshotCues.long
        let lines = cue.outcome.text.components(separatedBy: "\n").filter { !$0.hasPrefix("資料にないこと") && !$0.hasPrefix("出典") }
        let text = (lines + ["資料にないこと: " + missing, isOutside ? "出典: 一般知識" : "出典: 1"]).joined(separator: "\n")
        cue.outcome = CueOutcome(isQuestion: true, text: text, citations: cue.outcome.citations, firstLine: 1.2, completed: 2.4)
        return cue
    }

    private static let wordy = String(repeating: "搬入の車を誰が出すかと、駐車の場所と、鍵を返す時刻。", count: 6)

    /// 長い答えでも、スクロールせず、答えの動きも待たずに読める。文を替えて画像が変われば、見えている
    @Test(arguments: [0.05, 5]) func 資料にないことはスクロールしなくても初めから見える(time: Double) async throws {
        let one = try await ink(long(missing: "車を出す人"), room: .infinity, warnings: [], time: time), other = try await ink(long(missing: "鍵を返す人"), room: .infinity, warnings: [], time: time)
        #expect(one.body != other.body, "\(one.rows)")
    }

    /// 低い画面・長い文・ほかの注意が重なっても、答えの 1 行目と注意は欠けない
    @Test(arguments: [(300, 0), (300, 1), (300, 2), (210, 0), (210, 1), (210, 2)]) func 資料にないことが長くても答えの1行目と注意は欠けない(room: Int, notes: Int) async throws {
        let whole = try await ink(SnapshotCues.long, room: .infinity, warnings: [])
        let warnings: [MeetingController.Warning] = notes > 0 ? [.noMicrophone] : [], size = CGFloat(room)
        let low = try await ink(long(missing: Self.wordy, isOutside: true), room: size, warnings: warnings, notice: notes > 1)
        #expect(low.headline >= whole.headline - 0.5, "\(low.rows)")
        #expect(low.rows.filter { $0.warns && $0.height == 15 }.count == notes + 1, "\(low.rows)")
        // 始まりは見えている。警告と案内が両方出た低い画面だけは、場所がないので答えと一緒にスクロールする
        if room == 300 || notes < 2 {
            let other = try await ink(long(missing: "鍵" + Self.wordy.dropFirst(), isOutside: true), room: size, warnings: warnings, notice: notes > 1)
            #expect(low.body != other.body, "\(low.rows)")
        }
        // 終わりまでスクロールできる
        let end = try await ink(long(missing: Self.wordy + "以上", isOutside: true), room: size, warnings: warnings, notice: notes > 1, scrollsToEnd: true)
        let otherEnd = try await ink(long(missing: Self.wordy + "未定", isOutside: true), room: size, warnings: warnings, notice: notes > 1, scrollsToEnd: true)
        #expect(end.body != otherEnd.body, "\(end.rows)")
    }
}
