import AppKit
import Combine
import Foundation
import SwiftUI
import Testing
@testable import Koebumi

/// テストが決めたときに、決めた結果を返す
final class FakeCueAnswers: CueAnswering, @unchecked Sendable {
    struct Call {
        var request: CueRequest
        var onProgress: @Sendable (CueOutcome) -> Void
        var reply: CheckedContinuation<CueOutcome, Never>?
        var isCancelled = false
    }
    let calls = Locked<[Call]>([])
    let warms = Locked(0)
    var warming: OpenAIFailure?
    /// 取り消しても、すぐには終わらない
    let ignoresCancel: Bool

    init(ignoresCancel: Bool = false) { self.ignoresCancel = ignoresCancel }

    var requests: [CueRequest] { calls.value.map(\.request) }
    var cancelled: [Bool] { calls.value.map(\.isCancelled) }

    /// count 件目まで届き、返事を待っている
    func reached(_ count: Int) -> Bool { calls.withLock { $0.count >= count && ($0[count - 1].reply != nil || $0[count - 1].isCancelled) } }

    func warm() async throws {
        warms.withLock { $0 += 1 }
        if let warming { throw warming }
    }

    func run(_ request: CueRequest, onProgress: @escaping @Sendable (CueOutcome) -> Void) async -> CueOutcome {
        let index = calls.withLock { calls -> Int in
            calls.append(Call(request: request, onProgress: onProgress))
            return calls.count - 1
        }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { reply in calls.withLock { $0[index].reply = reply } }
        } onCancel: {
            calls.withLock { $0[index].isCancelled = true }
            if !ignoresCancel { answer(index, CueOutcome(isCancelled: true)) }
        }
    }

    /// 届いていない件に答えたら、そのテストだけを落とす。添字の間違いで落ちると、同じ組の残りのテストが流れない
    func answer(_ index: Int, _ outcome: CueOutcome) {
        calls.withLock { calls -> CheckedContinuation<CueOutcome, Never>? in
            guard calls.indices.contains(index) else {
                Issue.record("\(index + 1) 件目が届いていない")
                return nil
            }
            defer { calls[index].reply = nil }
            return calls[index].reply
        }?.resume(returning: outcome)
    }

    func progress(_ index: Int, _ outcome: CueOutcome) {
        let calls = calls.value
        if calls.indices.contains(index) { calls[index].onProgress(outcome) } else { Issue.record("\(index + 1) 件目が届いていない") }
    }
}

extension CueOutcome {
    static func answered(_ text: String = "月額は 1,200 円です。") -> CueOutcome {
        CueOutcome(isQuestion: true, text: text + "\n出典: 1", citations: [CueCitation(document: "a.md", quote: "月額 1,200 円", number: 1)], firstLine: 0.5, completed: 1)
    }
    static let none = CueOutcome(isQuestion: false, text: "[NONE]", completed: 1)
    static func failed(_ error: String, isQuestion: Bool? = nil, needsUser: Bool = false) -> CueOutcome {
        CueOutcome(isQuestion: isQuestion, completed: 1, error: error, needsUser: needsUser)
    }
}

/// 会話で出た質問への答え：質問と答えの管理
@MainActor @Suite struct MeetingCuesTests {
    /// 答えを作る所を差し替えた管理役
    @MainActor final class Stage {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("cues-\(UUID().uuidString)")
        let answers: FakeCueAnswers
        let settings: SettingsStore
        /// 別のプロセスは、資料のテストで確かめる。ここでは、速く終わるよう同じプロセスで読む
        let materials = CueMaterialStore(file: nil, reader: Stage.read)
        let announced = Locked<[String]>([])
        let made = Locked<[(tokens: Int, isGeneral: Bool, key: String)]>([])
        /// 今の答える部品として、金額（ドル）を使ったことにする
        let spend = Locked<@Sendable (Double) -> Void>({ _ in })
        var key: String? = "sk-fake"
        private(set) var cues: MeetingCues!
        /// 資料を読む所と、資料に番号を付ける所が、メインスレッドで動いた
        nonisolated static let blocksMain = Locked(false)

        nonisolated static let read: CueMaterialStore.Reader = { url in
            if pthread_main_np() != 0 { blocksMain.value = true }
            do { return .success(try MaterialReader.blocks(url)) } catch { return .failure(error as? MaterialReader.Problem ?? .broken) }
        }

        init(isOn: Bool = true, answers: FakeCueAnswers = FakeCueAnswers(), cancelsWithin: Double = 60, automaticLimit: Int = 1000, totalLimit: Int = 1100, hasMaterials: Bool = true, isGeneral: Bool = false, rewarmsAfter: Double = 1000, catchesUpWithin: Double = 1.5) async throws {
            self.answers = answers
            var app = AppSettings()
            (app.meetingCueOn, app.meetingCueGeneral) = (isOn, isGeneral)
            settings = SettingsStore(preview: app)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            if hasMaterials {
                try "月額は 1,200 円。".write(to: folder.appendingPathComponent("a.md"), atomically: true, encoding: .utf8)
                await materials.add([folder.appendingPathComponent("a.md")]).value
            }
            cues = MeetingCues(.init(settings: settings, materials: materials, key: { [weak self] _ in self?.key }, makeEngine: { [made, spend] in
                if pthread_main_np() != 0 { Stage.blocksMain.value = true }
                made.withLock { [m = $0, i = $1, k = $2] in $0.append((TokenEstimate.tokens(m.numberedText), i.isGeneral, k)) }
                spend.value = $3
                return answers
            }, announce: { [announced] text in announced.withLock { $0.append(text) } }, automaticLimit: automaticLimit, totalLimit: totalLimit, cancelsWithin: cancelsWithin, rewarmsAfter: rewarmsAfter, catchesUpWithin: catchesUpWithin))
        }

