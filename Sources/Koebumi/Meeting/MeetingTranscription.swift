import Foundation

/// 会議の区間を、1 つずつ認識に渡す順番。この Mac のモデルは 1 本の列で動くので、2 系統の区間が続けて並ぶと、後から来た音声入力が両方を待つ
@MainActor
final class SectionTurn {
    private var isTaken = false
    private var waiting: [(id: UUID, continuation: CheckedContinuation<Void, Error>)] = []

    func take() async throws {
        try Task.checkCancellation()
        guard isTaken else {
            isTaken = true
            return
        }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { waiting.append((id, $0)) }
        } onCancel: {
            Task { @MainActor in
                // もう順番が来ていれば、受け取った側が次へ渡す
                guard let i = self.waiting.firstIndex(where: { $0.id == id }) else { return }
                self.waiting.remove(at: i).continuation.resume(throwing: CancellationError())
            }
        }
    }

    /// 質問に答える部品の、まだ返っていない認識。オフとオンや次の会議で CueListener を作り直しても、認識を重ねないように、ここに置く
    enum CueRecognition { case running, overdue }
    var cueRecognition: CueRecognition?

    /// 確定の文を認識している
    var isBusy: Bool { isTaken }

    /// 空いているときだけ取る。待たない（仮の文の認識は、確定の文を遅らせない）
    func tryTake() -> Bool {
        guard !isTaken else { return false }
        isTaken = true
        return true
    }

    func give() {
        if waiting.isEmpty { isTaken = false } else { waiting.removeFirst().continuation.resume() }
    }
}

/// 会議 1 つ分の書き起こし。マイクと Mac の音を、録音中のファイルから別々に書き起こして MeetingStore に足す。
/// 録音中に書き起こせなくなったら（モデルがない、サービスにつながらないなど）、直るまで待って続きから始める
@MainActor
final class MeetingTranscription {
    /// 書き起こしに関わる設定。変わったら、次の区間から新しいエンジンを使う
    private struct Engine: Equatable {
        var choice: SpeechEngineChoice
        var model: String
        var baseURL: String
        var languages: [String]
        var removesFillers: Bool

        init(_ settings: AppSettings) {
            choice = SpeechEngineChoice(settings)
            model = settings.sttModel(settings.sttProvider)
            baseURL = settings.sttBaseURL(settings.sttProvider)
            languages = settings.sttLanguages(current: settings.currentDictationLanguage)
            removesFillers = settings.removeFillersInTranscript
        }
    }

    private struct EngineChanged: Error {}

    /// 始める前に分かる理由。音声をどこにも送らずに確かめられるので、直るまで何度でも確かめてよい
    private struct Blocked: LocalizedError {
        var errorDescription: String?
    }

    /// 録音が終わった後に、続けて失敗したらあきらめる回数。録音は残るので、後でやり直せる。
    /// 同じ区間が続けてこれだけ失敗したら、その区間だけの問題かを確かめる（isWorking）
    private static let maxFailures = 3
    /// 発言がないところを読み終えた位置を、ファイルに残す間隔（秒）
    private static let progressInterval: TimeInterval = 60

    /// その区間だけの問題かを確かめるのに、先の区間をいくつまで試すか。続けて 2 つまで認識できない区間があっても、先へ進める
    private static let probes = 3
    /// 先の区間を探す長さ（秒）
    private static let probeRange: TimeInterval = 600

    private struct Track {
        var speaker: Utterance.Speaker
        var audio: MeetingTrack
        /// audio から除く、この Mac の音
        var echo: MeetingTrack?
    }

