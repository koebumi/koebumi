import Foundation
import Testing
@testable import Koebumi

private let rate = AudioFileReader.sampleRate

/// 番号の大きさの声を、seconds 秒
private func voice(_ number: Int, _ seconds: Double) -> [Float] {
    (0..<Int(seconds * Double(rate))).map { Float(number) / 10 * sin(Float($0) * 0.2) }
}

private func silence(_ seconds: Double) -> [Float] { [Float](repeating: 0.0001, count: Int(seconds * Double(rate))) }

private struct Failure: Error {}

/// 作った音声を、流した分だけ録れたことにする
private final class LiveCapture: MeetingCapture, @unchecked Sendable {
    private let clock = Locked<TimeInterval>(0)
    private let deliver = Locked<(@Sendable (MeetingChannel, [Float], TimeInterval) -> Void)?>(nil)

    var now: TimeInterval { clock.value }
    var isOtherAppPlaying: Bool { false }
    func selectMicrophone(_ uid: String?) {}
    func start(_ kind: Meeting.Kind, deliver: @escaping @Sendable (MeetingChannel, [Float], TimeInterval) -> Void) async throws {
        clock.value = 0
        self.deliver.value = deliver
    }
    func stop() async { deliver.value = nil }

    func feed(_ microphone: [Float], _ system: [Float]) {
        let start = clock.value
        for i in stride(from: 0, to: microphone.count, by: 1600) {
            let end = min(i + 1600, microphone.count), time = start + Double(i) / Double(rate)
            deliver.value?(.system, Array(system[i..<end]), time)
            deliver.value?(.microphone, Array(microphone[i..<end]), time)
            clock.value = start + Double(end) / Double(rate)
        }
    }
}

/// 流した音声を覚えておき、結果はテストから渡す
private final class FakeStream: LiveSpeechStream, @unchecked Sendable {
    let samples = Locked<[Float]>([])
    let isStopped = Locked(false)
    let result: @Sendable (LiveSpeechResult) -> Void
    let end: @Sendable () -> Void

    init(_ result: @escaping @Sendable (LiveSpeechResult) -> Void, _ end: @escaping @Sendable () -> Void) { (self.result, self.end) = (result, end) }
    func append(_ samples: [Float]) { self.samples.withLock { $0 += samples } }
    func stop() { isStopped.value = true }

    func say(_ words: [(String, Double, Double)], isFinal: Bool = false) {
        result(LiveSpeechResult(start: words[0].1, end: words[words.count - 1].2, words: words.map { TimedText(text: $0.0, start: $0.1, end: $0.2) }, isFinal: isFinal))
    }
}

/// 作った認識を順に覚えておく
private final class FakeStreams: @unchecked Sendable {
    let made = Locked<[FakeStream]>([])
    /// 作るときに起こす失敗。先頭から 1 つずつ使う
    let failures = Locked<[Error]>([])
    let attempts = Locked(0)
    var make: StreamDraftTrack.Make {
        { result, end in
            self.attempts.withLock { $0 += 1 }
            if let error = self.failures.withLock({ $0.isEmpty ? nil : $0.removeFirst() }) { throw error }
            let stream = FakeStream(result, end)
            self.made.withLock { $0.append(stream) }
            return stream
        }
    }
}

