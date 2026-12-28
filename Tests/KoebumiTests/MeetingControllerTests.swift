import CoreGraphics
import Foundation
import Testing
@testable import Koebumi

private let rate = AudioFileReader.sampleRate

/// 作った音声を流す。時計は、流した分だけ進む
private final class FakeCapture: MeetingCapture, @unchecked Sendable {
    let clock = Locked<TimeInterval>(0)
    let isStopped = Locked(false)
    let isPlaying = Locked(false)
    /// 準備に時間がかかる装置
    let isSlow = Locked(false)
    private let deliver = Locked<(@Sendable (MeetingChannel, [Float], TimeInterval) -> Void)?>(nil)

    var now: TimeInterval { clock.value }
    var isOtherAppPlaying: Bool { isPlaying.value }
    func selectMicrophone(_ uid: String?) {}
    func start(_ kind: Meeting.Kind, deliver: @escaping @Sendable (MeetingChannel, [Float], TimeInterval) -> Void) async throws {
        while isSlow.value { try? await Task.sleep(for: .milliseconds(5)) }
        self.deliver.value = deliver
    }
    func stop() async { isStopped.value = true }

    /// 今の位置から、2 つの音を交互に渡す
    func feed(_ microphone: [Float], _ system: [Float]? = nil) {
        let start = clock.value
        for i in stride(from: 0, to: microphone.count, by: 1600) {
            let time = start + Double(i) / Double(rate)
            deliver.value?(.microphone, Array(microphone[i..<min(i + 1600, microphone.count)]), time)
            if let system { deliver.value?(.system, Array(system[i..<min(i + 1600, system.count)]), time) }
            clock.value = start + Double(min(i + 1600, microphone.count)) / Double(rate)
        }
    }
}

/// voices の位置（秒）で、1 秒ずつ声を出す。声の大きさが、話した文の番号になる（1...9）
/// 間には、つながっているマイクと同じように、ごく小さい音を入れる（ぴったり 0 が続くと、マイクの音が届かないとみなす）
private func talk(_ seconds: Double, _ voices: [Double: Int]) -> [Float] {
    var samples = [Float](repeating: 0.0001, count: Int(seconds * Double(rate)))
    for (start, number) in voices {
        for i in 0..<rate { samples[Int(start * Double(rate)) + i] = Float(number) / 10 * sin(Float(i) * 0.2) }
    }
    return samples
}

private struct Failure: LocalizedError { var errorDescription: String? { "つながりません" } }

private struct StuckTree: ProbeTreeSource {
    let release: DispatchSemaphore
    var isAllowed: Bool { true }
    func windows(_ pid: pid_t) -> [ProbeElement]? {
        release.wait()
        release.signal()
        return nil
    }
    func read(_ element: ProbeElement) -> ProbeRead { .busy }
    func document(_ window: ProbeElement) -> ProbeAnswer<String> { .busy }
    func windowID(_ window: ProbeElement) -> UInt32? { nil }
    func flag(_ pid: pid_t, _ attribute: String) -> ProbeAnswer<Bool> { .busy }
    func setFlag(_ pid: pid_t, _ attribute: String, _ value: Bool) -> Bool { false }
}

private struct StuckCamera: ProbeCamera {
    var isAllowed: Bool { true }
    func windows() async throws -> [ProbeCameraWindow] {
        try await Task.sleep(for: .seconds(3600))
        return []
    }
    func capture(_ id: UInt32) async throws -> CGImage { throw Failure() }
}

private final class SilentMonitor: AudioUseMonitoring, @unchecked Sendable {
    let onChange: @Sendable ([AppAudioUse]) -> Void
    init(onChange: @escaping @Sendable ([AppAudioUse]) -> Void) { self.onChange = onChange }
    func start() { onChange([AppAudioUse(app: MeetingApp(id: "us.zoom.xos"), input: true)]) }
    func stop() {}
    func check(_ done: @escaping @Sendable ([AppAudioUse]?) -> Void) { done(nil) }
}

