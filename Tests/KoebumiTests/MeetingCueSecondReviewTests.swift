import Foundation
import Testing
@testable import Koebumi

/// 会話で出た質問への答え：2 回目のレビューの指摘。「続けて足しても」と「書いている途中に」のほかは、直す前の動きで落ちることを確かめた
@MainActor @Suite struct MeetingCueSecondReviewTests {
    private typealias Stage = MeetingCuesTests.Stage
    private func wait(_ seconds: Double = 10, until condition: @MainActor () -> Bool) async { await MeetingCuesTests.wait(seconds, until: condition) }
    private func settle(_ milliseconds: Int = 80) async { try? await Task.sleep(for: .milliseconds(milliseconds)) }

    // MARK: 1. 根拠の行

    /// 送った資料の番号は 1〜9
    private func outcome(_ text: String, isWriting: Bool = false) -> CueOutcome {
        CueOutcome(isQuestion: true, text: text, citations: (1...9).map { CueCitation(document: "料金.md", quote: "月額", number: $0) }, firstLine: 1, completed: isWriting ? nil : 1)
    }

    /// 3 つの決まりのどれかを外れたら、資料の答えに見せず、書かれた文は 1 字も消さない
    @Test(arguments: [
        // 決めた形の行ではない
        "出典: 3.5", "出典: 2026/12/25", "出典: 3（一般知識で補足）", "出典: 3 ほか", "出典: 3 / 4", "出典: [3]", "出典: 3番", "出典: 3,", "出典: , 3", "出典:", "出典: なし", "出典: 会話、一般知識", "出典: 3 月額です",
        "出典: 1-9", "出典: 3-1", "出典: 1-2-3", "出典: ③", "出典: 三", "根拠: 3", "出典 3", "### 出典: 3", "（出典: 3）", "出典: 99999999999999999999",
        // 番号が資料にない
        "出典: 3, 99", "出典: 0",
        // ほかの行に、根拠や断りの語がある。決めた形の行が 2 つある
        "出典: 3\n（一般知識で補足）", "出典: 3\n一般的な知識では税別です", "出典: 3\n推測を含みます", "出典: 3\n根拠: 一般知識", "出典: 3\n「出典」欄に書きます", "出典: 3\n出典: 4", "出典: 3\n出典: 会話", "出典: 3\n出典: 3",
    ])
    func 決まりを外れたら資料の答えに見せず文を消さない(lines: String) throws {
        for text in [lines + "\n月額は 1,200 円です。\n税別です", "月額は 1,200 円です。\n税別です\n" + lines] {
            let outcome = outcome(text), answer = try #require(outcome.answer)
            #expect(outcome.basis == .outside && outcome.citations.isEmpty && answer.mark == nil, "\(text)")
            #expect(answer.text.components(separatedBy: "\n").sorted() == text.components(separatedBy: "\n").sorted(), "\(text) → \(answer.text)")
            if lines.wholeMatch(of: #/(出典|根拠):.*/#) != nil { #expect(answer.headline == "月額は 1,200 円です。", "根拠らしい行を、見出しにしない") }
        }
    }

    @Test func 資料にないことが2行あっても消さない() throws {
        let answer = try #require(CueAnswer("月額は 1,200 円です。\n資料にないこと: 返金\n資料にないこと: 解約"))
        #expect(answer.missing == "返金" && answer.points == ["資料にないこと: 解約"])
        #expect(CueAnswer("-5 度まで使えます。\n- -3 度なら 1 時間です")?.text == "-5 度まで使えます。\n-3 度なら 1 時間です", "符号を消さない")
    }

    /// 3 回目のレビュー
    @Test func 資料にありませんに続きがあれば答えとして全部見せる() throws {
        let general = try #require(CueAnswer("資料にありませんが、一般には 3 日です。\n出典: 一般知識"))
        #expect(general.kind == .answer && general.headline == "資料にありませんが、一般には 3 日です。" && general.mark == .general)
        for text in ["資料にありません", "資料にありません。", "**資料にありません。**"] { #expect(CueAnswer(text)?.kind == .notInMaterials && CueAnswer(text)?.isExact == true) }
        #expect(CueAnswer("資料にありません。\n資料にないこと: 返金")?.isExact == false)
    }

    @Test func 資料にないことだけの答えは1回だけ見せ根拠の行を見出しにしない() throws {
        let only = try #require(CueAnswer("資料にないこと: 返金\n出典: 3.5"))
        #expect(only.headline == "資料にないこと: 返金" && only.missing == nil && only.points == ["出典: 3.5"])
        #expect(CueAnswer("出典: 3 ほか")?.text == "出典: 3 ほか")
        // 強調の記号の書きかけを見せない
        let text = "**月額は 1,200 円です。**\n**税別**です"
        #expect((1...text.count).allSatisfy { CueAnswer(String(text.prefix($0)), isWriting: true)?.text.contains("*") != true })
    }

    @Test func 書いている途中に資料の答えや根拠の書きかけを見せない() {
        for text in ["出典: 3\n月額は 1,200 円です。\n（一般知識で補足）", "月額は 1,200 円です。\n出典: 3\n根拠: 一般知識", "出典: 3.5\n月額は 1,200 円です。\n税別です", "月額は 1,200 円です。\n出典: 3, 4", "**出典**: 会話\n月額は 1,200 円です。\n"] {
            for count in 1..<text.count {
                let part = String(text.prefix(count)), outcome = outcome(part, isWriting: true)
                #expect(outcome.basis == .outside, "\(part)")
                #expect(outcome.answer.map { $0.headline.hasPrefix("月") } ?? true, "\(part) → \(outcome.answer?.headline ?? "")")
                #expect(outcome.answer?.text.components(separatedBy: "\n").contains { ["出", "出典", "出典:", "出典: 3", "根", "根拠", "根拠: 一"].contains($0) } != true, "\(part)")
            }
        }
    }

    // MARK: 5. 読む時間

    @Test(arguments: [
        "答え" + String(repeating: " ", count: 10_000) + "x", "答え\n" + String(repeating: "\n", count: 10_000), "出典" + String(repeating: "（[【", count: 3300), String(repeating: "-*・", count: 3300) + "x",
        "出典: " + String(repeating: "3,", count: 5000), "出典: " + String(repeating: "- ", count: 5000), String(repeating: "[NONE", count: 2000),
    ])
    func 長いくり返しでもすぐに読む(text: String) {
        // 混んだ Mac で待たされた時間を含めないよう、このスレッドが動いた時間だけを数える
        let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        _ = CueAnswer(text, isWriting: true)
        #expect(Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - start) / 1e6 < 50)
    }

    // MARK: 4 と 7. 資料の読み込み

    /// 決めた結果を返す読み手。読んだ回数を数え、開くまで待つ
    private final class Reader: Sendable {
        let count = Locked(0), cancelled = Locked(0), isOpen = Locked(true)
        let result: Locked<Result<[MaterialDocument.Block], MaterialReader.Problem>> = Locked(.success([.init(text: "月額は 1,200 円。")]))
        var read: CueMaterialStore.Reader {
            { [self] _ in
                count.withLock { $0 += 1 }
                while !isOpen.value, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(5)) }
                if Task.isCancelled { cancelled.withLock { $0 += 1 } }
                return result.value
            }
        }
    }

