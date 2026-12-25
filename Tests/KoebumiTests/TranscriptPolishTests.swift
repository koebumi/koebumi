import AppKit
import SwiftUI
import Testing
@testable import Koebumi

private func utterance(_ id: Int, _ speaker: Utterance.Speaker, _ start: Double, _ text: String = "文") -> Utterance {
    Utterance(id: id, speaker: speaker, start: start, end: start + 1, text: text)
}

// MARK: - まとまり

@MainActor
@Suite struct TranscriptPlaceTests {
    /// 始めは「[」、終わりは「]」
    private func draw(_ utterances: [Utterance], missed: [Meeting.Missed] = [], drafts show: (MeetingDrafts) -> Void = { _ in }) -> [String] {
        let drafts = MeetingDrafts()
        show(drafts)
        return TranscriptPlace.places(TranscriptItem.items(TranscriptRow.rows(utterances), missed: missed, drafts: drafts.rows)).map { place in
            let name = switch place.item {
            case .row(let row): "\(row.id)"
            case .missed: "-"
            case .draft(let row, _): "仮\(row.id)"
            }
            return (place.starts ? "[" : "") + name + (place.ends ? "]" : "")
        }
    }

    @Test func remarksOfTheSameSpeakerAreOneGroup() {
        #expect(draw([]) == [])
        #expect(draw([utterance(1, .me, 0), utterance(2, .me, 5), utterance(3, .me, 9), utterance(4, .others, 12), utterance(5, .me, 20)]) == ["[1", "2", "3]", "[4]", "[5]"])
        // 名前があるときは、長く話し続けても分けない
        #expect(draw([utterance(1, .others, 0), utterance(2, .others, 500)]) == ["[1", "2]"])
    }

    @Test func aDraftJoinsTheGroupItWillBecomePartOf() {
        let rows = [utterance(1, .others, 1), utterance(2, .others, 10)]
        #expect(draw(rows) { $0.show([DraftSpan(id: 7, start: 15, end: 16, text: "あ")], for: .others) } == ["[1", "2", "仮7]"])
        #expect(draw(rows) { $0.show([DraftSpan(id: 7, start: 5, end: 6, text: "あ")], for: .me) } == ["[1]", "[仮7]", "[2]"])
        // 確定しても、まとまりの形は同じ
        #expect(draw(rows + [utterance(3, .others, 15)]) == ["[1", "2", "3]"])
    }

    @Test func aMissedPartSplitsTheGroup() {
        let missed = [Meeting.Missed(speaker: .others, start: 5, end: 8)]
        #expect(draw([utterance(1, .others, 1), utterance(2, .others, 10)], missed: missed) == ["[1]", "[-]", "[2]"])
        #expect(draw([utterance(1, .others, 1)], missed: missed) { $0.show([DraftSpan(id: 7, start: 9, end: 10, text: "あ")], for: .others) } == ["[1]", "[-]", "[仮7]"])
    }

    /// 誰の声か分からない会議でも、時刻がところどころに出る
    @Test func unnamedRemarksAreSplitByTime() {
        #expect(draw([0, 20, 59, 60, 100, 121].enumerated().map { utterance($0.offset, .room, $0.element) }) == ["[0", "1", "2]", "[3", "4]", "[5]"])
    }

    /// 根拠から飛ぶ目印は、まとめても変わらない
    @Test func theAnchorStaysTheSame() {
        let rows = TranscriptRow.rows([utterance(3, .me, 0), utterance(4, .me, 5)])
        #expect(TranscriptPlace.places(TranscriptItem.items(rows, missed: [])).map(\.id) == rows.map(\.anchor))
    }

