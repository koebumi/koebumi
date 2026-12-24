import AppKit
import Combine
import Foundation

/// 会議の録音と書き起こし。画面を移っても続くように、アプリに 1 つだけ置く。
/// 録音はファイルに書きながら進め、書き起こしはそのファイルを読む。アプリが途中で終わっても、録れた分から続けられる
@MainActor
final class MeetingController: ObservableObject {
    static let shared = MeetingController()

    enum Phase: Equatable, Sendable {
        case idle
        /// 録音の許可を待っているか、録音の準備をしている
        case starting
        case recording
    }

    /// 録音中に知らせること。録音は続いている
    enum Warning: Equatable, Sendable {
        /// マイクの音が届かない
        case noMicrophone
        /// この Mac の音が届かない。システム音声の録音が許可されていないか、まだ誰も話していない
        case noSystemAudio
        /// ディスクの空きが少ない
        case lowDisk
        /// 書き起こせない理由（モデルがない、サービスにつながらないなど）。録音は残るので、後で書き起こせる
        case transcription(String)
    }

    /// 音の大きさ（0...1）。1 秒に何度も変わるので、ほかの表示を描き直さないように分けてある
    @MainActor
    final class Levels: ObservableObject {
        @Published var me: Float = 0
        @Published var others: Float = 0
    }

    /// CLI とテストで差し替えるもの
    struct Dependencies {
        var store: @MainActor () -> MeetingStore = { .shared }
        var settings: @MainActor () -> SettingsStore = { .shared }
        var makeCapture: @MainActor () -> any MeetingCapture = { LiveMeetingCapture() }
        /// マイクに回り込んだ相手の声を除く部品。書き起こしを始めるたびに作る
        var makeEchoReducer: @MainActor () -> EchoReducer = { NoEchoReducer() }
        var transcriber: @MainActor (AppSettings) -> FileTranscriber = { settings in
            let words = DictionaryStore.shared
            return FileTranscriber(settings: settings, language: settings.currentDictationLanguage, vocabulary: words.terms,
                                   dictionary: words.entries.map(DictionaryTerm.init), aliases: words.aliases)
        }
        /// 書き起こしを始められない理由
        var obstacle: @MainActor (AppSettings) -> String? = { settings in
            // 途中で消えたモデルに気付けるように、ファイルを見直す
            LocalModelStore.shared.refresh()
            return FileTranscriptionStore.obstacle(settings, language: settings.currentDictationLanguage, models: .shared) { provider in
                provider.keyAccount.flatMap { Keychain.get($0) }?.isEmpty == false
            }?.message
        }
        /// 音声入力の録音か、その後の処理をしているか
        var isDictating: @MainActor () -> Bool = { LocalModelStore.shared.isDictating }
        var turnInterval: Duration = .milliseconds(150)
        /// 書き起こしに失敗してから、やり直すまでの秒数。渡すのは、続けて失敗した回数（0 から）
        var retryDelay: (Int) -> TimeInterval = { min(60, 5 * pow(2, Double($0))) }
        var requestMicrophone: @MainActor () async -> Bool = {
            if Permissions.microphoneGranted { return true }
            return await Permissions.requestMicrophone()
        }
        var freeSpace: @Sendable (URL) -> Int64? = { MeetingHealth.freeSpace($0) }
        /// 書き起こしが終わった
        var onFinished: @MainActor (UUID, AppSettings) -> Void = { MinutesCoordinator.shared.writeAfterMeeting($0, settings: $1) }
    }

    @Published private(set) var phase: Phase = .idle
    /// 録音している会議。止めたら nil
    @Published private(set) var meetingID: UUID?
    /// 録音を始めた時刻。経過時間はここから数える
    @Published private(set) var startedAt: Date?
    @Published private(set) var warnings: [Warning] = []
    /// 始められなかった理由
    @Published var startError: String?
    /// 自分で止めていないのに、録音が止まった理由（空きがない、スリープした）。録れた分は残っている
    @Published var stopReason: String?
    let levels = Levels()

    /// アプリを終了すると、録音が途中で終わるか
    var losesWorkOnQuit: Bool { phase != .idle }

