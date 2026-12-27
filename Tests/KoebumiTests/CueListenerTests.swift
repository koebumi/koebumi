import Foundation
import Testing
@testable import Koebumi

private let rate = AudioFileReader.sampleRate

private func silence(_ seconds: Double) -> [Float] { [Float](repeating: 0.0001, count: Int(seconds * Double(rate))) }

/// 番号の大きさの声。ピークが 0.05 より小さいと、認識する前に大きくされるので、それより大きくする
private func voice(_ number: Int, _ seconds: Double) -> [Float] {
    (0..<Int(seconds * Double(rate))).map { Float(number + 50) / 1000 * ($0 % 2 == 0 ? 1 : -1) }
}

/// 録音しているファイル。続きに書き足す
private final class Tape {
    private let writer: MeetingTrackWriter
    var track: MeetingTrack { writer.track }
    var count: Int { track.count }
    init(_ url: URL) throws { writer = try MeetingTrackWriter(url) }
    func append(_ samples: [Float]) throws { try writer.append(samples, at: Double(count) / Double(rate)) }
}

private struct Failure: LocalizedError { var errorDescription: String? { "認識できません" } }

private final class LoudGate: VoiceGate {
    /// 声とみなした枠の数
    let voiced: Locked<Int>
    init(_ voiced: Locked<Int> = Locked(0)) { self.voiced = voiced }
    func isVoice(_ chunk: [Float]) -> Bool {
        let isLoud = chunk.reduce(0) { max($0, abs($1)) } > 0.0005
        if isLoud { voiced.withLock { $0 += 1 } }
        return isLoud
    }
}

/// 話し終わりを決める枠を見分けている間、テストが決めるまで止まる
private final class StoppingGate: VoiceGate {
    let isArmed: Locked<Bool>, hasReached: Locked<Bool>
    private var quiet = 0
    init(_ isArmed: Locked<Bool>, _ hasReached: Locked<Bool>) { (self.isArmed, self.hasReached) = (isArmed, hasReached) }
    func isVoice(_ chunk: [Float]) -> Bool {
        let isLoud = chunk.reduce(0) { max($0, abs($1)) } > 0.0005
        quiet = isLoud ? 0 : quiet + 1
        if quiet == 15 {
            hasReached.value = true
            while isArmed.value { usleep(200) }
        }
        return isLoud
    }
}

/// 渡された音の大きさから、話した番号を返す。返事は、テストが決めるまで待たせられる
private final class FakeEars: @unchecked Sendable {
    let heard = Locked<[Int]>([])
    /// 番号ごとの、渡された声の長さ（サンプル数）の合計
    let listened = Locked<[Int: Int]>([:])
    let running = Locked((now: 0, most: 0))
    let isHeld = Locked(false)
    let isFailing = Locked(false)
    /// 返すまでの時間（ミリ秒）の範囲
    let delay = Locked(0...0)
    /// 認識に渡す設定。クラウドに送らないことを確かめる
    let providers = Locked<Set<STTProvider>>([])

    @MainActor func transcriber(_ settings: AppSettings) -> FileTranscriber {
        providers.withLock { _ = $0.insert(settings.sttProvider) }
        return FileTranscriber(recognize: { [self] audio in
            let number = Int((audio.samples.reduce(0) { max($0, abs($1)) } * 1000).rounded()) - 50
            heard.withLock { $0.append(number) }
            let length = audio.samples.count { abs($0) > 0.0005 }
            listened.withLock { $0[number, default: 0] += length }
            running.withLock { $0 = ($0.now + 1, max($0.most, $0.now + 1)) }
            defer { running.withLock { $0.now -= 1 } }
            while isHeld.value { try? await Task.sleep(for: .milliseconds(2)) }
            let wait = Int.random(in: delay.value)
            if wait > 0 { try? await Task.sleep(for: .milliseconds(wait)) }
            if isFailing.value { throw Failure() }
            return .text("発言\(number)")
        })
    }
}