    private func files(_ names: String...) throws -> [URL] {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("cue-second-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return try names.map { name in
            let url = folder.appendingPathComponent(name)
            try name.write(to: url, atomically: true, encoding: .utf8)
            return url
        }
    }

    @Test func 変わっていない資料は読み直さない() async throws {
        let reader = Reader(), store = CueMaterialStore(file: nil, reader: reader.read), urls = try files("a.md", "b.md")
        defer { try? FileManager.default.removeItem(at: urls[0].deletingLastPathComponent()) }
        await store.add(urls).value
        for _ in 0..<3 { #expect(try await store.load().get().documents.map(\.title) == ["a.md", "b.md"]) }
        #expect(reader.count.value == 2)
        try "書き換えた".write(to: urls[1], atomically: true, encoding: .utf8)
        _ = await store.load()
        #expect(reader.count.value == 3, "変わった資料だけを読む")
        // 時間切れは覚えておき、次の会議か「もう一度」で忘れて読み直す
        reader.result.value = .failure(.timedOut)
        try "また書き換えた".write(to: urls[1], atomically: true, encoding: .utf8)
        for _ in 0..<2 { #expect(try await store.load().get().documents.count == 1) }
        #expect(reader.count.value == 4)
        store.forgetTemporary()
        _ = await store.load()
        #expect(reader.count.value == 5)
    }

    /// 3 回目のレビュー
    @Test func 読んでいる間に書き換わったら読み直す() async throws {
        let urls = try files("a.md"), url = urls[0], reads = Locked(0)
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = CueMaterialStore(file: nil) { url in
            let text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
            // 1 回目を読んだ直後に、利用者が保存した
            if reads.withLock({ $0 += 1; return $0 }) == 1 { try? "新しい価格".write(to: url, atomically: true, encoding: .utf8) }
            return .success([.init(text: text)])
        }
        await store.add(urls).value
        #expect(try await store.load().get().documents.first?.blocks.map(\.text) == ["新しい価格"] && reads.value == 2)
        _ = await store.load()
        #expect(reads.value == 2)
    }

    @Test func 書き換わり続ける資料でも読み終える() async throws {
        let urls = try files("a.md"), reads = Locked(0)
        defer { try? FileManager.default.removeItem(at: urls[0].deletingLastPathComponent()) }
        let store = CueMaterialStore(file: nil) { url in
            let count = reads.withLock { $0 += 1; return $0 }
            try? "\(count)".write(to: url, atomically: true, encoding: .utf8)
            return .success([.init(text: "\(count) 回目")])
        }
        await store.add(urls).value
        #expect(try await store.load().get().documents.first?.blocks.map(\.text) == ["3 回目"])
        _ = await store.load()
        #expect(reads.value > 3, "最後に読んだ後にも変わっているので、次も読む")
    }

    @Test func 名前を変えた資料を足し直しても1件にまとめる() async throws {
        let store = CueMaterialStore(file: nil, reader: Reader().read), urls = try files("a.md", "c.md")
        let folder = urls[0].deletingLastPathComponent(), renamed = folder.appendingPathComponent("b.md")
        defer { try? FileManager.default.removeItem(at: folder) }
        await store.add(urls).value
        _ = await store.load()
        try FileManager.default.moveItem(at: urls[0], to: renamed)
        await store.add([renamed]).value
        #expect(store.items.count == 3)
        #expect(try await store.load().get().documents.map(\.title) == ["b.md", "c.md"] && store.items.count == 2 && store.states.count == 2)
    }

    @Test func 終わらない処理は待つのをやめる() async {
        let isOpen = DispatchSemaphore(value: 0), start = ContinuousClock.now
        #expect(await Blocking.run(within: 0.2) { isOpen.wait() } == nil)
        #expect(start.elapsed >= 0.2)
        isOpen.signal()
        #expect(await Blocking.run(within: 60) { 3 } == 3)
    }

    @Test func 頼んだ所がなくなれば読むのをやめ読んでいる途中のままにしない() async throws {
        let reader = Reader(), store = CueMaterialStore(file: nil, reader: reader.read), urls = try files("a.md")
        defer { try? FileManager.default.removeItem(at: urls[0].deletingLastPathComponent()) }
        reader.isOpen.value = false
        await store.add(urls).value
        let first = Task { await store.load() }, second = Task { await store.load() }
        await wait { reader.count.value == 1 }
        let id = try #require(store.items.first).id
        #expect(store.states[id] == .reading)
        first.cancel()
        await settle(300)
        #expect(reader.cancelled.value == 0 && reader.count.value == 1, "ほかに待っている所があれば、続ける")
        second.cancel()
        await wait { reader.cancelled.value == 1 && store.states[id] == nil }
        #expect(reader.cancelled.value == 1 && store.states[id] == nil)
        // 次に頼めば、また読める
        reader.isOpen.value = true
        #expect(try await store.load().get().documents.count == 1)
        // 外したら、その場でやめる
        reader.isOpen.value = false
        try "書き換えた".write(to: urls[0], atomically: true, encoding: .utf8)
        let third = Task { await store.load() }
        await wait { reader.count.value == 3 }
        store.remove(id)
        await wait { reader.cancelled.value == 2 }
        reader.isOpen.value = true
        #expect(try await third.value.get().documents.isEmpty && reader.cancelled.value == 2 && store.states.isEmpty)
    }

    @Test(arguments: ["オフ", "終わり"])
    func オフにするか録音を止めたら資料を読むのもやめる(how: String) async throws {
        let reader = Reader(), store = CueMaterialStore(file: nil, reader: reader.read), urls = try files("a.md")
        defer { try? FileManager.default.removeItem(at: urls[0].deletingLastPathComponent()) }
        reader.isOpen.value = false
        await store.add(urls).value
        var app = AppSettings()
        app.meetingCueOn = true
        let cues = MeetingCues(.init(settings: SettingsStore(preview: app), materials: store, key: { _ in "sk-fake" }, makeEngine: { _, _, _, _ in FakeCueAnswers() }, announce: { _ in }))
        cues.begin(meeting: UUID(), kind: .online)
        await wait { reader.count.value == 1 }
        // 用意のし直しでは、読んでいる途中のものを引き継ぐ
        cues.resume()
        await settle(300)
        #expect(reader.count.value == 1 && reader.cancelled.value == 0)
        if how == "オフ" { cues.setOn(false) } else { cues.end() }
        await wait { reader.cancelled.value == 1 }
        #expect(reader.cancelled.value == 1 && !store.isReading)
    }

    @Test func 順番待ちは決めた数より多く動かさず取り消されたものを始めない() async {
        let gate = AsyncGate(4), now = Locked((running: 0, most: 0, started: 0)), isOpen = Locked(false)
        func run() async -> Bool {
            await gate.run {
                now.withLock { $0 = ($0.running + 1, max($0.most, $0.running + 1), $0.started + 1) }
                while !isOpen.value { try? await Task.sleep(for: .milliseconds(5)) }
                now.withLock { $0.running -= 1 }
                return true
            } ?? false
        }
        let tasks = (0..<20).map { _ in Task { await run() } }
        await wait { now.value.running == 4 }
        await settle()
        for task in tasks { task.cancel() }
        isOpen.value = true
        var done = 0
        for task in tasks where await task.value { done += 1 }
        #expect(now.value.most == 4 && now.value.started == 4 && done == 4)
        #expect(await run(), "取り消した分の空きが残る")
    }

    @Test func 続けて足しても順番と重複の除き方は変わらない() async throws {
        let store = CueMaterialStore(file: nil, reader: Reader().read), urls = try files("c.md", "a.md", "b.md")
        let folder = urls[0].deletingLastPathComponent(), link = folder.appendingPathComponent("link.md")
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: urls[1])
        store.add([urls[0], urls[1]])
        store.add([link, urls[2], urls[0]])
        #expect(store.isAdding)
        await store.add([urls[2]]).value
        #expect(store.items.map { ($0.path as NSString).lastPathComponent } == ["c.md", "a.md", "b.md"] && !store.isAdding)
    }

    @Test func 読む権限がない資料は壊れているとは言わない() throws {
        let url = try files("a.md")[0]
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: url.path)
        #expect(throws: MaterialReader.Problem.notReadable) { try MaterialReader.blocks(url) }
        #expect(MaterialReader.Problem.notReadable.localizedDescription == "読む権限がありません")
        #expect(MaterialReader.Problem.timedOut.localizedDescription.hasPrefix("30 秒で読み終わりませんでした"))
    }

