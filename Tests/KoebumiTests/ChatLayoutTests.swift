import AppKit
import SwiftUI
import Testing
@testable import Koebumi

private func said(_ id: Int, _ speaker: Utterance.Speaker, _ text: String = "はい。") -> TranscriptItem {
    .row(TranscriptRow(utterance: Utterance(id: id, speaker: speaker, start: Double(id) * 10, end: Double(id) * 10 + 5, text: text), showsSpeaker: false))
}

/// 会話と答えを、どの順に並べるか
@Suite struct ChatItemTests {
    private func ids(_ items: [ChatItem]) -> [String] {
        items.map {
            switch $0 {
            case .talk(.row(let row), let showsName): "\(row.utterance.id)" + (showsName ? "名" : "")
            case .talk(.missed, _): "抜け"
            case .talk(.draft, _): "仮"
            case .question(let id, let text): "問\(id):\(text)"
            case .answer(let id): "答\(id)"
            case .tail: "下"
            }
        }
    }

    @Test func 名前は話し手が変わったときだけ() {
        #expect(ids(ChatItem.items([said(0, .others), said(1, .others), said(2, .me), said(3, .others)], cues: [])) == ["0名", "1", "2名", "3名"])
        // 誰の声か分からない会議では、出さない
        #expect(ids(ChatItem.items([said(0, .room), said(1, .room)], cues: [])) == ["0", "1"])
    }

    @Test func 相手の質問の答えはその発言のすぐ下に置く() {
        let talk = [said(0, .others), said(1, .others), said(2, .others)]
        #expect(ids(ChatItem.items(talk, cues: [ChatCue(id: 7, place: 15, isHeard: true)])) == ["0名", "1", "答7", "2"], "答えが間に入っても、名前を繰り返さない")
        // 質問の後に自分が話し始めていても、質問のすぐ下
        #expect(ids(ChatItem.items([said(0, .others), said(1, .me), said(2, .others)], cues: [ChatCue(id: 7, place: 15, isHeard: true)])) == ["0名", "答7", "1名", "2名"])
    }

    @Test func 自分で頼んだ答えは頼んだ時の会話の下に置く() {
        let talk = [said(0, .others), said(1, .me), said(2, .others)]
        #expect(ids(ChatItem.items(talk, cues: [ChatCue(id: 3, place: 15, isHeard: false)])) == ["0名", "1名", "答3", "2名"])
        #expect(ids(ChatItem.items(talk, cues: [ChatCue(id: 3, place: 15, isHeard: false, typed: "月額は")])) == ["0名", "1名", "問3:月額は", "答3", "2名"])
        #expect(ids(ChatItem.items(talk, cues: [ChatCue(id: 3, place: nil, isHeard: false)], tails: [.speaking])) == ["0名", "1名", "2名", "答3", "下"])
        #expect(ids(ChatItem.items([], cues: [ChatCue(id: 3, place: 2, isHeard: false, typed: "月額は")])) == ["問3:月額は", "答3"], "会話がまだなくても出す")
    }

    @Test func 同じ所の答えは頼んだ順に並べ番号は重ならない() {
        let items = ChatItem.items([said(0, .others), said(1, .others)], cues: [ChatCue(id: 9, place: 6, isHeard: false, typed: "b"), ChatCue(id: 4, place: 6, isHeard: true)], tails: [.speaking, .reading])
        #expect(ids(items) == ["0名", "答4", "問9:b", "答9", "1", "下", "下"])
        #expect(Set(items.map(\.id)).count == items.count)
        #expect(ChatItem.rows(below: 4, in: items) == 1 && ChatItem.rows(below: 9, in: items) == 1 && ChatItem.rows(below: 1, in: items) == 0)
    }
}

/// 会話のどこを見せるか
@Suite struct ChatFollowTests {
    /// 中身が content、答えが answer にある会話を、実際の窓と同じ順に動かす
    private struct Screen {
        var follow = ChatFollow(), content: CGFloat = 1000, offset: CGFloat = 0
        var height: CGFloat = 342, rest = ChatFollow.rest
        var answers: [Int: ClosedRange<CGFloat>] = [:]
        /// 答えの下の発言の数
        var below: [Int: Int] = [:]
        var now: ChatFollow.Geometry { .init(offset: offset, contentHeight: content + ChatFollow.reserve, viewHeight: height) }