    private let id: UUID
    private let store: MeetingStore
    private let dependencies: MeetingController.Dependencies
    private let tracks: [Track]
    private let turn: SectionTurn
    /// 回り込みがあるかを知らせる先。録音中の会議だけが持つ
    private let presence: EchoPresence?
    /// 録音しているか。録音中は、何度失敗してもあきらめない
    private let isRecording: () -> Bool
    /// 止まっている理由が変わった。nil なら書き起こせている
    private let onProblem: (String?) -> Void
    /// ある話し手の書き起こしが、この位置（秒）まで済んだ。発言があれば、保存した直後に呼ぶ
    private let onAdvance: (Utterance.Speaker, TimeInterval, TranscribedSection?) -> Void

    private var positions: [Utterance.Speaker: TimeInterval] = [:]
    private var problems: [Utterance.Speaker: String] = [:]
    private var saveFailure: [Utterance.Speaker: Error] = [:]
    /// 始められない理由（Blocked）を出しているもの
    private var blocked: Set<Utterance.Speaker> = []
    /// 認識に失敗して止まった区間
    private var failed: [Utterance.Speaker: AudioSection] = [:]

    var problem: String? { tracks.lazy.compactMap { self.problems[$0.speaker] }.first }

    /// microphone と system は、ファイルが残っているものだけを渡す
    init(_ id: UUID, kind: Meeting.Kind, microphone: MeetingTrack?, system: MeetingTrack?, store: MeetingStore,
         dependencies: MeetingController.Dependencies, turn: SectionTurn, presence: EchoPresence? = nil, isRecording: @escaping () -> Bool, onProblem: @escaping (String?) -> Void,
         onAdvance: @escaping (Utterance.Speaker, TimeInterval, TranscribedSection?) -> Void = { _, _, _ in }) {
        self.id = id
        self.store = store
        self.dependencies = dependencies
        self.turn = turn
        self.presence = presence
        self.isRecording = isRecording
        self.onProblem = onProblem
        self.onAdvance = onAdvance
        switch kind {
        case .online:
            tracks = (microphone.map { [Track(speaker: .me, audio: $0, echo: system)] } ?? []) + (system.map { [Track(speaker: .others, audio: $0)] } ?? [])
        case .inPerson:
            tracks = microphone.map { [Track(speaker: .room, audio: $0)] } ?? []
        }
    }

    /// 最後まで書き起こす。途中であきらめたら、理由を返す
    func run() async -> String? {
        // 片方が失敗しても、もう片方は最後まで進める
        await withTaskGroup(of: Void.self) { group in
            for track in tracks {
                group.addTask { await self.run(track) }
            }
        }
        // 片方だけが止まったのなら、もう片方の文で、区間だけの問題かを確かめられるようになっている（pass）
        for track in tracks where problems[track.speaker] != nil && !Task.isCancelled && tracks.contains(where: { problems[$0.speaker] == nil }) {
            await run(track)
        }
        return problem
    }

    private func run(_ track: Track) async {
        let speaker = track.speaker
        positions[speaker] = store.transcribed(speaker, in: id)
        var retries = 0, failures = 0
        // 同じ区間が続けて失敗した回数
        var stuck: (voice: Range<Int>, count: Int)?
        while !Task.isCancelled {
            let settings = dependencies.settings().settings
            let engine = Engine(settings), start = positions[speaker] ?? 0
            failed[speaker] = nil
            do {
                if let obstacle = dependencies.obstacle(settings) { throw Blocked(errorDescription: obstacle) }
                // 次の声を待たずに、知らせを消す
                if blocked.remove(speaker) != nil { setProblem(nil, speaker) }
                try await transcriber(settings, engine, track).run(track.audio.url, from: start) { [weak self] position, section in
                    await self?.advance(speaker, position, section)
                }
                if let failure = saveFailure[speaker] { throw failure }
                try store.setTranscribed(speaker, until: Double(track.audio.count) / MeetingTimeline.rate, in: id)
                return setProblem(nil, speaker)
            } catch is EngineChanged {
                (retries, failures, stuck) = (0, 0, nil)
            } catch {
                if Task.isCancelled { return }
                // 保存できないのは、区間のせいではない
                let section = saveFailure[speaker] == nil ? failed[speaker] : nil
                saveFailure[speaker] = nil
                if positions[speaker] ?? 0 > start { (retries, failures) = (0, 0) }
                setProblem(error.localizedDescription, speaker)
                let isBlocked = error is Blocked
                if isBlocked { blocked.insert(speaker) }
                stuck = section.map { section in
                    // 読み始める位置が変わると、声の範囲も少し変わることがある
                    (section.voice, stuck.map { $0.voice.overlaps(section.voice) ? $0.count + 1 : 1 } ?? 1)
                }
                if let section, let count = stuck?.count, count >= Self.maxFailures, await pass(section, track, settings, engine) {
                    (retries, failures, stuck) = (0, 0, nil)
                    continue
                }
                if Task.isCancelled { return }
                if !isRecording(), !isBlocked {
                    failures += 1
                    if failures >= Self.maxFailures { return }
                }
                await wait(dependencies.retryDelay(retries), engine, isBlocked: isBlocked)
                retries += 1
            }
        }
    }

