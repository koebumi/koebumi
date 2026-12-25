import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Koebumi

/// 会話で出た質問への答え：1 回目のレビューの指摘（根拠の行は MeetingCueSecondReviewTests）。どれも、直す前のコードで落ちることを確かめた
@MainActor @Suite struct MeetingCueReviewTests {
    private typealias Stage = MeetingCuesTests.Stage
    private func wait(_ seconds: Double = 10, until condition: @MainActor () -> Bool) async { await MeetingCuesTests.wait(seconds, until: condition) }
    private func settle(_ milliseconds: Int = 80) async { try? await Task.sleep(for: .milliseconds(milliseconds)) }

    // MARK: 1. 声が聞こえてから送る

    @Test func 声が聞こえるまで資料を送らず聞こえたら1回だけ先に送る() async throws {
        let stage = try await Stage()
        await stage.begin()
        await settle()
        #expect(stage.answers.warms.value == 0, "録音を始めただけでは、何も送らない")
        stage.say("よろしく", .me, at: 0, ends: false)
        stage.say("お願いします", .me, at: 1)
        await wait { stage.answers.warms.value > 0 }
        await settle()
        #expect(stage.answers.warms.value == 1)
    }

    @Test func 対面では頼むまで何も送らない() async throws {
        let stage = try await Stage()
        await stage.begin(.inPerson)
        for i in 0..<5 { stage.say("話 \(i)", .room, at: Double(i) * 5) }
        await settle()
        #expect(stage.answers.warms.value == 0 && stage.answers.requests.isEmpty)
    }

    // MARK: 3. 外した資料

    @Test func 資料を外したら動いている呼び出しを止め新しい資料で送り直す() async throws {
        let stage = try await Stage(answers: FakeCueAnswers(ignoresCancel: true))
        try "返金はしません。".write(to: stage.folder.appendingPathComponent("b.md"), atomically: true, encoding: .utf8)
        await stage.begin()
        await stage.materials.add([stage.folder.appendingPathComponent("b.md")]).value
        await wait { stage.made.value.count == 2 && stage.cues.preparation == .ready }
        stage.cues.ask("返金は")
        try await stage.sent(1)
        stage.answers.progress(0, CueOutcome(isQuestion: true, text: "出典: 2\n返金はしません。\n- 途", firstLine: 1))
        await wait { stage.cues.shown.first?.answer != nil }
        // 足しただけなら、動いているものは止めない
        try "解約".write(to: stage.folder.appendingPathComponent("c.md"), atomically: true, encoding: .utf8)
        await stage.materials.add([stage.folder.appendingPathComponent("c.md")]).value
        await wait { stage.made.value.count == 3 && stage.cues.preparation == .ready }
        #expect(stage.answers.cancelled == [false])
        stage.materials.remove(stage.materials.items[1].id)
        #expect(stage.answers.cancelled == [true], "外したその場で止める")
        await wait { stage.answers.requests.count == 2 }
        #expect(stage.answers.requests.count == 2 && stage.made.value.count == 4 && stage.answers.requests.last?.utterance == "返金は")
        // 止めた呼び出しの、遅れて届いた返事は使わない
        stage.answers.answer(0, .answered("外した資料の答え"))
        await settle()
        #expect(stage.cues.shown.count == 1 && stage.cues.shown.first?.answer == nil && stage.cues.shown.first?.state == .running)
    }

