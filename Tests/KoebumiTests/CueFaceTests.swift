import Combine
import SwiftUI
import Testing
@testable import Koebumi

/// 会議の窓に、会話と答えのどちらを出すか
@Suite struct CueFaceTests {
    @Test func 答えの面に替わるのは答えが届くか自分で頼んだときだけ() {
        var face = CueFace()
        face.settle(hasAnswer: false, isAsking: false)
        #expect(face.face == .talk)
        face.arrive()
        #expect(face.face == .answer)
        face.ask()
        #expect(face.face == .answer, "読んでいる答えは、頼んだ答えが届くまで替えない")
        face.talk()
        #expect(face.face == .talk)
        face.look()
        #expect(face.face == .answer)
        face.settle(hasAnswer: false, isAsking: true)
        #expect(face.face == .talk)
        face.ask()
        face.settle(hasAnswer: false, isAsking: true)
        #expect(face.face == .thinking)
        face.settle(hasAnswer: true, isAsking: false)
        #expect(face.face == .talk, "頼んだ質問が取り消されたら、会話に戻す")
    }

    @Test func 読み返している間に来た答えには替えない() {
        var face = CueFace()
        face.isReadingBack = true
        face.arrive()
        #expect(face.face == .talk)
        face.isReadingBack = false
        #expect(face.face == .talk, "「最新へ」を押しても、勝手に替えない")
        face.isReadingBack = true
        face.ask()
        #expect(face.face == .thinking, "自分で頼んだときは、読み返していても替える")
        face.arrive()
        #expect(face.face == .answer)
    }

    @Test func 見出しに出すものは1つだけ() {
        func status(_ face: CueFace.Face, answer: Bool = true, next: Bool = true, thinking: Bool = true, missing: Bool = true) -> CueFace.Status? {
            CueFace.status(face, hasAnswer: answer, hasNext: next, isThinking: thinking, isMissing: missing, isPreparing: true)
        }
        #expect(status(.answer) == .next)
        #expect(status(.answer, next: false) == .thinking)
        #expect(status(.answer, next: false, thinking: false) == .preparing, "読んでいる答えの上に「資料にありません」と出さない")
        #expect(status(.talk) == .thinking)
        #expect(status(.talk, thinking: false) == .answer)
        #expect(status(.talk, answer: false, thinking: false) == .missing)
        #expect(status(.talk, answer: false, thinking: false, missing: false) == .preparing)
        #expect(status(.thinking, answer: false, next: false) == .preparing, "考えていることは、答えの面に出ている")
        #expect(CueFace.status(.talk, hasAnswer: false, hasNext: false, isThinking: false, isMissing: false, isPreparing: false) == nil)
    }
}

/// 面の切り替えを、質問に答える部品と端の窓をつないで確かめる
@MainActor
@Suite(.serialized) struct MeetingWindowFaceTests {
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