    // MARK: 6. 金額の上限

    @Test func 金額の上限に達したら自動を止め頼んだ質問は送り続けると足す() async throws {
        let stage = try await Stage()
        await stage.begin()
        stage.say("料金は", at: 0)
        try await stage.sent(1)
        stage.spend.value(0.99)
        stage.answers.answer(0, .answered())
        await wait { stage.cues.shown.first?.isComplete == true }
        #expect(stage.cues.pause == nil)
        stage.say("返金は", at: 10)
        try await stage.sent(2)
        stage.spend.value(0.012)
        stage.answers.answer(1, .answered())
        await wait { stage.cues.pause != nil }
        #expect(stage.cues.pause == .init(reason: "この会議で約 $1 使ったので、自動で答えるのを止めました", canResume: false, isSpending: true) && !stage.cues.isAutomatic)
        stage.say("解約は", at: 20)
        // 「もう一度」とオンオフでは、上限は戻らない
        stage.cues.resume()
        await wait { stage.cues.pause != nil && stage.cues.preparation == .ready }
        stage.cues.setOn(false)
        stage.cues.setOn(true)
        await wait { stage.cues.pause != nil && stage.cues.preparation == .ready }
        stage.say("年払いは", at: 30)
        await settle()
        #expect(stage.answers.requests.count == 2 && stage.cues.pause?.isSpending == true)
        stage.cues.ask("自分の質問")
        try await stage.sent(3)
        stage.answers.answer(2, .answered())
        await wait { stage.cues.shown.first?.isComplete == true }
        stage.cues.keepSpending()
        #expect(stage.cues.pause == nil && stage.cues.isAutomatic)
        stage.say("続きの質問", at: 40)
        try await stage.sent(4)
        stage.spend.value(1)
        stage.answers.answer(3, .answered())
        await wait { stage.cues.pause != nil }
        #expect(stage.cues.pause?.reason.contains("約 $2 使った") == true)
        await stage.begin()
        #expect(stage.cues.pause == nil && stage.cues.isAutomatic, "次の会議では、0 から数える")
        stage.say("次の会議の質問", at: 0)
        try await stage.sent(5)
    }