/// 録音を聞いて、話し終わった発言を文にする
@MainActor @Suite struct CueListenerTests {
    @MainActor private final class Bench {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("cue-listener-\(UUID().uuidString)")
        let microphone: Tape
        let system: Tape?
        let ears = FakeEars()
        let voiced = Locked(0)
        let turn = SectionTurn()
        var settings = AppSettings()
        var engine = MeetingLiveText.Engine.local(.haas15, languages: ["ja-JP"], removesFillers: false)
        var isDictating = false
        /// 会議の時計を、録れた長さより進める
        var late = 0.0
        var heard: [CueHeard] = []
        var problems: [String?] = []
        var prepared = 0
        var recognizesWithin = 30.0
        var makeGate: (@Sendable () async -> VoiceGate)?
        /// 確定の文
        var recorded: [Utterance] = []

        init(isOnline: Bool = true) throws {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            microphone = try Tape(folder.appendingPathComponent("me.caf"))
            system = isOnline ? try Tape(folder.appendingPathComponent("others.caf")) : nil
            settings.sttProvider = .local
        }
        deinit { try? FileManager.default.removeItem(at: folder) }

        var dependencies: CueListener.Dependencies {
            .init(cues: { fatalError("使わない") }, engine: { [unowned self] _ in engine }, prepare: { [unowned self] _ in prepared += 1 },
                  transcriber: { [ears] settings, engine in ears.transcriber(CueListener.onDevice(settings, engine)) }, makeGate: makeGate ?? { [voiced] in LoudGate(voiced) },
                  tick: .milliseconds(2), recognizesWithin: recognizesWithin)
        }

        func listen(_ onHeard: @escaping (CueHeard) -> Void = { _ in }, _ onProblem: @escaping (String?) -> Void = { _ in }) throws -> CueListener {
            try CueListener(microphone: microphone.track, system: system?.track, dependencies: dependencies, settings: { [unowned self] in settings }, turn: turn,
                            isDictating: { [unowned self] in isDictating }, now: { [unowned self] in Double(microphone.count) / Double(rate) + late },
                            onHeard: { [unowned self] in
                heard.append($0)
                onHeard($0)
            }, onProblem: { [unowned self] in
                problems.append($0)
                onProblem($0)
            })
        }
        /// 答える部品と、会議につなぐ
        func begin(_ stage: MeetingCuesTests.Stage) async {
            stage.cues.begin(meeting: UUID(), kind: system == nil ? .inPerson : .online, recorded: { [unowned self] in recorded }, listen: { [unowned self] in try listen($0, $1) })
            await MeetingCuesTests.wait { stage.cues.preparation != .reading }
        }

        func feed(_ me: [Float], _ others: [Float]? = nil) throws {
            if let system { try system.append(others ?? silence(Double(me.count) / Double(rate))) }
            try microphone.append(me)
        }
        /// 相手が 1 秒話して、1 秒黙る
        func others(_ number: Int) throws { try feed(silence(2), voice(number, 1) + silence(1)) }
        /// 声を、合わせて seconds 秒まで聞いた
        func hasListened(_ seconds: Double) -> Bool { Double(voiced.value) * SpeechEndpointer.chunkSeconds > seconds - 0.05 }
        var texts: [String] { heard.map(\.text) }
    }

    private func until(_ line: SourceLocation = #_sourceLocation, _ condition: @MainActor () -> Bool) async throws {
        await MeetingCuesTests.wait(until: condition)
        try #require(condition(), sourceLocation: line)
    }
    private func settle() async { try? await Task.sleep(for: .milliseconds(80)) }

    @Test func 話し終わった順に話し手と時刻を付けて渡す() async throws {
        let bench = try Bench()
        let listener = try bench.listen()
        defer { listener.stop() }
        try bench.feed(silence(3) + voice(12, 1) + silence(1), silence(1) + voice(11, 1) + silence(3))
        try await until { bench.heard.count == 2 }
        #expect(bench.texts == ["発言11", "発言12"] && bench.heard.map(\.speaker) == [.others, .me] && bench.heard.allSatisfy(\.isAnswerable))
        #expect(abs(bench.heard[0].start - 1) < 0.05 && abs(bench.heard[0].end - 2) < 0.05 && abs(bench.heard[1].start - 3) < 0.05)
        #expect(bench.ears.running.value.most == 1 && bench.prepared == 1 && !bench.turn.isBusy)
    }