        deinit { try? FileManager.default.removeItem(at: folder) }

        func begin(_ kind: Meeting.Kind = .online) async {
            cues.begin(meeting: UUID(), kind: kind)
            await MeetingCuesTests.wait { self.cues.preparation != .reading }
        }

        /// 声の間が gap 秒の、続きの発言
        func say(_ text: String, _ speaker: Utterance.Speaker = .others, at start: Double, for length: Double = 1) {
            cues.hear(CueHeard(speaker: speaker, text: text, start: start, end: start + length))
        }

        func sent(_ count: Int) async throws {
            await MeetingCuesTests.wait { self.answers.reached(count) }
            try #require(answers.reached(count), "\(count) 件目が届かない")
        }
    }

    /// 全部のテストを同時に流すと、メインスレッドの順番が 10 秒以上来ないことがある
    nonisolated static func wait(_ seconds: Double = 60, until condition: @MainActor () -> Bool) async {
        let start = ContinuousClock.now
        while await !condition(), start.elapsed < seconds { try? await Task.sleep(for: .milliseconds(5)) }
    }
    private func settle() async { try? await Task.sleep(for: .milliseconds(60)) }

    // MARK: 送る時

    @Test func 相手の話が終わるたびに送り自分の話では送らない() async throws {
        let stage = try await Stage()
        await stage.begin()
        stage.say("資料は届きました", .me, at: 0)
        await settle()
        #expect(stage.answers.requests.isEmpty)
        stage.say("料金はいくらですか", at: 2)
        try await stage.sent(1)
        #expect(stage.answers.requests == [CueRequest(context: [CueTurn(speaker: "自分", text: "資料は届きました")], utterance: "料金はいくらですか")])
        #expect(stage.cues.shown.isEmpty && stage.cues.isChecking, "質問と分かるまでは、札を出さない")
        stage.answers.answer(0, .answered())
        await Self.wait { !stage.cues.shown.isEmpty }
        #expect(stage.cues.shown.first?.answer?.headline == "月額は 1,200 円です。" && stage.cues.shown.first?.time == 2 && !stage.cues.isChecking)
        #expect(stage.announced.value == ["質問への答え。月額は 1,200 円です。"])
    }

    @Test func 直近の会話は12発言まで送る() async throws {
        let stage = try await Stage()
        await stage.begin()
        for i in 0..<20 { stage.say("話 \(i)", .me, at: Double(i) * 5) }
        stage.say("質問", at: 200)
        try await stage.sent(1)
        #expect(stage.answers.requests[0].context.map(\.text) == (8..<20).map { "話 \($0)" })
    }

    @Test func 相づちでは札を出さず読み上げない() async throws {
        let stage = try await Stage()
        await stage.begin()
        stage.say("なるほど", at: 0)
        try await stage.sent(1)
        stage.answers.answer(0, .none)
        await Self.wait { !stage.cues.isChecking }
        #expect(stage.cues.cues.isEmpty && stage.cues.failure == nil && stage.announced.value.isEmpty)
    }

    // MARK: つなぎ直しと取り消し

    @Test func 判定の前に続きが来たらつないで送り直す() async throws {
        let stage = try await Stage()
        await stage.begin()
        stage.say("料金なんですけど", at: 0)
        try await stage.sent(1)
        stage.say("年払いだといくらですか", at: 1.8)
        try await stage.sent(2)
        #expect(stage.answers.requests.map(\.utterance) == ["料金なんですけど", "料金なんですけど 年払いだといくらですか"])
        #expect(stage.answers.cancelled == [true, false] && stage.cues.cues.count == 1)
        stage.answers.answer(1, .answered())
        await Self.wait { !stage.cues.shown.isEmpty }
        #expect(stage.cues.shown.map(\.question) == ["料金なんですけど 年払いだといくらですか"])
    }

    @Test func 続けて取り消すのは2回までにする() async throws {
        let stage = try await Stage()
        await stage.begin()
        for i in 0..<5 {
            stage.say("\(i)", at: Double(i) * 2)
            try await stage.sent(i + 1)
        }
        #expect(stage.answers.requests.map(\.utterance) == ["0", "0 1", "0 1 2", "3", "3 4"])
        #expect(stage.answers.cancelled == [true, true, false, true, false])
    }

    @Test func 間が空いたか始めてから時間がたった呼び出しは取り消さない() async throws {
        let stage = try await Stage()
        await stage.begin()
        stage.say("一つ目", at: 0)
        try await stage.sent(1)
        stage.say("二つ目", at: 3.5)
        try await stage.sent(2)
        #expect(stage.answers.cancelled == [false, false], "2 秒より空いたら、別の話")
        #expect(stage.answers.requests[1].context == [CueTurn(speaker: "相手", text: "一つ目")])

        let slow = try await Stage(cancelsWithin: 0.05)
        await slow.begin()
        slow.say("一つ目", at: 0)
        try await slow.sent(1)
        try await Task.sleep(for: .milliseconds(100))
        slow.say("二つ目", at: 1.5)
        try await slow.sent(2)
        #expect(slow.answers.cancelled == [false, false], "返事が遅いときに取り消し続けない")
    }