        init() { settle() }

        mutating func settle() {
            var answer: ClosedRange<CGFloat>?
            if case .answer(let id) = follow.place { answer = answers[id] }
            if let goal = follow.goal(now, answer: answer, rest: rest) { offset = goal }
        }

        mutating func arrive(_ id: Int, height: CGFloat = 120, pointed: Int? = nil) {
            answers[id] = content + 12...content + 12 + height
            (content, below[id]) = (content + height + 16, 0)
            hold(reading: id, pointed: pointed)
        }

        mutating func hold(reading: Int?, pointed: Int? = nil) {
            let below = below
            follow.hold(reading: reading, pointed: pointed) { below[$0] ?? 0 }
            settle()
        }

        mutating func say(_ count: Int = 1, height: CGFloat = 60) {
            content += height * CGFloat(count)
            for id in below.keys { below[id]! += count }
            let below = below
            follow.added(count) { below[$0] ?? 0 }
            settle()
        }

        mutating func scroll(_ distance: CGFloat) {
            let old = now
            offset = min(max(0, offset + distance), now.end)
            follow.scrolled(from: old, to: now, rest: rest)
            settle()
        }

        /// 答えの、窓の中での上下の端
        func seen(_ id: Int) -> ClosedRange<CGFloat> { answers[id]!.lowerBound - offset...answers[id]!.upperBound - offset }
        /// 会話の下の余白
        var space: CGFloat { offset + height - content }
    }

    @Test func ふだんは最新を追う() {
        var screen = Screen()
        #expect(screen.space == ChatFollow.rest)
        screen.say(3)
        #expect(screen.space == ChatFollow.rest && screen.follow.unread == 0)
        screen.rest = ChatFollow.footRest
        screen.settle()
        #expect(screen.space == ChatFollow.footRest, "欄を出したら、会話を 44pt 上へずらす")
    }

    @Test func 答えが届いたら全体が見える所で止め新しい発言で動かさない() {
        var screen = Screen()
        screen.arrive(1)
        let place = screen.seen(1), offset = screen.offset
        #expect(place.lowerBound >= 0 && place.upperBound <= screen.height - ChatFollow.below)
        for count in 1...12 {
            screen.say()
            #expect(screen.offset == offset && screen.seen(1) == place)
            #expect(screen.follow.unread == count)
        }
        // 読む時間が過ぎたら、最新へ戻る
        screen.hold(reading: nil)
        #expect(screen.follow.place == .latest && screen.space == ChatFollow.rest && screen.follow.unread == 0)
    }

    @Test func 届いたときに質問の後の会話が長くても答えの全体を見せる() {
        var screen = Screen()
        screen.answers[1] = 412...532
        screen.below[1] = 9
        screen.hold(reading: 1)
        #expect(screen.seen(1).lowerBound >= ChatFollow.leastFade && screen.seen(1).upperBound <= screen.height - ChatFollow.below)
        #expect(screen.follow.unread == 0, "数えるのは、止めた後に来た発言だけ")
        screen.say(2)
        #expect(screen.follow.unread == 2)
    }

    @Test func 欄の出し入れでも読んでいる答えを動かさない() {
        var screen = Screen()
        screen.arrive(1)
        let place = screen.seen(1)
        for rest in [ChatFollow.footRest, ChatFollow.rest, ChatFollow.footRest] {
            screen.rest = rest
            screen.settle()
            #expect(screen.seen(1) == place, "載せても離しても、読んでいる字は動かない")
        }
        // 欄を押したら、「直前の話に答える」に隠れる分だけずらす
        screen.rest = ChatFollow.typingRest
        screen.settle()
        #expect(screen.seen(1).upperBound <= screen.height - screen.rest, "答えに欄を重ねない")
        #expect(place.upperBound - screen.seen(1).upperBound <= ChatFollow.typingRest + ChatFollow.sourceRoom - ChatFollow.below)
    }