    @Test func 上限に達したら待っている発言も温めも送らない() async throws {
        let stage = try await Stage(rewarmsAfter: 0)
        await stage.begin()
        for i in 0..<5 { stage.say("話 \(i)", at: Double(i) * 10) }
        try await stage.sent(3)
        stage.spend.value(1.5)
        stage.answers.answer(0, .none)
        await wait { stage.cues.pause != nil }
        let warms = stage.answers.warms.value
        stage.say("はい", .me, at: 100)
        await settle()
        #expect(stage.answers.requests.count == 3 && stage.answers.warms.value == warms)
    }

    @Test func 使った量が届かないまま切れた呼び出しも見積もって数える() async throws {
        let spent = Locked(0.0)
        func calls(_ script: FakeCueOpenAI.Script) async -> (calls: [CueCall], spent: Double) {
            spent.value = 0
            let server = FakeCueOpenAI.server(maxRetries: 1, onSpend: { dollars in spent.withLock { $0 += dollars } }) { count, _ in count == 1 ? script : .answer() }
            let outcome = await CueEngine(materials: CueMaterials(documents: [.init(title: "a.md", blocks: [.init(text: "月額は 1,200 円。")])]), client: server.client)
                .run(CueRequest(context: [], utterance: "月額は")) { _ in }
            return (outcome.calls, spent.value)
        }
        for script in [FakeCueOpenAI.Script(steps: []), .init(steps: [], failure: .networkConnectionLost), .init(steps: [], failure: .timedOut)] {
            let result = await calls(script)
            #expect(result.calls.map(\.isEstimated) == [true, false] && result.calls.allSatisfy { $0.dollars > 0 }, "受け付けた後に切れた")
            #expect(abs(result.spent - result.calls.reduce(0) { $0 + $1.dollars }) < 1e-12 && result.spent > 0)
        }
        #expect(await calls(.init(steps: [], failure: .notConnectedToInternet)).calls.map(\.isEstimated) == [false], "つながる前の失敗には、費用がかからない")
    }