@MainActor
@Suite struct MeetingControllerTests {
    /// 会議を 1 つ動かすのに要るもの
    @MainActor
    private final class Bench {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("koebumi-meeting-\(UUID().uuidString)", isDirectory: true)
        let store: MeetingStore
        let settings: SettingsStore
        let capture = FakeCapture()
        let isFailing = Locked(false)
        let recognized = Locked(0)
        /// 何度試しても認識できない文の番号
        let bad = Locked<Set<Int>>([])
        /// 番号ごとに、認識した文を決める
        let texts = Locked<[Int: String]>([:])
        /// 同時に認識している区間の数と、その最大
        let running = Locked((now: 0, most: 0))
        let free = Locked<Int64>(10_000_000_000)
        var obstacle: String?
        var isDictating = false
        var finished: [UUID] = []
        var makeWindowProbe: (URL, @escaping @Sendable () -> TimeInterval) -> (any MeetingWindowProbing)? = { _, _ in nil }
        /// 質問に答える部品。渡した後に作った controller から使う
        var cue: CueListener.Dependencies?
        private(set) var controller: MeetingController!

        init(keepsAudio: Bool = true) {
            store = MeetingStore(root: root)
            var settings = AppSettings()
            settings.keepMeetingAudio = keepsAudio
            self.settings = SettingsStore(preview: settings)
            controller = makeController(store)
        }

        deinit { try? FileManager.default.removeItem(at: root) }

        func makeController(_ store: MeetingStore) -> MeetingController {
            var dependencies = MeetingController.Dependencies()
            dependencies.store = { store }
            dependencies.settings = { [settings] in settings }
            dependencies.makeCapture = { [capture] in capture }
            // 本物は、数秒先まで聞いてから返す
            dependencies.makeEchoReducer = { NoEchoReducer() }
            dependencies.transcriber = { [isFailing, recognized, bad, texts, running] settings in
                let engine = settings.sttProvider == .local ? "L" : ""
                return FileTranscriber(recognize: { audio in
                    running.withLock { $0 = ($0.now + 1, max($0.most, $0.now + 1)) }
                    defer { running.withLock { $0.now -= 1 } }
                    try await Task.sleep(for: .milliseconds(5))
                    let number = Int((audio.peak * 10).rounded())
                    if isFailing.value || bad.value.contains(number) { throw Failure() }
                    recognized.withLock { $0 += 1 }
                    return .text(texts.value[number] ?? "\(engine)文\(number)")
                })
            }
            dependencies.obstacle = { [unowned self] _ in obstacle }
            dependencies.isDictating = { [unowned self] in isDictating }
            dependencies.turnInterval = .milliseconds(5)
            dependencies.retryDelay = { _ in 0.02 }
            dependencies.requestMicrophone = { true }
            dependencies.freeSpace = { [free] _ in free.value }
            dependencies.onFinished = { [unowned self] id, _ in finished.append(id) }
            dependencies.makeWindowProbe = { [unowned self] in makeWindowProbe($0, $1) }
            dependencies.cue = cue
            return MeetingController(dependencies)
        }

        /// 会議で出た質問に答える部品をつなぐ。認識した文は「聞N」になる
        func answerQuestions(_ cues: MeetingCues, _ ears: @escaping @Sendable (Int) async throws -> String) {
            cue = .init(cues: { cues }, engine: { _ in .local(.haas15, languages: ["ja-JP"], removesFillers: false) },
                        transcriber: { _, _ in FileTranscriber(recognize: { .text(try await ears(Int(($0.peak * 10).rounded()))) }) },
                        makeGate: { LevelGate() }, tick: .milliseconds(5))
            controller = makeController(store)
        }

        func start(_ kind: Meeting.Kind = .online) async throws -> UUID {
            controller.start(kind)
            #expect(await wait { self.controller.phase != .starting })
            return try #require(controller.meetingID)
        }

        func wait(_ condition: () -> Bool) async -> Bool {
            for _ in 0..<1000 {
                if condition() { return true }
                try? await Task.sleep(for: .milliseconds(10))
            }
            return false
        }

        func lines(_ id: UUID, _ store: MeetingStore? = nil) -> [String] {
            (store ?? self.store).content(id).utterances.map { "\($0.speaker.rawValue) \($0.text) \(Int($0.start.rounded()))" }
        }

        func hasAudio(_ id: UUID) -> Bool {
            MeetingFiles.audio(in: store.folder(id)!).contains { FileManager.default.fileExists(atPath: $0.path) }
        }
    }