    @Test func 途中から聞くと前の話を認識せず時刻は会議の始まりから数える() async throws {
        let bench = try Bench(isOnline: false)
        try bench.feed(voice(11, 3) + silence(2))
        let listener = try bench.listen()
        defer { listener.stop() }
        #expect(listener.start == 5)
        try bench.feed(silence(1) + voice(12, 1) + silence(1))
        try await until { bench.heard.count == 1 }
        #expect(bench.ears.heard.value == [12] && bench.heard[0].speaker == .room && abs(bench.heard[0].start - 6) < 0.05)
    }

    @Test func 確定の文と同じ認識なら順番を待ちクラウドを待つ間は待たない() async throws {
        let bench = try Bench()
        try await bench.turn.take()
        let listener = try bench.listen()
        defer { listener.stop() }
        try bench.others(11)
        await settle()
        #expect(bench.ears.heard.value.isEmpty)
        bench.turn.give()
        try await until { bench.texts == ["発言11"] && !bench.turn.isBusy }

        // 確定の文はクラウド、こちらは Apple
        bench.engine = .stream(language: "ja-JP")
        bench.settings.sttProvider = .openai
        try await bench.turn.take()
        try bench.others(12)
        try await until { bench.texts == ["発言11", "発言12"] }
        #expect(bench.ears.providers.value == [.local, .apple], "クラウドには渡さない")
        // どちらも Apple
        bench.settings.sttProvider = .apple
        try bench.others(13)
        await settle()
        #expect(bench.heard.count == 2)
        bench.turn.give()
        try await until { bench.heard.count == 3 && !bench.turn.isBusy }
    }

    @Test func 順番を待つ間に止めても順番を返す() async throws {
        let bench = try Bench()
        try await bench.turn.take()
        let listener = try bench.listen()
        try bench.others(11)
        await settle()
        listener.stop()
        bench.turn.give()
        await settle()
        #expect(!bench.turn.isBusy && bench.ears.heard.value.isEmpty)
    }

    @Test func 認識の途中で止めたら文を渡さず順番を返す() async throws {
        let bench = try Bench()
        bench.ears.isHeld.value = true
        let listener = try bench.listen()
        try bench.others(11)
        try await until { bench.ears.heard.value == [11] }
        listener.stop()
        #expect(bench.turn.isBusy, "認識が終わるまでは、確定の文と重ねない")
        bench.ears.isHeld.value = false
        try await until { !bench.turn.isBusy }
        #expect(bench.heard.isEmpty)
    }

    @Test func 音声入力の間は始めず終わったら続ける() async throws {
        let bench = try Bench()
        bench.isDictating = true
        let listener = try bench.listen()
        defer { listener.stop() }
        try bench.others(11)
        await settle()
        #expect(bench.ears.heard.value.isEmpty && !bench.turn.isBusy)
        bench.isDictating = false
        try await until { bench.texts == ["発言11"] }
    }

    @Test func 待たせるのは話し手ごとに3つまでで古いものから捨てる() async throws {
        let bench = try Bench()
        bench.isDictating = true
        let listener = try bench.listen()
        defer { listener.stop() }
        try bench.feed(voice(20, 1) + silence(9))
        for number in 11...15 { try bench.others(number) }
        try await until { listener.waiting.last?.id == 6 }
        bench.isDictating = false
        try await until { bench.heard.count == 4 }
        await settle()
        #expect(bench.texts == ["発言20", "発言13", "発言14", "発言15"])
    }

    @Test func 八秒より遅れた文は質問として扱わない() async throws {
        let bench = try Bench()
        let listener = try bench.listen()
        defer { listener.stop() }
        bench.late = 8
        try bench.others(11)
        try await until { bench.heard.count == 1 }
        #expect(!bench.heard[0].isAnswerable)
        bench.late = 5
        try bench.others(12)
        try await until { bench.heard.count == 2 }
        #expect(bench.heard[1].isAnswerable)
    }

    @Test func 三回続けて失敗したら理由を1つ出し次の成功で消す() async throws {
        let bench = try Bench()
        bench.ears.isFailing.value = true
        let listener = try bench.listen()
        defer { listener.stop() }
        for count in 1...5 {
            try bench.others(10 + count)
            try await until { bench.ears.heard.value.count == count && !bench.turn.isBusy }
            #expect(bench.problems == (count < 3 ? [] : ["認識できません"]))
        }
        bench.ears.isFailing.value = false
        try bench.others(16)
        try await until { bench.texts == ["発言16"] && bench.problems == ["認識できません", nil] }
    }