    /// 3 回目のレビュー。キャッシュに当たっていないのに、切れた呼び出しだけを安く数えると、上限が効かない
    @Test(arguments: [true, false])
    func 切れた呼び出しはキャッシュに当たっていないなら書き込みとして数える(isHit: Bool) async throws {
        let server = FakeCueOpenAI.server(maxRetries: 0) { count, _ in count == 4 ? .init(steps: [.created]) : .answer(usage: isHit && count > 1 ? (read: 90_000, write: 0) : (read: 0, write: 90_000)) }
        let engine = CueEngine(materials: CueMaterials(documents: [.init(title: "a.md", blocks: [.init(text: "月額は 1,200 円。")])]), client: server.client)
        var calls: [CueCall] = []
        for _ in 0..<4 { calls += await engine.run(CueRequest(context: [], utterance: "月額は")) { _ in }.calls }
        #expect(calls.map(\.isEstimated) == [false, false, false, true])
        #expect(abs(calls[3].dollars - calls[2].dollars) < 1e-9 && (calls[0].dollars > calls[3].dollars * 5) == isHit)
    }

    @Test func 最初の呼び出しの次が切れたら読み出しとして数える() async throws {
        let server = FakeCueOpenAI.server(maxRetries: 0) { count, _ in count == 2 ? .init(steps: [.created]) : .answer(usage: (read: 0, write: 90_000)) }
        let engine = CueEngine(materials: CueMaterials(documents: [.init(title: "a.md", blocks: [.init(text: "月額は 1,200 円。")])]), client: server.client)
        var calls: [CueCall] = []
        for _ in 0..<2 { calls += await engine.run(CueRequest(context: [], utterance: "月額は")) { _ in }.calls }
        #expect(calls[1].isEstimated && calls[1].usage.cacheRead == 90_000 && calls[1].usage.cacheWrite == 0)
    }

    // MARK: 一般的な知識の切り替え

    @Test(arguments: [true, false])
    func 一般的な知識を切り替えたらその場で前の指示の送信を止める(isGeneral: Bool) async throws {
        let stage = try await Stage(answers: FakeCueAnswers(ignoresCancel: true), isGeneral: !isGeneral)
        await stage.begin()
        stage.cues.ask("返金は")
        try await stage.sent(1)
        stage.settings.settings.meetingCueGeneral = isGeneral
        #expect(stage.answers.cancelled == [true])
        stage.cues.ask("解約は")
        try await stage.sent(3)
        #expect(stage.made.value.map(\.isGeneral) == [!isGeneral, isGeneral], "新しい指示で送り直す")
    }
}