@MainActor
private func wait(_ condition: () -> Bool) async -> Bool {
    for _ in 0..<1000 {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return false
}

// MARK: - 仮の文の置き換え

@Suite struct DraftListTests {
    private func list(_ spans: DraftSpan...) -> DraftList {
        var list = DraftList()
        list.set(spans)
        return list
    }

    @Test func theFinalTextRemovesTheDraftItCovers() {
        var list = list(DraftSpan(id: 1, start: 1, end: 5, text: "おはようございます"), DraftSpan(id: 2, start: 8, end: 9, text: "次です"))
        #expect(list.confirm(until: 5.8, text: "おはようございます。") == .whole)
        #expect(list.spans.map(\.id) == [2])
    }

    @Test func onlyTheUnconfirmedRestStays() {
        var list = list(DraftSpan(id: 1, start: 1, end: 12, text: "資料は私が作ります。そのあと、佐藤さんに見て"))
        #expect(list.confirm(until: 6, text: "資料は、わたしが作ります。") == .split(id: 1, text: "そのあと、佐藤さんに見て"))
        #expect(list.spans == [DraftSpan(id: 1, start: 6, end: 12, text: "そのあと、佐藤さんに見て")])
    }

    @Test func aRowThatCannotBeCutStaysUntilTheNextRecognition() {
        var list = list(DraftSpan(id: 1, start: 1, end: 12, text: "まったく違う文が聞こえました"))
        #expect(list.confirm(until: 6, text: "資料は私が作ります。") == .split(id: 1, text: nil))
        #expect(list.spans.map(\.text) == ["まったく違う文が聞こえました"])
    }

    /// 語の時刻があれば、その時刻で切る。語の途中では切らない
    @Test func wordsAreCutByTime() {
        let words = [("資料は", 1.0, 2.0), ("作ります。", 2.0, 4.0), ("次に", 4.0, 5.0)].map { TimedText(text: $0.0, start: $0.1, end: $0.2) }
        var list = list(DraftSpan(id: 1, start: 1, end: 5, text: "資料は作ります。次に", words: words))
        #expect(list.confirm(until: 3.5, text: "違う字の文") == .split(id: 1, text: "次に"))
        #expect(list.spans.map(\.start) == [4])
    }

    /// 声ではなかったと分かったら、文なしで済んだことだけが届く
    @Test func aDraftOfNoiseIsRemoved() {
        var list = list(DraftSpan(id: 1, start: 1, end: 2, text: "ご視聴ありがとうございました"))
        list.confirm(until: 0.5, text: nil)
        #expect(list.spans.count == 1)
        list.confirm(until: 5, text: nil)
        #expect(list.spans.isEmpty)
    }

    @Test func confirmingTwiceOrBackwardsChangesNothing() {
        var list = list(DraftSpan(id: 1, start: 10, end: 12, text: "続き"))
        list.confirm(until: 9.9, text: "前の文")
        list.confirm(until: 4, text: "もっと前の文")
        #expect(list.spans.map(\.text) == ["続き"])
    }

    /// 確定の文が届かないまま話し続けても、増え続けない
    @Test func theOldestIsDroppedOverTheLimit() {
        var list = DraftList()
        for i in 0..<100 { list.set(DraftSpan(id: i, start: Double(i) * 20, end: Double(i) * 20 + 19, text: String(repeating: "あ", count: 100))) }
        #expect(list.spans.reduce(0) { $0 + $1.text.count } == DraftList.maxLetters && list.spans.last?.id == 99)
    }
}

@Suite struct DraftTextTests {
    @Test(arguments: [
        ("今日は大変楽しかったです。明日", "きょうは大変楽しかったです", "明日"),
        ("今日は楽しかった", "今日は楽しかった。", ""),
        ("Let’s start. Next item", "Lets start", "Next item"),
        ("はい。「次」へ", "はい", "「次」へ"),
    ]) func theRestIsFoundAcrossDifferentSpellings(_ text: String, _ head: String, _ rest: String) {
        #expect(DraftText.remainder(of: text, after: head) == rest)
    }

    @Test func unrelatedTextHasNoRest() { #expect(DraftText.remainder(of: "まったく別の話", after: "資料は私が作ります") == nil) }

    @Test func marksAloneDoNotRewriteTheRow() {
        var text = DraftStabilizer()
        text.receive("自爆テロ犯は、")
        text.receive("自爆テロ犯は")
        #expect(text.text == "自爆テロ犯は、" && text.fixed == 6)
    }

    /// 2 回続けて同じだったところは変えず、後ろだけを変える
    @Test func whatWasHeardTwiceStays() {
        var text = DraftStabilizer()
        for new in ["来週の会議の資料は私が", "来週の会議の資料は私が作り", "来週の会議の資料はわたしが作ります。"] { text.receive(new) }
        #expect(text.text == "来週の会議の資料は私が作ります。")
    }

    @Test func aCompletelyDifferentResultReplacesTheRow() {
        var text = DraftStabilizer()
        for new in ["ご視聴ありがとう", "ご視聴ありがとう", "資料は私が作ります"] { text.receive(new) }
        #expect(text.text == "資料は私が作ります")
    }
}

// MARK: - 音

@Suite struct LiveAudioTests {
    @Test func aVoiceIsFoundWithoutListeningAhead() {
        var detector = LiveVoice(), noise = SystemRandomNumberGenerator()
        let heard = detector.append((0..<5 * rate).map { _ in Float.random(in: -0.002...0.002, using: &noise) })
        #expect(heard.isEmpty)
        let frames = detector.append(voice(2, 0.5))
        #expect((frames.first ?? 0) < 5 * rate + 1000 && frames.count > 40)
        // 大きい声が続いた後の、小さい声も落とさない
        _ = detector.append(voice(8, 20))
        let quiet = detector.append(voice(1, 1).map { $0 * 0.3 })
        #expect(quiet.count > 90)
    }

    /// この Mac の音が鳴っている間と、その前後のマイクを無音にする
    @Test func theMicrophoneIsSilentWhileTheMacPlays() {
        var gate = LiveEchoGate()
        gate.hear(silence(1) + voice(3, 1) + silence(3))
        var microphone = voice(5, 5)
        gate.close(&microphone, at: 0)
        let open = microphone.indices.filter { microphone[$0] != 0 }.map { Double($0) / Double(rate) }
        #expect(open.contains { $0 < 0.89 } && open.contains { $0 > 1 + 1 + gate.after + 0.02 })
        #expect(!open.contains { $0 > 0.91 && $0 < 2 + gate.after })
    }
}

// MARK: - この Mac のモデル

@Suite struct LocalDraftTrackTests {
    private func track() -> LocalDraftTrack {
        var id = 0
        return LocalDraftTrack(from: 0) { id += 1; return id }
    }

    private func next(_ track: inout LocalDraftTrack) throws -> LocalDraftTrack.Request {
        let request = track.request()
        return try #require(request)
    }

    private func answer(_ track: inout LocalDraftTrack, _ text: String) throws { track.receive(text, for: try next(&track)) }

    @Test func recognizesAgainOnlyWithNewVoice() throws {
        var track = track()
        track.append(silence(3))
        let none = track.request()
        #expect(none == nil)
        track.append(voice(2, 0.6))
        let first = try next(&track)
        track.receive("資料は", for: first)
        let again = track.request()
        #expect(again == nil && track.list.spans.map(\.text) == ["資料は"] && abs(track.list.spans[0].start - 3) < 0.1)
        track.append(voice(2, 0.5))
        try answer(&track, "資料は私が")
        #expect(track.list.spans.map(\.text) == ["資料は私が"])
    }

    @Test func aPauseStartsANewRow() throws {
        var track = track()
        for text in ["一つ目", "二つ目"] {
            track.append(voice(2, 1) + silence(2))
            try answer(&track, text)
        }
        #expect(track.list.spans.map(\.text) == ["一つ目", "二つ目"])
    }

    /// 認識している間に確定の文が届いたら、その結果は使わない。続きは、次の認識で出す
    @Test func aResultOlderThanTheFinalTextIsIgnored() throws {
        var track = track()
        track.append(voice(2, 4))
        try answer(&track, "資料は私が作ります")
        track.append(voice(2, 4))
        let old = try next(&track)
        track.confirm(until: 4, text: "資料は私が作ります。")
        track.receive("資料は私が作ります。次に", for: old)
        #expect(track.list.spans.isEmpty)
        let next = try next(&track)
        #expect(next.range.lowerBound == 4 * rate)
        track.receive("次に", for: next)
        #expect(track.list.spans.map(\.text) == ["次に"])
    }

    /// 確定の文が来ないまま話し続けても、認識する長さと、ためる音声が増え続けない
    @Test func aLongSpeechIsCutWithoutTheFinalText() throws {
        var track = track(), longest = 0
        for i in 0..<100 {
            track.append(voice(2, 1))
            guard let request = track.request() else { continue }
            longest = max(longest, request.samples.count)
            track.receive(String((0...i).map { Character(UnicodeScalar(0x4E00 + $0)!) }.suffix(20)), for: request)
        }
        #expect(longest <= 21 * rate && track.list.spans.count > 3)
        // 音声入力の間など、認識できないとき
        for _ in 0..<100 { track.append(voice(2, 1)) }
        let last = try next(&track)
        #expect(last.samples.count <= 41 * rate)
    }
}

// MARK: - 流す認識

@MainActor
@Suite struct StreamDraftTrackTests {
    private func track(_ streams: FakeStreams, from position: TimeInterval = 0) -> StreamDraftTrack {
        var id = 0
        let track = StreamDraftTrack(from: position, isUnspaced: true, makeID: { id += 1; return id }, make: streams.make)
        track.retryDelay = { _ in 1 }
        return track
    }

    @Test func rewrittenResultsKeepTheSameRow() async throws {
        let streams = FakeStreams(), track = track(streams, from: 10)
        track.append(voice(2, 3))
        #expect(await wait { streams.made.value.first?.samples.value.count == 3 * rate })
        let stream = streams.made.value[0]
        stream.say([("資料", 0, 1)])
        stream.say([("資料は", 0, 1), ("私が", 1, 2)])
        #expect(await wait { track.list.spans.map(\.text) == ["資料は私が"] })
        #expect(track.list.spans[0].id == 1 && abs(track.list.spans[0].start - 10) < 0.1)
        track.confirm(until: 11, text: "資料は")
        #expect(track.list.spans.map(\.text) == ["私が"] && track.list.spans[0].id == 1)
        // 確定した後で届いた書き直しに、確定したところが入っていても、2 回は出さない
        stream.say([("資料は", 0, 1), ("私が", 1, 2), ("作る", 2, 3)], isFinal: true)
        #expect(await wait { track.list.spans.map(\.text) == ["私が作る"] })
        track.confirm(until: 20, text: nil)
        #expect(track.list.spans.isEmpty)
    }

    /// 黙った後の初めの語は、黙っていた時間も含めた時刻で届く
    @Test func theRowStartsWhereTheVoiceStarts() async throws {
        let streams = FakeStreams(), track = track(streams)
        track.append(silence(4) + voice(2, 1))
        #expect(await wait { !streams.made.value.isEmpty })
        streams.made.value[0].say([("はい", 0, 5)])
        #expect(await wait { !track.list.spans.isEmpty })
        #expect(abs(track.list.spans[0].start - 4) < 0.1)
    }

    /// 無音のところから返ってきた字を、黙っている人の文にしない
    @Test func lettersWithoutAVoiceAreDropped() async throws {
        let streams = FakeStreams(), track = track(streams)
        track.append(silence(9))
        #expect(await wait { streams.made.value.first?.samples.value.isEmpty == false })
        streams.made.value[0].say([("あ", 0, 8.5)])
        track.append(voice(2, 1))
        streams.made.value[0].say([("はい", 8.5, 10)])
        #expect(await wait { !track.list.spans.isEmpty })
        #expect(track.list.spans.map(\.text) == ["はい"])
    }

    @Test func aStoppedRecognizerIsMadeAgainFromTheCurrentPosition() async throws {
        let streams = FakeStreams(), track = track(streams)
        track.append(voice(2, 2))
        #expect(await wait { streams.made.value.count == 1 })
        streams.made.value[0].say([("前の", 0, 1)])
        #expect(await wait { !track.list.spans.isEmpty })
        streams.made.value[0].end()
        #expect(await wait { streams.made.value[0].isStopped.value })
        for _ in 0..<3 { track.append(voice(2, 1)) }
        #expect(await wait { streams.made.value.count == 2 })
        // 止まった認識から遅れて届いた結果は使わない
        streams.made.value[0].say([("遅れた", 0, 2)])
        streams.made.value[1].say([("続き", 0, 1)])
        #expect(await wait { track.list.spans.map(\.text).joined() == "前の続き" })
        #expect(track.list.spans.last!.end > 3)
    }

    @Test func givesUpAfterFailingAgainAndAgain() async throws {
        let streams = FakeStreams(), track = track(streams)
        streams.failures.value = (0..<20).map { _ in Failure() }
        for _ in 0..<60 where !track.isOff {
            track.append(voice(2, 1))
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(track.isOff && streams.attempts.value == StreamDraftTrack.maxFailures && track.list.spans.isEmpty)
    }

    @Test func anUnsupportedLanguageIsNotTriedAgain() async throws {
        let streams = FakeStreams(), track = track(streams)
        streams.failures.value = [LiveSpeechError.unsupported]
        track.append(voice(2, 1))
        #expect(await wait { track.isOff })
        for _ in 0..<30 { track.append(voice(2, 1)) }
        #expect(streams.attempts.value == 1)
    }

    /// 部品を取ってきている間は、何度でも待つ
    @Test func waitsForTheAssets() async throws {
        let streams = FakeStreams(), track = track(streams)
        streams.failures.value = (0..<8).map { _ in LiveSpeechError.notInstalled }
        for _ in 0..<400 where streams.made.value.isEmpty {
            track.append(voice(2, 1))
            try await Task.sleep(for: .milliseconds(2))
        }
        #expect(streams.made.value.count == 1)
    }

    /// 長く使ったら、黙っているところで作り直す
    @Test func aLongUsedRecognizerIsRenewedInSilence() async throws {
        let streams = FakeStreams(), track = track(streams)
        track.renewal = 5
        track.append(voice(2, 1))
        #expect(await wait { streams.made.value.first?.samples.value.isEmpty == false })
        for _ in 0..<8 { track.append(voice(2, 1)) }
        #expect(streams.made.value.count == 1)
        for _ in 0..<6 { track.append(silence(1)) }
        #expect(await wait { streams.made.value.count == 2 })
        #expect(streams.made.value[0].isStopped.value)
    }
}

// MARK: - 会議

@MainActor
@Suite struct MeetingLiveTextTests {
    @MainActor
    private final class Bench {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("koebumi-live-\(UUID().uuidString)", isDirectory: true)
        let store: MeetingStore
        let settings = SettingsStore(preview: AppSettings())
        let capture = LiveCapture()
        let streams = FakeStreams()
        /// 仮の文の認識が返す文。大きさの番号で決める
        let drafted = Locked(0)
        /// 仮の文の認識を、終わらせずに待たせる
        let isHeld = Locked(false)
        let failsDrafts = Locked(false)
        let failsFinals = Locked(false)
        /// 確定の文の認識を、終わらせずに待たせる
        let holdsFinals = Locked(false)
        let running = Locked((now: 0, most: 0))
        var isDictating = false
        var engine: MeetingLiveText.Engine = .local(.haas15, languages: ["ja-JP"], removesFillers: false)
        /// 出した行の変化
        var changes: [String] = []
        private(set) var controller: MeetingController!

        init(live: Bool = true) {
            store = MeetingStore(root: root)
            var dependencies = MeetingController.Dependencies()
            dependencies.store = { [store] in store }
            dependencies.settings = { [settings] in settings }
            dependencies.makeCapture = { [capture] in capture }
            dependencies.makeEchoReducer = { NoEchoReducer() }
            dependencies.transcriber = { [failsFinals, holdsFinals, running] _ in
                FileTranscriber(recognize: { audio in
                    running.withLock { $0 = ($0.now + 1, max($0.most, $0.now + 1)) }
                    defer { running.withLock { $0.now -= 1 } }
                    try await Task.sleep(for: .milliseconds(5))
                    while holdsFinals.value { try await Task.sleep(for: .milliseconds(5)) }
                    if failsFinals.value { throw Failure() }
                    return .text("確定\(Int((audio.peak * 10).rounded()))")
                })
            }
            dependencies.obstacle = { _ in nil }
            dependencies.isDictating = { [weak self] in self?.isDictating ?? false }
            dependencies.turnInterval = .milliseconds(5)
            dependencies.retryDelay = { _ in 0.02 }
            dependencies.requestMicrophone = { true }
            dependencies.freeSpace = { _ in 10_000_000_000 }
            dependencies.onFinished = { _, _ in }
            if live {
                dependencies.live = MeetingLiveText.Dependencies(engine: { [weak self] _ in self?.engine ?? .stream(language: "ja-JP") }, recognize: { [drafted, isHeld, failsDrafts, running] _ in
                    { audio in
                        running.withLock { $0 = ($0.now + 1, max($0.most, $0.now + 1)) }
                        defer { running.withLock { $0.now -= 1 } }
                        drafted.withLock { $0 += 1 }
                        while isHeld.value { try await Task.sleep(for: .milliseconds(5)) }
                        if failsDrafts.value { throw Failure() }
                        return "仮\(Int((audio.peak * 10).rounded()))"
                    }
                }, stream: { [streams] _ in streams.make }, tidy: { $0 }, isLowPower: { false }, tick: .milliseconds(5))
            }
            controller = MeetingController(dependencies)
            controller.drafts.onChange = { [weak self] row, text in self?.changes.append("\(row.speaker.rawValue) \(text)") }
        }

        deinit { try? FileManager.default.removeItem(at: root) }

        func start(_ kind: Meeting.Kind = .online) async throws -> UUID {
            controller.start(kind)
            #expect(await wait { self.controller.phase != .starting })
            return try #require(controller.meetingID)
        }

        var drafts: [String] { controller.drafts.rows.map { "\($0.speaker.rawValue) \($0.line.text)" } }
        func finals(_ id: UUID) -> [String] { store.content(id).utterances.map { "\($0.speaker.rawValue) \($0.text)" } }
    }

    @Test func theDraftAppearsWhileTalkingAndIsReplacedByTheFinalText() async throws {
        let bench = Bench(), id = try await bench.start()
        bench.capture.feed(silence(2.5), silence(1) + voice(2, 1.5))
        #expect(await wait { bench.drafts == ["others 仮2"] })
        #expect(bench.finals(id).isEmpty)
        // 置き換わる瞬間に、両方が出ることも、どちらも出ないこともない
        var isBroken = false
        let watch = bench.store.objectWillChange.sink { _ in }
        bench.capture.feed(silence(10), silence(10))
        #expect(await wait {
            let count = bench.drafts.count + bench.finals(id).count
            if count != 1 { isBroken = true }
            return !bench.finals(id).isEmpty
        })
        watch.cancel()
        #expect(!isBroken && bench.finals(id) == ["others 確定2"] && bench.drafts.isEmpty)
        bench.controller.stop()
        await bench.controller.finishWork(id)
        #expect(bench.finals(id) == ["others 確定2"], "仮の文は保存しない")
    }

    /// 相手の音が鳴っている間は、マイクに声が入っていても、「自分」の仮の文にしない
    @Test func theOthersNeverAppearAsMe() async throws {
        let bench = Bench(), id = try await bench.start()
        bench.capture.feed(silence(1) + voice(3, 4), silence(1) + voice(5, 4))
        #expect(await wait { bench.drafts == ["others 仮5"] })
        bench.capture.feed(silence(2) + voice(4, 1.5), silence(3.5))
        #expect(await wait { bench.drafts.contains("me 仮4") })
        #expect(!bench.changes.contains("me 仮3"))
        bench.controller.stop()
        await bench.controller.finishWork(id)
        #expect(bench.finals(id).contains("me 確定3"), "確定の文は、門を通さない")
    }

    @Test func anInPersonMeetingHasOneSpeaker() async throws {
        let bench = Bench()
        _ = try await bench.start(.inPerson)
        bench.capture.feed(silence(1) + voice(2, 1), silence(2))
        #expect(await wait { bench.drafts == ["room 仮2"] })
        bench.controller.stop()
        #expect(bench.drafts.isEmpty)
    }

    @Test func dictationComesFirst() async throws {
        let bench = Bench()
        bench.isDictating = true
        _ = try await bench.start()
        bench.capture.feed(silence(3), silence(1) + voice(2, 2))
        try await Task.sleep(for: .milliseconds(200))
        #expect(bench.drafted.value == 0)
        bench.isDictating = false
        #expect(await wait { bench.drafts == ["others 仮2"] })
        bench.controller.stop()
    }

    /// 確定の文が届かない間も出し続け、あきらめるまでの認識は増え続けない
    @Test func draftsContinueWhileTheFinalTextFails() async throws {
        let bench = Bench(), id = try await bench.start()
        bench.failsFinals.value = true
        bench.capture.feed(silence(12), silence(1) + voice(2, 1) + silence(10))
        #expect(await wait { !bench.controller.warnings.isEmpty })
        bench.capture.feed(silence(2), silence(0.5) + voice(3, 1.5))
        #expect(await wait { bench.drafts == ["others 仮2", "others 仮3"] })
        #expect(bench.finals(id).isEmpty)
        bench.controller.stop()
    }

    @Test func failingDraftsDoNotAffectTheFinalText() async throws {
        let bench = Bench(), plain = Bench(live: false)
        bench.failsDrafts.value = true
        var texts: [[String]] = []
        for bench in [bench, plain] {
            let id = try await bench.start()
            bench.capture.feed(silence(1) + voice(1, 1) + silence(18), silence(5) + voice(2, 2) + silence(3) + voice(3, 4) + silence(6))
            bench.controller.stop()
            await bench.controller.finishWork(id)
            texts.append(bench.finals(id))
            #expect(bench.store.meeting(id)?.stage == .finished && bench.drafts.isEmpty)
        }
        #expect(texts[0] == texts[1] && texts[0].count == 3)
    }

    /// 仮の文と確定の文を、同時には認識しない
    @Test func draftsAndFinalTextTakeTurns() async throws {
        let bench = Bench(), id = try await bench.start()
        for i in 0..<20 {
            bench.capture.feed(silence(1), voice(1 + i % 8, 1))
            try await Task.sleep(for: .milliseconds(30))
        }
        bench.controller.stop()
        await bench.controller.finishWork(id)
        #expect(bench.running.value.most == 1 && bench.drafted.value > 0)
    }

    /// Apple の認識を同時に 2 つ動かさない。確定の文を認識している間の音声は、終わってから渡す
    @Test func theStreamWaitsForTheFinalTextOfTheSameEngine() async throws {
        let bench = Bench()
        bench.engine = .stream(language: "ja-JP")
        bench.holdsFinals.value = true
        #expect(bench.settings.settings.sttProvider == .apple)
        _ = try await bench.start(.inPerson)
        bench.capture.feed(silence(1) + voice(2, 1) + silence(5), silence(7))
        #expect(await wait { bench.running.value.now == 1 })
        try await Task.sleep(for: .milliseconds(100))
        let heard = { bench.streams.made.value.first?.samples.value.count ?? 0 }
        let before = heard()
        bench.capture.feed(silence(2), silence(2))
        try await Task.sleep(for: .milliseconds(200))
        #expect(heard() == before)
        bench.holdsFinals.value = false
        #expect(await wait { heard() == 9 * rate })
        bench.controller.stop()
    }

    /// 止めてすぐに次の会議を始めても、前の会議の認識の結果は出ない
    @Test func theNextMeetingDoesNotShowThePreviousDraft() async throws {
        let bench = Bench()
        bench.isHeld.value = true
        let first = try await bench.start()
        bench.capture.feed(silence(3), silence(1) + voice(2, 2))
        #expect(await wait { bench.drafted.value == 1 })
        bench.controller.stop()
        let second = try await bench.start()
        #expect(first != second)
        bench.isHeld.value = false
        bench.capture.feed(silence(3), silence(1) + voice(3, 2))
        #expect(await wait { bench.drafts == ["others 仮3"] })
        #expect(!bench.changes.contains("others 仮2"))
        bench.controller.stop()
        await bench.controller.finishWork(first)
        #expect(bench.finals(first) == ["others 確定2"])
    }

    /// 録音中にエンジンを変えたら、出ている文を残して、続きから新しいほうを使う
    @Test func changingTheEngineKeepsTheText() async throws {
        let bench = Bench()
        _ = try await bench.start()
        bench.capture.feed(silence(2.5), silence(1) + voice(2, 1.5))
        #expect(await wait { bench.drafts == ["others 仮2"] })
        bench.engine = .stream(language: "ja-JP")
        #expect(await wait {
            bench.capture.feed(silence(0.1), silence(0.1))
            return bench.streams.made.value.count == 2
        })
        #expect(bench.drafts == ["others 仮2"])
        bench.controller.stop()
        #expect(bench.drafts.isEmpty)
        #expect(await wait { bench.streams.made.value.allSatisfy(\.isStopped.value) })
    }

    // MARK: 設定から選ぶ認識

    @Test func theEngineFollowsTheSettings() {
        func engine(_ change: (inout AppSettings) -> Void, isDownloaded: Bool = true) -> MeetingLiveText.Engine {
            var settings = AppSettings()
            settings.dictationLanguages = ["ja-JP"]
            change(&settings)
            return MeetingLiveText.Engine(settings) { _ in isDownloaded }
        }
        let haas = engine { $0.sttProvider = .local; $0.sttModels[STTProvider.local.rawValue] = LocalSpeechModel.haas15.rawValue }
        guard case .local(.haas15, _, _) = haas else { Issue.record("\(haas)"); return }
        #expect(engine({ $0.sttProvider = .local; $0.sttModels[STTProvider.local.rawValue] = LocalSpeechModel.haas15.rawValue }, isDownloaded: false) == .stream(language: "ja-JP"))
        // クラウドを選んでいても、仮の文のために音声を外へ送らない
        for provider in STTProvider.allCases where provider != .local { #expect(engine { $0.sttProvider = provider } == .stream(language: "ja-JP")) }
        for model in LocalSpeechModel.allCases where !model.transcribesWhileRecording {
            #expect(engine { $0.sttProvider = .local; $0.sttModels[STTProvider.local.rawValue] = model.rawValue } == .stream(language: "ja-JP"))
        }
    }

    /// テストで本物の認識を動かさないように、初めは切ってある。アプリでは使う
    @Test func onlyTheAppMakesDrafts() {
        #expect(MeetingController.Dependencies().live == nil && MeetingController.shared.makesDrafts)
    }
}