    @Test func エンジンを替えたら失敗を数え直し理由を消す() async throws {
        let bench = try Bench()
        bench.ears.isFailing.value = true
        let listener = try bench.listen()
        defer { listener.stop() }
        for number in 11...13 {
            try bench.others(number)
            try await until { bench.ears.heard.value.last == number && !bench.turn.isBusy }
        }
        try await until { bench.problems == ["認識できません"] }
        bench.engine = .stream(language: "ja-JP")
        try await until { bench.problems == ["認識できません", nil] }
    }

    @Test func 話している途中でも区切って文にする() async throws {
        let bench = try Bench()
        let listener = try bench.listen()
        defer { listener.stop() }
        try bench.feed(silence(3), silence(1) + voice(11, 2))
        try await until { bench.hasListened(2) }
        #expect(bench.heard.isEmpty)
        await listener.catchUp(within: 60)
        #expect(bench.texts == ["発言11"] && !bench.heard[0].isAnswerable, "頼んだ側が送るので、自動では答えない")
        // 続きは、別の発言になる
        try bench.feed(silence(2), voice(12, 1) + silence(1))
        try await until { bench.texts == ["発言11", "発言12"] }
        #expect(bench.heard[1].isAnswerable && bench.heard[1].start >= bench.heard[0].end - 0.05)
    }

    @Test func 待つ発言がなければすぐ戻り間に合わなければ自動に戻す() async throws {
        let bench = try Bench()
        let listener = try bench.listen()
        defer { listener.stop() }
        try bench.feed(silence(2) + voice(20, 1))
        // マイクの終わりの 0.1 秒は、相手の音を確かめてから読む
        try await until { bench.hasListened(0.8) }
        let start = ContinuousClock.now
        await listener.catchUp(within: 60)
        #expect(start.elapsed < 30 && bench.heard.isEmpty, "自分の話は待たない")
        bench.ears.isHeld.value = true
        // すぐ後に相手が話すと、自分の話の終わりが無音になる
        try bench.feed(silence(1))
        try bench.others(11)
        try await until { bench.hasListened(2) && bench.ears.heard.value == [20] }
        await listener.catchUp(within: 0.1)
        #expect(bench.heard.isEmpty)
        bench.ears.isHeld.value = false
        try await until { bench.heard.contains { $0.text == "発言11" } }
        #expect(bench.heard.first { $0.speaker == .others }?.isAnswerable == true)
    }

    // MARK: 1 回目のレビューの指摘

    /// 同時に話すと、回り込みを消すために、自分の声の一部が無音になる。言葉の抜けた文で、逆の意味にしない
    @Test func 一部を無音にした自分の発言は使わず確定の文が届いたら全文を使う() async throws {
        let bench = try Bench(), stage = try await MeetingCuesTests.Stage()
        await bench.begin(stage)
        // 自分が 1〜5 秒に話す間に、相手が 2〜3 秒に相づちを打つ。自分の 8 秒からの話は、相手と重ならない。12 秒からの返事は、相手の声の余韻に頭がかかる
        try bench.feed(silence(1) + voice(20, 4) + silence(3) + voice(21, 1) + silence(3) + voice(22, 1) + silence(2),
                       silence(2) + voice(11, 1) + silence(8) + voice(12, 1) + silence(3))
        try await until { bench.hasListened(6) && bench.texts.contains("発言12") }
        await settle()
        #expect(bench.texts == ["発言11", "発言21", "発言12"])
        stage.cues.ask("届く前")
        await MeetingCuesTests.wait { stage.answers.requests.contains { $0.utterance == "届く前" } }
        #expect(stage.answers.requests.last?.context.map(\.text) == ["発言11", "発言21", "発言12"])
        bench.recorded = [Utterance(id: 0, speaker: .me, start: 1, end: 5, text: "自分の全文"), Utterance(id: 1, speaker: .others, start: 2, end: 3, text: "相づち")]
        stage.cues.ask("届いた後")
        await MeetingCuesTests.wait { stage.answers.requests.contains { $0.utterance == "届いた後" } }
        #expect(stage.answers.requests.last?.context.map(\.text) == ["相づち", "自分の全文", "発言21", "発言12"])
        stage.cues.end()
    }