    @Test func 書いている途中の答えは上の端を動かさずに伸びる() {
        var screen = Screen()
        screen.arrive(1, height: 45)
        screen.say(4)
        let top = screen.seen(1).lowerBound
        for height in stride(from: CGFloat(45), through: 90, by: 15) {
            screen.answers[1] = screen.answers[1]!.lowerBound...screen.answers[1]!.lowerBound + height
            screen.settle()
            #expect(screen.seen(1).upperBound <= screen.height - ChatFollow.below)
            #expect(screen.seen(1).lowerBound <= top, "下へは動かさない")
        }
    }

    @Test func ポインタを載せている間は時間が過ぎても動かさない() {
        var screen = Screen()
        screen.arrive(1)
        screen.hold(reading: 1, pointed: 1)
        screen.say(2)
        let place = screen.seen(1)
        screen.hold(reading: nil, pointed: 1)
        screen.say(3)
        #expect(screen.seen(1) == place && screen.follow.unread == 5)
        screen.hold(reading: nil)
        #expect(screen.follow.place == .latest && screen.space == ChatFollow.rest)
    }

    @Test func 前からある答えに載せても今の位置で止めるだけ() {
        var screen = Screen()
        screen.arrive(1)
        screen.hold(reading: nil)
        screen.say(4)
        let offset = screen.offset
        #expect(screen.seen(1).lowerBound < 0 && screen.seen(1).upperBound > 0, "上が隠れている")
        screen.hold(reading: nil, pointed: 1)
        #expect(screen.offset == offset, "載せただけで動くと、ポインタの下から逃げる")
        screen.say()
        #expect(screen.offset == offset && screen.follow.unread == 1)
        // 載せている間に次の答えが届いても、離すまで動かさない
        screen.arrive(2, pointed: 1)
        #expect(screen.offset == offset)
        screen.hold(reading: 2)
        #expect(screen.follow.place == .answer(2) && screen.seen(2).lowerBound >= 0 && screen.seen(2).upperBound <= screen.height - ChatFollow.below)
    }

    @Test func 自分で動かしたら任せ答えが来ても動かさない() {
        var screen = Screen()
        screen.scroll(-300)
        #expect(screen.follow.place == .back)
        let offset = screen.offset
        screen.say(2)
        screen.arrive(1)
        screen.say()
        screen.hold(reading: nil)
        #expect(screen.offset == offset && screen.follow.place == .back && screen.follow.unread == 3)
        // 下の端まで戻したら、また最新を追う
        screen.scroll(5000)
        #expect(screen.follow.place == .latest && screen.follow.unread == 0)
        screen.say()
        #expect(screen.space == ChatFollow.rest)
    }

    @Test func 読む時間の途中で離れた答えへは引き戻さない() {
        var screen = Screen()
        screen.arrive(1)
        screen.say(6)
        screen.scroll(-200)
        #expect(screen.follow.place == .back)
        // 「新しい発言」を押した
        screen.follow.toLatest()
        screen.settle()
        #expect(screen.space == ChatFollow.rest)
        screen.hold(reading: 1)
        #expect(screen.follow.place == .latest, "読む時間が残っていても、戻さない")
        // 次の答えでは、また止める
        screen.arrive(2)
        #expect(screen.follow.place == .answer(2))
    }

    @Test func わずかな動きと中身の縮みは読み返しとみなさない() {
        var screen = Screen()
        screen.scroll(-10)
        #expect(screen.follow.place == .latest)
        // 仮の文が消えて、中身が縮んだ
        let old = screen.now
        screen.content -= 80
        screen.offset -= 80
        screen.follow.scrolled(from: old, to: screen.now, rest: screen.rest)
        #expect(screen.follow.place == .latest)
    }

    @Test func 知らせの行が出ても画面の上での答えの場所を変えない() {
        var screen = Screen()
        screen.arrive(1, height: 80)
        screen.say(5)
        let place = screen.seen(1)
        screen.height -= ChatMetrics.notice
        screen.follow.resized(ChatMetrics.notice)
        screen.settle()
        #expect(screen.seen(1).lowerBound + ChatMetrics.notice == place.lowerBound)
    }

