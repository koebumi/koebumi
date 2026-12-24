import Foundation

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

    /// 録音が終わった後に、続けて失敗したらあきらめる回数。録音は残るので、後でやり直せる
    private static let maxFailures = 3
    /// 発言がないところを読み終えた位置を、ファイルに残す間隔（秒）
    private static let progressInterval: TimeInterval = 60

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
    /// 録音しているか。録音中は、何度失敗してもあきらめない
    private let isRecording: () -> Bool
    /// 止まっている理由が変わった。nil なら書き起こせている
    private let onProblem: (String?) -> Void

    private var positions: [Utterance.Speaker: TimeInterval] = [:]
    private var problems: [Utterance.Speaker: String] = [:]
    private var saveFailure: [Utterance.Speaker: Error] = [:]

    var problem: String? { tracks.lazy.compactMap { self.problems[$0.speaker] }.first }

    init(_ id: UUID, kind: Meeting.Kind, microphone: MeetingTrack, system: MeetingTrack?, store: MeetingStore,
         dependencies: MeetingController.Dependencies, isRecording: @escaping () -> Bool, onProblem: @escaping (String?) -> Void) {
        self.id = id
        self.store = store
        self.dependencies = dependencies
        self.isRecording = isRecording
        self.onProblem = onProblem
        switch kind {
        case .online:
            tracks = [Track(speaker: .me, audio: microphone, echo: system)] + (system.map { [Track(speaker: .others, audio: $0)] } ?? [])
        case .inPerson:
            tracks = [Track(speaker: .room, audio: microphone)]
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
        return problem
    }

    private func run(_ track: Track) async {
        let speaker = track.speaker
        positions[speaker] = store.transcribed(speaker, in: id)
        var retries = 0, failures = 0
        while !Task.isCancelled {
            let settings = dependencies.settings().settings
            let engine = Engine(settings), start = positions[speaker] ?? 0
            do {
                if let obstacle = dependencies.obstacle(settings) { throw Blocked(errorDescription: obstacle) }
                try await transcriber(settings, engine, track).run(track.audio.url, from: start) { [weak self] position, section in
                    await self?.advance(speaker, position, section)
                }
                if let failure = saveFailure[speaker] { throw failure }
                try store.setTranscribed(speaker, until: Double(track.audio.count) / MeetingTimeline.rate, in: id)
                return setProblem(nil, speaker)
            } catch is EngineChanged {
                (retries, failures) = (0, 0)
            } catch {
                if Task.isCancelled { return }
                saveFailure[speaker] = nil
                if positions[speaker] ?? 0 > start { (retries, failures) = (0, 0) }
                setProblem(error.localizedDescription, speaker)
                let isBlocked = error is Blocked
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
        transcriber.open = { _, start in
            try MeetingAudioSource(source.value.0, from: start, system: source.value.1?.0, reducer: source.value.1?.1)
        }
        transcriber.waitForTurn = { [weak self] in try await self?.waitForTurn(engine, track.speaker) }
        return transcriber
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
            } else if position - store.transcribed(speaker, in: id) >= Self.progressInterval {
                try store.setTranscribed(speaker, until: position, in: id)
            }
            positions[speaker] = max(positions[speaker] ?? 0, position)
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