    /// 確定の文は、最長 20 秒で区切る。オンにした時刻は、その途中になる
    @Test func 途中でオンにしたときまたがる確定の文も1回だけ入る() async throws {
        let bench = try Bench(), stage = try await MeetingCuesTests.Stage(isOn: false)
        try bench.feed(silence(5))
        await bench.begin(stage)
        stage.cues.setOn(true)
        await MeetingCuesTests.wait { stage.cues.preparation == .ready }
        try bench.feed(silence(1) + voice(20, 1) + silence(1) + voice(21, 1) + silence(1))
        try await until { bench.texts == ["発言20", "発言21"] }
        bench.recorded = [Utterance(id: 0, speaker: .others, start: 0, end: 2, text: "前の話"), Utterance(id: 1, speaker: .me, start: 2.5, end: 7, text: "またがる話と発言20")]
        try bench.others(11)
        try await stage.sent(1)
        #expect(stage.answers.requests[0].context.map(\.text) == ["前の話", "またがる話と発言20", "発言21"] && stage.answers.requests[0].utterance == "発言11")
        stage.cues.end()
    }

    @Test(arguments: [false, true])
    func 認識が返ってこなければ順番を返し返るまで次を始めない(isStopped: Bool) async throws {
        let bench = try Bench()
        bench.recognizesWithin = 0.1
        bench.ears.isHeld.value = true
        let listener = try bench.listen()
        defer { listener.stop() }
        try bench.others(11)
        try await until { bench.ears.heard.value == [11] }
        if isStopped { listener.stop() }
        try await bench.turn.take()
        #expect(bench.ears.running.value.now == 1, "認識は、まだ返っていない")
        bench.turn.give()
        if !isStopped {
            #expect(bench.problems.count == 1)
            try bench.others(12)
            try await until { !listener.waiting.isEmpty }
            await settle()
        }
        #expect(bench.ears.heard.value == [11] && !bench.turn.isBusy)
        bench.recognizesWithin = 30
        // 遅れて返っても、返した順番を 2 回返さない
        try await bench.turn.take()
        bench.ears.isHeld.value = false
        await settle()
        #expect(bench.turn.isBusy && bench.heard.isEmpty)
        bench.turn.give()
        if !isStopped { try await until { bench.texts == ["発言12"] && bench.problems.last == .some(nil) } }
    }

    /// オフとオンを繰り返すか次の会議に移ると、CueListener は作り直される
    @Test func 返ってこない認識があれば作り直しても重ねず返ったら聞き取れない印を消す() async throws {
        let bench = try Bench(), stage = try await MeetingCuesTests.Stage()
        bench.recognizesWithin = 0.1
        bench.ears.isHeld.value = true
        await bench.begin(stage)
        try bench.others(11)
        try await until { bench.ears.heard.value == [11] }
        for number in 12...14 {
            if number == 14 { await bench.begin(stage) } else {
                stage.cues.setOn(false)
                stage.cues.setOn(true)
                await MeetingCuesTests.wait { stage.cues.preparation == .ready }
            }
            try bench.others(number)
            try await until { !bench.turn.isBusy && stage.cues.hearingProblem != nil }
            await settle()
        }
        #expect(bench.ears.heard.value == [11] && stage.cues.hearingProblem != nil, "作り直しても、理由は出したままにする")
        bench.recognizesWithin = 30
        // 待っている発言を文にする前に、印が消える
        bench.isDictating = true
        bench.ears.isHeld.value = false
        try await until { stage.cues.hearingProblem == nil }
        #expect(bench.ears.heard.value == [11] && bench.heard.isEmpty)
        bench.isDictating = false
        try await until { bench.texts == ["発言14"] }
        #expect(bench.ears.running.value.most == 1)
        stage.cues.end()
    }

