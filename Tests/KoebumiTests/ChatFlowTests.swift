import Combine
import SwiftUI
import Testing
@testable import Koebumi

/// 会話の中の答えと、止める所を、質問に答える部品と端の窓をつないで確かめる
@MainActor
@Suite(.serialized) struct ChatFlowTests {
    init() { TestHome.use() }

    @MainActor private final class Rig {
        let bench = EdgeBench(), stage: MeetingCuesTests.Stage, indicator: MeetingIndicatorController
        var dock: EdgeDock { indicator.dock }
        var answers: MeetingWindowAnswers { indicator.answers }
        var glance: CueGlance { indicator.link!.glance }
        private var sent = 0

        init(isOpen: Bool = true, _ kind: Meeting.Kind = .online) async throws {
            stage = try await MeetingCuesTests.Stage()
            indicator = MeetingCueLinkTests.make(bench, stage.cues).0
            await stage.begin(kind)
            if isOpen { indicator.dock.setPinned(true) }
            try await settle()
        }

        func settle() async throws { try await Task.sleep(for: .milliseconds(80)) }

        /// 相手の質問か、自分で頼んだ質問を送る。返すのは何件目か
        @discardableResult func question(_ text: String, isMine: Bool = false) async throws -> Int {
            if isMine { stage.cues.ask(text) } else { stage.say(text, at: Double(sent) * 10) }
            sent += 1
            try await stage.sent(sent)
            try await settle()
            return sent - 1
        }

        func answer(_ index: Int, _ text: String) async throws {
            stage.answers.answer(index, CueOutcome(isQuestion: true, text: text, firstLine: 0.5, completed: 1))
            await MeetingCuesTests.wait { self.stage.cues.shown.contains { $0.state == .finished && $0.outcome.text == text } }
            try await settle()
        }

        func pass(_ seconds: Double) async throws {
            bench.now += seconds
            dock.tick()
            glance.refresh()
            indicator.link?.update()
            try await settle()
        }

        func close() async throws {
            dock.setPinned(false)
            bench.point(dock, at: CGPoint(x: -29280, y: -29900), for: 0.6)
            try await settle()
            #expect(await EdgeBench.wait { self.dock.state.shown != .open })
            try await settle()
        }

        /// 会話の中の、上から順に並べた答え
        var looks: [ChatCard.Look] { answers.chat.compactMap { answers.cards[$0.id]?.look } }
        /// 会話を止めている答えの 1 行目
        var reading: String? { answers.reading.flatMap { headline(answers.cards[$0]) } }
        /// 目立つ色の答えの 1 行目
        var newest: String? { answers.newest.flatMap { headline(answers.cards[$0]) } }
        /// 答えだけの窓に出す答えの 1 行目
        var alone: String? { headline(answers.answer) }

        private func headline(_ card: ChatCard?) -> String? { if case .answer(let answer) = card?.look { answer.headline } else { nil } }
    }

    @Test func 相手の質問は考えている間も質問の下に点を出す() async throws {
        let rig = try await Rig()
        defer { rig.dock.removeFromScreen() }
        let first = try await rig.question("月額はいくらですか")
        #expect(rig.answers.chat.isEmpty, "質問かを確かめているだけの間は、出さない")
        rig.stage.answers.progress(first, CueOutcome(isQuestion: true))
        #expect(await EdgeBench.wait { rig.looks == [.thinking] })
        #expect(rig.answers.chat[0].isHeard && rig.answers.reading == nil && rig.answers.newest == nil)
        let card = try #require(rig.answers.cards[rig.answers.chat[0].id])
        rig.stage.answers.progress(first, MeetingCueLinkTests.partial("1,200 円です。\n"))
        #expect(await EdgeBench.wait { rig.reading == "1,200 円です。" && rig.newest == "1,200 円です。" })
        #expect(card.caution == .waiting && card.source == nil, "書いている途中だと分かる")
        rig.stage.answers.answer(first, .answered("1,200 円です。"))
        #expect(await EdgeBench.wait { card.caution == nil && card.source?.text == "a.md" })
        #expect(rig.answers.chat.count == 1 && rig.answers.cards[rig.answers.chat[0].id] === card, "同じ場所で、点が答えに替わる")
    }

    @Test func 自分で頼んだ答えは読んでいる答えに替わって止まる() async throws {
        let rig = try await Rig()
        defer { rig.dock.removeFromScreen() }
        let first = try await rig.question("月額は", isMine: true)
        #expect(rig.looks == [.thinking] && rig.answers.chat[0].typed == "月額は" && !rig.answers.chat[0].isHeard)
        try await rig.answer(first, "1,200 円です。")
        #expect(rig.reading == "1,200 円です。")
        let second = try await rig.question("解約は", isMine: true)
        #expect(rig.reading == "1,200 円です。" && rig.looks.last == .thinking, "頼んだ答えが届くまで、読んでいる答えで止めておく")
        try await rig.answer(second, "月末までです。")
        #expect(rig.reading == "月末までです。" && rig.newest == "月末までです。" && rig.answers.chat.map(\.typed) == ["月額は", "解約は"])
        // 譲った答えは会話の中に残っているので、読み終わっていなくても、もう戻らない
        #expect(!rig.answers.hasNext)
        try await rig.pass(9)
        #expect(rig.reading == nil && rig.looks.count == 2, "読む時間が過ぎても、会話の中には残る")
    }