    /// 根拠から飛んだ目印は、地のある自分の発言でも、文の後ろに見える
    @Test func theMarkShowsBehindEveryRemark() throws {
        let rows = TranscriptRow.rows([utterance(1, .others, 0, "相手の発言です。"), utterance(2, .me, 5, "自分の発言です。")])
        func draw(_ marked: Int?) throws -> NSBitmapImageRep {
            let host = NSHostingView(rootView: VStack(spacing: 0) { ForEach(TranscriptPlace.places(TranscriptItem.items(rows, missed: []))) { TranscriptItemView(place: $0) } }
                .frame(width: 600, height: 160, alignment: .top).background(Color.white).environment(\.highlightedAnchor, marked.map { AnyHashable($0) }))
            host.appearance = NSAppearance(named: .aqua)
            host.frame = NSRect(x: 0, y: 0, width: 600, height: 160)
            host.layoutSubtreeIfNeeded()
            let image = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: image)
            return image
        }
        let plain = try draw(nil), scale = plain.pixelsWide / 600
        for id in [1, 2] {
            let marked = try draw(id)
            // 時刻の列を除いた、文の側だけを数える（pt）
            var changed = 0
            for y in stride(from: 0, to: plain.pixelsHigh, by: scale) {
                for x in stride(from: 60 * scale, to: 580 * scale, by: scale) where plain.colorAt(x: x, y: y) != marked.colorAt(x: x, y: y) { changed += 1 }
            }
            #expect(changed > 10_000, "発言 \(id): \(changed)")
        }
    }
}

// MARK: - 新しい発言の数

@Suite struct TranscriptUnreadTests {
    @Test func countsOnlyWhileReadingBack() {
        var follow = TranscriptFollow()
        follow.added(3)
        #expect(follow.unread == 0)
        follow.isFollowing = false
        follow.added(1)
        follow.added(1)
        #expect(follow.unread == 2)
        follow.added(-5)
        #expect(follow.unread == 0)
        follow.added(4)
        follow.scrolled(from: .init(offset: 0, contentHeight: 1000, viewHeight: 400), to: .init(offset: 600, contentHeight: 1000, viewHeight: 400))
        #expect(follow == TranscriptFollow(), "いちばん下に着いたら、数も戻す")
    }

    @Test @MainActor func theButtonTellsTheCount() {
        #expect(TranscriptLatestButton.title(0) == t("最新へ", "Latest"))
        #expect(TranscriptLatestButton.title(2) == t("新しい発言 2 件", "2 new"))
    }
}

// MARK: - 検索

@MainActor
@Suite struct TranscriptSearchTests {
    private func found(_ query: String, in text: String) -> [String] {
        let scalars = Array(text.unicodeScalars)
        return FoldedText(text).ranges(of: FoldedText(query)).map { range in
            var part = String.UnicodeScalarView()
            part.append(contentsOf: scalars[range])
            return String(part)
        }
    }

    @Test func ignoresCaseWidthAndKana() {
        #expect(found("api", in: "API と Ａｐｉ と api") == ["API", "Ａｐｉ", "api"])
        #expect(found("ＡＰＩ１", in: "api1") == ["api1"])
        #expect(found("ぱんふ", in: "パンフと、ぱんふと、ﾊﾟﾝﾌ") == ["パンフ", "ぱんふ", "ﾊﾟﾝﾌ"])
        #expect(found("ガイド", in: "ｶﾞｲﾄﾞ、がいど、か\u{3099}いと\u{3099}") == ["ｶﾞｲﾄﾞ", "がいど", "か\u{3099}いと\u{3099}"])
        #expect(found("ヴ", in: "ｳﾞとゔ") == ["ｳﾞ", "ゔ"])
        #expect(found("サーバー", in: "ｻｰﾊﾞｰ") == ["ｻｰﾊﾞｰ"])
        #expect(found("éa", in: "ÉA") == ["ÉA"])
        #expect(found("か", in: "が").isEmpty, "濁点の違いは、別の字")
        #expect(found("ああ", in: "あああああ").count == 2, "重なりは数えない")
        #expect(found("", in: "あ").isEmpty && found("ああ", in: "あ").isEmpty)
    }

    @Test func highlightsTheOriginalText() {
        let text = "👩‍👩‍👧 ﾊﾟﾝﾌと API"
        for query in ["パンフ", "api"] {
            let marked = TranscriptMark(ranges: FoldedText(text).ranges(of: FoldedText(query)), current: 0).highlighted(text)
            #expect(String(marked.characters) == text, "字は変えない")
            let parts = marked.runs.filter { $0.swiftUI.backgroundColor != nil }.map { String(marked[$0.range].characters) }
            #expect(parts == [query == "api" ? "API" : "ﾊﾟﾝﾌ"])
        }
    }

    private func search(_ texts: [String]) -> TranscriptSearch {
        let search = TranscriptSearch()
        search.update(TranscriptRow.rows(texts.enumerated().map { utterance($0.offset, .me, Double($0.offset), $0.element) }))
        return search
    }