    @Test func 送り直している呼び出しと答えの出た質問は取り消さない() async throws {
        let stage = try await Stage()
        await stage.begin()
        stage.say("一つ目", at: 0)
        try await stage.sent(1)
        stage.answers.progress(0, CueOutcome(isRetrying: true))
        await Self.wait { stage.cues.cues.first?.outcome.isRetrying == true }
        stage.say("二つ目", at: 1.5)
        try await stage.sent(2)
        stage.answers.progress(1, CueOutcome(isQuestion: true, text: "答えは"))
        await Self.wait { stage.cues.shown.count == 1 }
        stage.say("お願いします", at: 3)
        try await stage.sent(3)
        #expect(stage.answers.cancelled == [false, false, false])
        #expect(stage.answers.requests.map(\.utterance) == ["一つ目", "二つ目", "お願いします"])
    }

    // MARK: 自分で頼む

    @Test func 対面の会議では自動で送らず頼んだときだけ答える() async throws {
        let stage = try await Stage()
        await stage.begin(.inPerson)
        stage.say("料金はいくらですか", .room, at: 0)
        await settle()
        #expect(stage.answers.requests.isEmpty && !stage.cues.isAutomatic && stage.cues.canAsk && stage.cues.hasTalk)
        stage.cues.answerNow()
        try await stage.sent(1)
        #expect(stage.answers.requests == [CueRequest(kind: .manual, context: [], utterance: "料金はいくらですか", speaker: "参加者")])
        #expect(stage.cues.shown.count == 1, "頼んだものは、待っている間も見せる")
    }

    @Test func 頼んだらここまでの話から答える() async throws {
        let stage = try await Stage()
        await stage.begin()
        stage.cues.answerNow()
        #expect(stage.cues.cues.isEmpty, "話がなければ送らない")
        stage.say("前の話", .me, at: 0)
        // 遅れて文になった質問には、自動では答えない
        stage.cues.hear(CueHeard(speaker: .others, text: "それで料金って", start: 2, end: 3, isAnswerable: false))
        await settle()
        #expect(stage.answers.requests.isEmpty)
        stage.cues.answerNow()
        try await stage.sent(1)
        #expect(stage.answers.requests == [CueRequest(kind: .manual, context: [CueTurn(speaker: "自分", text: "前の話")], utterance: "それで料金って")])
    }

    @Test func 自分で打った質問に答える() async throws {
        let stage = try await Stage()
        await stage.begin()
        stage.cues.ask("  \n")
        stage.cues.ask(" 返金はできますか ")
        try await stage.sent(1)
        #expect(stage.answers.requests == [CueRequest(kind: .typed, context: [], utterance: "返金はできますか")])
        stage.answers.answer(0, .answered("資料にありません"))
        await Self.wait { stage.cues.shown.first?.isComplete == true }
        #expect(stage.announced.value == ["質問の答えは、資料にありません"])
    }