    @Test func 直前の話に答えるの答えはいちばん下に置く() async throws {
        let rig = try await Rig(.inPerson)
        defer { rig.dock.removeFromScreen() }
        rig.stage.say("月額はいくらですか", at: 0)
        try await rig.settle()
        #expect(rig.answers.chat.isEmpty && !rig.answers.isSending)
        rig.stage.cues.answerNow()
        #expect(await EdgeBench.wait { rig.looks == [.thinking] })
        #expect(!rig.answers.chat[0].isHeard && rig.answers.chat[0].typed == nil)
    }

    @Test func 作れなかった質問は目立つ答えにせず理由だけを残す() async throws {
        let rig = try await Rig()
        defer { rig.dock.removeFromScreen() }
        try await rig.answer(try await rig.question("月額はいくらですか"), "1,200 円です。")
        let second = try await rig.question("解約は", isMine: true)
        rig.stage.answers.answer(second, .failed("通信が切れました", isQuestion: true))
        #expect(await EdgeBench.wait { rig.looks.last == .failed("通信が切れました") })
        #expect(rig.answers.notice == nil && rig.newest == "1,200 円です。" && rig.reading == "1,200 円です。", "読んでいる答えは、そのまま")
    }

    /// 読んでいる答えは、次の答えが届いても替えない。読む時間が過ぎたら、次の答えで止める
    @Test func 読んでいる途中に届いた答えは待たせる() async throws {
        let rig = try await Rig()
        defer { rig.dock.removeFromScreen() }
        try await rig.answer(try await rig.question("月額はいくらですか"), "1,200 円です。")
        try await rig.answer(try await rig.question("解約はいつまでですか"), "月末までです。")
        #expect(rig.reading == "1,200 円です。" && rig.newest == "月末までです。" && rig.looks.count == 2, "新しい答えも、会話の中にはすぐ出す")
        try await rig.pass(7)
        #expect(rig.reading == "1,200 円です。")
        try await rig.pass(2)
        #expect(rig.reading == "月末までです。")
        try await rig.pass(9)
        #expect(rig.reading == nil && !rig.answers.hasNext)
        // 読み終わった答えは、閉じた窓の横にまた出さない
        try await rig.close()
        #expect(rig.dock.state.shown == .closed)
    }

    /// 自動の答えが待っている間に、頼んだ答えが届く。まだ見せていない答えは、頼んだ答えを読み終えた後に見せる。届いてから 60 秒を過ぎたら見せない
    @Test(arguments: [true, false]) func 待っていた答えは頼んだ答えの後で一分以内なら見せる(isFresh: Bool) async throws {
        let rig = try await Rig()
        defer { rig.dock.removeFromScreen() }
        try await rig.answer(try await rig.question("月額はいくらですか"), "1,200 円です。")
        try await rig.answer(try await rig.question("解約はいつまでですか"), "月末までです。")
        try await rig.answer(try await rig.question("電源は", isMine: true), "4 つあります。")
        #expect(rig.reading == "4 つあります。" && rig.answers.hasNext)
        if !isFresh {
            // 頼んだ答えに載せたまま、待っている答えが古くなる
            rig.answers.pointed = rig.answers.reading
            try await rig.pass(61)
            rig.answers.pointed = nil
            try await rig.settle()
        } else {
            try await rig.pass(9)
            #expect(rig.reading == "月末までです。", "まだ見せていない答えは、譲ったことにしない")
        }
        // 一度見せた「1,200 円です。」へは、どちらでも戻らない
        for _ in 0..<3 {
            try await rig.pass(9)
            #expect(rig.reading == nil && !rig.answers.hasNext, "\(rig.reading ?? "")")
        }
        #expect(rig.looks.count == 3, "会話の中には残る")
    }

    /// 一度見せた答えは、読み終わっていなくても、後から届いた答えに譲ったら戻らない
    @Test func 一度見せた答えへは戻らない() async throws {
        let rig = try await Rig()
        defer { rig.dock.removeFromScreen() }
        try await rig.answer(try await rig.question("月額はいくらですか"), "1,200 円です。")
        try await rig.pass(1)
        #expect(rig.reading == "1,200 円です。")
        try await rig.answer(try await rig.question("電源は", isMine: true), "4 つあります。")
        #expect(rig.reading == "4 つあります。" && !rig.answers.hasNext)
        for _ in 0..<3 {
            try await rig.pass(9)
            #expect(rig.reading == nil && !rig.answers.hasNext, "\(rig.reading ?? "")")
        }
    }

