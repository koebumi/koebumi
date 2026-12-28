import AppKit
import Combine
import Foundation

/// 会議の録音と書き起こし。画面を移っても続くように、アプリに 1 つだけ置く。
/// 録音はファイルに書きながら進め、書き起こしはそのファイルを読む。アプリが途中で終わっても、録れた分から続けられる
@MainActor
final class MeetingController: ObservableObject {
    static let shared: MeetingController = {
        var dependencies = Dependencies()
        dependencies.live = .app()
        dependencies.cue = .app()
        return MeetingController(dependencies)
    }()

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
        var makeEchoReducer: @MainActor () -> EchoReducer = { MeetingEchoReducer() }
        var transcriber: @MainActor (AppSettings) -> FileTranscriber = { settings in
            let words = DictionaryStore.shared
            return FileTranscriber(settings: settings, language: settings.currentDictationLanguage, vocabulary: words.terms,
                                   dictionary: words.entries.map(DictionaryTerm.init), aliases: words.aliases)
        }
        /// 話している途中の文を作る認識。nil なら、確定の文だけを出す。テストで本物の認識を動かさないように、アプリと CLI だけが渡す
        var live: MeetingLiveText.Dependencies?
        /// 会議で出た質問に答える部品。live と同じく、アプリと CLI だけが渡す
        var cue: CueListener.Dependencies?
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
        /// 会議の画面を調べる記録。隠し設定がオフ（既定）なら nil。渡すのは、会議のフォルダと、会議の始まりからの秒数
        var makeWindowProbe: @MainActor (URL, @escaping @Sendable () -> TimeInterval) -> (any MeetingWindowProbing)? = { MeetingWindowProbe.ifEnabled(folder: $0, now: $1) }
        /// 書き起こしが終わった
        var onFinished: @MainActor (UUID, AppSettings) -> Void = { MinutesCoordinator.shared.writeAfterMeeting($0, settings: $1) }
    }

    @Published private(set) var phase: Phase = .idle
    /// 録音している会議。止めたら nil
    @Published private(set) var meetingID: UUID?
    /// 録音を始めた時刻。経過時間はここから数える
    @Published private(set) var startedAt: Date?
    @Published private(set) var warnings: [Warning] = []
    /// 飛ばした区間（Meeting.missed）だけを、もう一度書き起こしている会議
    @Published private(set) var retryingMissed: Set<UUID> = []
    /// 飛ばした区間をやり直しても、書き起こせなかった理由。次にやり直すまで残す
    @Published private(set) var missedProblems: [UUID: String] = [:]
    /// 始められなかった理由
    @Published var startError: String?
    /// 自分で止めていないのに、録音が止まった理由（空きがない、スリープした）。録れた分は残っている
    @Published var stopReason: String?
    let levels = Levels()
    /// 話している途中の文
    let drafts = MeetingDrafts()
    /// 話している途中の文を作る作りになっているか
    var makesDrafts: Bool { dependencies.live != nil }
    /// 最後に始めた会議の種類。phase が変わる前に決まる
    private(set) var kind: Meeting.Kind?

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
    /// 装置を開いている会議。一覧にはあるが、まだ録音していない（meetingID は nil）
    @Published private(set) var opening: Set<UUID> = []
    private let turn = SectionTurn()
    private var isDictating = false
    private var storeChange: AnyCancellable?

    /// 録音している会議
    private struct Active {
        var id: UUID
        var kind: Meeting.Kind
        var capture: any MeetingCapture
        var recorder: MeetingRecorder
        var live: MeetingLiveText?
        var cues: MeetingCues?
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
        var windowProbe: (any MeetingWindowProbing)?
    }

    /// 進んでいる書き起こし
    private struct Job {
        var token = UUID()
        var transcription: MeetingTranscription
        var task: Task<Void, Never>
    }

    init(_ dependencies: Dependencies) { self.dependencies = dependencies }

    /// `--snapshot` とテストで、決まった状態を出すためのもの
    init(preview phase: Phase, meetingID: UUID? = nil, startedAt: Date? = nil, warnings: [Warning] = [], startError: String? = nil,
         retryingMissed: Set<UUID> = [], missedProblems: [UUID: String] = [:], opening: Set<UUID> = []) {
        dependencies = Dependencies()
        self.phase = phase
        self.meetingID = meetingID
        self.startedAt = startedAt
        self.warnings = warnings
        self.startError = startError
        self.retryingMissed = retryingMissed
        self.missedProblems = missedProblems
        self.opening = opening
    }

    private var store: MeetingStore { dependencies.store() }

    // MARK: - 録音

    /// 録音を始める。書き起こせた発言は MeetingStore に足していく
    func start(_ kind: Meeting.Kind) {
        guard phase == .idle else { return }
        self.kind = kind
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
        defer {
            opening.remove(meeting.id)
            if !isStarted {
                store.delete(meeting.id)
                try? FileManager.default.removeItem(at: folder)
            }
        }
        if let free = dependencies.freeSpace(folder), free < MeetingHealth.fullDisk { throw StartError(errorDescription: Self.diskFull) }

        // 装置を開く前に一覧に入れる。開いている間に落ちても、残った録音を画面から消せる
        opening.insert(meeting.id)
        store.save(meeting)
        let capture = dependencies.makeCapture()
        let recorder = try MeetingRecorder(folder: folder, kind: kind, now: { capture.now })
        recorder.muteMicrophone(isDictating)
        capture.selectMicrophone(dependencies.settings().settings.microphoneUID)
        let presence = EchoPresence()
        capture.watchDevices { [weak capture] mayBeEarphones in capture.map { presence.devicesChanged(at: $0.now, mayBeEarphones: mayBeEarphones) } }
        do {
            try await capture.start(kind) { [weak recorder] in recorder?.receive($0, $1, at: $2) }
            try Task.checkCancellation()
            // 開いている間に、一覧から消された
            if store.meeting(meeting.id) == nil { throw CancellationError() }
        } catch {
            await capture.stop()
            throw error
        }
        isStarted = true
        // 画面が隠れている間に動きを遅くされたり、操作しない間に Mac がスリープしたりしないようにする
        let activity = ProcessInfo.processInfo.beginActivity(options: .userInitiated, reason: "Recording a meeting")
        active = Active(id: meeting.id, kind: kind, capture: capture, recorder: recorder, folder: folder, activity: activity)
        // 準備の間に、音声入力の状態が変わっていることがある
        recorder.muteMicrophone(isDictating)
        meetingID = meeting.id
        startedAt = meeting.start
        phase = .recording
        watchRecording()
        transcribe(meeting.id, kind: kind, microphone: recorder.microphone, system: recorder.system, presence: presence)
        // 録音が始まった後に、録音とは別に動かす。失敗しても、ここには伝わらない
        if kind == .online, let probe = dependencies.makeWindowProbe(folder, { capture.now }) {
            active?.windowProbe = probe
            probe.start()
        }
        if let cue = dependencies.cue { answerQuestions(cue, in: meeting.id, kind, recorder, presence, now: { capture.now }) }
        guard let live = dependencies.live else { return }
        do {
            active?.live = try MeetingLiveText(microphone: recorder.microphone, system: recorder.system, drafts: drafts, dependencies: live,
                                               settings: { [dependencies] in dependencies.settings().settings }, turn: turn, presence: presence, isDictating: dependencies.isDictating)
        } catch {
            NSLog("Koebumi: live meeting text is unavailable: \((error as NSError).domain) \((error as NSError).code)")
        }
    }

    /// 質問に答える部品に、この会議の始まりを伝える。オフなら、部品は音も読まない
    private func answerQuestions(_ cue: CueListener.Dependencies, in id: UUID, _ kind: Meeting.Kind, _ recorder: MeetingRecorder, _ presence: EchoPresence, now: @escaping () -> TimeInterval) {
        let cues = cue.cues()
        active?.cues = cues
        cues.begin(meeting: id, kind: kind, recorded: { [store] in store.content(id).utterances }, now: { now() }) { [turn, dependencies] onHeard, onProblem in
            try CueListener(microphone: recorder.microphone, system: recorder.system, dependencies: cue, settings: { dependencies.settings().settings }, turn: turn, presence: presence,
                            isDictating: dependencies.isDictating, now: now, onHeard: onHeard, onProblem: onProblem)
        }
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
        active.windowProbe?.stop()
        active.live?.stop()
        active.cues?.end()
        // 止めたら、仮の文はすぐに消す。止めた後は会議の画面に移り、残りの確定の文は数秒で届く
        drafts.clear()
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
            // 書き起こしの続きを待たせない。先に録音が消されるときは、消す側（MeetingStore.deleteAudio）が書く
            if active.windowProbe != nil { Task.detached(priority: .utility) { ProbeLevels.save(in: active.folder) } }
        }
    }

    /// 人が止めたのではないとき。理由を、小さな窓と議事録の画面に残す
    func stop(because reason: String) {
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

    /// previous は、終わるのを待つ書き起こし。missing は、録音の片方がなくて書き起こせないところがあるときの理由
    private func transcribe(_ id: UUID, kind: Meeting.Kind, microphone: MeetingTrack?, system: MeetingTrack?, presence: EchoPresence? = nil, missing: String? = nil, after previous: Task<Void, Never>? = nil) {
        let token = UUID()
        let transcription = MeetingTranscription(id, kind: kind, microphone: microphone, system: system, store: store, dependencies: dependencies, turn: turn, presence: presence,
                                                 isRecording: { [weak self] in self?.active?.id == id }, onProblem: { [weak self] problem in
            guard let self, jobs[id]?.token == token else { return }
            // 録音中は知らせに出す。止めた後は、一覧と会議の画面に出す
            if active?.id == id { updateWarnings() } else { store.update(id) { $0.problem = problem } }
        }, onAdvance: { [weak self] speaker, position, section in
            guard let active = self?.active, active.id == id else { return }
            active.live?.confirm(speaker, until: position, section)
        })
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
            if let problem { store.update(id) { $0.problem = problem } } else { finish(id, problem: missing) }
        }
        jobs[id] = Job(token: token, transcription: transcription, task: task)
    }

    private func finish(_ id: UUID, problem: String? = nil) {
        guard let meeting = store.meeting(id) else { return }
        let settings = dependencies.settings().settings
        // 録音を先に消す。逆の順では、間で落ちたときに、消すはずの録音が残り続ける。
        // 書き起こせなかったところがあれば、後でやり直せるように残す
        if !settings.keepMeetingAudio, meeting.missed.isEmpty { store.deleteAudio(id) }
        store.update(id) {
            $0.stage = .finished
            $0.problem = problem
        }
        dependencies.onFinished(id, settings)
    }

    /// 起動したときに呼ぶ。前回、録音か書き起こしの途中で終わった会議を、残っている録音から書き起こす
    func resumeUnfinished() {
        watchStore()
        // 1 つずつ、新しい会議から始める
        var previous: Task<Void, Never>?
        for meeting in store.meetings where meeting.stage != .finished && meeting.id != meetingID && !opening.contains(meeting.id) && jobs[meeting.id] == nil {
            transcribeRecorded(meeting, after: previous)
            previous = jobs[meeting.id]?.task ?? previous
        }
    }

    /// 書き起こしが止まった会議を、残っている録音からやり直す。済んだところは書き起こし直さず、続きから始める。
    /// 終わった会議では、飛ばした区間（Meeting.missed）だけをやり直す
    func retryTranscription(_ id: UUID) {
        guard let meeting = store.meeting(id), id != meetingID, !opening.contains(id), closing[id] == nil else { return }
        watchStore()
        if meeting.stage == .finished { return retryMissed(meeting) }
        let old = jobs[id]?.task
        old?.cancel()
        jobs[id] = nil
        transcribeRecorded(meeting, after: old)
    }

    private func retryMissed(_ meeting: Meeting) {
        let id = meeting.id
        guard !meeting.missed.isEmpty, jobs[id] == nil, let folder = store.folder(id) else { return }
        let tracks = Self.tracks(MeetingFiles.audio(in: folder), meeting.kind)
        let transcription = MeetingTranscription(id, kind: meeting.kind, microphone: tracks.microphone, system: tracks.system, store: store,
                                                 dependencies: dependencies, turn: turn, isRecording: { false }, onProblem: { _ in })
        let token = UUID()
        retryingMissed.insert(id)
        missedProblems[id] = nil
        jobs[id] = Job(token: token, transcription: transcription, task: Task {
            defer { retryingMissed.remove(id) }
            let problem = await transcription.retryMissed()
            guard !Task.isCancelled, jobs[id]?.token == token else { return }
            jobs[id] = nil
            missedProblems[id] = problem
            if store.meeting(id)?.missed.isEmpty == true, !dependencies.settings().settings.keepMeetingAudio { store.deleteAudio(id) }
        })
    }

    /// 残っている録音
    private static func tracks(_ files: [URL], _ kind: Meeting.Kind) -> (microphone: MeetingTrack?, system: MeetingTrack?) {
        func track(_ url: URL) -> MeetingTrack? { MeetingFiles.samples(url) == nil ? nil : MeetingTrack(recorded: url) }
        return (track(files[0]), kind == .online ? track(files[1]) : nil)
    }

    private func transcribeRecorded(_ meeting: Meeting, after previous: Task<Void, Never>?) {
        let id = meeting.id
        guard let folder = store.folder(id) else { return }
        let files = MeetingFiles.audio(in: folder)
        let lengths = files.map { MeetingFiles.samples($0).map { Double($0) / MeetingTimeline.rate } }
        // 録音中に落ちた会議では、長さがまだ書かれていない
        let duration = max(meeting.duration, lengths.compactMap { $0 }.max() ?? 0)
        store.update(id) {
            $0.stage = .transcribing
            $0.duration = duration
            $0.problem = nil
        }
        // 録音は、書き起こしが終わってから消す。もう最後まで済んでいれば、消した直後に終わっただけ
        let speakers: [Utterance.Speaker] = meeting.kind == .online ? [.me, .others] : [.room]
        let isUnread = zip(speakers, lengths).contains { speaker, length in
            length == nil && (duration == 0 || store.transcribed(speaker, in: id) < duration - 1)
        }
        let missing = isUnread ? t("録音のファイルがないので、続きを書き起こせません", "The recording is missing, so the rest can’t be transcribed") : nil
        let tracks = Self.tracks(files, meeting.kind)
        guard tracks.microphone != nil || tracks.system != nil else {
            guard let missing else { return finish(id) }
            return store.update(id) {
                $0.hasAudio = false
                $0.stage = .finished
                $0.problem = missing
            }
        }
        transcribe(id, kind: meeting.kind, microphone: tracks.microphone, system: tracks.system, missing: missing, after: previous)
    }

    /// 録音のファイルを閉じて、書き起こしが終わるか止まるのを待つ（CLI とテスト用）
    func finishWork(_ id: UUID) async {
        await closing[id]?.value
        while let job = jobs[id] { await job.task.value }
    }
}