    @Test func 失敗したら送り直せる() async throws {
        let stage = try await Stage()
        await stage.begin()
        stage.cues.ask("返金は")
        try await stage.sent(1)
        stage.answers.answer(0, .failed("OpenAI から返事がありません", isQuestion: true))
        await Self.wait { stage.cues.shown.first?.state == .finished }
        let failed = try #require(stage.cues.shown.first)
        #expect(failed.outcome.error == "OpenAI から返事がありません" && stage.cues.pause == nil && stage.announced.value.isEmpty)
        stage.cues.retry(failed.id)
        try await stage.sent(2)
        #expect(stage.answers.requests[0] == stage.answers.requests[1] && stage.cues.shown.count == 1)

        // 質問かどうかも分からない失敗は、札にせずに知らせる
        stage.say("料金は", at: 0)
        try await stage.sent(3)
        stage.answers.answer(2, .failed("通信できませんでした"))
        await Self.wait { stage.cues.failure != nil }
        #expect(stage.cues.shown.count == 1 && stage.cues.failure?.question == "料金は")
        stage.cues.retry(try #require(stage.cues.failure).cue)
        try await stage.sent(4)
        #expect(stage.cues.failure == nil && stage.answers.requests[3] == stage.answers.requests[2])
    }

    // MARK: 上限と停止

    @Test func 同時に送るのは3つまでで古い自動の発言は送らない() async throws {
        let stage = try await Stage()
        await stage.begin()
        for i in 0..<8 { stage.say("話 \(i)", at: Double(i) * 10) }
        stage.cues.ask("自分の質問")
        try await stage.sent(3)
        await settle()
        #expect(stage.answers.requests.map(\.utterance).sorted() == ["話 0", "話 1", "話 2"])
        stage.answers.answer(0, .none)
        try await stage.sent(3)
        await Self.wait { stage.answers.requests.count == 4 }
        #expect(stage.answers.requests.last?.utterance == "自分の質問", "自分で頼んだものを先に送る")
        for (index, text) in [(1, "話 7"), (2, "話 6"), (3, "話 5")] {
            try await stage.sent(index + 1)
            stage.answers.answer(index, .none)
            await Self.wait { stage.answers.requests.last?.utterance == text }
            #expect(stage.answers.requests.last?.utterance == text, "新しい話から送る")
        }
        #expect(!stage.answers.requests.contains { $0.utterance == "話 3" || $0.utterance == "話 4" })
    }

    @Test func 回数の上限に達したら自動を止めて理由を出し頼んだものは送る() async throws {
        let stage = try await Stage(automaticLimit: 2, totalLimit: 4)
        await stage.begin()
        for i in 0..<3 {
            stage.say("話 \(i)", at: Double(i) * 10)
            await settle()
        }
        #expect(stage.answers.requests.count == 2 && stage.cues.pause?.reason.contains("2 回") == true && !stage.cues.isAutomatic)
        stage.cues.ask("質問 1")
        try await stage.sent(3)
        #expect(stage.cues.canAsk)
        stage.answers.answer(0, .none)
        stage.cues.ask("質問 2")
        await Self.wait { stage.answers.requests.count == 4 }
        #expect(!stage.cues.canAsk && stage.cues.isExhausted)
        stage.cues.ask("質問 3")
        await settle()
        #expect(stage.answers.requests.count == 4)
    }

    @Test func 残高切れなどでは自動を止めもう一度始められる() async throws {
        let stage = try await Stage()
        await stage.begin()
        stage.say("料金は", at: 0)
        try await stage.sent(1)
        var outcome = CueOutcome.failed("OpenAI の残高がありません", needsUser: true)
        outcome.link = OpenAIFailure.billing
        stage.answers.answer(0, outcome)
        await Self.wait { stage.cues.pause != nil }
        #expect(stage.cues.pause == .init(reason: "OpenAI の残高がありません", link: OpenAIFailure.billing) && stage.cues.failure == nil)
        stage.say("返金は", at: 10)
        await settle()
        #expect(stage.answers.requests.count == 1, "止まっている間は送らない")
        stage.cues.resume()
        await Self.wait { stage.cues.preparation == .ready }
        stage.say("解約は", at: 20)
        try await stage.sent(2)
        #expect(stage.cues.pause == nil && stage.answers.requests.last?.utterance == "解約は")
    }

    @Test func 温めでキーの間違いが分かれば自動を止める() async throws {
        let answers = FakeCueAnswers()
        answers.warming = OpenAIFailure(kind: .invalidKey)
        let stage = try await Stage(answers: answers)
        await stage.begin()
        stage.say("よろしくお願いします", .me, at: 0)
        await Self.wait { stage.cues.pause != nil }
        #expect(stage.cues.pause?.reason.contains("API キー") == true && !stage.cues.isAutomatic)
    }

    /// OpenAI がキーを断ったら、温めでも答えでも、今の設定で直せる所を案内する
    @Test(arguments: [CueKey.Place.minutes, .shared, .choosesMinutes]) func 断られたキーは直す所を案内する(place: CueKey.Place) async throws {
        func set(_ stage: Stage) {
            switch place {
            case .minutes: (stage.settings.settings.minutesProvider, stage.settings.settings.minutesCompatService) = (.openAICompatible, .openai)
            case .shared: break
            case .choosesMinutes: stage.settings.settings.sttBaseURLs = [STTProvider.openai.rawValue: "https://proxy.example/v1"]
            }
        }
        let expected = MeetingCues.Pause(reason: CueKey.rejected(place), link: OpenAIFailure(kind: .invalidKey).link, keyPlace: place)

        let answers = FakeCueAnswers()
        answers.warming = OpenAIFailure(kind: .invalidKey)
        let warmed = try await Stage(answers: answers)
        set(warmed)
        await warmed.begin()
        warmed.say("よろしくお願いします", .me, at: 0)
        await Self.wait(10) { warmed.cues.pause != nil }
        #expect(warmed.cues.pause == expected)

        let asked = try await Stage()
        set(asked)
        await asked.begin()
        asked.cues.ask("料金は")
        try await asked.sent(1)
        var outcome = CueOutcome.failed("OpenAI の API キーが正しくありません", needsUser: true)
        (outcome.isKeyRejected, outcome.link) = (true, expected.link)
        asked.answers.answer(0, outcome)
        await Self.wait(10) { asked.cues.pause != nil }
        #expect(asked.cues.pause == expected && asked.cues.shown.first?.outcome.error == CueKey.rejected(place))
    }

    // MARK: オフ・終わり・始め直し

    @Test func オフにしたら取り消し直後に届いた返事も出さない() async throws {
        let stage = try await Stage(answers: FakeCueAnswers(ignoresCancel: true))
        await stage.begin()
        stage.say("料金は", at: 0)
        stage.cues.ask("返金は")
        try await stage.sent(2)
        stage.cues.setOn(false)
        #expect(stage.answers.cancelled == [true, true] && stage.cues.cues.isEmpty && !stage.cues.canAsk)
        stage.answers.progress(0, .answered())
        stage.answers.answer(0, .answered())
        stage.answers.answer(1, .answered())
        await settle()
        #expect(stage.cues.cues.isEmpty && stage.announced.value.isEmpty)
        // オフの間は、何も受け取らない
        stage.say("オフの間の話", at: 10)
        await settle()
        #expect(stage.answers.requests.count == 2)
        stage.cues.setOn(true)
        await Self.wait { stage.cues.preparation == .ready }
        stage.say("オンにした後の質問", at: 20)
        try await stage.sent(3)
        #expect(stage.answers.requests[2].context.map(\.text) == ["料金は"])
    }

    @Test func 会議を続けて始めたら前の会議の答えと返事を混ぜない() async throws {
        let stage = try await Stage(answers: FakeCueAnswers(ignoresCancel: true))
        await stage.begin()
        stage.cues.ask("前の会議の質問 1")
        stage.cues.ask("前の会議の質問 2")
        try await stage.sent(2)
        stage.answers.answer(0, .answered())
        await Self.wait { stage.cues.shown.contains(where: \.isComplete) }
        let first = stage.cues.meetingID
        stage.cues.end()
        #expect(stage.cues.shown.count == 1 && stage.cues.meetingID == first, "終わった後も、次の会議までは読める")
        stage.say("終わった後の話", at: 50)
        await stage.begin()
        #expect(stage.cues.cues.isEmpty && stage.cues.meetingID != first && !stage.cues.hasTalk)
        stage.answers.answer(1, .answered())
        await settle()
        #expect(stage.cues.cues.isEmpty)
        // 終わりを呼ばずに始め直しても同じ
        stage.cues.ask("二つ目の会議の質問")
        await Self.wait { stage.answers.requests.count == 3 }
        await stage.begin()
        stage.cues.ask("三つ目の会議の質問")
        await Self.wait { stage.answers.requests.count == 4 }
        stage.answers.answer(2, .answered("古い"))
        await settle()
        #expect(stage.cues.shown.map(\.question) == ["三つ目の会議の質問"] && stage.cues.shown.first?.answer == nil)
        #expect(stage.answers.requests.last?.context.isEmpty == true, "前の会議の話を送らない")
    }

    @Test func 書いている途中で止めたら途中まで残す() async throws {
        let stage = try await Stage()
        await stage.begin()
        stage.cues.ask("質問")
        try await stage.sent(1)
        stage.answers.progress(0, CueOutcome(isQuestion: true, text: "出典: 1\n月額は 1,200 円です。\n- 年", firstLine: 1))
        await Self.wait { stage.cues.shown.first?.answer != nil }
        stage.cues.end()
        await settle()
        #expect(stage.cues.shown.first?.isCutOff == true && stage.announced.value.isEmpty)
    }

    @Test func オフのままなら何も読まず何も送らない() async throws {
        let stage = try await Stage(isOn: false)
        stage.cues.begin(meeting: UUID(), kind: .online)
        stage.say("料金は", at: 0)
        stage.cues.answerNow()
        stage.cues.ask("質問")
        await settle()
        #expect(stage.made.value.isEmpty && stage.answers.requests.isEmpty && stage.answers.warms.value == 0 && stage.cues.preparation == .none)
        #expect(!AppSettings().meetingCueOn && !AppSettings().meetingCueGeneral, "既定はオフ")
    }

    // MARK: 準備

    @Test func 用意ができる前の質問は待たせて送る() async throws {
        let stage = try await Stage()
        stage.cues.begin(meeting: UUID(), kind: .online)
        stage.cues.ask("早い質問")
        #expect(stage.cues.preparation == .reading && stage.cues.shown.first?.state == .waiting)
        try await stage.sent(1)
        #expect(stage.answers.requests.map(\.utterance) == ["早い質問"])
    }

    @Test func 資料がなくても使え温めない() async throws {
        let stage = try await Stage(hasMaterials: false, isGeneral: true)
        await stage.begin()
        #expect(stage.cues.preparation == .ready)
        stage.say("料金は", at: 0)
        try await stage.sent(1)
        #expect(stage.made.value.map(\.tokens) == [0] && stage.answers.warms.value == 0)
    }

    @Test func キーがなければ何をすればよいかを出し送らない() async throws {
        let stage = try await Stage()
        stage.key = nil
        await stage.begin()
        #expect(stage.cues.preparation == .noKey(.shared) && !stage.cues.canAsk)
        stage.say("料金は", at: 0)
        await settle()
        #expect(stage.answers.requests.isEmpty)
        stage.key = "sk-later"
        stage.cues.resume()
        await Self.wait { stage.cues.preparation == .ready }
        #expect(stage.made.value.map(\.key) == ["sk-later"])
    }

    @Test func 会議の途中で資料と指示を替えたら作り直す() async throws {
        let stage = try await Stage()
        await stage.begin()
        try "返金はしません。".write(to: stage.folder.appendingPathComponent("b.md"), atomically: true, encoding: .utf8)
        await stage.materials.add([stage.folder.appendingPathComponent("b.md")]).value
        await Self.wait { stage.made.value.count == 2 }
        #expect(stage.made.value.count == 2 && stage.made.value[1].tokens > stage.made.value[0].tokens)
        stage.settings.settings.meetingCueGeneral = true
        await Self.wait { stage.made.value.count == 3 }
        #expect(stage.made.value.map(\.isGeneral) == [false, false, true])
    }

    @Test func 答えは決めた数だけ残す() async throws {
        let stage = try await Stage()
        await stage.begin()
        for i in 0..<(MeetingCues.keptAnswers + 5) {
            stage.cues.ask("質問 \(i)")
            await Self.wait { stage.answers.calls.value.count == i + 1 && stage.answers.calls.value[i].reply != nil }
            stage.answers.answer(i, .answered())
            await Self.wait { stage.cues.shown.first?.state == .finished }
        }
        #expect(stage.cues.shown.count == MeetingCues.keptAnswers && stage.cues.shown.first?.question == "質問 \(MeetingCues.keptAnswers + 4)")
        #expect(stage.announced.value.count == MeetingCues.keptAnswers + 5, "1 つの答えにつき、読み上げは 1 回")
    }

    // MARK: 偽の会話から画面の状態まで

    /// 本物の CueEngine を、偽の OpenAI につなぐ
    private func connected(_ server: FakeCueOpenAI.Server, materials: CueMaterialStore) -> (cues: MeetingCues, announced: Locked<[String]>) {
        var app = AppSettings()
        app.meetingCueOn = true
        let announced = Locked<[String]>([])
        let cues = MeetingCues(.init(settings: SettingsStore(preview: app), materials: materials, key: { _ in "sk-fake" },
                                     makeEngine: { materials, instructions, _, _ in CueEngine(materials: materials, instructions: instructions, client: server.client) }, announce: { text in announced.withLock { $0.append(text) } }))
        return (cues, announced)
    }

    @Test func 偽の会話が最後まで通って列に並ぶ() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("talk-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try "# 料金\n月額は 1,200 円です。\n\n返金はしません。".write(to: folder.appendingPathComponent("料金.md"), atomically: true, encoding: .utf8)
        let materials = CueMaterialStore(file: nil)
        await materials.add([folder.appendingPathComponent("料金.md")]).value
        let server = FakeCueOpenAI.server { _, body in
            if body.contains(CueRequest.warming) { return .answer("はい") }
            guard let utterance = body.range(of: "<発言 話者") else { return .answer("出典: 会話\n来週の水曜です。") }
            let said = body[utterance.upperBound...]
            if said.contains("月額") { return .init(steps: [.created, .text("出典: 1\n"), .text("月額は 1,200 円です。\n", after: 0.02), .text("- 税別です", after: 0.02), .completed]) }
            if said.contains("GDPR") { return .answer("EU の個人情報の決まりです。") }
            return said.contains("為替") ? .answer("資料にありません") : .answer("[NONE]")
        }
        let (cues, announced) = connected(server, materials: materials)
        cues.begin(meeting: UUID(), kind: .online)
        await Self.wait { cues.preparation == .ready }
        for (index, text) in ["よろしくお願いします", "月額はいくらですか", "なるほど", "為替の影響は", "GDPR って何ですか"].enumerated() {
            let start = Double(index) * 10
            cues.hear(CueHeard(speaker: .others, text: text, start: start, end: start + 2))
            await Self.wait { !cues.isChecking && cues.cues.allSatisfy { $0.state == .finished } }
        }
        cues.ask("次の会議はいつ")
        await Self.wait { cues.shown.first?.isComplete == true && cues.shown.count == 4 }
        #expect(cues.shown.map(\.question) == ["次の会議はいつ", "GDPR って何ですか", "為替の影響は", "月額はいくらですか"])
        #expect(cues.shown.map(\.outcome.basis) == [.conversation, .outside, .outside, .materials])
        #expect(cues.shown.map { $0.answer?.kind } == [.answer, .answer, .notInMaterials, .answer])
        #expect(cues.shown.last?.outcome.citations.first?.quote == "# 料金\n月額は 1,200 円です。" && cues.shown.last?.answer?.points == ["税別です"])
        #expect(announced.value.count == 4 && announced.value.dropFirst(2).first?.hasPrefix("資料にない答え。") == true)
        #expect(server.bodies.allSatisfy { $0.contains("\"store\":false") && $0.contains("返金はしません。") })
        cues.end()
    }

    @Test func 返事が遅くても話し続ける相手に途中で答えを出す() async throws {
        let server = FakeCueOpenAI.server { _, _ in .answer(after: 0.6) }
        let materials = CueMaterialStore(file: nil)
        var app = AppSettings()
        (app.meetingCueOn, app.meetingCueGeneral) = (true, true)
        // 返事 3 秒・発言の間隔 2 秒・1.5 秒までは取り消す、を 1/5 の時間で確かめる
        let cues = MeetingCues(.init(settings: SettingsStore(preview: app), materials: materials, key: { _ in "sk-fake" },
                                     makeEngine: { materials, instructions, _, _ in CueEngine(materials: materials, instructions: instructions, client: server.client) }, announce: { _ in }, cancelsWithin: 0.3))
        cues.begin(meeting: UUID(), kind: .online)
        await Self.wait { cues.preparation == .ready }
        var first: Int?
        for i in 0..<12 {
            cues.hear(CueHeard(speaker: .others, text: "発言 \(i)", start: Double(i) * 2, end: Double(i) * 2 + 1.2))
            try await Task.sleep(for: .seconds(0.4))
            if first == nil, cues.shown.contains(where: { $0.answer != nil }) { first = i }
        }
        #expect(try #require(first) <= 6, "話し終わる前に出る")
        cues.end()
    }

    // MARK: キー

    @Test func 本物のOpenAIのために入れたキーだけを使う() {
        func resolve(_ change: (inout AppSettings) -> Void, keys: [String: String]) -> String? {
            var settings = AppSettings()
            settings.minutesProvider = nil
            change(&settings)
            return CueKey.resolve(settings) { keys[$0] ?? "" }
        }
        let shared = CompatService.openai.keyAccount
        #expect(resolve({ _ in }, keys: [:]) == nil)
        #expect(resolve({ _ in }, keys: [shared: "sk-shared"]) == "sk-shared")
        #expect(resolve({ $0.apiKeyOrigins[shared] = "https://proxy.example" }, keys: [shared: "sk-shared"]) == nil, "別の接続先のために入れたキーは送らない")
        // 議事録の AI が本物の OpenAI なら、議事録のキーを先に使う
        func useOpenAI(_ settings: inout AppSettings) { (settings.minutesCompatService, settings.minutesProvider) = (.openai, .openAICompatible) }
        var real = AppSettings()
        useOpenAI(&real)
        let own = real.minutesKeyAccount(.openai)
        #expect(resolve(useOpenAI, keys: [shared: "sk-shared", own: "sk-minutes"]) == "sk-minutes")
        #expect(resolve(useOpenAI, keys: [shared: "sk-shared"]) == "sk-shared")
        // 議事録の接続先を別の所に替えていたら、そのキーは使わない
        func useProxy(_ settings: inout AppSettings) {
            useOpenAI(&settings)
            settings.minutesCompatBaseURLs[CompatService.openai.rawValue] = "https://proxy.example/v1"
        }
        var proxy = AppSettings()
        useProxy(&proxy)
        #expect(resolve(useProxy, keys: [proxy.minutesKeyAccount(.openai): "sk-proxy", own: "sk-minutes"]) == nil)
    }

    // MARK: 小さな窓

    private func cue(_ id: Int, _ text: String = "月額は 1,200 円です。") -> MeetingCue {
        MeetingCue(id: id, utterances: [id], question: "質問 \(id)", request: CueRequest(context: [], utterance: "質問 \(id)"), state: .finished, outcome: .answered(text))
    }

    @Test func 読んでいる途中の答えは替えず次があることだけを知らせる() async throws {
        let now = Locked(ContinuousClock.now)
        let glance = CueGlance(try await Stage().cues, now: { now.value })
        glance.window = .peek
        glance.receive([cue(0)])
        #expect(glance.shown?.id == 0 && !glance.hasNext)
        glance.receive([cue(0), cue(1)])
        #expect(glance.shown?.id == 0 && glance.hasNext)
        // 書き足された分は、同じ札に出す
        glance.receive([cue(0, "月額は 1,200 円です。\n- 税別"), cue(1)])
        #expect(glance.shown?.answer?.points == ["税別"])
        now.value += .seconds(9)
        glance.isHovering = true
        glance.refresh()
        #expect(glance.shown?.id == 0 && glance.hasNext, "ポインタを載せている間は替えない")
        glance.isHovering = false
        #expect(glance.shown?.id == 1 && !glance.hasNext)
        // 自分で窓を閉じたら、次に替える
        glance.receive([cue(0), cue(1), cue(2)])
        glance.finish()
        #expect(glance.shown?.id == 2)
    }

    @Test func 閉じた答えは二度出さず新しい答えで出る() async throws {
        let now = Locked(ContinuousClock.now)
        let glance = CueGlance(try await Stage().cues, now: { now.value })
        glance.window = .peek
        glance.receive([cue(0)])
        glance.dismiss()
        now.value += .seconds(60)
        glance.receive([cue(0)])
        #expect(glance.shown == nil)
        glance.receive([cue(0), cue(1)])
        #expect(glance.shown?.id == 1)
        glance.receive([])
        #expect(glance.shown == nil, "次の会議が始まったら下げる")
    }

    @Test func 秒数が過ぎたら自分で次に替える() async throws {
        let base = ContinuousClock.now, offset = Locked(Duration.zero)
        let glance = CueGlance(try await Stage().cues, now: { ContinuousClock.now + offset.value })
        glance.window = .peek
        glance.receive([cue(0)])
        offset.value = .seconds(7.8)
        glance.receive([cue(0), cue(1)])
        #expect(glance.shown?.id == 0 || base.elapsed > 0.2)
        await Self.wait { glance.shown?.id == 1 }
        #expect(glance.shown?.id == 1)
        #expect(CueGlance.holding(CueAnswer("短い")) == 8 && CueGlance.holding(CueAnswer(String(repeating: "長", count: 300))) == 20 && CueGlance.holding(CueAnswer("資料にありません")) == 5)
    }

    // MARK: 列

    /// 上を見ていれば新しい答えに合わせ、古い答えを読んでいれば、上に足されても読んでいる所を動かさない
    @Test func 古い答えを読んでいる間は新しい答えで動かない() async throws {
        let stage = try await Stage(isOn: true)
        await stage.begin()
        func answer(_ index: Int) async throws {
            stage.say("質問 \(index) です", at: Double(index) * 10)
            try await stage.sent(index + 1)
            stage.answers.answer(index, .answered("答え \(index)。" + String(repeating: "長い答えです。", count: 12)))
            await Self.wait { stage.cues.shown.count == index + 1 && stage.cues.shown[0].isComplete }
        }
        for index in 0..<8 { try await answer(index) }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 320), styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: CueList(cues: stage.cues, holding: { _ in 0 }) { EmptyView() }.frame(width: 300, height: 320))
        func settle(_ milliseconds: Int = 600) async throws {
            for _ in 0..<(milliseconds / 20) {
                try await Task.sleep(for: .milliseconds(20))
                window.contentView?.layoutSubtreeIfNeeded()
            }
        }
        func all(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(all) }
        try await settle()
        let scroll = try #require(all(window.contentView!).compactMap { $0 as? NSScrollView }.first)
        func offset() -> CGFloat { scroll.contentView.bounds.minY }
        func height() -> CGFloat { scroll.documentView?.frame.height ?? 0 }
        #expect(offset() < 2)
        var old = height()
        try await answer(8)
        try await settle()
        #expect(height() > old + 50 && offset() < 2, "上を見ているときは、新しい答えを見せる \(offset())")