    private let dependencies: Dependencies
    private var active: Active?
    /// 準備の間に止められたら、録り始めない
    private var starting: Task<Void, Never>?
    /// 最後に始めた準備。取り消した準備が遅れて終わっても、次の準備の状態を変えない
    private var startToken = UUID()
    private var jobs: [UUID: Job] = [:]
    private var closing: [UUID: Task<Void, Never>] = [:]
    private var isDictating = false
    private var storeChange: AnyCancellable?

    /// 録音している会議
    private struct Active {
        var id: UUID
        var kind: Meeting.Kind
        var capture: any MeetingCapture
        var recorder: MeetingRecorder
        var folder: URL
        var health = MeetingHealth()
        var isChecking = false
        /// マイクや空きについての知らせ
        var warnings: [Warning] = []
        /// 音の大きさと知らせを更新し続ける
        var watch: Task<Void, Never>?
        var ticks = 0
        var sleep: NSObjectProtocol?
        var activity: NSObjectProtocol
    }

    /// 進んでいる書き起こし
    private struct Job {
        var token = UUID()
        var transcription: MeetingTranscription
        var task: Task<Void, Never>
    }

    convenience init() { self.init(Dependencies()) }

    init(_ dependencies: Dependencies) { self.dependencies = dependencies }

    /// `--snapshot` とテストで、決まった状態を出すためのもの
    init(preview phase: Phase, meetingID: UUID? = nil, startedAt: Date? = nil, warnings: [Warning] = [], startError: String? = nil) {
        dependencies = Dependencies()
        self.phase = phase
        self.meetingID = meetingID
        self.startedAt = startedAt
        self.warnings = warnings
        self.startError = startError
    }

    private var store: MeetingStore { dependencies.store() }

    // MARK: - 録音

    /// 録音を始める。書き起こせた発言は MeetingStore に足していく
    func start(_ kind: Meeting.Kind) {
        guard phase == .idle else { return }
        phase = .starting
        startError = nil
        stopReason = nil
        watchStore()
        let token = UUID()
        startToken = token
        starting = Task {
            do {
                try await open(kind)
            } catch {
                // 準備の間に止めたのなら、理由を出さない
                guard token == startToken, !Task.isCancelled else { return }
                if !(error is CancellationError) { startError = error.localizedDescription }
                phase = .idle
            }
            starting = nil
        }
    }

    private struct StartError: LocalizedError { var errorDescription: String? }

    private func open(_ kind: Meeting.Kind) async throws {
        guard await dependencies.requestMicrophone() else {
            throw StartError(errorDescription: t("マイクへのアクセスを許可してください", "Allow microphone access in System Settings"))
        }
        try Task.checkCancellation()
        let meeting = Meeting(kind: kind)
        guard let folder = store.folder(meeting.id) else { throw CancellationError() }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var isStarted = false
        defer { if !isStarted { try? FileManager.default.removeItem(at: folder) } }
        if let free = dependencies.freeSpace(folder), free < MeetingHealth.fullDisk { throw StartError(errorDescription: Self.diskFull) }

        let capture = dependencies.makeCapture()
        let recorder = try MeetingRecorder(folder: folder, kind: kind, now: { capture.now })
        recorder.muteMicrophone(isDictating)
        capture.selectMicrophone(dependencies.settings().settings.microphoneUID)
        do {
            try await capture.start(kind) { [weak recorder] in recorder?.receive($0, $1, at: $2) }
            try Task.checkCancellation()
        } catch {
            await capture.stop()
            throw error
        }
        isStarted = true
        // 画面が隠れている間に動きを遅くされたり、操作しない間に Mac がスリープしたりしないようにする
        let activity = ProcessInfo.processInfo.beginActivity(options: .userInitiated, reason: "Recording a meeting")
        store.save(meeting)
        active = Active(id: meeting.id, kind: kind, capture: capture, recorder: recorder, folder: folder, activity: activity)
        // 準備の間に、音声入力の状態が変わっていることがある
        recorder.muteMicrophone(isDictating)
        meetingID = meeting.id
        startedAt = meeting.start
        phase = .recording
        watchRecording()
        transcribe(meeting.id, kind: kind, microphone: recorder.microphone, system: recorder.system)
    }

    private static var diskFull: String {
        t("ディスクの空きが足りないので録音できません。空きを増やしてください。", "There isn’t enough free disk space to record. Free up some space.")
    }