    @Test func 送り直しの待ちの間に外した資料を送らない() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("withdraw-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let materials = CueMaterialStore(file: nil)
        for (name, text) in [("a.md", "月額は 1,200 円。"), ("b.md", "外す資料の中身。")] {
            try text.write(to: folder.appendingPathComponent(name), atomically: true, encoding: .utf8)
            await materials.add([folder.appendingPathComponent(name)]).value
        }
        let server = FakeCueOpenAI.server { _, _ in .failure(500, #"{"error":{"message":"x"}}"#) }
        var app = AppSettings()
        app.meetingCueOn = true
        let cues = MeetingCues(.init(settings: SettingsStore(preview: app), materials: materials, key: { _ in "sk-fake" },
                                     makeEngine: { materials, instructions, _, _ in CueEngine(materials: materials, instructions: instructions, client: server.client) }, announce: { _ in }))
        cues.begin(meeting: UUID(), kind: .inPerson)
        await wait { cues.preparation == .ready }
        cues.ask("料金は")
        await wait { server.count >= 1 }
        materials.remove(materials.items[1].id)
        let before = server.count
        await wait { cues.shown.first?.state == .finished }
        #expect(server.count > before && server.bodies.dropFirst(before).allSatisfy { !$0.contains("外す資料の中身") && $0.contains("1,200") })
    }

    // MARK: 4. 資料がないとき

    @Test func 使える資料がなく一般的な知識もオフなら何も送らない() async throws {
        for isBroken in [false, true] {
            let stage = try await Stage(hasMaterials: false)
            if isBroken { await stage.materials.add([stage.folder.appendingPathComponent("消えた.md")]).value }
            await stage.begin()
            stage.say("料金は", at: 0)
            stage.cues.answerNow()
            stage.cues.ask("料金は")
            await settle()
            #expect(stage.answers.requests.isEmpty && !stage.cues.canAsk && !stage.cues.isAutomatic)
            stage.settings.settings.meetingCueGeneral = true
            await wait { stage.cues.canAsk && stage.cues.preparation == .ready }
            stage.say("それで料金は", at: 10)
            try await stage.sent(1)
            #expect(stage.answers.requests.map(\.utterance) == ["それで料金は"] && stage.answers.requests.first?.context.map(\.text) == ["料金は"])
        }
        #expect(!CueMaterialsList.emptyNote(isGeneral: false).contains("話したことにしか"))
    }

    // MARK: 5. 終わりと文の順

    @Test func 終わりが文より先に届いても同じ発言になる() async throws {
        let stage = try await Stage()
        await stage.begin()
        // 書き起こしの終わりは、声の終わりより早いことがある
        stage.say("", at: 1, for: 2, ends: true)
        stage.say("料金は", at: 0, ends: false)
        stage.say("いくらですか", at: 1.2, for: 1.3, ends: false)
        await wait(3) { stage.answers.reached(1) }
        #expect(stage.answers.requests.map(\.utterance) == ["料金はいくらですか"])
        stage.say("では次の話です", at: 300)
        await wait(3) { stage.answers.reached(2) }
        #expect(stage.answers.requests.last?.utterance == "では次の話です")
    }

    @Test func 終わりの時刻まで文が届かなくても待ち続けない() async throws {
        let stage = try await Stage()
        await stage.begin()
        stage.say("料金は", at: 0, ends: false)
        stage.say("", at: 1, for: 3, ends: true)
        await wait(4) { stage.answers.reached(1) }
        #expect(stage.answers.requests.map(\.utterance) == ["料金は"])
    }

    @Test func 二秒以上空いた文はつながない() async throws {
        let stage = try await Stage()
        await stage.begin()
        stage.say("料金はいくらですか", at: 0, ends: false)
        stage.say("では次の話です", at: 300, ends: false)
        await wait(3) { stage.answers.reached(1) }
        #expect(stage.answers.requests.map(\.utterance) == ["料金はいくらですか"])
        stage.say("", at: 300, ends: true)
        try await stage.sent(2)
        #expect(stage.answers.requests.last?.utterance == "では次の話です")
    }

    // MARK: 6. 上限

    @Test func 待っている手動の質問も上限を超えて送らない() async throws {
        let stage = try await Stage(totalLimit: 4)
        await stage.begin(.inPerson)
        for i in 0..<20 { stage.cues.ask("質問 \(i)") }
        #expect(stage.cues.shown.count <= 6, "待たせるのは 3 件まで")
        for i in 0..<20 {
            await wait(0.3) { stage.answers.calls.value.count > i && stage.answers.calls.value[i].reply != nil }
            if stage.answers.calls.value.count > i { stage.answers.answer(i, .answered()) }
        }
        #expect(stage.answers.requests.count == 4 && !stage.cues.canAsk)
        #expect(stage.cues.shown.allSatisfy { $0.state == .finished }, "送れなかった質問も、理由を付けて残す")
    }

    @Test func オンとオフを繰り返しても上限を超えて温めない() async throws {
        let stage = try await Stage(totalLimit: 2)
        await stage.begin()
        for i in 0..<8 {
            stage.say("話 \(i)", .me, at: Double(i) * 5)
            await settle(30)
            stage.cues.setOn(false)
            stage.cues.setOn(true)
            await wait { stage.cues.preparation == .ready }
            await settle(30)
        }
        #expect(stage.answers.warms.value + stage.answers.requests.count <= 2)
    }

    // MARK: 8. 小さな窓

    @Test func 答えが伸びたら見せる秒数も延ばす() async throws {
        let now = Locked(ContinuousClock.now)
        let glance = CueGlance(try await Stage().cues, now: { now.value })
        func cue(_ id: Int, _ text: String) -> MeetingCue {
            MeetingCue(id: id, utterances: [id], question: "質問", request: CueRequest(context: [], utterance: "質問"), state: .finished, outcome: .answered(text))
        }
        let long = cue(0, "短い答え。\n- " + String(repeating: "長い補足。", count: 40))
        glance.receive([cue(0, "短い答え。")])
        glance.receive([long])
        now.value += .seconds(9)
        glance.receive([long, cue(1, "次")])
        #expect(glance.shown?.id == 0 && glance.hasNext)
        now.value += .seconds(11.5)
        glance.refresh()
        #expect(glance.shown?.id == 1, "上限は 20 秒")
    }

    // MARK: 9. 列

    /// 窓に出さずに置いた列の中の、文字のある場所を調べる
    @Test func 上の端で読んでいる答えも決めた秒数は動かさない() async throws {
        let stage = try await Stage()
        await stage.begin()
        func answer(_ index: Int) async throws {
            stage.say("質問 \(index)", at: Double(index) * 10)
            try await stage.sent(index + 1)
            stage.answers.answer(index, .answered("答え \(index)。"))
            await wait { stage.cues.shown.count == index + 1 && stage.cues.shown[0].isComplete }
        }
        try await answer(0)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 320), styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: CueList(cues: stage.cues) { EmptyView() }.frame(width: 300, height: 320))
        func layout(_ milliseconds: Int) async {
            for _ in 0..<(milliseconds / 20) {
                try? await Task.sleep(for: .milliseconds(20))
                window.contentView?.layoutSubtreeIfNeeded()
            }
        }
        func all(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(all) }
        await layout(400)
        let scroll = try #require(all(window.contentView!).compactMap { $0 as? NSScrollView }.first)
        let height = scroll.documentView?.frame.height ?? 0
        try await answer(1)
        await layout(400)
        #expect(abs((scroll.documentView?.frame.height ?? 0) - height) < 1 && scroll.contentView.bounds.minY < 2, "上に札を足していない")
    }