    /// 話し終わりを決めている最中に押す。どちらが先に戻っても、その発言に答える
    @Test func 話し終わる瞬間に押しても最後の発言に答える() async throws {
        for _ in 0..<30 {
            let bench = try Bench(isOnline: false), stage = try await MeetingCuesTests.Stage(catchesUpWithin: 60)
            let isArmed = Locked(false), hasReached = Locked(false)
            bench.makeGate = { StoppingGate(isArmed, hasReached) }
            await bench.begin(stage)
            try bench.feed(voice(11, 0.5) + silence(1))
            try await until { bench.texts == ["発言11"] }
            (hasReached.value, isArmed.value) = (false, true)
            try bench.feed(voice(12, 0.5) + silence(0.6))
            try await until { hasReached.value }
            stage.cues.answerNow()
            await Task.yield()
            isArmed.value = false
            try await stage.sent(1)
            #expect(stage.answers.requests.map(\.utterance) == ["発言12"])
            stage.cues.end()
        }
    }

    @Test func 初めの話の途中でも押せて待つ間は資料を温めない() async throws {
        let bench = try Bench(), stage = try await MeetingCuesTests.Stage(catchesUpWithin: 60)
        await bench.begin(stage)
        try bench.feed(silence(1) + voice(20, 1))
        try await until { bench.hasListened(0.8) }
        await settle()
        #expect(!stage.cues.hasTalk, "自分の話の途中では、答える話がない")
        // 自分の話は続いたまま、相手が話し始める。自分の話は、無音にした所があるので届かない
        try bench.feed(silence(3), voice(11, 3))
        try await until { bench.hasListened(3.8) }
        await settle()
        #expect(stage.cues.hasTalk && bench.heard.isEmpty)
        stage.cues.answerNow()
        try await stage.sent(1)
        await settle()
        #expect(stage.answers.requests.map(\.utterance) == ["発言11"] && stage.answers.warms.value == 0)
        stage.cues.end()
        #expect(!stage.cues.hasTalk)
    }

    @Test func 声の見分け方は2人分を同時に読み込む() async throws {
        let bench = try Bench(), loading = Locked((now: 0, most: 0))
        bench.makeGate = {
            loading.withLock { $0 = ($0.now + 1, max($0.most, $0.now + 1)) }
            try? await Task.sleep(for: .milliseconds(200))
            loading.withLock { $0.now -= 1 }
            return LoudGate()
        }
        let listener = try bench.listen()
        defer { listener.stop() }
        try bench.others(11)
        try await until { bench.texts == ["発言11"] }
        #expect(loading.value.most == 2)
    }

    // MARK: 答える部品と会議につなぐ

    @Test func オンの間だけ聞き途中でオンにしたら確定の文で前の話を補う() async throws {
        let bench = try Bench(), stage = try await MeetingCuesTests.Stage(isOn: false)
        var made = 0
        var recorded = [Utterance(id: 1, speaker: .others, start: 0, end: 2, text: "前の話"), Utterance(id: 2, speaker: .me, start: 3, end: 4, text: "はい")]
        try bench.feed(silence(5))
        stage.cues.begin(meeting: UUID(), kind: .online, recorded: { recorded }, listen: { onHeard, onProblem in
            made += 1
            return try bench.listen(onHeard, onProblem)
        })
        await settle()
        #expect(made == 0, "オフの間は、音も読まない")
        stage.cues.setOn(true)
        await MeetingCuesTests.wait { stage.cues.preparation == .ready }
        #expect(made == 1 && stage.cues.hasTalk)
        // 聞いた発言と同じ所の確定の文が、後から届く
        recorded.append(Utterance(id: 3, speaker: .others, start: 4.9, end: 6.4, text: "同じ話の確定の文"))
        try bench.feed(silence(3), silence(0.2) + voice(11, 1.2) + silence(1.6))
        try await stage.sent(1)
        #expect(stage.answers.requests[0].utterance == "発言11" && stage.answers.requests[0].context.map(\.text) == ["前の話", "はい"])
        stage.cues.setOn(false)
        try bench.others(12)
        await settle()
        #expect(bench.ears.heard.value == [11])
        stage.cues.end()
    }