    /// 録音を止める。残りの書き起こしは裏で続き、終わったら議事録を作り始める（MinutesCoordinator）
    func stop() {
        guard let active else {
            guard let starting else { return }
            starting.cancel()
            self.starting = nil
            phase = .idle
            return
        }
        active.watch?.cancel()
        if let sleep = active.sleep { NSWorkspace.shared.notificationCenter.removeObserver(sleep) }
        let id = active.id, elapsed = active.capture.now
        self.active = nil
        phase = .idle
        meetingID = nil
        startedAt = nil
        warnings = []
        (levels.me, levels.others) = (0, 0)
        store.update(id) {
            $0.stage = .transcribing
            $0.duration = elapsed
            $0.problem = jobs[id]?.transcription.problem
        }
        closing[id] = Task { [store] in
            await active.capture.stop()
            let recorder = active.recorder
            let duration = await Task.detached { recorder.finish() }.value
            store.update(id) { $0.duration = duration }
            ProcessInfo.processInfo.endActivity(active.activity)
            closing[id] = nil
        }
    }

    private func stop(because reason: String) {
        guard active != nil else { return }
        stop()
        stopReason = reason
    }

    /// 音声入力がマイクを使っているか。使っている間の声は、別の相手に話しているので、会議には無音として書く
    func setDictating(_ isDictating: Bool) {
        self.isDictating = isDictating
        active?.recorder.muteMicrophone(isDictating)
    }