    /// 注意と「資料にないこと」は答えの下のほうにある。上を切っても、下を見せる
    @Test func 高すぎる答えは下を優先し上限は欄の出入りで変わらない() {
        var screen = Screen()
        screen.height = 176
        screen.settle()
        let limit = ChatFollow.limit(screen.height)
        screen.arrive(1, height: limit)
        #expect(screen.seen(1).upperBound <= screen.height - ChatFollow.below)
        screen.rest = ChatFollow.footRest
        screen.settle()
        #expect(screen.seen(1).lowerBound >= ChatFollow.leastFade && screen.seen(1).upperBound <= screen.height - ChatFollow.footRest)
        #expect(screen.follow.topFade <= screen.seen(1).lowerBound, "上の端のぼかしを、答えに掛けない")
    }

    /// どの順に起きても、読んでいる答えは、自分で動かすか、時間が過ぎるか、新しく読む答えに替わるまで動かない
    @Test(arguments: 0..<200) func 起きる順を変えても読んでいる答えは動かない(seed: UInt64) {
        var random = SeededRandom(seed: seed), screen = Screen(), reading: Int?, pointed: Int?, next = 1
        for _ in 0..<60 {
            let place = screen.follow.place, before = screen.offset
            var isQuiet = false
            switch Int.random(in: 0..<7, using: &random) {
            case 0, 1, 2: (isQuiet, _) = (true, screen.say(Int.random(in: 1...3, using: &random)))
            case 3 where pointed == nil: (reading, next) = (next, next + 1); screen.arrive(reading!)
            case 4: reading = nil; screen.hold(reading: nil, pointed: pointed)
            case 5: pointed = pointed == nil ? next > 1 ? next - 1 : nil : nil; screen.hold(reading: reading, pointed: pointed)
            default: screen.scroll(CGFloat(Int.random(in: -300...300, using: &random)))
            }
            #expect(screen.offset >= 0 && screen.offset <= screen.now.end + 0.01)
            if isQuiet, place != .latest { #expect(screen.offset == before && screen.follow.place == place) }
            if screen.follow.place == .latest { #expect(screen.space == ChatFollow.rest && screen.follow.unread == 0) }
        }
    }
}

private struct SeededRandom: RandomNumberGenerator {
    private var state: UInt64
    init(seed: UInt64) { state = seed &+ 1 }
    mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }
}

@Suite struct ChatVoiceTests {
    @Test func 一瞬の物音では点を出さず息継ぎでは消さない() {
        var voice = ChatVoice()
        voice.hear(0.6, at: 0)
        #expect(!voice.isSpeaking)
        voice.hear(0, at: 0.1)
        voice.hear(0.6, at: 5)
        #expect(!voice.isSpeaking)
        voice.hear(0.6, at: 5.3)
        #expect(voice.isSpeaking)
        voice.hear(0, at: 6)
        #expect(voice.isSpeaking)
        voice.hear(0, at: 6.6)
        #expect(!voice.isSpeaking)
    }
}

/// 答えの 1 行目の折り方
@MainActor @Suite struct ChatHeadlineTests {
    nonisolated static let texts = [
        "請求書払いにすると、月額は 1 人あたり 1,200 円です。", "解約は、契約が切れる月の末日までにメールで申し込んでください。", "はい、30 日間の無料試用があります。",
        "データは東京リージョンの Amazon S3 に保存し、AES-256 で暗号化しています。", "It’s ¥1,200 per person each month when you pay by invoice.", "「スタンダード」プランなら、50 人まで使えます（2027 年 3 月末まで）。",
        // 文の頭の数字は、NLTokenizer が重なった範囲で返す
        "1,200 円です。", "3.5 万円から始められて、初めの月は請求されません。", "👩‍👩‍👧 か\u{3099}家族向けのプランです。",
    ]

    private func lines(_ text: String, width: CGFloat = ChatMetrics.answerWidth) -> [String] { ChatHeadline.lines(text, width: width, measure: ChatMetrics.measureHeadline) }
    private func bare(_ text: String) -> String { text.filter { !$0.isWhitespace } }

