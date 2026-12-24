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
        let free = Locked<Int64>(10_000_000_000)
        var obstacle: String?
        var isDictating = false
        var finished: [UUID] = []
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
            dependencies.transcriber = { [isFailing, recognized] settings in
                let engine = settings.sttProvider == .local ? "L" : ""
                return FileTranscriber(recognize: { audio in
                    if isFailing.value { throw Failure() }
                    recognized.withLock { $0 += 1 }
                    return .text("\(engine)文\(Int((audio.peak * 10).rounded()))")
                })
            }
            dependencies.obstacle = { [unowned self] _ in obstacle }
            dependencies.isDictating = { [unowned self] in isDictating }
            dependencies.turnInterval = .milliseconds(5)
            dependencies.retryDelay = { _ in 0.02 }
            dependencies.requestMicrophone = { true }
            dependencies.freeSpace = { [free] _ in free.value }
            dependencies.onFinished = { [unowned self] id, _ in finished.append(id) }
            return MeetingController(dependencies)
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
        #expect(await bench.wait { bench.capture.isStopped.value })
        #expect(bench.controller.phase == .idle && bench.controller.startError == nil && bench.store.meetings.isEmpty)
        #expect(await bench.wait { (try? FileManager.default.contentsOfDirectory(atPath: bench.root.appendingPathComponent("Meetings").path))?.isEmpty ?? true })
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
}