    // MARK: 10・11. 送り直しと、止まっている間

    @Test func 自動の上限の後に送り直しても札を消さない() async throws {
        let stage = try await Stage(automaticLimit: 1, totalLimit: 2)
        await stage.begin()
        stage.say("料金は", at: 0)
        try await stage.sent(1)
        stage.answers.answer(0, .failed("切れました", isQuestion: true))
        await wait { stage.cues.shown.first?.state == .finished }
        let id = try #require(stage.cues.shown.first).id
        stage.cues.retry(id)
        #expect(stage.cues.shown.count == 1)
        await wait(2) { stage.answers.reached(2) }
        #expect(stage.answers.requests.count == 2, "自分で頼んだ分として送る")
        if stage.answers.requests.count == 2 { stage.answers.answer(1, .failed("また切れました", isQuestion: true)) }
        await wait { stage.cues.shown.first?.state == .finished }
        stage.cues.retry(id)
        await settle()
        #expect(stage.cues.shown.first?.outcome.error == "また切れました" && stage.answers.requests.count == 2, "上限の後は、札を残したまま送らない")
    }

    @Test func 止まっていた間の発言は後から送らず会話としては残す() async throws {
        let stage = try await Stage()
        stage.key = nil
        await stage.begin()
        for i in 0..<3 { stage.say("古い話 \(i)", at: Double(i) * 10) }
        stage.key = "sk-later"
        stage.cues.resume()
        await wait { stage.cues.preparation == .ready }
        await settle()
        #expect(stage.answers.requests.isEmpty)
        stage.say("新しい質問", at: 100)
        try await stage.sent(1)
        #expect(stage.answers.requests.map(\.utterance) == ["新しい質問"] && stage.answers.requests.first?.context.count == 3)
    }

    // MARK: 1. 温め直し