    @Test(arguments: texts) func 語の途中で折らずはみ出さない(text: String) {
        let lines = lines(text)
        #expect(lines.allSatisfy { ChatMetrics.measureHeadline($0) <= ChatMetrics.answerWidth && !$0.isEmpty })
        #expect(bare(lines.joined()) == bare(text), "字を足しも減らしもしない")
        #expect(!lines.joined().unicodeScalars.contains("\u{2060}"))
        // 行の切れ目は、必ず語の切れ目にある
        var cuts: Set<Int> = [], count = 0
        for word in ChatHeadline.words(text) { cuts.insert(count); count += bare(word).count }
        count = 0
        for line in lines.dropLast() { count += bare(line).count; #expect(cuts.contains(count), "\(line)") }
    }

    @Test func 助詞と単位と句読点は前の語から離さない() {
        #expect(ChatHeadline.phrases("月額は 1,200 円です。").joined() == "月額は 1,200 円です。")
        for text in Self.texts { for line in lines(text).dropFirst() { #expect(!"、。はがをにで）」".contains(line.first!), "\(line)") } }
    }

    @Test(arguments: ["https://example.com/a/very/long/path/that/never/ends/and/goes/on/and/on?query=1", String(repeating: "あ", count: 60), String(repeating: "W", count: 60), "東京都千代田区丸の内一丁目九番一号東京駅八重洲口前広場"])
    func 一行に収まらない長い語もはみ出さない(text: String) {
        let lines = lines(text)
        #expect(lines.count > 1 && lines.joined() == text && lines.allSatisfy { ChatMetrics.measureHeadline($0) <= ChatMetrics.answerWidth })
    }

    @Test func 空の文は何も出さない() { #expect(lines("").isEmpty && lines("  ").isEmpty) }

    /// 目で見る行だけを折り、読み上げと写し取りには元の文を渡す
    @Test func 折った行は札の中だけにある() throws {
        let answer = try #require(CueAnswer("請求書払いにすると、月額は 1 人あたり 1,200 円です。\n年払いは 1 割引きです。"))
        #expect(!answer.text.contains("\u{2060}") && !answer.headline.contains("\n"))
    }
}

/// 「…」のメニュー。続けて押しても、録音が止まらない
@MainActor @Suite struct ChatMenuTests {
    nonisolated static let screens = [CGRect(x: 0, y: 70, width: 1440, height: 800), CGRect(x: -1200, y: 0, width: 1200, height: 260)]
    // アプリがないと、NSMenu は項目を選んでも何もしない
    init() { _ = NSApplication.shared }

    private func entries(stopsFirst: Bool, answers: Bool = true, opened: EdgeSettling = EdgeSettling(), stop: @escaping @MainActor () -> Void = {}) -> [MenuEntry] {
        let window = MeetingWindowAnswers()
        if answers { window.asking = .init(ask: { _ in true }, answerNow: {}) }
        return ChatMenu.entries(ChatSent(window, MeetingWindowModel()), isPinned: false, elapsed: 754, stopsFirst: stopsFirst, opened: opened, open: {}, pin: { _ in }, stop: stop)
    }

    /// 窓が画面の上・真ん中・下、左右のどちらにあっても、「…」の範囲と「記録を止める」の範囲は重ならない
    @Test(arguments: [EdgeSide.left, .right], [0.0, 0.25, 0.5, 0.75, 1]) func 記録を止めるは三点から離れた所に出る(side: EdgeSide, height: Double) throws {
        for visible in Self.screens {
            let tab = EdgePlacement.tab(CGSize(width: EdgeTabMetrics.width, height: EdgeTabMetrics.height), at: EdgePosition(side: side, height: height, screen: ""), in: visible)
            let size = CGSize(width: EdgeWindowMetrics.width, height: min(MeetingWindowView.height, visible.height - EdgePlacement.windowMargin * 2))
            let window = EdgePlacement.window(size, tab: tab, side: side, in: visible, full: MeetingWindowView.height)
            let button = CGRect(x: window.maxX - 8 - ChatMetrics.field, y: window.minY + 8, width: ChatMetrics.field, height: ChatMetrics.field)
            let menu = MenuPresenter.menu(entries(stopsFirst: false)), place = ChatMenuPlace.place(menu.size, button: button, visible: visible)
            #expect(visible.contains(place.frame), "画面からはみ出すと、macOS が出す所を変える")
            #expect(!place.frame.intersects(button), "2 回目に押しても、項目に当たらない")
            // 「記録を止める」は、いつもメニューの端の 1 行
            let last = place.stopsFirst ? place.frame.maxY - 30 : place.frame.minY
            let stop = CGRect(x: place.frame.minX, y: last, width: place.frame.width, height: 30)
            #expect(!stop.insetBy(dx: -8, dy: -8).intersects(button))
            if place.frame.minX < button.maxX, place.frame.maxX > button.minX { #expect(abs(stop.midY - button.midY) > place.frame.height / 2, "「…」から遠い端に置く") }
        }
    }

    @Test(arguments: [false, true]) func 記録を止めるは端に線で離して置く(stopsFirst: Bool) throws {
        let menu = MenuPresenter.menu(entries(stopsFirst: stopsFirst)), titles = menu.items.map { $0.isSeparatorItem ? "-" : $0.title }
        let stop = try #require(titles.firstIndex { $0.contains(t("記録を止める", "Stop recording")) })
        #expect(stop == (stopsFirst ? 0 : titles.count - 1) && titles[stopsFirst ? 1 : stop - 1] == "-")
        #expect(titles.contains { $0.contains(t("議事録の画面を開く", "Open the meeting")) } && titles.contains { $0.contains(t("開いたままにする", "Keep open")) })
    }

    /// メニューが出た直後の 1 回は、どこに当たっても止めない
    @Test func 出たばかりの記録を止めるは効かない() async throws {
        var opened = EdgeSettling(), stops = 0
        opened.start()
        let menu = MenuPresenter.menu(entries(stopsFirst: false, opened: opened) { stops += 1 }), index = menu.items.count - 1
        menu.performActionForItem(at: index)
        #expect(stops == 0 && !menu.items[index].isEnabled, "選べない間は、薄く見せる")
        #expect(ChatMenu.wait <= 0.6)
        try await Task.sleep(for: .seconds(ChatMenu.wait + 0.1))
        #expect(menu.items[index].isEnabled)
        menu.performActionForItem(at: index)
        #expect(stops == 1)
    }

    /// 会議の窓は画面共有に映りにくいのに、メニューだけ相手に見えることがないようにする。
    /// 本物のメニューはここで開かない。閉じた所でテストの実行が終わり、残りを流さずに成功と報告される
    @Test func メニューの窓も画面共有に映さない() {
        let other = NSPanel(), hiding = MenuHiding(besides: [other]), added = NSPanel()
        for panel in [other, added] { panel.isReleasedWhenClosed = false }
        #expect(added.sharingType != .none)
        hiding.hide([other, added])
        #expect(added.sharingType == .none && other.sharingType != .none, "ほかの窓は、そのまま撮れる")
    }
}

/// 字と地の明暗の差は、明るい画面でも暗い画面でも 4.5:1 以上
@MainActor @Suite struct ChatContrastTests {
    private func brightness(_ color: Color, _ isDark: Bool) -> Double {
        var value = 0.0
        NSAppearance(named: isDark ? .darkAqua : .aqua)!.performAsCurrentDrawingAppearance {
            let color = NSColor(cgColor: NSColor(color).cgColor)!.usingColorSpace(.sRGB)!
            func linear(_ c: CGFloat) -> Double { c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
            value = 0.2126 * linear(color.redComponent) + 0.7152 * linear(color.greenComponent) + 0.0722 * linear(color.blueComponent)
        }
        return value
    }

    @Test(arguments: [false, true]) func 字は地から見分けられる(isDark: Bool) {
        typealias P = ChatPalette
        let pairs: [(String, Color, Color)] = [
            ("相手の発言", P.text, P.others), ("自分の発言", P.text, P.mine), ("仮の文（相手）", P.draft, P.others), ("仮の文（自分）", P.draft, P.mine), ("相手の名前", P.othersName, P.ground), ("自分の名前", P.mineName, P.ground),
            ("小さな 1 行", P.note, P.ground), ("窓の字", P.text, P.ground), ("最新の答え", ChatInk.newest.text, ChatInk.newest.ground), ("最新の答えの注意", ChatInk.newest.weak, ChatInk.newest.ground),
            ("前の答え", ChatInk.older.text, ChatInk.older.ground), ("前の答えの注意", ChatInk.older.weak, ChatInk.older.ground),
        ]
        for (name, text, ground) in pairs {
            let a = brightness(text, isDark), b = brightness(ground, isDark), ratio = (max(a, b) + 0.05) / (min(a, b) + 0.05)
            #expect(ratio >= 4.5, "\(name): \(ratio)")
        }
    }
}
