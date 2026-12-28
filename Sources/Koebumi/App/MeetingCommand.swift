import Foundation

/// 音声ファイルを、録音しているかのように流す
final class FileMeetingCapture: MeetingCapture, @unchecked Sendable {
    /// 1 回に渡す長さ（サンプル数）。マイクから届くのと同じくらいにする
    private static let chunk = 1600

    private struct Input {
        var channel: MeetingChannel
        var source: any AudioSource
        /// まだ渡していない音声と、その位置（サンプル数）
        var waiting: [Float] = []
        var position = 0
    }

    private let microphone: URL
    private let system: URL?
    private let isRealtime: Bool
    /// 流し終えた位置。実際の速さで流さないときは、これを時計にする
    private let fed = Locked<TimeInterval>(0)
    private let started = Locked<ContinuousClock.Instant?>(nil)
    private let task = Locked<Task<Void, Error>?>(nil)

    init(microphone: URL, system: URL?, isRealtime: Bool) {
        self.microphone = microphone
        self.system = system
        self.isRealtime = isRealtime
    }

    var now: TimeInterval {
        guard isRealtime else { return fed.value }
        return started.value.map { (ContinuousClock.now - $0) / .seconds(1) } ?? 0
    }

    var isOtherAppPlaying: Bool { false }
    func selectMicrophone(_ uid: String?) {}
    /// 何から鳴った音かは分からない。回り込みがあるかを測った結果だけで決める
    func watchDevices(_ changed: @escaping @Sendable (Bool?) -> Void) { changed(true) }

    func start(_ kind: Meeting.Kind, deliver: @escaping @Sendable (MeetingChannel, [Float], TimeInterval) -> Void) async throws {
        var inputs = [Input(channel: .microphone, source: try await AudioFileReader(microphone))]
        if let system { inputs.append(Input(channel: .system, source: try await AudioFileReader(system))) }
        started.value = .now
        let box = UncheckedBox(inputs)
        task.value = Task.detached { [self] in try await feed(box.value, deliver) }
    }

    /// 遅れているほうから順に渡す
    private func feed(_ inputs: [Input], _ deliver: (MeetingChannel, [Float], TimeInterval) -> Void) async throws {
        var inputs = inputs, end = 0
        while let i = inputs.indices.min(by: { inputs[$0].position < inputs[$1].position }) {
            try Task.checkCancellation()
            while inputs[i].waiting.count < Self.chunk, let more = try autoreleasepool(invoking: { try inputs[i].source.next() }) { inputs[i].waiting += more }
            let samples = Array(inputs[i].waiting.prefix(Self.chunk))
            guard !samples.isEmpty else {
                inputs.remove(at: i)
                continue
            }
            inputs[i].waiting.removeFirst(samples.count)
            let time = Double(inputs[i].position) / MeetingTimeline.rate
            inputs[i].position += samples.count
            end = max(end, inputs[i].position)
            if isRealtime {
                let wait = Double(inputs[i].position) / MeetingTimeline.rate - now
                if wait > 0 { try await Task.sleep(for: .seconds(wait)) }
            }
            deliver(inputs[i].channel, samples, time)
            fed.value = Double(inputs.map(\.position).min() ?? end) / MeetingTimeline.rate
        }
        fed.value = Double(end) / MeetingTimeline.rate
    }

    /// 最後まで流し終えるのを待つ
    func finishFeeding() async throws { try await task.value?.value }

    func stop() async {
        task.value?.cancel()
        _ = await task.value?.result
    }
}

/// 会議で出た質問を、送らずに数える
private final class CueCounter: CueAnswering, @unchecked Sendable {
    let count = Locked(0)
    func warm() async throws {}
    func run(_ request: CueRequest, onProgress: @escaping @Sendable (CueOutcome) -> Void) async -> CueOutcome {
        count.withLock { $0 += 1 }
        return CueOutcome(isQuestion: false, completed: 0)
    }
}