    @Test func 温め直すのは前に使ってから声を聞いたときだけ() async throws {
        let stage = try await Stage(rewarmsAfter: 0.2)
        await stage.begin()
        await settle(300)
        #expect(stage.answers.warms.value == 0, "録音を始めただけでは送らない")
        stage.say("こんにちは", .me, at: 0)
        await wait { stage.answers.warms.value == 1 }
        await settle(500)
        #expect(stage.answers.warms.value == 1, "誰も話していない間は送り続けない")
        stage.say("続きです", .me, at: 10)
        await wait { stage.answers.warms.value == 2 }
        #expect(stage.answers.warms.value == 2)
    }

    @Test func 最初の文が質問なら別に温めない() async throws {
        let stage = try await Stage()
        await stage.begin()
        stage.say("料金はいくらですか", at: 0)
        try await stage.sent(1)
        await settle()
        #expect(stage.answers.warms.value == 0 && stage.answers.requests.count == 1)
    }

    // MARK: 6. 頼めない理由

    @Test func 頼めない理由を見せ空いたらまた頼める() async throws {
        let stage = try await Stage(totalLimit: 7)
        await stage.begin(.inPerson)
        for i in 0..<6 {
            #expect(stage.cues.canAsk && stage.cues.askingProblem == nil)
            stage.cues.ask("質問 \(i)")
        }
        #expect(!stage.cues.canAsk && stage.cues.askingProblem?.contains("3 件") == true)
        try await stage.sent(1)
        stage.answers.answer(0, .answered())
        await wait { stage.cues.canAsk }
        #expect(stage.cues.canAsk && stage.cues.askingProblem == nil)
        stage.cues.ask("質問 6")
        for i in 1..<7 {
            try await stage.sent(i + 1)
            stage.answers.answer(i, .answered())
        }
        await wait { stage.cues.shown.allSatisfy(\.isComplete) }
        #expect(!stage.cues.canAsk && stage.cues.askingProblem?.contains("7 回") == true)
    }

    // MARK: 9. 列に足す時

    @Test func 秒数が過ぎたら新しい答えを足し伸びた答えはその分待つ() async throws {
        let stage = try await Stage()
        await stage.begin()
        func ask(_ index: Int) async throws {
            stage.say("質問 \(index)", at: Double(index) * 10)
            try await stage.sent(index + 1)
        }
        try await ask(0)
        stage.answers.progress(0, CueOutcome(isQuestion: true, text: "答え。\n", firstLine: 1))
        await wait { stage.cues.shown.first?.answer != nil }
        // 伸びる前は 0.4 秒、伸びた後は 2 秒
        let list = CueList(cues: stage.cues, holding: { ($0?.text.count ?? 0) > 10 ? 2 : 0.4 }) { EmptyView() }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 320), styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: list.frame(width: 300, height: 320))
        func all(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(all) }
        func layout(until seconds: Double, _ isDone: () -> Bool = { false }) async {
            let start = ContinuousClock.now
            while start.elapsed < seconds, !isDone() {
                try? await Task.sleep(for: .milliseconds(20))
                window.contentView?.layoutSubtreeIfNeeded()
            }
        }
        await layout(until: 0.2)
        let since = ContinuousClock.now
        let scroll = try #require(all(window.contentView!).compactMap { $0 as? NSScrollView }.first)
        func height() -> CGFloat { scroll.documentView?.frame.height ?? 0 }
        stage.answers.answer(0, .answered("答え。\n- 後から届いた、長い補足の文です。"))
        await wait { stage.cues.shown.first?.isComplete == true }
        await layout(until: 0.4)
        let old = height()
        try await ask(1)
        stage.answers.answer(1, .answered("次の答え。"))
        await wait { stage.cues.shown.count == 2 }
        await layout(until: 0.3)
        // 混んでいて 2 秒を過ぎていたら、この確認は意味を持たない
        if since.elapsed < 1.6 { #expect(abs(height() - old) < 1, "伸びた分だけ待つ") }
        await layout(until: 10) { height() > old + 30 }
        #expect(height() > old + 30 && scroll.contentView.bounds.minY < 2, "読み終わる秒数が過ぎたら、上に足して見せる")
    }

    // MARK: 12. 画面を止めない

    @Test func 資料の読み取りと番号付けはメインスレッドで行わない() async throws {
        let stage = try await Stage()
        await stage.begin()
        #expect(stage.made.value.count == 1 && !Stage.blocksMain.value)
    }
}