    @Test(arguments: [true, false])
    func 今の話から答えるは話の途中の文を待ち2回押しても1件だけ送る(isInTime: Bool) async throws {
        let bench = try Bench(), stage = try await MeetingCuesTests.Stage(catchesUpWithin: isInTime ? 60 : 0.3)
        await bench.begin(stage)
        if isInTime {
            try bench.feed(silence(2), voice(12, 2))
        } else {
            // 話の途中の文が間に合わなければ、既に文になっている発言で答える
            try bench.others(11)
            try await stage.sent(1)
            try await until { !bench.turn.isBusy }
            stage.answers.answer(0, .none)
            bench.ears.isHeld.value = true
            try bench.feed(silence(2), voice(12, 2))
        }
        try await until { bench.hasListened(isInTime ? 2 : 3) }
        stage.cues.answerNow()
        stage.cues.answerNow()
        #expect(stage.cues.isCatchingUp)
        let before = isInTime ? 0 : 1
        try await stage.sent(before + 1)
        await settle()
        #expect(stage.answers.requests.count == before + 1 && !stage.cues.isCatchingUp)
        #expect(stage.answers.requests.last?.utterance == (isInTime ? "発言12" : "発言11") && stage.answers.requests.last?.kind == .manual)
        bench.ears.isHeld.value = true
        try bench.feed(silence(2), voice(13, 2))
        try await until { bench.hasListened(isInTime ? 4 : 5) }
        // 待っている間に止めたら、送らない
        stage.cues.answerNow()
        stage.cues.end()
        bench.ears.isHeld.value = false
        await settle()
        #expect(stage.answers.requests.count == before + 1 && !stage.cues.isCatchingUp)
    }
}

/// でたらめな順に、話す・待つ・オンオフ・止める・次の会議・エンジンの変更・音声入力をして、守ることを確かめる
@MainActor @Suite(.serialized) struct CueListenerRandomTests {
    private struct Dice: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    /// 会議 1 つの録音。声の番号は、会議をまたいで 1 つずつ増える
    @MainActor private final class Meeting {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("cue-listener-\(UUID().uuidString)")
        let microphone: Tape, system: Tape
        var numbers: Set<Int> = []
        init() throws {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            microphone = try Tape(folder.appendingPathComponent("me.caf"))
            system = try Tape(folder.appendingPathComponent("others.caf"))
        }
        deinit { try? FileManager.default.removeItem(at: folder) }
    }