// MARK: - 並べ方

@MainActor
@Suite struct DraftItemsTests {
    private func row(_ id: Int, _ speaker: Utterance.Speaker, _ start: Double) -> Utterance { Utterance(id: id, speaker: speaker, start: start, end: start + 1, text: "文\(id)") }

    private func draw(_ utterances: [Utterance], missed: [Meeting.Missed] = [], _ show: (MeetingDrafts) -> Void) -> [String] {
        let drafts = MeetingDrafts()
        show(drafts)
        return TranscriptItem.items(TranscriptRow.rows(utterances), missed: missed, drafts: drafts.rows).map {
            switch $0 {
            case .row(let row): "\(row.id)\(row.showsSpeaker ? "*" : "")"
            case .missed: "-"
            case .draft(let row, let showsSpeaker): "仮\(row.id)\(showsSpeaker ? "*" : "")"
            }
        }
    }

    /// 仮の文は、話し始めた時刻の位置に入る。話し手の名前は、並べた後の前の行と比べて出す
    @Test func draftsAreSortedByTime() {
        let rows = [row(1, .others, 1), row(2, .others, 10), row(3, .others, 20)]
        #expect(draw(rows) { _ in } == ["1*", "2", "3"])
        #expect(draw(rows) { $0.show([DraftSpan(id: 7, start: 15, end: 16, text: "あ")], for: .me) } == ["1*", "2", "仮7*", "3*"])
        #expect(draw(rows) { $0.show([DraftSpan(id: 7, start: 25, end: 26, text: "あ")], for: .others) } == ["1*", "2", "3", "仮7"])
        #expect(draw([]) { $0.show([DraftSpan(id: 7, start: 2, end: 3, text: "あ")], for: .room) } == ["仮7"])
        #expect(draw(rows, missed: [.init(speaker: .others, start: 22, end: 24)]) { $0.show([DraftSpan(id: 7, start: 25, end: 26, text: "あ")], for: .others) } == ["1*", "2", "3", "-", "仮7*"])
    }

    /// 文だけが変わったときは、行の並びを変えない（確定した行を描き直さない）
    @Test func onlyTheChangedRowIsRedrawn() {
        let drafts = MeetingDrafts()
        drafts.show([DraftSpan(id: 1, start: 1, end: 2, text: "資料")], for: .me)
        var changes = 0
        let watch = drafts.objectWillChange.sink { changes += 1 }
        defer { watch.cancel() }
        let line = drafts.rows[0].line
        drafts.show([DraftSpan(id: 1, start: 1, end: 3, text: "資料は")], for: .me)
        #expect(changes == 0 && line.text == "資料は" && drafts.rows[0].line === line)
        drafts.show([], for: .me)
        #expect(changes == 1 && drafts.rows.isEmpty)
    }
}