    private func transcriber(_ settings: AppSettings, _ engine: Engine, _ track: Track) -> FileTranscriber {
        var transcriber = dependencies.transcriber(settings)
        let echo = track.echo.map { ($0, dependencies.makeEchoReducer()) }
        let source = UncheckedBox((track.audio, echo))
        transcriber.open = { [presence] _, start in
            try MeetingAudioSource(source.value.0, from: start, system: source.value.1?.0, reducer: source.value.1?.1, presence: source.value.1 == nil ? nil : presence)
        }
        let recognize = transcriber.recognize, speaker = track.speaker
        transcriber.recognize = { [weak self, turn] audio in
            try await turn.take()
            do {
                // もう片方を待っている間に、音声入力が始まっていることがある
                try await self?.waitForTurn(engine, speaker)
                let recognized = try await recognize(audio)
                await turn.give()
                await self?.recognized(speaker)
                return recognized
            } catch {
                await turn.give()
                throw error
            }
        }
        transcriber.onFailure = { [weak self] in await self?.stopped(at: $0, speaker) }
        return transcriber
    }

    private func stopped(at section: AudioSection, _ speaker: Utterance.Speaker) { failed[speaker] = section }

    /// 何も聞き取れなくても、認識はできている
    private func recognized(_ speaker: Utterance.Speaker) {
        if !Task.isCancelled, saveFailure[speaker] == nil { setProblem(nil, speaker) }
    }

    // MARK: - 認識できない区間

    /// 続けて失敗した区間から先へ進む。ほかの区間も認識できないなら全体の問題（接続・モデル・キー・利用上限など）なので、進まずに false を返す。
    /// 失敗の種類では決めない。同じ 400 でも、その音声だけのこともキーや設定のこともあり、サービスごとに違う
    private func pass(_ section: AudioSection, _ track: Track, _ settings: AppSettings, _ engine: Engine) async -> Bool {
        let transcriber = transcriber(settings, engine, track), speaker = track.speaker
        let resume = Double(section.resume) / MeetingTimeline.rate
        do {
            guard try await isWorking(around: section, track, transcriber) else { return false }
            let result: TranscribedSection?
            // 確かめている間に、サービスが直ったのかもしれない
            do { result = try await transcriber.transcribe(section) } catch {
                if error is EngineChanged || Task.isCancelled { throw error }
                let voice = section.voice
                try store.skip(.init(speaker: speaker, start: Double(voice.lowerBound) / MeetingTimeline.rate, end: Double(voice.upperBound) / MeetingTimeline.rate),
                               resume: resume, in: id)
                positions[speaker] = resume
                onAdvance(speaker, resume, nil)
                setProblem(nil, speaker)
                return true
            }
            advance(speaker, resume, result)
            defer { saveFailure[speaker] = nil }
            return saveFailure[speaker] == nil
        } catch {
            // エンジンが変わったら、新しいエンジンで同じ区間からやり直す
            return error is EngineChanged && !Task.isCancelled
        }
    }