    // MARK: 会議で出た質問に答える

    @Test func theQuestionListenerHearsOnlyTheMeetingInProgress() async throws {
        let bench = Bench(), stage = try await MeetingCuesTests.Stage()
        bench.answerQuestions(stage.cues) { "聞\($0)" }
        let first = try await bench.start()
        #expect(stage.cues.isActive && stage.cues.meetingID == first && stage.cues.kind == .online)
        bench.capture.feed(talk(4, [:]), talk(4, [1: 2]))
        #expect(await bench.wait { stage.answers.requests.map(\.utterance) == ["聞2"] })
        // 話している途中で止めて、すぐ次の会議を始める
        bench.capture.feed(talk(2, [:]), talk(2, [1: 3]))
        bench.controller.stop()
        #expect(!stage.cues.isActive)
        bench.capture.clock.value = 0
        let second = try await bench.start()
        #expect(stage.cues.isActive && stage.cues.meetingID == second)
        bench.capture.feed(talk(4, [:]), talk(4, [1: 4]))
        #expect(await bench.wait { stage.answers.requests.count == 2 })
        #expect(stage.answers.requests.last == CueRequest(context: [], utterance: "聞4"))
        bench.controller.stop()
        await bench.controller.finishWork(first)
        await bench.controller.finishWork(second)
        #expect(bench.lines(second) == ["others 文4 1"])
    }

    /// 質問に答える側が失敗し続けても、確定の文と録音は変わらない
    @Test func aBrokenQuestionListenerDoesNotTouchTheTranscript() async throws {
        let bench = Bench(), stage = try await MeetingCuesTests.Stage()
        bench.answerQuestions(stage.cues) { _ in throw Failure() }
        let id = try await bench.start()
        bench.capture.feed(talk(16, [:]), talk(16, [1: 2, 5: 3, 9: 4, 13: 5]))
        #expect(await bench.wait { stage.cues.hearingProblem == "つながりません" })
        bench.controller.stop()
        await bench.controller.finishWork(id)
        #expect(bench.lines(id) == ["others 文2 1", "others 文3 5", "others 文4 9", "others 文5 13"])
        #expect(bench.store.meeting(id)?.stage == .finished && bench.store.meeting(id)?.problem == nil)
        #expect(stage.cues.hearingProblem == nil && stage.answers.requests.isEmpty)
    }

    private final class FakeProbe: MeetingWindowProbing, @unchecked Sendable {
        let calls = Locked<[String]>([])
        func start() { calls.withLock { $0.append("start") } }
        func stop() { calls.withLock { $0.append("stop") } }
    }

    @Test func theWindowProbeRunsOnlyWhileRecordingOnline() async throws {
        let bench = Bench(), probe = FakeProbe()
        var made = 0
        bench.makeWindowProbe = { _, _ in
            made += 1
            return probe
        }
        let id = try await bench.start()
        #expect(probe.calls.value == ["start"])
        bench.controller.stop()
        #expect(probe.calls.value == ["start", "stop"])
        await bench.controller.finishWork(id)
        let other = try await bench.start(.inPerson)
        bench.controller.stop()
        await bench.controller.finishWork(other)
        #expect(made == 1)
    }

    /// 記録する場所を作れない・読み取りと撮影が返ってこないとき
    @Test(arguments: [true, false]) func aFailingWindowProbeDoesNotStopTheMeeting(_ isStuck: Bool) async throws {
        let bench = Bench(keepsAudio: false), release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        bench.makeWindowProbe = { folder, now in
            if !isStuck { try? Data().write(to: MeetingFiles.window(in: folder)) }
            var sources = MeetingWindowProbe.Sources()
            sources.tree = StuckTree(release: release)
            sources.camera = StuckCamera()
            sources.processes = { [ProbeProcess(pid: 1, bundleID: "us.zoom.xos")] }
            sources.makeMonitor = { SilentMonitor(onChange: $0) }
            return MeetingWindowProbe(folder: folder, now: now, sources: sources)
        }
        let id = try await bench.start()
        bench.capture.feed(talk(12, [1: 1]), talk(12, [5: 2]))
        #expect(await bench.wait { bench.lines(id).count == 2 })
        bench.controller.stop()
        await bench.controller.finishWork(id)
        #expect(bench.finished == [id] && bench.store.meeting(id)?.stage == .finished && !bench.hasAudio(id))
        #expect(abs((bench.store.meeting(id)?.duration ?? 0) - 12) < 0.1)
        // 録音を消しても、画面の記録と音の大きさは残る
        #expect(!isStuck || FileManager.default.fileExists(atPath: MeetingFiles.window(in: bench.store.folder(id)!).appendingPathComponent(MeetingFiles.systemLevels).path))
    }

