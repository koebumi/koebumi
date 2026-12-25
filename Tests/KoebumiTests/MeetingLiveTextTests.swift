import AppKit
import Combine
import Foundation
import SwiftUI
import Testing
@testable import Koebumi

private let rate = AudioFileReader.sampleRate

/// 番号の大きさの声を、seconds 秒
private func voice(_ number: Int, _ seconds: Double) -> [Float] {
    (0..<Int(seconds * Double(rate))).map { Float(number) / 10 * sin(Float($0) * 0.2) }
}

private func silence(_ seconds: Double) -> [Float] { [Float](repeating: 0.0001, count: Int(seconds * Double(rate))) }

private struct Failure: Error {}

/// 音は変えずに、回り込みの見立てだけを、テストが決めたとおりに 0.5 秒ごとに知らせる
private final class JudgingReducer: EchoReducer {
    final class Script: Sendable {
        let weight = Locked<Float>(5000), isAbsent = Locked(true), judged = Locked(0)
    }
    private let script: Script
    private var position = 0
    var onJudge: ((EchoPresence.Judgement) -> Void)?
    init(_ script: Script) { self.script = script }
    func process(microphone: [Float], system: [Float]) -> [Float] {
        for start in stride(from: position, to: position + microphone.count, by: rate / 2) {
            onJudge?(.init(range: start..<min(start + rate / 2, position + microphone.count), weight: script.weight.value, isAbsent: script.isAbsent.value))
        }
        position += microphone.count
        script.judged.value = position
        return microphone
    }
    func finish() -> [Float] { [] }
}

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
    private let changed = Locked<(@Sendable (Bool?) -> Void)?>(nil)
    func watchDevices(_ changed: @escaping @Sendable (Bool?) -> Void) {
        self.changed.value = changed
        changed(true)
    }
    func changeOutput() { changed.value?(true) }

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

    /// Apple が、確定の文の終わりを聞き落としたか、聞き間違えた。足りない分を、次の文の字で埋めない
    @Test(arguments: [("歩けと言われた時のあの隆さんの顔な。", "歩けと言われた時のあの自爆テロ犯は元首相を", 11),
                      ("歩けと言われた時のあの顔な。", "歩けと言われた時のあのほ自爆テロ犯は元首相を", 11),
                      ("資料は私が作ります。", "資料は私が作ります。次の話ですが", 9)])
    func theNextSentenceIsNotTheMissingEnd(head: String, text: String, count: Int) { #expect(DraftText.reach(of: head, in: text) == count) }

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

extension LiveAudioTests {
    private func noise(_ level: Float, _ seconds: Double, seed: UInt64 = 1) -> [Float] {
        // 一様な雑音の大きさは、幅 / √3。毎回同じ並びにする
        var state = seed
        let width = pow(10, level / 20) * Float(3).squareRoot()
        return (0..<Int(seconds * Double(rate))).map { _ in
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return (Float(state >> 40) / Float(1 << 24) * 2 - 1) * width
        }
    }

    private func open(_ system: [Float], voice: Float = 0.1) -> Double {
        var gate = LiveEchoGate()
        gate.hear(system)
        var microphone = [Float](repeating: voice, count: system.count)
        gate.close(&microphone, at: 0)
        return Double(microphone.count { $0 != 0 }) / Double(rate)
    }

    /// 相手の声が -50 dBFS より小さくても、声とみなしたところでは閉じる
    @Test func aQuietVoiceClosesTheGate() {
        let background = noise(-75, 5), quiet = noise(-53, 3)
        #expect(open(background + quiet + background, voice: 0.005) < 5 + 5 - 0.4)
    }

    /// 相手の側の小さな音（キー・消えていく音楽・呼吸・ざわめき）は、自分が普通の大きさで話していれば、閉じる理由にしない
    @Test func smallSoundsDoNotHideMyVoice() {
        let loud = noise(0, 20), quiet = noise(-54, 20)
        func gain(_ level: Float) -> Float { pow(10, level / 20) }
        let sounds: [[Float]] = [
            loud.indices.map { loud[$0] * gain($0 % 4000 < 960 ? -52 : -75) },
            loud.indices.map { i in let t = Double(i) / Double(rate); return gain(-58) * 2.4 * Float(sin(t * 2764) * exp(-3 * t.truncatingRemainder(dividingBy: 0.5))) },
            loud.indices.map { loud[$0] * gain($0 % 48000 < 16000 ? -54 : -70) },
            quiet.indices.map { quiet[$0] * gain(Float(($0 / 4800 * 7919) % 13) - 6) },
        ]
        for sound in sounds { #expect(open(sound) > 19) }
        // 相手の声なら、同時に話していても閉じる
        #expect(open(noise(-40, 5)) < 0.1)
    }

    /// 声が小さい人でも、キーの音より十分に大きければ開けておく。差が小さければ、回り込んだ相手の声かもしれないので閉じる
    @Test func aSmallVoiceIsComparedWithTheSound() {
        let keys = noise(-52, 20).enumerated().map { $0.offset % 4000 < 960 ? $0.element : $0.element * 0.07 }
        #expect(open(keys, voice: pow(10, -32 / 20)) > 19)
        #expect(open(keys, voice: pow(10, -38 / 20)) < 1)
    }

    /// 相手の側に小さな雑音が続いても、閉じたままにしない
    @Test func aSteadyNoiseLeavesTheGateOpen() {
        #expect(open(noise(-52, 20)) > 19)
    }
}

extension LiveAudioTests {
    /// 相手の音が遅れて届いても、マイクを待つのは 0.5 秒まで。その間に届けば、門を通す
    @Test func theMicrophoneWaitsHalfASecondForTheMac() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("koebumi-live-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let microphone = try MeetingTrackWriter(root.appendingPathComponent("mic.pcm")), system = try MeetingTrackWriter(root.appendingPathComponent("system.pcm"))
        let reader = try LiveAudioReader(microphone: microphone.track, system: system.track)
        func seconds(_ samples: [Float]) -> Double { Double(samples.count) / Double(rate) }
        try system.append(silence(1), at: 0)
        try microphone.append(voice(5, 1.3), at: 0)
        // 相手の 1 秒目まで届いた。鳴り始める前の 0.1 秒を除いて読む
        #expect(abs(seconds(try await reader.read().microphone) - 0.9) < 0.02)
        try system.append(voice(3, 0.2), at: 1)
        let closed = try await reader.read().microphone
        #expect(abs(seconds(closed) - 0.2) < 0.02 && closed.allSatisfy { $0 == 0 }, "遅れて届いた相手の声で、閉じる")
        // 相手の音が届かないまま。0.5 秒より前は、無音とみなして読む
        try microphone.append(voice(5, 1.7), at: 1.3)
        #expect(abs(seconds(try await reader.read().microphone) - (3 - 0.5 - 1.1)) < 0.02)
        #expect(try await reader.read().microphone.isEmpty)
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

    /// 認識できない間に話し終わった文も、後で認識する。今話しているところが先
    @Test func whatWasNotRecognizedInTimeIsRecognizedLater() throws {
        var track = track()
        track.append(voice(2, 1) + silence(2) + voice(3, 1) + silence(2) + voice(4, 1))
        try answer(&track, "三つ目")
        try answer(&track, "二つ目")
        let first = try next(&track)
        #expect(first.range.lowerBound == 0)
        track.confirm(until: 1.5, text: "一つ目")
        track.receive("一つ目", for: first)
        let none = track.request()
        #expect(none == nil && Set(track.list.spans.map(\.text)) == ["二つ目", "三つ目"])
    }

    /// 認識している間に話し終わり、次の声が始まっても、終わりまで認識する
    @Test func theEndOfARowIsRecognizedAfterTheNextOneStarts() throws {
        var track = track()
        track.append(voice(2, 1))
        let first = try next(&track)
        track.append(voice(2, 1) + silence(2) + voice(3, 1))
        track.receive("資料は", for: first)
        try answer(&track, "次の文")
        try answer(&track, "資料は私が作ります")
        #expect(Set(track.list.spans.map(\.text)) == ["資料は私が作ります", "次の文"])
        let none = track.request()
        #expect(none == nil)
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

    /// 書き直される間は、何文もつながった文が 1 語として届く。確定した文を、仮の行に残さない
    @Test func confirmedSentencesLeaveALongResult() async throws {
        let streams = FakeStreams(), track = track(streams)
        track.append(voice(2, 6) + silence(0.5) + voice(2, 6))
        #expect(await wait { !streams.made.value.isEmpty })
        let stream = streams.made.value[0]
        stream.say([("自爆テロハンは首相に向けて発砲したが球はそれたノルマン人が英国を征服した", 0, 12.5)])
        #expect(await wait { !track.list.spans.isEmpty })
        track.confirm(until: 6.2, text: "自爆テロ犯は首相に向けて発砲したが、球はそれた。")
        #expect(track.list.spans.map(\.text) == ["ノルマン人が英国を征服した"] && abs(track.list.spans[0].start - 6.5) < 0.1)
        // その後の書き直しにも、確定した文が入っている
        track.append(silence(0.5) + voice(2, 3))
        stream.say([("自爆テロハンは首相に向けて発砲したが球はそれたノルマン人が英国を征服したことが影響した魚と肉", 0, 16)])
        #expect(await wait { track.list.spans.map(\.text) == ["ノルマン人が英国を征服したことが影響した魚と肉"] })
        track.confirm(until: 12.7, text: "ノルマン人が英国を征服したことが影響した。")
        #expect(track.list.spans.map(\.text) == ["魚と肉"] && track.list.spans[0].start > 12.9)
        stream.say([("自爆テロハンは首相に向けて発砲したが球はそれた。", 0, 6), ("ノルマン人が英国を征服したことが影響した。", 6, 12.6), ("魚と肉は", 13, 16)], isFinal: true)
        #expect(await wait { track.list.spans.map(\.text) == ["魚と肉は"] })
        #expect(track.list.spans[0].id == 1)
    }

    /// 前の文を聞き落とすと、次の語の時刻に、聞き落とした長さまで含まれる
    @Test func aWordAfterAMissedSentenceStartsAtItsOwnVoice() async throws {
        let streams = FakeStreams(), track = track(streams)
        track.append(silence(2) + voice(2, 3) + silence(10) + voice(2, 1))
        #expect(await wait { !streams.made.value.isEmpty })
        streams.made.value[0].say([("病院で", 1, 16)])
        #expect(await wait { !track.list.spans.isEmpty })
        #expect(abs(track.list.spans[0].start - 15) < 0.1)
        // 次の語の声が、終わりの直前に始まっていても、そこまでは縮めない
        track.append(silence(1) + voice(2, 1))
        streams.made.value[0].say([("病院で", 1, 17.05), ("行きます", 17.05, 18)])
        #expect(await wait { track.list.spans.first?.text == "病院で行きます" })
        #expect(abs(track.list.spans[0].start - 15) < 0.1)
        // 初めの結果の終わりは、声の始まりのすぐ後のことがある
        streams.made.value[0].say([("病院", 1, 15.05)])
        #expect(await wait { track.list.spans.first?.text == "病院" })
        #expect(abs(track.list.spans[0].start - 15) < 0.1)
        // 長い文が 1 語として届いたら、間の前から話している
        track.append(silence(1) + voice(2, 1))
        streams.made.value[0].say([("短い間を挟みながら話した長い文が一度に届いた", 14, 20)])
        #expect(await wait { track.list.spans.first?.text.hasPrefix("短い") == true })
        #expect(abs(track.list.spans[0].start - 15) < 0.1)
    }

    /// Apple が前の文をもう変わらない結果にし、続きが 1 語で届いているときに、続きの途中までの確定の文が届く
    @Test func theFinalTextMayStartBeforeTheLongWord() async throws {
        let streams = FakeStreams(), track = track(streams)
        track.append(voice(2, 6) + silence(0.5) + voice(2, 5) + silence(0.5) + voice(2, 6))
        #expect(await wait { !streams.made.value.isEmpty })
        let a = "自爆テロ犯は首相に向けて発砲したが球はそれた。", b = "ノルマン人が英国を征服したことが影響した。", c = "魚と肉の値段が上がって困っている人が多い"
        streams.made.value[0].say([(a, 0, 6)], isFinal: true)
        streams.made.value[0].say([(b + c, 6, 18)])
        #expect(await wait { track.list.spans.map(\.text).joined() == a + b + c })
        track.confirm(until: 11.75, text: a + b)
        #expect(track.list.spans.map(\.text) == [c] && abs(track.list.spans[0].start - 12) < 0.1)
        // 語ごとに届き、確定した文の「。」が次の語の先頭に付いていても、残さない
        streams.made.value[0].say([(String(b.dropLast()), 6, 11.5), ("。" + c, 11.5, 18)], isFinal: true)
        try await Task.sleep(for: .milliseconds(100))
        #expect(track.list.spans.map(\.text) == [c])
    }

    /// 語の終わりが、声の始まりより 0.3 秒以内だけ早い
    @Test func aWordMayEndJustBeforeItsVoice() async throws {
        let streams = FakeStreams(), track = track(streams)
        track.append(voice(2, 2) + silence(18) + voice(2, 1))
        #expect(await wait { !streams.made.value.isEmpty })
        track.confirm(until: 5, text: nil)
        streams.made.value[0].say([("病院", 2, 19.85)])
        #expect(await wait { !track.list.spans.isEmpty })
        #expect(abs(track.list.spans[0].start - 20) < 0.1 && track.list.spans[0].end >= track.list.spans[0].start)
        track.confirm(until: 19.9, text: nil)
        #expect(track.list.spans.map(\.text) == ["病院"])
        // 語ごとに届いても、初めの字を落とさない
        streams.made.value[0].say([("病", 19, 19.88), ("院", 19.88, 20.5)])
        try await Task.sleep(for: .milliseconds(100))
        #expect(track.list.spans.map(\.text) == ["病院"])
        // 初めの字が、声よりもっと早くても落とさない。確定した「前」は付けない
        streams.made.value[0].say([("前", 0, 2), ("病", 2, 19.4), ("院", 19.4, 19.6), ("で", 19.6, 20.5)], isFinal: true)
        #expect(await wait { track.list.spans.map(\.text) == ["病院で"] })
    }

    /// 語の時刻が前の確定の文より前から始まっていても、終わりの「きます」が同じだけの文は、続きとして残す
    @Test func aSimilarEndingIsNotTheSameSentence() async throws {
        let streams = FakeStreams(), track = track(streams)
        track.append(voice(2, 3) + silence(15) + voice(2, 2))
        #expect(await wait { !streams.made.value.isEmpty })
        track.confirm(until: 3.5, text: "田中さんはテニスができます。")
        streams.made.value[0].say([("病院で行きます", 2, 19)])
        #expect(await wait { track.list.spans.map(\.text) == ["病院で行きます"] })
    }

    /// 確定した声が終わった後に始まった語は、字が似ていても次の文
    @Test(arguments: [("次の項目は売上です。", "次の項目は利益です。"), ("これは田中さんの担当です。", "鈴木さんの担当です。")])
    func aSimilarNextSentenceStays(first: String, second: String) async throws {
        let streams = FakeStreams(), track = track(streams)
        track.append(voice(2, 2) + silence(1) + voice(2, 2))
        #expect(await wait { !streams.made.value.isEmpty })
        streams.made.value[0].say([(first, 0, 2)], isFinal: true)
        // 語の始まりは、黙っていた時間も含む。句読点は、前の文のもの
        streams.made.value[0].say([("。" + second, 2, 5)])
        #expect(await wait { track.list.spans.count == 1 && track.list.spans[0].text.hasSuffix(second) || track.list.spans.count == 2 })
        track.confirm(until: 2.5, text: first)
        #expect(track.list.spans.map(\.text) == [second])
    }

    /// 最後の 1 字が分かれて届き、その終わりの時刻が、後ろの黙っている時間まで伸びていても、確定した文と一緒に消える
    @Test(arguments: [(4.8, 4.4), (5.6, 4.8), (6, 4.4), (6.5, 4.4)]) func theLastLetterDoesNotStayAlone(end: TimeInterval, position: TimeInterval) async throws {
        let streams = FakeStreams(), track = track(streams)
        track.append(silence(2) + voice(2, 2) + silence(3) + voice(2, 2))
        #expect(await wait { streams.made.value.first != nil })
        streams.made.value[0].say([("資料", 2, 2.5), ("は", 2.5, 2.7), ("私が", 2.7, 3.1), ("作りま", 3.1, 3.8), ("す", 3.8, end), ("次は", 7, 7.6), ("田中さん", 7.6, 8.4)])
        #expect(await wait { !track.list.spans.isEmpty })
        track.confirm(until: position, text: "資料は私が作ります。")
        #expect(track.list.spans.map(\.text).joined() == "次は田中さん")
    }

    /// 声ではなかったと決まった語は、終わりの時刻が後でも、続きを残さない
    @Test func nothingStaysWithoutVoice() async throws {
        let streams = FakeStreams(), track = track(streams)
        track.append(voice(2, 3) + silence(3))
        #expect(await wait { !streams.made.value.isEmpty })
        streams.made.value[0].say([("ご視聴ありがとうございました", 0, 5)])
        #expect(await wait { !track.list.spans.isEmpty })
        track.confirm(until: 3.6, text: nil)
        #expect(track.list.spans.isEmpty)
    }

    /// 認識を作り直しても、前の認識の仮の文は、確定の文が届くまで残る
    @Test func draftsOfTheStoppedRecognizerStay() async throws {
        let streams = FakeStreams(), track = track(streams)
        track.append(voice(2, 6))
        #expect(await wait { !streams.made.value.isEmpty })
        streams.made.value[0].say([("資料は私が明日までに作ります", 0, 5)])
        #expect(await wait { !track.list.spans.isEmpty })
        streams.made.value[0].end()
        #expect(await wait { streams.made.value[0].isStopped.value })
        for _ in 0..<5 { track.append(voice(2, 1)) }
        #expect(await wait { streams.made.value.count == 2 })
        streams.made.value[1].say([("次の議題", 0, 2)])
        streams.made.value[1].say([("次の議題です", 0, 2)], isFinal: true)
        #expect(await wait { track.list.spans.map(\.text).joined() == "資料は私が明日までに作ります次の議題です" })
        track.confirm(until: 5.5, text: "資料は私が明日までに作ります。")
        #expect(track.list.spans.map(\.text) == ["次の議題です"])
    }

    /// 20 秒より前から書き直されている結果は、隠して戻しても、認識し直さない部分を残す
    @Test func aLongDraftSurvivesHiding() async throws {
        let streams = FakeStreams(), track = track(streams)
        track.append(voice(2, 26))
        #expect(await wait { !streams.made.value.isEmpty })
        streams.made.value[0].say((0..<25).map { ("\($0)、", Double($0), Double($0 + 1)) })
        #expect(await wait { !track.list.spans.isEmpty })
        track.isNeeded = false
        track.append(voice(2, 1))
        track.isNeeded = true
        #expect(await wait { streams.made.value.count == 2 })
        // 戻って認識し直すのは、約 6.5 秒から
        streams.made.value[1].say([("七、", 0, 1)])
        #expect(await wait { track.list.spans.last?.text.hasSuffix("七、") == true })
        #expect(track.list.spans.map(\.text).joined().hasPrefix("0、1、2、3、4、5、"))
    }

    /// 確定の文が届かないまま会議が続いても、持っている結果が増え続けず、捨てた行に新しい番号を振らない
    @Test func resultsDoNotPileUpWithoutTheFinalText() async throws {
        let streams = FakeStreams(), track = track(streams)
        track.append(silence(0.1))
        #expect(await wait { !streams.made.value.isEmpty })
        let stream = streams.made.value[0], minute = voice(2, 3) + silence(2)
        var received = 0, most = (pieces: 0, voices: 0), times: [UInt64] = []
        // ほかのテストで混んでいても変わらないように、このスレッドが使った時間で測る
        func used() -> UInt64 { clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) / 1000 }
        track.onChange = { received += 1 }
        // 5 秒に 1 文（25 字）を 40 分
        for i in 0..<480 {
            track.append(minute)
            let start = 0.1 + Double(i) * 5
            stream.say((0..<5).map { ("五文字の語", start + Double($0) * 0.6, start + Double($0 + 1) * 0.6) }, isFinal: true)
            let before = used()
            for _ in 0..<100_000 where received == i { await Task.yield() }
            times.append(used() - before)
            #expect(received == i + 1)
            most = (max(most.pieces, track.kept.pieces), max(most.voices, track.kept.voices))
        }
        // 1 文は 25 字なので、上限は 120 文。声の範囲は 1 文に 1 つ
        #expect(most.pieces <= 122 && most.voices <= 122, "\(most)")
        #expect(track.list.spans.reduce(0) { $0 + $1.text.count } <= DraftList.maxLetters)
        #expect(track.list.spans.last!.id <= 480, "捨てた行に番号を振ると、文の数より大きくなる: \(track.list.spans.last!.id)")
        let early = times[132..<180].sorted()[24], late = times[432...].sorted()[24]
        print("40 分流したときの 1 結果: 11〜15 分 \(early) マイクロ秒、最後の 4 分 \(late) マイクロ秒")
        #expect(late < early * 2)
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

    /// 部品を取れない間は、間隔を 10 秒から 5 分まで延ばしながら、何度でも試す
    @Test func waitsLongerAndLongerForTheAssets() async throws {
        let streams = FakeStreams(), track = track(streams)
        streams.failures.value = (0..<8).map { _ in LiveSpeechError.notInstalled }
        var tried: [Int] = []
        for second in 0..<1600 where streams.made.value.isEmpty {
            track.append(silence(1))
            // 準備は別の Task で進む
            for _ in 0..<20 { await Task.yield() }
            if streams.attempts.value > tried.count {
                tried.append(second)
                try await Task.sleep(for: .milliseconds(20))
            }
        }
        #expect(streams.made.value.count == 1)
        let gaps = zip(tried.dropFirst(), tried).map { $0 - $1 }
        #expect(zip(gaps, [10, 20, 40, 80, 160, 300, 300, 300]).allSatisfy { abs($0 - $1) <= 2 } && gaps.count == 8, "\(gaps)")
    }

    /// 声が続いているのに 20 秒結果が来なければ、止まったとみなして作り直す
    @Test func aSilentRecognizerIsMadeAgainAfterTwentySeconds() async throws {
        let streams = FakeStreams(), track = track(streams)
        track.append(voice(2, 1))
        #expect(await wait { streams.made.value.first?.samples.value.isEmpty == false })
        streams.made.value[0].say([("初め", 0, 1)])
        #expect(await wait { !track.list.spans.isEmpty })
        // 黙っているだけなら、結果が来なくても作り直さない
        for _ in 0..<30 { track.append(silence(1)) }
        for _ in 0..<20 { track.append(voice(2, 1)) }
        #expect(!streams.made.value[0].isStopped.value)
        for _ in 0..<4 { track.append(voice(2, 1)) }
        #expect(await wait { streams.made.value.count == 2 })
        #expect(streams.made.value[0].isStopped.value && !track.isOff && track.list.spans.map(\.text) == ["初め"])
    }

    /// 必要とされない間は認識を止め、必要になったら、まだ確定していないところから始める
    @Test func aPausedTrackStartsAgainFromTheUnconfirmedPart() async throws {
        let streams = FakeStreams(), track = track(streams)
        track.append(voice(2, 4))
        #expect(await wait { streams.made.value.first?.samples.value.isEmpty == false })
        streams.made.value[0].say([("一つ目", 0, 2), ("二つ", 2, 4)])
        #expect(await wait { !track.list.spans.isEmpty })
        track.isNeeded = false
        #expect(streams.made.value[0].isStopped.value)
        track.append(voice(2, 4))
        try await Task.sleep(for: .milliseconds(50))
        #expect(streams.attempts.value == 1 && track.list.spans.map(\.text) == ["一つ目二つ"])
        track.confirm(until: 2, text: "一つ目")
        let id = track.list.spans[0].id
        track.isNeeded = true
        #expect(await wait { streams.made.value.count == 2 && streams.made.value[1].samples.value.count == 6 * rate })
        streams.made.value[1].say([("二つ目", 0, 2), ("三つ目", 2, 6)])
        #expect(await wait { track.list.spans.map(\.text) == ["二つ目三つ目"] })
        #expect(track.list.spans[0].id == id && abs(track.list.spans[0].start - 2) < 0.1)
        // 長く止めた後は、上限まで戻る
        track.isNeeded = false
        for _ in 0..<60 { track.append(voice(2, 1)) }
        track.isNeeded = true
        #expect(await wait { streams.made.value.count == 3 && !streams.made.value[2].samples.value.isEmpty })
        #expect((20 * rate...22 * rate).contains(streams.made.value[2].samples.value.count))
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
        let echo = JudgingReducer.Script()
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
        /// 仮の文を認識し始めた時刻と、その声の大きさの番号
        let starts = Locked<[(time: ContinuousClock.Instant, number: Int)]>([])
        /// 届いた知らせ
        var events: [MeetingDrafts.Event] = []
        /// 仮の文として出た行
        var changes: [String] {
            events.flatMap { event -> [String] in if case .drafts(let speaker, let spans) = event { spans.map { "\(speaker.rawValue) \($0.text)" } } else { [] } }
        }
        private(set) var controller: MeetingController!
        private var watch: AnyCancellable?

        init(live: Bool = true, judges: Bool = false, isNeeded: Bool = true, tick: Duration = .milliseconds(5), isLowPower: Bool = false) {
            store = MeetingStore(root: root)
            var dependencies = MeetingController.Dependencies()
            dependencies.store = { [store] in store }
            dependencies.settings = { [settings] in settings }
            dependencies.makeCapture = { [capture] in capture }
            dependencies.makeEchoReducer = { [echo] in judges ? JudgingReducer(echo) as EchoReducer : NoEchoReducer() }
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
                dependencies.live = MeetingLiveText.Dependencies(engine: { [weak self] _ in self?.engine ?? .stream(language: "ja-JP") }, recognize: { [drafted, isHeld, failsDrafts, running, starts] _ in
                    { audio in
                        running.withLock { $0 = ($0.now + 1, max($0.most, $0.now + 1)) }
                        defer { running.withLock { $0.now -= 1 } }
                        drafted.withLock { $0 += 1 }
                        starts.withLock { $0.append((.now, Int((audio.peak * 10).rounded()))) }
                        while isHeld.value { try await Task.sleep(for: .milliseconds(5)) }
                        if failsDrafts.value { throw Failure() }
                        return "仮\(Int((audio.peak * 10).rounded()))"
                    }
                }, stream: { [streams] _ in streams.make }, tidy: { $0 }, isLowPower: { isLowPower }, tick: tick)
            }
            controller = MeetingController(dependencies)
            controller.drafts.setNeeded(isNeeded, by: "test")
            watch = controller.drafts.events.sink { [weak self] in self?.events.append($0) }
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

    /// ヘッドホンの人の声は、相手と重なっていても「自分」の仮の文に出す。音の出口が替わったら、また無音にする
    @Test func overlappedSpeechAppearsWhileThereIsNoEcho() async throws {
        let bench = Bench(judges: true), id = try await bench.start()
        bench.capture.feed(silence(4), voice(5, 4))
        #expect(await wait { bench.echo.judged.value >= 4 * rate })
        bench.capture.feed(silence(1) + voice(3, 3), voice(5, 4))
        #expect(await wait { bench.changes.contains("me 仮3") })
        #expect(await wait { bench.echo.judged.value >= 8 * rate })
        // これからの分は、まだ十分に聞いていない
        bench.echo.weight.value = 0
        bench.capture.changeOutput()
        bench.capture.feed(silence(1) + voice(4, 3) + silence(12), voice(5, 4) + silence(12))
        #expect(await wait { bench.finals(id).contains { $0.hasPrefix("me 確定") && $0.contains("4") } })
        #expect(!bench.changes.contains("me 仮4"))
        bench.controller.stop()
        await bench.controller.finishWork(id)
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

    /// 替えたことに気付くのは 10 回に 1 回なので、その間に、手放したモデルを読み直さない
    @Test func aModelThatIsNoLongerChosenIsNotUsed() async throws {
        let bench = Bench(tick: .milliseconds(100))
        _ = try await bench.start()
        bench.capture.feed(silence(1), silence(1))
        try await Task.sleep(for: .milliseconds(150))
        bench.engine = .stream(language: "ja-JP")
        bench.capture.feed(silence(1), voice(2, 1))
        #expect(await wait {
            bench.capture.feed(silence(0.1), silence(0.1))
            return bench.streams.made.value.count == 2
        })
        #expect(bench.drafted.value == 0)
        bench.controller.stop()
    }

    // MARK: 認識する間隔と順番

    /// 声が続く間、同じ人の文を認識し直す間隔
    @Test(arguments: [(false, 0.5), (true, 1.5)]) func theIntervalDependsOnThePowerMode(_ isLowPower: Bool, _ interval: Double) async throws {
        let bench = Bench(isLowPower: isLowPower)
        _ = try await bench.start(.inPerson)
        for _ in 0..<36 {
            bench.capture.feed(voice(2, 0.4), silence(0.4))
            try await Task.sleep(for: .milliseconds(100))
        }
        bench.controller.stop()
        let times = bench.starts.value.map(\.time)
        #expect(times.count >= 2)
        // 認識を始めた時刻は別の Task で記録するので、少し前後する
        for (a, b) in zip(times, times.dropFirst()) { #expect(b - a >= .seconds(interval - 0.1)) }
    }

    /// 2 人とも認識を待っていれば、番を交互にする
    @Test func theTwoSpeakersTakeTurns() async throws {
        let bench = Bench()
        bench.isHeld.value = true
        _ = try await bench.start()
        // 相手が話し、自分が返し、相手がまた話している。自分の番は、相手の 2 回目より先
        bench.capture.feed(silence(3), silence(1) + voice(2, 2))
        #expect(await wait { bench.drafted.value == 1 })
        bench.capture.feed(silence(0.6) + voice(4, 1) + silence(1), silence(1.6) + voice(3, 1))
        try await Task.sleep(for: .milliseconds(700))
        #expect(bench.drafted.value == 1)
        bench.isHeld.value = false
        #expect(await wait { bench.drafted.value >= 3 })
        #expect(bench.starts.value.prefix(3).map(\.number) == [2, 4, 3])
        bench.controller.stop()
    }

    // MARK: 必要とする所

    /// 必要とする所がない間は認識せず、必要になったら、まだ確定していないところを出す
    @Test func nothingIsRecognizedUntilSomeoneNeedsIt() async throws {
        let bench = Bench(isNeeded: false), id = try await bench.start()
        // 確定の文を止めておき、2 つの文をためる
        bench.holdsFinals.value = true
        bench.capture.feed(silence(8), silence(1) + voice(2, 1.5) + silence(2) + voice(3, 1.5) + silence(2))
        try await Task.sleep(for: .milliseconds(200))
        #expect(bench.drafted.value == 0 && bench.drafts.isEmpty)
        // 確定の文が 1 つ届くと、残りだけを認識する
        bench.holdsFinals.value = false
        #expect(await wait { bench.finals(id).count >= 1 })
        let drafts = bench.controller.drafts
        drafts.setNeeded(true, by: "a")
        drafts.setNeeded(true, by: "a")
        drafts.setNeeded(true, by: "b")
        bench.capture.feed(silence(1), voice(4, 1))
        #expect(await wait { bench.drafts.contains("others 仮4") })
        #expect(!bench.changes.contains("others 仮2"))
        // 同じ所が 2 回伝えていても、1 回で要らなくなる。ほかに必要な所があれば続ける
        drafts.setNeeded(false, by: "a")
        #expect(drafts.isNeeded)
        drafts.setNeeded(false, by: "b")
        drafts.setNeeded(false, by: "b")
        #expect(!drafts.isNeeded)
        try await Task.sleep(for: .milliseconds(100))
        let count = bench.drafted.value
        bench.capture.feed(silence(1), voice(5, 1))
        try await Task.sleep(for: .milliseconds(200))
        #expect(bench.drafted.value == count)
        bench.controller.stop()
        await bench.controller.finishWork(id)
        #expect(bench.finals(id).count >= 2)
    }

    /// 流す認識も止め、必要になったら始める
    @Test func theStreamRunsOnlyWhileNeeded() async throws {
        let bench = Bench(isNeeded: false)
        bench.engine = .stream(language: "ja-JP")
        _ = try await bench.start(.inPerson)
        bench.capture.feed(silence(1) + voice(2, 2), silence(3))
        try await Task.sleep(for: .milliseconds(200))
        #expect(bench.streams.attempts.value == 0)
        bench.controller.drafts.setNeeded(true, by: "test")
        #expect(await wait { bench.streams.made.value.first?.samples.value.count == 3 * rate })
        bench.controller.drafts.setNeeded(false, by: "test")
        #expect(await wait { bench.streams.made.value[0].isStopped.value })
        bench.controller.stop()
    }

    // MARK: 知らせ

    /// 仮の文と、それが消えたことが、何か所にも同じように届く
    @Test func everyListenerHearsDraftsFinalsAndTheEnd() async throws {
        let bench = Bench()
        var other: [MeetingDrafts.Event] = []
        let watch = bench.controller.drafts.events.sink { other.append($0) }
        defer { watch.cancel() }
        let id = try await bench.start()
        bench.capture.feed(silence(3.5), silence(1) + voice(2, 1.5) + silence(1))
        #expect(await wait { bench.controller.drafts.spans[.others]?.first.map { abs($0.end - 2.5) < 0.1 } == true })
        guard case .drafts(.others, let spans) = bench.events.last, let span = spans.first else { Issue.record("\(bench.events)"); return }
        #expect(abs(span.start - 1) < 0.1 && abs(span.end - 2.5) < 0.1 && span.id == bench.controller.drafts.rows[0].id)
        #expect(bench.controller.drafts.spans[.others] == spans)
        bench.capture.feed(silence(10), silence(10))
        #expect(await wait { !bench.finals(id).isEmpty })
        #expect(bench.events.last == .drafts(.others, []))
        // 話している途中で止めても、文が残らない
        bench.capture.feed(silence(1), voice(3, 1))
        #expect(await wait { bench.drafts == ["others 仮3"] })
        bench.controller.stop()
        #expect(bench.controller.drafts.spans.isEmpty && bench.controller.drafts.rows.isEmpty)
        await bench.controller.finishWork(id)
        #expect(bench.controller.drafts.spans.isEmpty && other == bench.events)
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

// MARK: - 見えているか

@MainActor
@Suite struct WindowVisibilityTests {
    /// 見えているかを、テストで決めるウインドウ。画面には出さない
    final class FakeWindow: NSWindow {
        var isShown = false
        override var occlusionState: NSWindow.OcclusionState { isShown ? .visible : [] }
        func show(_ shown: Bool) {
            isShown = shown
            NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: self)
        }
    }

    /// 録音中の画面は、見えている間だけ仮の文を必要とする
    @Test func theTranscriptNeedsDraftsOnlyWhileVisible() async throws {
        let meeting = Meeting(start: Date(), kind: .online, stage: .recording)
        let document = MeetingDocument(meeting.id, store: MeetingStore(preview: [(meeting, MeetingContent())])), drafts = MeetingDrafts()
        let window = FakeWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: LiveTranscriptView(document: document, drafts: drafts))
        window.contentView?.layoutSubtreeIfNeeded()
        #expect(!drafts.isNeeded)
        window.show(true)
        #expect(await wait { drafts.isNeeded })
        window.show(false)
        #expect(await wait { !drafts.isNeeded })
        window.show(true)
        #expect(await wait { drafts.isNeeded })
        // ほかの画面へ移った
        window.contentView = NSView()
        #expect(await wait { !drafts.isNeeded })
    }
}