        var headline: String? { answers.face == .answer ? glance.shown?.answer?.headline : nil }
    }

    @Test func 相手の質問は1行目が届くまで会話のまま() async throws {
        let rig = try await Rig()
        defer { rig.dock.removeFromScreen() }
        let first = try await rig.question("月額はいくらですか")
        rig.stage.answers.progress(first, CueOutcome(isQuestion: true))
        #expect(await EdgeBench.wait { rig.answers.status == .thinking })
        #expect(rig.answers.face == .talk && rig.answers.questions == ["月額はいくらですか"])
        rig.stage.answers.progress(first, MeetingCueLinkTests.partial("1,200 円です。\n"))
        #expect(await EdgeBench.wait { rig.headline == "1,200 円です。" })
        try await rig.settle()
        #expect(rig.answers.status == nil && rig.answers.questions.isEmpty, "緑の地は、考えている間だけ")
    }

    @Test func 自分で頼んだら考えている間から答えの面() async throws {
        let rig = try await Rig()
        defer { rig.dock.removeFromScreen() }
        rig.answers.actions.readBack(true)
        let first = try await rig.question("月額は", isMine: true)
        #expect(rig.answers.face == .thinking && rig.answers.waiting?.question == "月額は" && rig.answers.status == nil)
        try await rig.answer(first, "1,200 円です。")
        #expect(rig.headline == "1,200 円です。" && rig.answers.waiting == nil)
        // 答えが出ている間に頼む
        let second = try await rig.question("解約は", isMine: true)
        #expect(rig.headline == "1,200 円です。" && rig.answers.status == .thinking)
        try await rig.answer(second, "月末までです。")
        #expect(rig.headline == "月末までです。" && rig.answers.status == .next, "譲った答えは、読み終わっていなければ、また見られる")
    }

    @Test func 直前の話に答えるでも考えている間から替わる() async throws {
        let rig = try await Rig(.inPerson)
        defer { rig.dock.removeFromScreen() }
        rig.stage.say("月額はいくらですか", at: 0)
        try await rig.settle()
        #expect(rig.answers.face == .talk && rig.answers.status == nil && !rig.answers.isSending)
        rig.stage.cues.answerNow()
        #expect(await EdgeBench.wait { rig.answers.face == .thinking })
    }

    @Test func 頼んだ質問が失敗したら会話に戻し理由を出す() async throws {
        let rig = try await Rig()
        defer { rig.dock.removeFromScreen() }
        let first = try await rig.question("月額は", isMine: true)
        rig.stage.answers.answer(first, .failed("通信が切れました", isQuestion: true))
        #expect(await EdgeBench.wait { rig.answers.face == .talk && rig.answers.notice != nil })
    }

    @Test func 最新の1行で会話に戻り答えを見るで戻れる() async throws {
        let rig = try await Rig()
        defer { rig.dock.removeFromScreen() }
        try await rig.answer(try await rig.question("月額はいくらですか"), "1,200 円です。")
        rig.answers.actions.talk()
        #expect(rig.answers.face == .talk && rig.answers.status == .answer, "次の描画までに替える")
        try await rig.pass(30)
        #expect(rig.answers.face == .talk && rig.answers.status == .answer)
        rig.answers.actions.look()
        #expect(rig.headline == "1,200 円です。" && rig.answers.status == nil)
        // 隠した答えは、閉じた窓の横にまた出さない
        rig.answers.actions.talk()
        try await rig.close()
        #expect(rig.dock.state.shown == .closed)
        // 新しい答えが来たら替わる
        rig.dock.setPinned(true)
        try await rig.settle()
        try await rig.answer(try await rig.question("解約はいつまでですか"), "月末までです。")
        #expect(rig.headline == "月末までです。")
    }

    @Test(arguments: [false, true]) func 固定中は答えを見るで隠した答えに戻る(returnsAfterMinute: Bool) async throws {
        let rig = try await Rig()
        defer { rig.dock.removeFromScreen() }
        try await rig.answer(try await rig.question("月額はいくらですか"), "1,200 円です。")
        try await rig.answer(try await rig.question("解約はいつまでですか"), "月末までです。")
        #expect(!rig.glance.isHovering && rig.answers.status == .next)
        rig.answers.actions.talk()
        #expect(rig.answers.face == .talk && rig.answers.status == .answer)
        if returnsAfterMinute {
            try await rig.pass(61)
            let tab = rig.dock.tabFrame
            rig.bench.point(rig.dock, at: CGPoint(x: tab.midX, y: tab.midY))
            try await rig.settle()
            #expect(rig.glance.isHovering && rig.dock.state.shown == .open)
        }
        rig.answers.actions.look()
        #expect(rig.headline == "1,200 円です。" && rig.answers.status == .next)
        try await rig.pass(4)
        #expect(rig.headline == "1,200 円です。")
        rig.answers.actions.next()
        #expect(rig.headline == "月末までです。")
    }

    @Test func 閉じると待つ答えに替わりなければ会話に戻る() async throws {
        let rig = try await Rig()
        defer { rig.dock.removeFromScreen() }
        try await rig.answer(try await rig.question("月額はいくらですか"), "1,200 円です。")
        try await rig.answer(try await rig.question("解約はいつまでですか"), "月末までです。")
        #expect(rig.headline == "1,200 円です。" && rig.answers.status == .next && !rig.answers.hasPrevious)
        rig.glance.close()
        try await rig.settle()
        #expect(rig.headline == "月末までです。" && rig.answers.status == nil)
        rig.glance.close()
        try await rig.settle()
        #expect(rig.answers.face == .talk && rig.answers.status == nil && rig.answers.hasPrevious)
        rig.answers.actions.previous()
        #expect(rig.headline == "月末までです。")
        try await rig.settle()
        #expect(!rig.answers.hasPrevious)
        // 次の会議が始まったら、なくなる
        rig.glance.close()
        #expect(await EdgeBench.wait { rig.answers.hasPrevious })
        rig.stage.cues.end()
        await rig.stage.begin()
        #expect(await EdgeBench.wait { !rig.answers.hasPrevious && rig.glance.previous == nil })
    }

    @Test func 見出しの次の答えを見るで替わる() async throws {
        let rig = try await Rig()
        defer { rig.dock.removeFromScreen() }
        try await rig.answer(try await rig.question("月額はいくらですか"), "1,200 円です。")
        try await rig.answer(try await rig.question("解約はいつまでですか"), "月末までです。")
        rig.answers.actions.next()
        #expect(rig.headline == "月末までです。" && rig.answers.status == nil)
    }

    /// 60 秒たったかは、閉じた時ではなく、最後に見えていた時から数える
    @Test(arguments: [(58.0, true), (61, false)]) func 前に見た答えは60秒で会話に戻す(seconds: Double, stays: Bool) async throws {
        let rig = try await Rig()
        defer { rig.dock.removeFromScreen() }
        try await rig.answer(try await rig.question("月額はいくらですか"), "1,200 円です。")
        try await rig.pass(100)
        #expect(rig.headline == "1,200 円です。", "開いている間は、何秒でも残す")
        try await rig.close()
        #expect(rig.dock.state.shown == .closed)
        try await rig.pass(seconds - 0.6)
        rig.bench.point(rig.dock, at: CGPoint(x: rig.dock.tabFrame.midX, y: rig.dock.tabFrame.midY), for: 0.2)
        try await rig.settle()
        #expect(rig.dock.state.shown == .open && (rig.answers.face == .answer) == stays && rig.answers.hasPrevious != stays)
        if !stays {
            rig.answers.actions.previous()
            #expect(rig.headline == "1,200 円です。")
        }
    }

    @Test func 一度も見えていない答えは60秒を過ぎても出す() async throws {
        let rig = try await Rig(isOpen: false)
        defer { rig.dock.removeFromScreen() }
        rig.stage.settings.settings.meetingCueGlance = false
        try await rig.answer(try await rig.question("月額はいくらですか"), "1,200 円です。")
        #expect(rig.dock.state.shown == .closed)
        try await rig.pass(300)
        rig.dock.setPinned(true)
        #expect(rig.headline == "1,200 円です。")
    }

    @Test func 読み返している間に来た答えは見出しで知らせる() async throws {
        let rig = try await Rig()
        defer { rig.dock.removeFromScreen() }
        rig.answers.actions.readBack(true)
        try await rig.answer(try await rig.question("月額はいくらですか"), "1,200 円です。")
        #expect(rig.answers.face == .talk && rig.answers.status == .answer)
        rig.answers.actions.readBack(false)
        try await rig.settle()
        #expect(rig.answers.face == .talk, "「最新へ」を押しても、替えない")
        rig.answers.actions.look()
        #expect(rig.headline == "1,200 円です。")
    }

    @Test func 相手の質問が資料にないことは見出しに5秒だけ出す() async throws {
        let rig = try await Rig()
        defer { rig.dock.removeFromScreen() }
        try await rig.answer(try await rig.question("会場の Wi-Fi のパスワードは何ですか"), "資料にありません")
        #expect(rig.answers.face == .talk && rig.answers.status == .missing && rig.glance.shown == nil)
        // 次の答えを待たせない
        try await rig.answer(try await rig.question("月額はいくらですか"), "1,200 円です。")
        #expect(rig.headline == "1,200 円です。" && rig.answers.status == nil)
        rig.glance.close()
        try await rig.pass(5.1)
        #expect(rig.answers.face == .talk && rig.answers.status == nil)
        // 自分で聞いたなら、答えの面に出す
        try await rig.answer(try await rig.question("パスワードは", isMine: true), "資料にありません")
        #expect(rig.answers.face == .answer && rig.glance.shown?.answer?.kind == .notInMaterials)
    }

    @Test func 答えだけの窓から開くと同じものから始まる() async throws {
        let rig = try await Rig(isOpen: false)
        defer { rig.dock.removeFromScreen() }
        try await rig.answer(try await rig.question("月額はいくらですか"), "1,200 円です。")
        #expect(rig.dock.state.shown == .peek)
        rig.dock.setPinned(true)
        #expect(rig.headline == "1,200 円です。")
        rig.dock.close()
        #expect(await EdgeBench.wait { rig.dock.state.shown == .closed })
        try await rig.settle()
        // 相手の質問への「資料にありません」から開くと、会話から始まる
        try await rig.answer(try await rig.question("会場の Wi-Fi のパスワードは何ですか"), "資料にありません")
        #expect(rig.dock.state.shown == .peek)
        rig.dock.setPinned(true)
        try await rig.settle()
        #expect(rig.dock.state.shown == .open && rig.answers.face == .talk)
    }

    @Test func オフにしたら会話だけになる() async throws {
        let rig = try await Rig()
        defer { rig.dock.removeFromScreen() }
        try await rig.answer(try await rig.question("月額はいくらですか"), "1,200 円です。")
        rig.stage.cues.setOn(false)
        #expect(await EdgeBench.wait { rig.answers.face == .talk && rig.answers.status == nil && !rig.answers.hasPrevious && rig.answers.answer == nil })
    }
}