        for _ in 0..<5 {
            let event = try #require(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: -80, wheel2: 0, wheel3: 0))
            scroll.scrollWheel(with: try #require(NSEvent(cgEvent: event)))
            try await settle(40)
        }
        try await settle()
        let reading = offset()
        old = height()
        #expect(reading > 200)
        try await answer(9)
        try await settle()
        #expect(abs((offset() - reading) - (height() - old)) < 3, "足された分だけずらして、同じ文を見せ続ける \(reading) \(offset()) \(height() - old)")
    }
}

/// 会話で出た質問への答え：話の終わりの検知
@Suite struct MeetingCueEndpointTests {
    /// 音量が 0 でなければ声とみなす
    private final class FakeGate: VoiceGate {
        func isVoice(_ chunk: [Float]) -> Bool { chunk[0] != 0 }
    }

    private func audio(_ parts: [(Float, Double)]) -> [Float] {
        parts.flatMap { [Float](repeating: $0.0, count: Int(($0.1 / SpeechEndpointer.chunkSeconds).rounded()) * SpeechEndpointer.chunk) }
    }

    @Test func 無音が決めた長さ続いたら発言を区切る() throws {
        let endpointer = SpeechEndpointer(gate: FakeGate())
        let segments = endpointer.append(audio([(0, 1), (0.5, 1), (0, 0.3), (0.5, 1), (0, 1)]))
        let segment = try #require(segments.first)
        #expect(segments.count == 1, "0.3 秒の間では区切らない")
        #expect(abs(segment.start - 1) < 0.05 && abs(segment.voiceEnd - 3.3) < 0.07 && abs(segment.decidedAt - segment.voiceEnd - 0.5) < 0.04)
        // 頭に 0.3 秒、後ろに 0.2 秒の余白を付ける
        #expect(abs(Double(segment.samples.count) / 16_000 - 2.8) < 0.1)
    }