    @Test(arguments: [true, false]) func aMeetingIsRecordedAndTranscribed(_ keepsAudio: Bool) async throws {
        let bench = Bench(keepsAudio: keepsAudio), id = try await bench.start()
        #expect(bench.controller.phase == .recording && bench.controller.losesWorkOnQuit)
        bench.capture.feed(talk(20, [1: 1, 9: 3]), talk(20, [5: 2, 13: 4]))
        // 録音中に文が出る
        #expect(await bench.wait { bench.lines(id).count == 4 })
        bench.capture.feed(talk(3, [1: 5]), talk(3, [:]))
        bench.controller.stop()
        #expect(bench.controller.phase == .idle && bench.controller.meetingID == nil)
        await bench.controller.finishWork(id)
        #expect(bench.lines(id) == ["me 文1 1", "others 文2 5", "me 文3 9", "others 文4 13", "me 文5 21"])
        #expect(Set(bench.store.content(id).utterances.map(\.id)).count == 5)
        let meeting = try #require(bench.store.meeting(id))
        #expect(meeting.stage == .finished && meeting.problem == nil && abs(meeting.duration - 23) < 0.01)
        #expect(meeting.hasAudio == keepsAudio && bench.hasAudio(id) == keepsAudio)
        #expect(bench.finished == [id] && bench.capture.isStopped.value)
    }