    @Test(arguments: 1...6)
    func どんな順でも守る(seed: Int) async throws {
        var dice = Dice(state: UInt64(seed)), number = 10, heardCount = 0
        let ears = FakeEars(), turn = SectionTurn()
        ears.delay.value = 0...6
        let stage = try await MeetingCuesTests.Stage(automaticLimit: 100_000, totalLimit: 100_000)
        let cues = stage.cues!
        var settings = AppSettings(), isDictating = false, isOn = true, isActive = false, problems: [String] = []
        var engine = MeetingLiveText.Engine.local(.haas15, languages: ["ja-JP"], removesFillers: false)
        settings.sttProvider = .local
        var meeting = try Meeting(), spoken: [Int: Int] = [:]
        weak var listener: CueListener?
        func begin() throws {
            let new = try Meeting()
            meeting = new
            isActive = true
            cues.begin(meeting: UUID(), kind: .online, listen: { onHeard, onProblem in
                var ends: [Double] = []
                let made = try CueListener(microphone: new.microphone.track, system: new.system.track, dependencies: .init(cues: { cues }, engine: { _ in engine }, transcriber: { ears.transcriber(CueListener.onDevice($0, $1)) },
                                                                                                          makeGate: { LoudGate() }, tick: .milliseconds(1)),
                                       settings: { settings }, turn: turn, isDictating: { isDictating }, now: { Double(new.microphone.count) / Double(rate) }, onHeard: { heard in
                    heardCount += 1
                    if new !== meeting || !isActive || !isOn { problems.append("止めた後に渡した") }
                    if !new.numbers.contains(Int(heard.text.dropFirst(2)) ?? 0) { problems.append("別の会議の発言 \(heard.text)") }
                    if let last = ends.last, heard.end < last - 0.6 { problems.append("順番が違う \(heard.end) \(last)") }
                    ends.append(heard.end)
                    onHeard(heard)
                }, onProblem: onProblem)
                listener = made
                return made
            })
        }
        try begin()
        var steps = 0
        // Mac が混んでいて進まないときは、確かめられる数になるまで続ける
        while steps < 250 || (min(heardCount, ears.heard.value.count) <= 10 && steps < 3000) {
            steps += 1
            // 止まったままでは、何も確かめられない
            if !isOn, Int.random(in: 0..<4, using: &dice) == 0 {
                isOn = true
                cues.setOn(true)
            }
            if isDictating, Int.random(in: 0..<4, using: &dice) == 0 { isDictating = false }
            if ears.isFailing.value, Int.random(in: 0..<4, using: &dice) == 0 { ears.isFailing.value = false }
            if !isActive, Int.random(in: 0..<4, using: &dice) == 0 { try begin() }
            switch Int.random(in: 0..<100, using: &dice) {
            case 0..<50:
                // どちらかが話して黙る。ときどき、2 人の声が重なる
                guard isActive else { continue }
                let first = number, isMine = Bool.random(using: &dice), overlaps = Int.random(in: 0..<5, using: &dice) == 0
                number += 2
                let length = Double.random(in: 0.3...1.5, using: &dice), a = voice(first, length) + silence(0.7), b = overlaps ? voice(first + 1, length) + silence(0.7) : silence(length + 0.7)
                meeting.numbers.formUnion([first, first + 1])
                (spoken[first], spoken[first + 1]) = (voice(first, length).count, voice(first, length).count)
                try meeting.system.append(isMine ? b : a)
                try meeting.microphone.append(isMine ? a : b)
            case 50..<54: if isActive { cues.answerNow() }
            case 54..<58: isDictating.toggle()
            case 58..<62:
                isOn.toggle()
                cues.setOn(isOn)
            case 62..<64:
                cues.end()
                isActive = false
            case 64..<67: try begin()
            case 67..<71:
                switch Int.random(in: 0..<3, using: &dice) {
                case 0: (engine, settings.sttProvider) = (.local(.haas15, languages: ["ja-JP"], removesFillers: false), .local)
                case 1: (engine, settings.sttProvider) = (.stream(language: "ja-JP"), .apple)
                default: (engine, settings.sttProvider) = (.stream(language: "ja-JP"), .openai)
                }
            case 71..<74: ears.isFailing.value.toggle()
            case 74..<80:
                // 確定の文が、順番を取る
                Task {
                    guard (try? await turn.take()) != nil else { return }
                    try? await Task.sleep(for: .milliseconds(5))
                    turn.give()
                }
            case 80..<86:
                // Mac が混んでいても、聞き終わるところまで進むことがあるようにする
                guard isActive, isOn, !isDictating else { continue }
                let before = ears.heard.value.count, isWaiting = !(listener?.waiting.isEmpty ?? true)
                await MeetingCuesTests.wait(isWaiting ? 5 : 0.3) { ears.heard.value.count > before && ears.running.value.now == 0 }
            default: try await Task.sleep(for: .milliseconds(Int.random(in: 1...30, using: &dice)))
            }
            for speaker in [Utterance.Speaker.me, .others] where (listener?.waiting.filter { $0.speaker == speaker }.count ?? 0) > 3 { problems.append("待ちが 3 を超えた") }
            // 送ったものは、すぐに終わらせる
            for (index, call) in stage.answers.calls.value.enumerated() where call.reply != nil { stage.answers.answer(index, .none) }
            if !problems.isEmpty { break }
        }
        #expect(problems.isEmpty, "種 \(seed): \(Set(problems).sorted())")
        // 同時に話した 2 人の番号は、奇数と偶数の組にしてある
        for request in stage.answers.requests {
            let order = request.context.compactMap { Int($0.text.dropFirst(2)) }.map { $0 / 2 }
            #expect(order == order.sorted(), "会話の順番が違う \(order)")
        }
        let all = ears.heard.value
        // 「今の話から答える」で、1 つの声を 2 つに分けることはある
        #expect(ears.listened.value.allSatisfy { $1 <= spoken[$0] ?? 0 }, "同じ音を 2 回認識した")
        #expect(!ears.providers.value.contains(.openai), "クラウドに渡した")
        #expect(heardCount > 10 && all.count > 10, "確かめたことにならない: 渡した文 \(heardCount)、認識 \(all.count)")
        cues.end()
        ears.isFailing.value = false
        await MeetingCuesTests.wait { !turn.isBusy && ears.running.value.now == 0 }
        #expect(!turn.isBusy)
    }
}