    @Test func 細かく渡しても結果は変わらない() {
        let samples = audio([(0, 0.5), (0.5, 1), (0, 0.8), (0.5, 0.6), (0, 1)])
        let whole = SpeechEndpointer(gate: FakeGate()).append(samples), endpointer = SpeechEndpointer(gate: FakeGate())
        let pieces = stride(from: 0, to: samples.count, by: 160).flatMap { endpointer.append(Array(samples[$0..<min($0 + 160, samples.count)])) }
        #expect(whole.count == 2 && pieces == whole)
    }

    @Test func 短い音は発言とみなさず長い話は途中で区切る() {
        let endpointer = SpeechEndpointer(gate: FakeGate(), silence: 0.5, maxLength: 2)
        #expect(endpointer.append(audio([(0, 0.5), (0.5, 0.1), (0, 1)])).isEmpty)
        #expect(endpointer.append(audio([(0.5, 5), (0, 1)])).map(\.isForced) == [true, true, false])
    }

    @Test func 音量だけの判定でも声の終わりが分かる() {
        var generator = SystemRandomNumberGenerator()
        func noise(_ level: Float, _ seconds: Double) -> [Float] { (0..<Int(seconds * 16_000)).map { _ in Float.random(in: -level...level, using: &generator) } }
        let segments = SpeechEndpointer(gate: LevelGate()).append(noise(0.001, 2) + noise(0.2, 1.5) + noise(0.001, 1.5))
        #expect(segments.count == 1 && abs((segments.first?.voiceEnd ?? 0) - 3.5) < 0.1)
    }

    @Test func モデルが使えなければ音量で決め待たせない() async {
        struct Broken: Error {}
        #expect(await VoiceGates.make { throw Broken() } is LevelGate)
        let start = ContinuousClock.now
        // 取り消しに応えない読み込み
        let gate = await VoiceGates.make(limit: 0.1) {
            await withCheckedContinuation { done in DispatchQueue.global().asyncAfter(deadline: .now() + 3) { done.resume() } }
            return FakeGate()
        }
        #expect(gate is LevelGate && start.elapsed < 2)
        #expect(await VoiceGates.make { FakeGate() } is FakeGate)
    }
}