    @Test func theAppRemovesTheEcho() { #expect(MeetingController.Dependencies().makeEchoReducer() is MeetingEchoReducer) }

    /// 相手の話と重なった、同じ言葉の短い返事を残す。文が似ていても、回り込みとは決められない
    @Test func aReplyInTheSameWordsAsTheOthersIsKept() async throws {
        let bench = Bench()
        bench.texts.value = [2: "資料は私が作ります。", 4: "資料は私が作りますか、それとも佐藤さんが作りますか。"]
        let id = try await bench.start()
        bench.capture.feed(talk(20, [1: 1, 6: 2]), talk(20, [5: 4]))
        bench.controller.stop()
        await bench.controller.finishWork(id)
        #expect(bench.lines(id) == ["me 文1 1", "others 資料は私が作りますか、それとも佐藤さんが作りますか。 5", "me 資料は私が作ります。 6"])
    }

    @Test func anInPersonMeetingHasOneTrack() async throws {
        let bench = Bench(), id = try await bench.start(.inPerson)
        bench.capture.feed(talk(6, [1: 1, 4: 2]))
        bench.controller.stop()
        await bench.controller.finishWork(id)
        #expect(bench.lines(id) == ["room 文1 1", "room 文2 4"])
    }

    @Test func aFailureKeepsTheRecordingAndRetryContinues() async throws {
        let bench = Bench(keepsAudio: false), id = try await bench.start()
        bench.capture.feed(talk(10, [1: 1]), talk(10, [3: 2]))
        #expect(await bench.wait { bench.lines(id).count == 2 })
        bench.isFailing.value = true
        bench.capture.feed(talk(10, [1: 3]), talk(10, [3: 4]))
        // 録音は続き、理由だけを知らせる
        #expect(await bench.wait { bench.controller.warnings == [.transcription("つながりません")] })
        #expect(bench.controller.phase == .recording)
        bench.controller.stop()
        await bench.controller.finishWork(id)
        #expect(bench.store.meeting(id)?.stage == .transcribing && bench.store.meeting(id)?.problem == "つながりません")
        #expect(bench.hasAudio(id) && bench.finished.isEmpty)
        #expect(bench.store.meeting(id)?.missed == [], "サービス全体の問題なら、飛ばさない")
        bench.isFailing.value = false
        bench.controller.retryTranscription(id)
        #expect(bench.store.meeting(id)?.problem == nil)
        await bench.controller.finishWork(id)
        #expect(bench.lines(id) == ["me 文1 1", "others 文2 3", "me 文3 11", "others 文4 13"])
        #expect(bench.recognized.value == 4, "済んだところは、もう一度認識しない")
        #expect(bench.store.meeting(id)?.stage == .finished && !bench.hasAudio(id) && bench.finished == [id])
    }

    @Test func aMeetingCutOffByACrashIsResumedWithoutDuplicates() async throws {
        let bench = Bench()
        // 録音中に落ちた会議。1 つ目の文だけ書き起こしてあり、Mac の音は 1 秒短い
        let meeting = Meeting(kind: .online)
        bench.store.save(meeting)
        let files = MeetingFiles.audio(in: try #require(bench.store.folder(meeting.id)))
        for (url, audio) in zip(files, [talk(12, [1: 1, 6: 3]), talk(11, [3: 2])]) { try MeetingTrackWriter.encode(audio[...]).write(to: url) }
        try bench.store.append(.me, start: 1, end: 2, text: "文1", resume: 3, to: meeting.id)
        // 録音のない会議は、ほかの会議の邪魔をしない
        let lost = Meeting(kind: .inPerson)
        bench.store.save(lost)
        let store = MeetingStore(root: bench.root), controller = bench.makeController(store)
        controller.resumeUnfinished()
        controller.resumeUnfinished()
        await controller.finishWork(meeting.id)
        await controller.finishWork(lost.id)
        #expect(bench.lines(meeting.id, store) == ["me 文1 1", "others 文2 3", "me 文3 6"])
        #expect(store.meeting(meeting.id)?.stage == .finished && store.meeting(meeting.id)?.duration == 12)
        #expect(bench.recognized.value == 2)
        // 終わった会議は、次の起動で書き起こし直さない
        controller.resumeUnfinished()
        #expect(store.meeting(meeting.id)?.stage == .finished)
    }

    @Test func aNewEngineIsUsedFromTheNextSection() async throws {
        let bench = Bench()
        bench.settings.settings.sttProvider = .apple
        let id = try await bench.start(.inPerson)
        bench.capture.feed(talk(8, [1: 1]))
        #expect(await bench.wait { bench.lines(id).count == 1 })
        bench.settings.settings.sttProvider = .local
        bench.capture.feed(talk(5, [1: 2]))
        bench.controller.stop()
        await bench.controller.finishWork(id)
        #expect(bench.lines(id) == ["room 文1 1", "room L文2 9"])
    }

    @Test func aMissingModelIsWaitedFor() async throws {
        let bench = Bench()
        bench.obstacle = "モデルがありません"
        let id = try await bench.start(.inPerson)
        bench.capture.feed(talk(8, [1: 1]))
        #expect(await bench.wait { bench.controller.warnings == [.transcription("モデルがありません")] })
        bench.obstacle = nil
        #expect(await bench.wait { bench.lines(id) == ["room 文1 1"] && bench.controller.warnings.isEmpty })
        bench.controller.stop()
        await bench.controller.finishWork(id)
    }

    @Test func dictationIsLeftOutAndGoesFirst() async throws {
        let bench = Bench(), id = try await bench.start()
        bench.capture.feed(talk(8, [1: 1]), talk(8, [:]))
        #expect(await bench.wait { bench.lines(id).count == 1 })
        bench.controller.setDictating(true)
        bench.isDictating = true
        // 音声入力の間の声は入れない。相手の声は入れる
        bench.capture.feed(talk(8, [1: 2]), talk(8, [2: 3]))
        try await Task.sleep(for: .milliseconds(200))
        #expect(bench.recognized.value == 1, "音声入力が終わるまで、認識を始めない")
        bench.controller.setDictating(false)
        bench.isDictating = false
        bench.capture.feed(talk(8, [1: 4]), talk(8, [:]))
        bench.controller.stop()
        await bench.controller.finishWork(id)
        #expect(bench.lines(id) == ["me 文1 1", "others 文3 10", "me 文4 17"])
    }

    @Test func aFullDiskStopsTheRecordingAndKeepsIt() async throws {
        let bench = Bench(), id = try await bench.start()
        bench.capture.feed(talk(4, [1: 1]), talk(4, [:]))
        bench.free.value = 500_000_000
        #expect(await bench.wait { bench.controller.warnings.contains(.lowDisk) })
        bench.free.value = 100_000_000
        #expect(await bench.wait { bench.controller.phase == .idle })
        #expect(bench.controller.stopReason != nil)
        await bench.controller.finishWork(id)
        #expect(bench.lines(id) == ["me 文1 1"])
        bench.controller.start(.online)
        #expect(await bench.wait { bench.controller.phase == .idle && bench.controller.startError != nil })
        #expect(bench.store.meetings.count == 1, "始められなかった会議は残さない")
    }

    @Test func deletingTheMeetingBeingRecordedStopsEverything() async throws {
        let bench = Bench(), id = try await bench.start()
        bench.capture.feed(talk(4, [1: 1]), talk(4, [:]))
        bench.store.delete(id)
        #expect(await bench.wait { bench.controller.phase == .idle && bench.capture.isStopped.value })
        await bench.controller.finishWork(id)
        try await Task.sleep(for: .milliseconds(100))
        #expect(bench.store.meetings.isEmpty && bench.finished.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: bench.store.folder(id)!.path))
    }

    @Test func stoppingWhileStartingLeavesNothing() async throws {
        let bench = Bench()
        bench.capture.isSlow.value = true
        bench.controller.start(.online)
        try await Task.sleep(for: .milliseconds(50))
        bench.controller.stop()
        #expect(bench.controller.phase == .idle)
        bench.capture.isSlow.value = false
        #expect(await bench.wait { bench.capture.isStopped.value && bench.store.meetings.isEmpty })
        #expect(bench.controller.phase == .idle && bench.controller.startError == nil)
        #expect(await bench.wait { (try? FileManager.default.contentsOfDirectory(atPath: bench.root.appendingPathComponent("Meetings").path))?.isEmpty ?? true })
    }

    @Test func theWarningGoesAwayEvenIfThatSideStaysSilent() async throws {
        let bench = Bench()
        bench.obstacle = "モデルがありません"
        let id = try await bench.start()
        #expect(await bench.wait { bench.controller.warnings.contains(.transcription("モデルがありません")) })
        bench.obstacle = nil
        // 自分は黙っていて、相手だけが話す
        bench.capture.feed(talk(8, [:]), talk(8, [1: 1]))
        #expect(await bench.wait { bench.lines(id) == ["others 文1 1"] && bench.controller.warnings.isEmpty })
        bench.controller.stop()
        await bench.controller.finishWork(id)
    }

    /// 文 2 と 3 は、何度試しても認識できない。前に認識できた文がないとき（最初）、続きがないとき（最後）、続けて 2 つあるときも先へ進む
    @Test(arguments: [[2, 1, 4], [1, 2, 4], [1, 4, 2], [2, 3, 1], [1, 2, 3]]) func aSectionThatAlwaysFailsIsSkipped(_ numbers: [Int]) async throws {
        let bench = Bench(keepsAudio: false), id = try await bench.start()
        bench.bad.value = [2, 3]
        let times = [1.0, 7, 13]
        bench.capture.feed(talk(20, Dictionary(uniqueKeysWithValues: zip(times, numbers))), talk(20, [4: 5]))
        bench.controller.stop()
        await bench.controller.finishWork(id)
        func expected(_ isIncluded: (Int) -> Bool) -> [String] {
            (zip(times, numbers).filter { isIncluded($1) }.map { ($0, "me 文\($1) \(Int($0))") } + [(4, "others 文5 4")]).sorted { $0.0 < $1.0 }.map(\.1)
        }
        #expect(bench.lines(id) == expected { ![2, 3].contains($0) })
        var meeting = try #require(bench.store.meeting(id))
        #expect(meeting.stage == .finished && meeting.problem == nil && bench.finished == [id])
        #expect(meeting.missed.map { Int($0.start.rounded()) } == zip(times, numbers).filter { [2, 3].contains($1) }.map { Int($0.0) })
        #expect(meeting.missed.allSatisfy { $0.speaker == .me && abs($0.end - $0.start - 1) < 0.2 })
        #expect(meeting.hasAudio && bench.hasAudio(id), "まだ書き起こせていない録音は消さない")
        // まだ直っていなければ、何も変わらない
        bench.controller.retryTranscription(id)
        await bench.controller.finishWork(id)
        #expect(bench.store.meeting(id) == meeting)
        #expect(bench.controller.missedProblems[id] != nil, "理由を出す")
        // 認識を始められないときも、その理由を出す
        bench.obstacle = "モデルがない"
        bench.controller.retryTranscription(id)
        #expect(bench.controller.missedProblems[id] == nil, "やり直している間は、前の理由を出さない")
        await bench.controller.finishWork(id)
        #expect(bench.store.meeting(id) == meeting && bench.controller.missedProblems[id] == "モデルがない")
        bench.obstacle = nil
        bench.bad.value = []
        let before = bench.recognized.value
        bench.controller.retryTranscription(id)
        await bench.controller.finishWork(id)
        meeting = try #require(bench.store.meeting(id))
        #expect(bench.lines(id) == expected { _ in true })
        #expect(bench.recognized.value - before == numbers.filter { [2, 3].contains($0) }.count, "飛ばした区間だけを認識する")
        #expect(meeting.missed.isEmpty && meeting.stage == .finished && !meeting.hasAudio && !bench.hasAudio(id))
        #expect(bench.controller.missedProblems[id] == nil)
        #expect(Set(bench.store.content(id).utterances.map(\.id)).count == 4)
    }

    @Test func theOtherSideShowsThatOnlyThisSectionFails() async throws {
        let bench = Bench(), id = try await bench.start()
        bench.bad.value = [2]
        bench.capture.feed(talk(60, [1: 2]), talk(60, [50: 5]))
        bench.controller.stop()
        await bench.controller.finishWork(id)
        #expect(bench.lines(id) == ["others 文5 50"])
        #expect(bench.store.meeting(id)?.stage == .finished && bench.store.meeting(id)?.missed.count == 1)
    }

    @Test func aSkipCutOffByACrashIsTriedAgain() async throws {
        let bench = Bench()
        // 飛ばしたことを書いた直後（済んだ位置を書く前）に落ちた
        var meeting = Meeting(kind: .inPerson)
        meeting.missed = [.init(speaker: .room, start: 1, end: 2)]
        bench.store.save(meeting)
        let file = MeetingFiles.audio(in: try #require(bench.store.folder(meeting.id)))[0]
        try MeetingTrackWriter.encode(talk(8, [1: 1])[...]).write(to: file)
        bench.controller.resumeUnfinished()
        await bench.controller.finishWork(meeting.id)
        #expect(bench.lines(meeting.id) == ["room 文1 1"])
        #expect(bench.store.meeting(meeting.id)?.missed == [], "書き起こせたら、記録から外す")
    }

    @Test func aMissingMicrophoneFileDoesNotDeleteTheOtherSide() async throws {
        let bench = Bench(keepsAudio: false)
        let meeting = Meeting(kind: .online)
        bench.store.save(meeting)
        let files = MeetingFiles.audio(in: try #require(bench.store.folder(meeting.id)))
        try MeetingTrackWriter.encode(talk(8, [1: 1])[...]).write(to: files[1])
        bench.controller.resumeUnfinished()
        await bench.controller.finishWork(meeting.id)
        #expect(bench.lines(meeting.id) == ["others 文1 1"])
        #expect(bench.store.meeting(meeting.id)?.stage == .finished && bench.store.meeting(meeting.id)?.problem != nil)
    }

    @Test func aMeetingIsListedBeforeTheDevicesOpen() async throws {
        let bench = Bench()
        bench.capture.isSlow.value = true
        bench.controller.start(.online)
        #expect(await bench.wait { bench.store.meetings.count == 1 }, "ここで落ちても、一覧から消せる")
        // 準備中の会議を、前回の途中と取り違えない
        bench.controller.resumeUnfinished()
        #expect(bench.store.meetings.first?.stage == .recording)
        // 準備中に消したら、録音を始めない
        let id = try #require(bench.store.meetings.first?.id)
        bench.store.delete(id)
        bench.capture.isSlow.value = false
        #expect(await bench.wait { bench.controller.phase == .idle && bench.capture.isStopped.value })
        #expect(bench.store.meetings.isEmpty && !FileManager.default.fileExists(atPath: bench.store.folder(id)!.path))
    }

    @Test func onlyOneSectionIsRecognizedAtATime() async throws {
        let bench = Bench(), id = try await bench.start()
        let voices = Dictionary(uniqueKeysWithValues: (0..<9).map { (Double($0) * 3 + 1, $0 + 1) })
        bench.capture.feed(talk(30, voices), talk(30, voices))
        bench.controller.stop()
        await bench.controller.finishWork(id)
        #expect(bench.lines(id).count == 18)
        #expect(bench.running.value.most == 1)
    }

    /// 書くのが遅れて待っている音声を、届いていないとみなして無音で埋めると、後から書くときに捨ててしまう
    @Test func aSlowDiskLosesNothing() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("koebumi-recorder-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let clock = Locked<TimeInterval>(0)
        let recorder = try MeetingRecorder(folder: folder, kind: .inPerson, now: { clock.value })
        let chunk = [Float](repeating: 0.5, count: 1600)
        // 書くより速く渡し続ける。無音で埋めるかを確かめる処理（0.5 秒ごと）が、何度か間に入る
        let count = await Task.detached {
            let end = ContinuousClock.now + .seconds(1.6)
            var count = 0
            while ContinuousClock.now < end {
                recorder.receive(.microphone, chunk, at: Double(count) * 0.1)
                count += 1
                clock.value = Double(count) * 0.1
            }
            return count
        }.value
        let duration = await Task.detached { recorder.finish() }.value
        #expect(abs(duration - Double(count) * 0.1) < 0.001)
        let data = try Data(contentsOf: folder.appendingPathComponent(MeetingFiles.microphone), options: .alwaysMapped)
        let silent = data.withUnsafeBytes { $0.bindMemory(to: Int16.self).reduce(0) { $0 + ($1 == 0 ? 1 : 0) } }
        #expect(silent == 0, "無音になった長さ: \(Double(silent) / Double(rate)) 秒")
    }
}

extension VoiceBarFlowTests {
    @Test func meetingsAreToldWhileTheMicrophoneIsUsedForDictation() async {
        let c = controller(.idle)
        c.settingsStore.settings.muteWhileDictating = false
        var uses: [Bool] = []
        c.microphoneUse = { uses.append($0) }
        c.stopRecorder = { RecordedAudio(samples: []) }
        struct Broken: Error {}
        c.startRecorder = { _ in
            #expect(uses == [true], "マイクを開く前に伝える")
            throw Broken()
        }
        c.begin(.dictate)
        #expect(uses == [true, false])
        uses = []
        c.startRecorder = { _ in }
        c.begin(.dictate)
        #expect(uses == [true])
        c.cancel()
        #expect(uses == [true, false])
    }

    @Test func startingAMeetingBringsTheSoundBack() async throws {
        let c = controller(.idle)
        c.settingsStore.settings.muteWhileDictating = true
        defer { c.settingsStore.settings.muteWhileDictating = false }
        var isMeeting = false, muted = 0, restored = 0
        c.microphoneUse = { _ in }
        c.stopRecorder = { RecordedAudio(samples: []) }
        c.isMeetingRunning = { isMeeting }
        c.muteOutput = {
            muted += 1
            return AudioDevices.MuteToken(device: 0, previousMute: 0, previousVolume: nil)
        }
        c.restoreOutput = { _ in restored += 1 }
        c.startEngines = { [unowned c] _ in c.muteOthers() }
        func until(_ condition: () -> Bool) async -> Bool {
            for _ in 0..<500 where !condition() { try? await Task.sleep(for: .milliseconds(10)) }
            return condition()
        }
        c.begin(.dictate)
        #expect(await until { muted == 1 })
        #expect(restored == 0)
        isMeeting = true
        #expect(await until { restored == 1 })
        c.cancel()
        #expect(restored == 1, "2 回戻さない")
        // 会議中に始めた音声入力では、消さない
        c.begin(.dictate)
        try await Task.sleep(for: .seconds(Sounds.startLength + 0.3))
        #expect(muted == 1)
        c.cancel()
    }
}