    @Test func 答えに載せている間は次の答えで止め直さない() async throws {
        let rig = try await Rig()
        defer { rig.dock.removeFromScreen() }
        try await rig.answer(try await rig.question("月額はいくらですか"), "1,200 円です。")
        rig.answers.pointed = rig.answers.reading
        #expect(rig.answers.isHeld)
        try await rig.answer(try await rig.question("解約はいつまでですか"), "月末までです。")
        try await rig.pass(60)
        #expect(rig.alone == "1,200 円です。" && rig.answers.reading == nil, "止めておくのは、載せている答えのほう")
        rig.answers.pointed = nil
        try await rig.settle()
        #expect(rig.reading == "月末までです。")
    }

    /// 読み返していて答えが隠れている間は、読む時間を数えない
    @Test func 読み返している間に来た答えは戻ってから読む時間を取る() async throws {
        let rig = try await Rig()
        defer { rig.dock.removeFromScreen() }
        rig.answers.actions.cover(true)
        try await rig.answer(try await rig.question("月額はいくらですか"), "1,200 円です。")
        rig.answers.actions.cover(true)
        try await rig.pass(60)
        #expect(rig.glance.remaining == 8)
        rig.answers.actions.cover(false)
        #expect(rig.glance.remaining == 8 && rig.reading == "1,200 円です。")
        try await rig.pass(9)
        #expect(rig.reading == nil)
    }

    /// 古い答えへは飛ばない。会話の中には残っている
    @Test(arguments: [(55.0, true), (300, false)]) func 一度も見えていない答えは一分以内に開いたときだけ止めて見せる(after: Double, stops: Bool) async throws {
        let rig = try await Rig(isOpen: false)
        defer { rig.dock.removeFromScreen() }
        rig.stage.settings.settings.meetingCueGlance = false
        try await rig.answer(try await rig.question("月額はいくらですか"), "1,200 円です。")
        #expect(rig.dock.state.shown == .closed)
        try await rig.pass(after)
        rig.dock.setPinned(true)
        #expect(rig.reading == (stops ? "1,200 円です。" : nil), "次の描画までに決める")
        #expect(rig.looks.count == 1)
    }

    @Test func 相手の質問が資料にないことは1行だけ出し会話を止めない() async throws {
        let rig = try await Rig()
        defer { rig.dock.removeFromScreen() }
        try await rig.answer(try await rig.question("会場の Wi-Fi のパスワードは何ですか"), "資料にありません")
        #expect(rig.looks == [.missing] && rig.answers.reading == nil && rig.answers.newest == nil)
        // 次の答えを待たせない
        try await rig.answer(try await rig.question("月額はいくらですか"), "1,200 円です。")
        #expect(rig.reading == "1,200 円です。")
        try await rig.pass(9)
        // 自分で聞いたなら、見える所で止める
        try await rig.answer(try await rig.question("パスワードは", isMine: true), "資料にありません")
        #expect(rig.looks.last == .missing && rig.answers.reading == rig.answers.chat.last?.id && rig.newest == "1,200 円です。")
    }

    @Test func 答えだけの窓から開くと同じ答えで止まる() async throws {
        let rig = try await Rig(isOpen: false)
        defer { rig.dock.removeFromScreen() }
        try await rig.answer(try await rig.question("月額はいくらですか"), "1,200 円です。")
        #expect(rig.dock.state.shown == .peek && rig.alone == "1,200 円です。" && rig.answers.reading == nil)
        rig.dock.setPinned(true)
        #expect(rig.reading == "1,200 円です。")
        rig.dock.close()
        #expect(await EdgeBench.wait { rig.dock.state.shown == .closed })
        try await rig.settle()
        // 相手の質問への「資料にありません」から開いても、止めない
        try await rig.answer(try await rig.question("会場の Wi-Fi のパスワードは何ですか"), "資料にありません")
        #expect(rig.dock.state.shown == .peek)
        rig.dock.setPinned(true)
        try await rig.settle()
        #expect(rig.dock.state.shown == .open && rig.answers.reading == nil && rig.looks.last == .missing)
    }

    @Test func オフにしたら会話だけになる() async throws {
        let rig = try await Rig()
        defer { rig.dock.removeFromScreen() }
        try await rig.answer(try await rig.question("月額はいくらですか"), "1,200 円です。")
        rig.stage.cues.setOn(false)
        #expect(await EdgeBench.wait { rig.answers.chat.isEmpty && rig.answers.answer == nil && rig.answers.reading == nil && rig.answers.newest == nil && rig.answers.asking == nil })
    }

    @Test func 次の会議に前の答えを残さない() async throws {
        let rig = try await Rig()
        defer { rig.dock.removeFromScreen() }
        try await rig.answer(try await rig.question("月額はいくらですか"), "1,200 円です。")
        rig.stage.cues.end()
        try await rig.settle()
        #expect(rig.answers.chat.count == 1, "窓が消えていく間は、そのまま見せる")
        await rig.stage.begin()
        #expect(await EdgeBench.wait { rig.answers.chat.isEmpty && rig.answers.answer == nil && rig.answers.cards.isEmpty })
    }
}