    /// 今、ほかの区間なら認識できるか。この会議で前に認識できた文があれば、まずそれを試す。
    /// 先の区間だけに頼ると、録音中は次に話すまで、最後の区間ではずっと、確かめられない
    private func isWorking(around section: AudioSection, _ track: Track, _ transcriber: FileTranscriber) async throws -> Bool {
        func works(_ sections: [AudioSection]) async throws -> Bool {
            for section in sections {
                do {
                    _ = try await transcriber.transcribe(section)
                    return true
                } catch {
                    if error is EngineChanged || Task.isCancelled { throw error }
                }
            }
            return false
        }
        let utterances = store.content(id).utterances
        if let known = utterances.last(where: { $0.speaker == track.speaker }) ?? utterances.last, let source = tracks.first(where: { $0.speaker == known.speaker }),
           let sample = try? await sections(source, from: known.start, to: known.end, maxDuration: transcriber.maxDuration).first,
           try await works([sample]) { return true }
        let ahead = (try? await sectionsAhead(of: section, track, maxDuration: transcriber.maxDuration)) ?? []
        return try await works(ahead)
    }

    /// 今までに録れたところだけを読む。録音中でも、続きを待たない
    private func recorded(_ track: Track, from start: TimeInterval) throws -> MeetingAudioSource {
        try MeetingAudioSource(MeetingTrack(recorded: track.audio.url), from: start, system: track.echo.map { MeetingTrack(recorded: $0.url) },
                               reducer: track.echo.map { _ in dependencies.makeEchoReducer() })
    }

    private func sectionsAhead(of section: AudioSection, _ track: Track, maxDuration: TimeInterval) async throws -> [AudioSection] {
        let source = try recorded(track, from: Double(section.resume) / MeetingTimeline.rate), queue = DispatchQueue(label: "Koebumi.MeetingProbe", qos: .userInitiated)
        let end = source.position + Int(Self.probeRange * MeetingTimeline.rate)
        var sectioner = AudioSectioner(from: source.position, maxDuration: maxDuration), found: [AudioSection] = []
        while found.count < Self.probes, source.position < end, let samples = try await FileTranscriber.read(source, on: queue) { found += sectioner.append(samples) }
        if found.count < Self.probes { found += sectioner.finish() }
        return Array(found.prefix(Self.probes))
    }

    /// 声の範囲（秒）を読み直して、認識に渡す区間にする。前後の無音も、隣の発言にかからない分だけ付ける
    private func sections(_ track: Track, from start: TimeInterval, to end: TimeInterval, maxDuration: TimeInterval) async throws -> [AudioSection] {
        let around = store.content(id).utterances.filter { $0.speaker == track.speaker }.map { ($0.start, $0.end) }
            + (store.meeting(id)?.missed ?? []).filter { $0.speaker == track.speaker }.map { ($0.start, $0.end) }
        let from = max(0, start - AudioSectioner.padding, around.map(\.1).filter { $0 <= start }.max() ?? 0)
        let to = min(end + AudioSectioner.padding, around.map(\.0).filter { $0 >= end }.min() ?? .infinity)
        let source = try recorded(track, from: from), queue = DispatchQueue(label: "Koebumi.MeetingProbe", qos: .userInitiated)
        var offset = source.position
        let count = Int(to * MeetingTimeline.rate) - offset
        var samples: [Float] = []
        while samples.count < count, let more = try await FileTranscriber.read(source, on: queue) { samples += more }
        let voice = Int(start * MeetingTimeline.rate)..<Int(end * MeetingTimeline.rate)
        // エンジンが変わって、区間の上限が短くなっていることがある
        return RecordedAudio(samples: Array(samples.prefix(count))).split(maxDuration: maxDuration).compactMap { part in
            defer { offset += part.samples.count }
            let range = voice.clamped(to: offset..<offset + part.samples.count)
            return range.isEmpty ? nil : AudioSection(samples: part.samples, offset: offset, voice: range, resume: range.upperBound)
        }
    }