extension CLI {
    /// `--meeting-transcribe --mic FILE --system FILE`。会議の録音と同じ経路（書き足す → 読みながら書き起こす）で書き起こし、発言を時刻順に出す。
    /// `--live` を付けると、話している途中の文（仮の文）も、届いた時刻と一緒に標準エラーに出す（`--realtime` と一緒に使う）。
    /// `--cues` を付けると、「会議で出た質問に答える」に渡す発言も、届いた時刻と一緒に標準エラーに出す（`--realtime` と一緒に使う）。答えは作らず、送るはずだった件数だけを数える。
    /// 会議の保存先には触らず、一時フォルダに置いて、終わったら消す
    static func transcribeMeeting(_ args: [String]) async -> Int32 {
        func value(_ flag: String) -> String? {
            guard let i = args.firstIndex(of: flag), i + 1 < args.count else { return nil }
            return args[i + 1]
        }
        func log(_ text: String) { FileHandle.standardError.write(Data((text + "\n").utf8)) }
        guard let microphone = value("--mic") else {
            print(usage)
            return 2
        }
        if let problem = speechArgumentProblem(args) {
            print("ERROR: \(problem)")
            return 2
        }
        // --transcribe-file と同じく、引数で指定しなかったものは、保存してある設定と辞書を使う。保存先を替える前に読む
        var settings = speechSettings(args)
        let words = words(args)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("koebumi-meeting-\(UUID().uuidString)", isDirectory: true)
        Storage.rootOverride = folder
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        if let language = value("--lang") {
            settings.dictationLanguages = [language]
            settings.activeDictationLanguage = language
        }
        let system = value("--system").map(URL.init(fileURLWithPath:))
        let capture = FileMeetingCapture(microphone: URL(fileURLWithPath: microphone), system: system, isRealtime: args.contains("--realtime"))
        var dependencies = MeetingController.Dependencies()
        if let obstacle = dependencies.obstacle(settings) {
            print("ERROR: \(obstacle)")
            return 1
        }
        // 答える機能がオンのときだけ聞くので、この中だけオンにする
        if args.contains("--cues") { (settings.meetingCueOn, settings.meetingCueGeneral) = (true, true) }
        let store = MeetingStore(root: folder), settingsStore = SettingsStore(preview: settings)
        dependencies.store = { store }
        dependencies.settings = { settingsStore }
        dependencies.makeCapture = { capture }
        dependencies.transcriber = {
            FileTranscriber(settings: $0, language: $0.currentDictationLanguage, vocabulary: words.vocabulary, dictionary: words.dictionary, aliases: words.aliases)
        }
        dependencies.isDictating = { false }
        dependencies.requestMicrophone = { true }
        dependencies.makeWindowProbe = { _, _ in nil }
        dependencies.onFinished = { _, _ in }
        if args.contains("--live") { dependencies.live = .app { (words.vocabulary, words.dictionary, words.aliases) } }
        let counter = CueCounter()
        let cues = MeetingCues(.init(settings: settingsStore, materials: CueMaterialStore(file: nil), key: { _ in "unused" }, makeEngine: { _, _, _, _ in counter }, announce: { _ in }))
        var heard: [[String: Any]] = []
        if args.contains("--cues") {
            var cue = CueListener.Dependencies.app(cues: { cues }) { (words.vocabulary, words.dictionary, words.aliases) }
            cue.onRecognized = { spoken, text in
                let now = capture.now
                heard.append(["speaker": spoken.speaker.rawValue, "start": spoken.start, "voice_end": spoken.end, "decided": spoken.decided,
                              "detected": spoken.detected, "text_at": now, "text": text])
                log(String(format: "[%.2fs] 発言 %@ %.2f–%.2fs 話し終わり %.2fs（分かったのは %.2fs）+%.2fs: ", now, spoken.speaker.rawValue, spoken.start, spoken.end,
                           spoken.decided, spoken.detected, now - spoken.end) + text)
            }
            dependencies.cue = cue
        }
        let problems = cues.$hearingProblem.sink { if let problem = $0 { log("発言を文にできません: \(problem)") } }
        defer { problems.cancel() }
        let controller = MeetingController(dependencies)
        controller.drafts.setNeeded(true, by: "--live")
        // 行の番号と声の始まりを付けて、文か始まりが変わるたびに出す。消えた行は、文が空になる
        var shown: [Utterance.Speaker: [DraftSpan]] = [:]
        func show(_ event: MeetingDrafts.Event) {
            guard case .drafts(let speaker, let spans) = event else { return }
            func write(_ span: DraftSpan, _ text: String) {
                log(String(format: "[%.2fs] 仮 %@ #%d %.1fs: ", capture.now, speaker.rawValue, span.id, span.start) + text)
            }
            let old = shown.updateValue(spans, forKey: speaker) ?? []
            for span in old where !spans.contains(where: { $0.id == span.id }) { write(span, "") }
            for span in spans where !old.contains(where: { $0.id == span.id && $0.text == span.text && abs($0.start - span.start) < 0.05 }) { write(span, span.text) }
        }
        let events = controller.drafts.events.sink(receiveValue: show)
        defer { events.cancel() }
        let started = Date()
        controller.start(system == nil ? .inPerson : .online)
        while controller.phase == .starting { try? await Task.sleep(for: .milliseconds(5)) }
        guard let id = controller.meetingID else {
            print("ERROR: \(controller.startError ?? "could not start")")
            return 1
        }
        // 実際の速さで流すときは、話してから文が出るまでの遅れも分かる
        var delays: [TimeInterval] = []
        let watch = args.contains("--realtime") ? Task {
            var seen = 0
            while !Task.isCancelled {
                for utterance in store.content(id).utterances.sorted(by: { $0.id < $1.id }).dropFirst(seen) {
                    seen += 1
                    delays.append(capture.now - utterance.end)
                    log(String(format: "[%.1fs, +%.1fs] ", capture.now, capture.now - utterance.end) + "\(utterance.speaker.rawValue): \(utterance.text)")
                }
                try? await Task.sleep(for: .milliseconds(100))
            }
        } : nil
        do { try await capture.finishFeeding() } catch {
            print("ERROR: \(error.localizedDescription)")
            return 1
        }
        let fed = Date().timeIntervalSince(started)
        controller.stop()
        await controller.finishWork(id)
        watch?.cancel()
        let seconds = Date().timeIntervalSince(started)
        let content = store.content(id), meeting = store.meeting(id)
        if args.contains("--json") {
            var fields: [String: Any] = [
                "duration": meeting?.duration ?? 0, "seconds": seconds, "record_seconds": fed, "engine": SpeechEngineChoice(settings).id,
                "utterances": content.utterances.map {
                    ["id": $0.id, "speaker": $0.speaker.rawValue, "start": $0.start, "end": $0.end, "text": $0.text] as [String: Any]
                },
            ]
            fields["missed"] = (meeting?.missed ?? []).map { ["speaker": $0.speaker.rawValue, "start": $0.start, "end": $0.end] as [String: Any] }
            if let problem = meeting?.problem { fields["problem"] = problem }
            if !delays.isEmpty { fields["delays"] = delays }
            if args.contains("--cues") { (fields["cues"], fields["cue_requests"]) = (heard, counter.count.value) }
            guard let data = try? JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys]) else { return 1 }
            print(String(decoding: data, as: UTF8.self))
        } else {
            for utterance in content.utterances {
                print("[\(playbackTime(utterance.start))] " + (utterance.speaker == .room ? "" : utterance.speaker.title + ": ") + utterance.text)
            }
        }
        if args.contains("--cues") { log("質問かを確かめるために送るはずだった件数: \(counter.count.value)") }
        log(String(format: "%.1fs for %.1fs of audio", seconds, meeting?.duration ?? 0))
        if let problem = meeting?.problem { log("ERROR: \(problem)") }
        return meeting?.stage == .finished ? 0 : 1
    }
}