    private func watchRecording() {
        active?.watch = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(100))
                guard !Task.isCancelled else { return }
                self?.tick()
            }
        }
        active?.sleep = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.stop(because: t("Mac がスリープしたので録音を止めました。ここまでの録音は残っています。", "Recording stopped because the Mac went to sleep. What was recorded so far is kept."))
            }
        }
    }

    private func tick() {
        guard let active else { return }
        let status = active.recorder.takeStatus()
        if levels.me != status.microphoneLevel { levels.me = status.microphoneLevel }
        if levels.others != status.systemLevel { levels.others = status.systemLevel }
        if let failure = status.failure {
            return stop(because: t("録音を保存できないので止めました（\(failure)）。ここまでの録音は残っています。", "Recording stopped because it couldn’t be saved (\(failure)). What was recorded so far is kept."))
        }
        self.active?.ticks += 1
        guard active.ticks % 10 == 0, !active.isChecking else { return }
        self.active?.isChecking = true
        active.capture.selectMicrophone(dependencies.settings().settings.microphoneUID)
        let capture = active.capture, folder = active.folder, id = active.id, freeSpace = dependencies.freeSpace
        // 装置とディスクの様子を調べるのに時間がかかっても、画面を止めない
        Task {
            let (isPlaying, free) = await Task.detached { (capture.isOtherAppPlaying, freeSpace(folder)) }.value
            check(id, status, isOtherAppPlaying: isPlaying, free: free)
        }
    }

    private func check(_ id: UUID, _ status: MeetingRecorder.Status, isOtherAppPlaying: Bool, free: Int64?) {
        guard var active, active.id == id else { return }
        active.isChecking = false
        active.warnings = active.health.warnings(status, kind: active.kind, now: active.capture.now, isOtherAppPlaying: isOtherAppPlaying, free: free)
        self.active = active
        if let free, free < MeetingHealth.fullDisk {
            return stop(because: t("ディスクの空きが足りないので録音を止めました。ここまでの録音は残っています。", "Recording stopped because the disk is almost full. What was recorded so far is kept."))
        }
        updateWarnings()
    }

    private func updateWarnings() {
        guard let active else { return }
        let new = active.warnings + (jobs[active.id]?.transcription.problem.map { [.transcription($0)] } ?? [])
        if warnings != new { warnings = new }
    }

    /// 会議が消されたら、その録音と書き起こしを止める
    private func watchStore() {
        guard storeChange == nil else { return }
        // 通知は一覧が変わる直前に届く。その場で止めると、消している途中の会議を保存し直して、フォルダを作り直してしまう
        storeChange = store.$meetings.receive(on: DispatchQueue.main).sink { [weak self] _ in
            guard let self, active != nil || !jobs.isEmpty else { return }
            let ids = Set(store.meetings.map(\.id))
            for (id, job) in jobs where !ids.contains(id) {
                job.task.cancel()
                jobs[id] = nil
            }
            if let active, !ids.contains(active.id) { stop() }
        }
    }

    // MARK: - 書き起こし

    /// previous は、終わるのを待つ書き起こし
    private func transcribe(_ id: UUID, kind: Meeting.Kind, microphone: MeetingTrack, system: MeetingTrack?, after previous: Task<Void, Never>? = nil) {
        let token = UUID()
        let transcription = MeetingTranscription(id, kind: kind, microphone: microphone, system: system, store: store, dependencies: dependencies,
                                                 isRecording: { [weak self] in self?.active?.id == id }) { [weak self] problem in
            guard let self, jobs[id]?.token == token else { return }
            // 録音中は知らせに出す。止めた後は、一覧と会議の画面に出す
            if active?.id == id { updateWarnings() } else { store.update(id) { $0.problem = problem } }
        }
        let task = Task {
            await previous?.value
            guard !Task.isCancelled else { return }
            let activity = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep, reason: "Transcribing a meeting")
            defer { ProcessInfo.processInfo.endActivity(activity) }
            let problem = await transcription.run()
            // 録音の長さを書き終えてから、終わったことにする。書けなくなったときは、録音を止めるより先に読み終えることがある
            while active?.id == id, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(50)) }
            await closing[id]?.value
            guard !Task.isCancelled, jobs[id]?.token == token else { return }
            jobs[id] = nil
            if let problem { store.update(id) { $0.problem = problem } } else { finish(id) }
        }
        jobs[id] = Job(token: token, transcription: transcription, task: task)
    }

    private func finish(_ id: UUID) {
        guard store.meeting(id) != nil else { return }
        let settings = dependencies.settings().settings
        // 録音を先に消す。逆の順では、間で落ちたときに、消すはずの録音が残り続ける
        if !settings.keepMeetingAudio { store.deleteAudio(id) }
        store.update(id) {
            $0.stage = .finished
            $0.problem = nil
        }
        dependencies.onFinished(id, settings)
    }

    /// 起動したときに呼ぶ。前回、録音か書き起こしの途中で終わった会議を、残っている録音から書き起こす
    func resumeUnfinished() {
        watchStore()
        // 1 つずつ、新しい会議から始める
        var previous: Task<Void, Never>?
        for meeting in store.meetings where meeting.stage != .finished && meeting.id != meetingID && jobs[meeting.id] == nil {
            transcribeRecorded(meeting, after: previous)
            previous = jobs[meeting.id]?.task ?? previous
        }
    }

    /// 書き起こしが止まった会議を、残っている録音からやり直す。済んだところは書き起こし直さず、続きから始める
    func retryTranscription(_ id: UUID) {
        guard let meeting = store.meeting(id), meeting.stage != .finished, id != meetingID, closing[id] == nil else { return }
        watchStore()
        let old = jobs[id]?.task
        old?.cancel()
        jobs[id] = nil
        transcribeRecorded(meeting, after: old)
    }

    private func transcribeRecorded(_ meeting: Meeting, after previous: Task<Void, Never>?) {
        let id = meeting.id
        guard let folder = store.folder(id) else { return }
        let files = MeetingFiles.audio(in: folder)
        let lengths = files.map { MeetingFiles.samples($0).map { Double($0) / MeetingTimeline.rate } }
        let recorded = lengths.compactMap { $0 }.max()
        store.update(id) {
            $0.stage = .transcribing
            $0.duration = max($0.duration, recorded ?? 0)
            $0.problem = nil
        }
        guard lengths[0] != nil else {
            // 録音は、書き起こしが終わってから消す。もう最後まで済んでいれば、消した直後に終わっただけ
            let speakers: [Utterance.Speaker] = meeting.kind == .online ? [.me, .others] : [.room]
            if speakers.allSatisfy({ store.transcribed($0, in: id) >= meeting.duration - 1 }) { return finish(id) }
            return store.update(id) {
                $0.hasAudio = false
                $0.stage = .finished
                $0.problem = t("録音のファイルがないので、続きを書き起こせません", "The recording is missing, so the rest can’t be transcribed")
            }
        }
        transcribe(id, kind: meeting.kind, microphone: MeetingTrack(recorded: files[0]),
                   system: meeting.kind == .online && lengths[1] != nil ? MeetingTrack(recorded: files[1]) : nil, after: previous)
    }

    /// 録音のファイルを閉じて、書き起こしが終わるか止まるのを待つ（CLI とテスト用）
    func finishWork(_ id: UUID) async {
        await closing[id]?.value
        while let job = jobs[id] { await job.task.value }
    }
}