    /// 飛ばした区間だけを、もう一度書き起こす。できなかった区間は、記録に残したままにして、理由を返す
    func retryMissed() async -> String? {
        var reason: String?
        for missed in store.meeting(id)?.missed ?? [] {
            guard let track = tracks.first(where: { $0.speaker == missed.speaker }) else {
                reason = t("録音のファイルがありません。", "The recording is missing.")
                continue
            }
            var isDone = false
            while !isDone, !Task.isCancelled {
                let settings = dependencies.settings().settings
                // ほかの区間も、同じ理由で始められない
                if let obstacle = dependencies.obstacle(settings) { return obstacle }
                let transcriber = transcriber(settings, Engine(settings), track)
                do {
                    var found: [TranscribedSection] = []
                    for section in try await sections(track, from: missed.start, to: missed.end, maxDuration: transcriber.maxDuration) {
                        if let transcribed = try await transcriber.transcribe(section) { found.append(transcribed) }
                    }
                    guard !Task.isCancelled else { return nil }
                    try store.recover(missed, with: found, in: id)
                    isDone = true
                } catch {
                    // エンジンを変えたら、新しいエンジンで同じ区間をやり直す
                    isDone = !(error is EngineChanged)
                    if isDone { reason = error.localizedDescription }
                }
            }
        }
        return reason
    }

    /// 区間を認識する前に呼ばれる。音声入力の録音とその後の処理の間は、同じ認識のプロセスを使わずに待つ
    private func waitForTurn(_ engine: Engine, _ speaker: Utterance.Speaker) async throws {
        while dependencies.isDictating() { try await Task.sleep(for: dependencies.turnInterval) }
        // 保存できなかった区間より先には進まない
        if let failure = saveFailure[speaker] { throw failure }
        guard Engine(dependencies.settings().settings) == engine else { throw EngineChanged() }
    }

    /// 失敗した後に待つ。エンジンを変えるか、始められない理由がなくなったら、すぐに始める
    private func wait(_ seconds: TimeInterval, _ engine: Engine, isBlocked: Bool) async {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(min(isBlocked ? 3 : 1, seconds)))
            let settings = dependencies.settings().settings
            if Engine(settings) != engine { return }
            if isBlocked {
                if dependencies.obstacle(settings) == nil { return }
            } else if .now >= deadline {
                return
            }
        }
    }

    private func advance(_ speaker: Utterance.Speaker, _ position: TimeInterval, _ section: TranscribedSection?) {
        // 取り消した後に届いた結果は、続きから始めたときにもう一度届く。保存できなかった区間の先は、残さない
        guard !Task.isCancelled, saveFailure[speaker] == nil else { return }
        do {
            if let section {
                try store.append(speaker, start: section.start, end: section.end, text: section.text, resume: position, to: id)
                // 飛ばしたことを記録した直後に落ちて、やり直したら書き起こせた
                let isRecovered: (Meeting.Missed) -> Bool = { $0.overlaps(speaker, section.start, section.end) }
                if store.meeting(id)?.missed.contains(where: isRecovered) == true { store.update(id) { $0.missed.removeAll(where: isRecovered) } }
            } else if position - store.transcribed(speaker, in: id) >= Self.progressInterval {
                try store.setTranscribed(speaker, until: position, in: id)
            }
            positions[speaker] = max(positions[speaker] ?? 0, position)
            onAdvance(speaker, position, section)
            if section != nil { setProblem(nil, speaker) }
        } catch {
            NSLog("Koebumi: could not save the transcript: \((error as NSError).domain) \((error as NSError).code)")
            saveFailure[speaker] = error
        }
    }

    private func setProblem(_ text: String?, _ speaker: Utterance.Speaker) {
        let before = problem
        problems[speaker] = text
        if problem != before { onProblem(problem) }
    }
}