    @Test func goesThroughTheHitsInOrder() {
        let search = search(["資料と資料", "なし", "資料"])
        #expect(search.status.isEmpty)
        search.query = " 資料 "
        #expect(search.found.hits == [.init(id: 0, index: 0), .init(id: 0, index: 1), .init(id: 2, index: 0)])
        #expect(search.status == "1 / 3" && search.reveal?.id == 0 && search.found.marks[0]?.current == 0)
        search.move(by: 1)
        #expect(search.status == "2 / 3" && search.found.marks[0]?.current == 1)
        search.move(by: 1)
        #expect(search.status == "3 / 3" && search.reveal?.id == 2 && search.found.marks[0]?.current == nil && search.found.marks[2]?.current == 0)
        search.move(by: 1)
        #expect(search.status == "1 / 3", "最後の次は、最初に戻る")
        search.move(by: -1)
        #expect(search.status == "3 / 3")
        search.clear()
        #expect(search.found == .init() && search.reveal == nil && search.status.isEmpty)
    }

    @Test func tellsWhenNothingIsFound() {
        let search = search(["資料"])
        search.query = "予算"
        #expect(search.status == t("なし", "None") && search.reveal == nil)
        search.move(by: 1)
        #expect(search.found == .init())
        search.query = "  "
        #expect(search.status.isEmpty)
    }

    /// 書き起こしが後から増えても、今見ている所にとどまる
    @Test func staysInPlaceWhenTheTranscriptGrows() {
        let search = search(["資料", "資料"])
        search.query = "資料"
        search.move(by: 1)
        let reveal = search.reveal
        search.update(TranscriptRow.rows([utterance(9, .me, 0, "資料"), utterance(0, .me, 1, "資料"), utterance(1, .me, 2, "資料")]))
        #expect(search.status == "3 / 3" && search.reveal == reveal)
    }

    private static let long = (0..<1000).map { i in
        utterance(i, i / 3 % 2 == 0 ? .me : .others, Double(i) * 7, "発言 \(i)。" + String(repeating: "長さをそろえない文です。", count: i % 7))
    }

    @Test func aThousandRemarksAreFoundAtOnce() {
        let search = TranscriptSearch()
        search.update(TranscriptRow.rows(Self.long))
        func cost(_ body: () -> Void) -> Double {
            let start = clock()
            body()
            return Double(clock() - start) / Double(CLOCKS_PER_SEC) * 1000
        }
        let first = cost { search.query = "そろえない" }, again = cost { search.query = "そろえ" }, next = cost { search.move(by: 1) }
        print(String(format: "1,000 発言の検索: 初めて %.1f ms、2 回目 %.1f ms、次へ %.2f ms（%d 件）", first, again, next, search.found.hits.count))
        #expect(search.found.hits.count == Self.long.indices.reduce(0) { $0 + $1 % 7 })
        #expect(first < 200 && again < 100 && next < 20)
    }

    /// 見えていない発言まで動かす。見えているときは動かさない
    @Test func movesToAFarHit() async throws {
        TestHome.use()
        struct Screen: View {
            @ObservedObject var search: TranscriptSearch
            var rows: [TranscriptRow]
            var body: some View { Page(top: 6, fade: 18) { TranscriptList(rows: rows, marks: search.found.marks, reveal: search.reveal) }.frame(width: 860, height: 600) }
        }
        let rows = TranscriptRow.rows(Self.long), search = TranscriptSearch()
        search.update(rows)
        let host = NSHostingView(rootView: Screen(search: search, rows: rows))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 860, height: 600), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        func settle() async throws { for _ in 0..<40 { try await Task.sleep(for: .milliseconds(20)); host.layoutSubtreeIfNeeded() } }
        func all(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(all) }
        try await settle()
        let scroll = try #require(all(host).compactMap { $0 as? NSScrollView }.first)
        for id in [900, 4, 999, 500] {
            search.query = "発言 \(id)。"
            try await settle()
            let visible = scroll.contentView.bounds, height = try #require(scroll.documentView?.frame.height)
            let place = visible.midY / height * 1000
            print("検索で発言 \(id) へ動いた後の中央は、およそ \(Int(place)) 番目")
            #expect(abs(place - Double(id)) < 25)
        }
        let before = scroll.contentView.bounds.minY
        search.query = "発言 501。"
        try await settle()
        #expect(abs(scroll.contentView.bounds.minY - before) < 1, "見えている発言へは、動かさない")
    }
}
