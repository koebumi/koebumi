import AVFoundation
import Foundation

/// 音声ファイルやテキストで認識と整形を試すためのコマンドラインモード。
/// 例: Koebumi --transcribe sample.aiff --mode translate --target en-US --category email
///     Koebumi --polish "えーと、明日は3時、いや4時です" --vocab "Claude Code=クロードコード,Koebumi" --json
@MainActor
enum CLI {
    static let usage = """
    usage: Koebumi (--transcribe <file> | --polish <text>) [--mode dictate|translate|ask] [--lang ja-JP] [--target en-US]
                 [--category chat] [--app Name] [--dir PATH] [--ssh HOST] [--selection TEXT] [--vocab "Term=heard|heard2,Term2~heard3"] [--json] [--prewarm] [--verbose] [--stream]
                 [--llm appleOnDevice|claude|claudeCode|codex|openAICompatible|none] [--stt apple|local|openai|groq|elevenLabs|custom] [--stt-model NAME] [--stt-base-url URL] [--verbatim | --no-fillers]
                 [--previous-question TEXT --previous-answer TEXT] [--stop-after SECONDS]
                 [--service openai|groq|openrouter|gemini|ollama|custom] [--base-url URL] [--model NAME]
           Koebumi --transcribe-file <audio or video> [--srt FILE] [--txt FILE] [--from SECONDS] [--section SECONDS] [--json] [--lang ja-JP] [--vocab SPEC] [--stt ...]
    """

    private static var streamFinishSeconds: TimeInterval = 0

    /// `--download-model NAME`。進み具合を 10% ごとに出す
    static func downloadModel(_ args: [String]) async -> Int32 {
        guard let i = args.firstIndex(of: "--download-model"), i + 1 < args.count,
              let model = LocalSpeechModel(rawValue: args[i + 1]) else {
            print("usage: Koebumi --download-model " + LocalSpeechModel.allCases.map(\.rawValue).joined(separator: "|"))
            return 2
        }
        final class Step: @unchecked Sendable {
            let lock = NSLock()
            var shown = -1
        }
        let step = Step()
        let start = Date()
        do {
            try await LocalSpeechRuntime.shared.download(model) { p in
                let tenth = Int(min(max(p, 0), 1) * 10)
                guard step.lock.withLock({ tenth > step.shown ? { step.shown = tenth; return true }() : false }) else { return }
                print("\(model.title): \(tenth * 10)%")
            }
            print(String(format: "ready: %@ (%.1fs)", model.title, Date().timeIntervalSince(start)))
            return 0
        } catch {
            print("failed: \(error.localizedDescription)")
            return 1
        }
    }

    /// 音声を 0.1 秒ずつ実際の速さでセッションに流し、途中の書き起こしを標準エラーに出す。セッションを作らないエンジンなら、まとめて認識する
    private static func stream(_ audio: RecordedAudio, to transcriber: Transcriber, request: TranscriptionRequest) async throws -> String {
        var request = request
        let start = Date()
        request.onLive = { event in
            switch event {
            case .transcribing:
                FileHandle.standardError.write(Data(String(format: "[%5.2fs] (書き起こし開始)\n", Date().timeIntervalSince(start)).utf8))
            case .progress(let confirmed, let tentative):
                // 確定していない部分は [ ] で囲む
                FileHandle.standardError.write(Data(String(format: "[%5.2fs] %@[%@]\n", Date().timeIntervalSince(start), confirmed, tentative).utf8))
            case .partial(let text), .final(let text):
                FileHandle.standardError.write(Data(String(format: "[%5.2fs] %@\n", Date().timeIntervalSince(start), text).utf8))
            }
        }
        guard let session = try await transcriber.makeSession(request) else {
            FileHandle.standardError.write(Data("(this engine does not transcribe while recording)\n".utf8))
            let t0 = Date()
            defer { streamFinishSeconds = Date().timeIntervalSince(t0) }
            return try await transcriber.transcribe(audio, request)
        }
        let chunk = Int(audio.sampleRate / 10)
        var i = 0
        while i < audio.samples.count {
            let end = min(i + chunk, audio.samples.count)
            if let buffer = AppleSpeechSession.buffer(from: Array(audio.samples[i..<end])) { session.append(buffer) }
            i = end
            let wait = Double(i) / audio.sampleRate - Date().timeIntervalSince(start)
            if wait > 0 { try await Task.sleep(for: .seconds(wait)) }
        }
        let t0 = Date()
        defer { streamFinishSeconds = Date().timeIntervalSince(t0) }
        return try await session.finish()
    }

    /// 保存した設定に、音声認識の引数を重ねる
    private static func speechSettings(_ args: [String]) -> AppSettings {
        func value(_ flag: String) -> String? {
            guard let i = args.firstIndex(of: flag), i + 1 < args.count else { return nil }
            return args[i + 1]
        }
        var settings = SettingsStore.shared.settings
        if let stt = value("--stt").flatMap(STTProvider.init(rawValue:)) { settings.sttProvider = stt }
        if let url = value("--stt-base-url") { settings.sttBaseURLs[settings.sttProvider.rawValue] = url }
        if let model = value("--stt-model") { settings.sttModels[settings.sttProvider.rawValue] = model }
        // 「えーと」などを残すか除くか（Haas ja v1.5 と ElevenLabs）。どちらもなければ設定に従う
        if args.contains("--verbatim") { settings.removeFillersInTranscript = false }
        if args.contains("--no-fillers") { settings.removeFillersInTranscript = true }
        return settings
    }

    /// 知らない名前の `--stt`・`--stt-model` は、始める前に知らせる。そのまま進むと、別のモデルで動いた結果を、頼んだモデルの結果と取り違える。
    /// クラウドのモデルの名前は、サービスの側で増えるので確かめない
    static func speechArgumentProblem(_ args: [String]) -> String? {
        func value(_ flag: String) -> String? {
            guard let i = args.firstIndex(of: flag), i + 1 < args.count else { return nil }
            return args[i + 1]
        }
        if let name = value("--stt"), STTProvider(rawValue: name) == nil {
            return "unknown --stt \(name): " + STTProvider.allCases.map(\.rawValue).joined(separator: "|")
        }
        guard let name = value("--stt-model"), !name.isEmpty else { return nil }
        switch speechSettings(args).sttProvider {
        case .apple:
            return "--stt-model \(name): Apple speech recognition has no models to choose. Add --stt local|openai|groq|elevenLabs|custom"
        case .local where LocalSpeechModel(rawValue: name) == nil:
            return "unknown --stt-model \(name): " + LocalSpeechModel.allCases.map(\.rawValue).joined(separator: "|")
        default:
            return nil
        }
    }

    /// `--vocab` の語。なければ保存してある辞書
    private static func words(_ args: [String]) -> (vocabulary: [String], aliases: [String: String], hints: [String: String], dictionary: [DictionaryTerm]) {
        guard let i = args.firstIndex(of: "--vocab"), i + 1 < args.count else {
            let store = DictionaryStore.shared
            return (store.terms, store.aliases, store.aliasHints, store.entries.map(DictionaryTerm.init))
        }
        let (vocabulary, aliases, hints) = parseVocabulary(args[i + 1])
        let dictionary = vocabulary.map { term in
            DictionaryTerm(term: term, heard: aliases.merging(hints) { a, _ in a }.filter { $0.value == term }.keys.sorted())
        }
        return (vocabulary, aliases, hints, dictionary)
    }

    /// `--transcribe-file FILE`。ファイルの書き起こしの画面と同じ処理で、音声・動画ファイルを書き起こす。進み具合は標準エラーに出す
    static func transcribeFile(_ args: [String]) async -> Int32 {
        func value(_ flag: String) -> String? {
            guard let i = args.firstIndex(of: flag), i + 1 < args.count else { return nil }
            return args[i + 1]
        }
        guard let path = value("--transcribe-file") else {
            print(usage)
            return 2
        }
        if let problem = speechArgumentProblem(args) {
            print("ERROR: \(problem)")
            return 2
        }
        // 長い書き起こしが終わってから保存に失敗しないように、先に確かめる
        for output in [value("--srt"), value("--txt")].compactMap({ $0 }) {
            guard let problem = outputProblem(output) else { continue }
            print("ERROR: \(problem)")
            return 1
        }
        let url = URL(fileURLWithPath: path)
        let settings = speechSettings(args)
        let words = words(args)
        var transcriber = FileTranscriber(settings: settings, language: value("--lang") ?? settings.currentDictationLanguage,
                                          vocabulary: words.vocabulary, dictionary: words.dictionary, aliases: words.aliases)
        if let seconds = value("--section").flatMap(Double.init) { transcriber.maxDuration = seconds }
        final class Result: @unchecked Sendable {
            let lock = NSLock()
            var sections: [TranscribedSection] = []
            var position: TimeInterval = 0
        }
        let result = Result()
        let started = Date()
        /// 書けなかったファイルがあれば、標準エラーに理由を出して false を返す
        func write(_ sections: [TranscribedSection]) -> Bool {
            var written = true
            for (path, contents) in [(value("--srt"), Subtitles.srt(sections)), (value("--txt"), Subtitles.text(sections) + "\n")] {
                guard let path else { continue }
                do { try contents.write(toFile: path, atomically: true, encoding: .utf8) } catch {
                    FileHandle.standardError.write(Data("ERROR: \(error.localizedDescription)\n".utf8))
                    written = false
                }
            }
            return written
        }
        transcriber.onPause = { if $0 { FileHandle.standardError.write(Data("(サービスの回数制限か混雑で待っています)\n".utf8)) } }
        do {
            let duration = try await AudioFileReader.duration(of: url)
            var from = value("--from").flatMap(Double.init) ?? 0, lastFailure: TimeInterval?
            while true {
                do {
                    try await transcriber.run(url, from: from, lastFailure: lastFailure) { position, section in
                        result.lock.withLock {
                            result.position = position
                            if let section { result.sections.append(section) }
                        }
                        FileHandle.standardError.write(Data("[\(playbackTime(position)) / \(playbackTime(duration))] \(section?.text ?? "")\n".utf8))
                    }
                    break
                } catch AudioFileError.readFailed(let time) where lastFailure == nil {
                    // 続きから 1 回だけやり直す。同じところで読めなければ、読めた分まで書き起こして終わる
                    lastFailure = time
                    from = max(from, result.lock.withLock { result.position })
                }
            }
            let sections = result.sections
            let written = write(sections)
            let seconds = Date().timeIntervalSince(started)
            if args.contains("--json") {
                let fields: [String: Any] = [
                    "duration": duration, "seconds": seconds, "engine": SpeechEngineChoice(settings).id,
                    "sections": sections.map { section in
                        ["start": section.start, "end": section.end, "text": section.text,
                         "words": section.words.map { ["text": $0.text, "start": $0.start, "end": $0.end] as [String: Any] }] as [String: Any]
                    },
                ]
                print(String(decoding: try JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys]), as: UTF8.self))
            } else {
                print(Subtitles.text(sections))
            }
            FileHandle.standardError.write(Data(String(format: "%.1fs for %.1fs of audio\n", seconds, duration).utf8))
            return written ? 0 : 1
        } catch {
            // 途中で失敗しても、できた分は書き出す。書けなければ標準出力に出す
            if !result.sections.isEmpty, !write(result.sections) { print(Subtitles.text(result.sections)) }
            print("ERROR: \(error.localizedDescription)")
            return 1
        }
    }

    /// path に書けない理由。書けそうなら nil
    static func outputProblem(_ path: String) -> String? {
        let url = URL(fileURLWithPath: path), files = FileManager.default
        let folder = url.deletingLastPathComponent().path
        var isFolder: ObjCBool = false
        if files.fileExists(atPath: url.path, isDirectory: &isFolder) {
            if isFolder.boolValue { return t("\(path) はフォルダです。保存するファイルの名前を付けてください。", "\(path) is a folder. Give the name of a file to save.") }
            if !files.isWritableFile(atPath: url.path) { return t("\(path) を書き換えられません。", "\(path) can’t be overwritten.") }
        }
        guard files.fileExists(atPath: folder, isDirectory: &isFolder), isFolder.boolValue else {
            return t("保存先のフォルダ \(folder) がありません。", "The folder \(folder) doesn’t exist.")
        }
        return files.isWritableFile(atPath: folder) ? nil : t("フォルダ \(folder) に書き込めません。", "The folder \(folder) isn’t writable.")
    }

    static func run(_ args: [String]) async -> Int32 {
        func value(_ flag: String) -> String? {
            guard let i = args.firstIndex(of: flag), i + 1 < args.count else { return nil }
            return args[i + 1]
        }
        let path = value("--transcribe")
        let text = value("--polish")
        guard path != nil || text != nil else {
            print(usage)
            return 2
        }
        if let problem = speechArgumentProblem(args) {
            print("ERROR: \(problem)")
            return 2
        }
        var settings = speechSettings(args)
        if let llm = value("--llm").flatMap(LLMProvider.init(rawValue:)) { settings.llmProvider = llm }
        if let service = value("--service").flatMap(CompatService.init(rawValue:)) { settings.compatService = service }
        if let url = value("--base-url") { settings.compatBaseURLs[settings.compatService.rawValue] = url }
        if let model = value("--model") {
            settings.claudeModel = model
            settings.codexModel = model
            settings.compatModels[settings.compatService.rawValue] = model
        }
        let mode = value("--mode").flatMap(Mode.init(rawValue:)) ?? .dictate
        let lang = value("--lang") ?? settings.currentDictationLanguage
        let category = value("--category").flatMap(AppCategory.init(rawValue:)) ?? .other
        let appName = value("--app") ?? "Terminal"
        let json = args.contains("--json")
        Polisher.verbose = args.contains("--verbose")
        let (vocabulary, aliases, aliasHints, dictionary) = words(args)

        func report(_ fields: [String: Any]) {
            if json, let data = try? JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys]) {
                print(String(decoding: data, as: UTF8.self))
            } else {
                for key in ["raw", "out", "ask"] {
                    guard let v = fields[key] else { continue }
                    print(String(format: "%@  (%.2fs, %@): ", key.uppercased(), fields[key + "_sec"] as? Double ?? 0,
                                 fields[key + "_engine"] as? String ?? "") + "\(v)")
                }
                if let w = fields["warning"] { print("WARNING: \(w)") }
                if let sec = fields["batch_sec"] as? Double {
                    print(String(format: "BATCH (%.2fs): ", sec) + (fields["batch"] as? String ?? "(same)"))
                }
            }
        }

        var fields: [String: Any] = [:]
        do {
            let raw: String
            if let path {
                let audio = try loadAudio(URL(fileURLWithPath: path))
                let request = TranscriptionRequest(languages: settings.sttLanguages(current: lang), vocabulary: vocabulary, dictionary: dictionary)
                let transcriber = TranscriberFactory.make(settings: settings, language: lang)
                if args.contains("--stream") {
                    // アプリはこの Mac のモデルを読み込んだままにしておくので、読み込む時間は測らない
                    if settings.sttProvider == .local { await LocalSpeechRuntime.shared.retain(settings.localSpeechModel) }
                    // 録音しながら認識するのと同じく、音声を実際の速さで流す。raw_sec は流し終えてから結果が出るまでの時間
                    raw = try await stream(audio, to: transcriber, request: request)
                    fields["raw_sec"] = streamFinishSeconds
                    // 録音が終わってからまとめて認識した場合（モデルは読み込み済み）と比べる
                    let t0 = Date()
                    let batch = try await transcriber.transcribe(audio, request)
                    fields["batch_sec"] = Date().timeIntervalSince(t0)
                    fields["batch_same"] = batch == raw
                    if batch != raw { fields["batch"] = batch }
                } else {
                    let t0 = Date()
                    raw = try await transcriber.transcribe(audio, request)
                    fields["raw_sec"] = Date().timeIntervalSince(t0)
                }
                fields["raw_engine"] = settings.sttProvider == .local ? settings.localSpeechModel.rawValue : settings.sttProvider.rawValue
            } else {
                raw = text ?? ""
            }
            fields["raw"] = raw

            // 環境変数のキーがあれば、キーチェーンを読まずにそれを使う（試験用）
            let env = ProcessInfo.processInfo.environment
            let engine: LLMEngine?
            if settings.llmProvider == .claude, let key = env["ANTHROPIC_API_KEY"] {
                engine = ClaudeEngine(apiKey: key, model: settings.claudeModel, webSearch: settings.webSearch)
            } else if settings.llmProvider == .openAICompatible, let key = env["OPENAI_API_KEY"] {
                let svc = settings.compatService
                engine = OpenAICompatibleEngine(service: svc, baseURL: settings.compatBaseURL(svc), model: settings.compatModel(svc), apiKey: key)
            } else {
                engine = LLMFactory.make(settings: settings)
            }
            if args.contains("--prewarm"), settings.llmProvider == .appleOnDevice {
                // アプリでは録音中に済ませる準備を、録音時間ぶん待って再現する
                AppleLLMEngine.prewarm(mode: mode, language: lang)
                try await Task.sleep(for: .seconds(3))
            }
            let t1 = Date()
            if mode == .ask {
                // --stream: 回答を届いた分から標準エラーに出す（[取り下げ] は、出した文を消すとき）
                let shown = Locked<String?>(nil)
                let report: AskProgress = { read in
                    let text = read()
                    guard shown.withLock({ defer { $0 = text }; return $0 != text }) else { return }
                    let line = String(format: "[%5.2fs] ", Date().timeIntervalSince(t1)) + (text ?? "[取り下げ]") + "\n"
                    FileHandle.standardError.write(Data(line.utf8))
                }
                let onAnswer = args.contains("--stream") ? report : nil
                guard let engine else { throw LLMError.unavailable("Ask anything needs an AI engine") }
                let ask = AskRequest(query: Polisher.prepare(raw, aliases: aliases), selection: value("--selection"),
                                     selectionEditable: value("--selection") != nil,
                                     hasFocusedTextField: false, appName: appName, vocabulary: vocabulary,
                                     history: value("--previous-question").map { [AskTurn(question: $0, answer: value("--previous-answer") ?? "")] } ?? [])
                let asking = Task { try await engine.ask(ask, onAnswer: onAnswer) }
                // --stop-after 秒: 途中で取り消す。通信や子プロセスが止まったかを相手側で確かめられるよう、少し待ってから終わる
                if let delay = value("--stop-after").flatMap(Double.init) {
                    try await Task.sleep(for: .seconds(delay))
                    asking.cancel()
                    let result = await asking.result
                    try await Task.sleep(for: .seconds(2))
                    print("STOPPED: \(result)")
                    return 0
                }
                let outcome = try await asking.value
                fields["ask"] = "\(outcome)"
                fields["ask_sec"] = Date().timeIntervalSince(t1)
                fields["ask_engine"] = engine.name
            } else {
                // --app "Claude Code"・"T3 Code" などでは送信・スラッシュコマンドを扱う（--dir の作業フォルダの .claude にある自作のコマンドも探す。
                // --ssh を付けると、その SSH 先で探す）
                let agent = CodingAgent.allCases.first { $0.name == appName }
                let (spoken, submit) = agent != nil && mode == .dictate ? AgentInput.splitSubmit(raw) : (raw, false)
                if submit { fields["submit"] = true }
                // --screen FILE: 保存した端末の画面に Claude Code の許可の確認が出ていれば、どれを選ぶかを表示する
                if agent == .claudeCode, mode == .dictate,
                   let prompt = value("--screen").flatMap({ try? String(contentsOfFile: $0, encoding: .utf8) }).flatMap(CodingAgent.permissionPrompt(in:)) {
                    let answer = AgentInput.answer(spoken, to: prompt)
                    fields["options"] = prompt.options
                    fields["choice"] = answer.map { "\($0.choice + 1). \(prompt.options[$0.choice])" } ?? "(none)"
                    if let rest = answer?.rest { fields["rest"] = rest }
                    report(fields)
                    return 0
                }
                if let agent, mode == .dictate,
                   let command = AgentInput.slashCommand(spoken, commands: commands(for: agent, directory: value("--dir"), ssh: value("--ssh"))) {
                    fields["out"] = agent == .t3Code ? T3Code.textToInsert(command, isCommand: true, submit: submit) : command
                    report(fields)
                    return 0
                }
                // --dir・--ssh の作業フォルダにあるファイルの名前に直す
                let files = agent == nil ? ProjectFiles() : projectFiles(directory: value("--dir"), ssh: value("--ssh"))
                let named = FileNameFixer.fix(spoken, files: files)
                if !files.paths.isEmpty { fields["project_files"] = files.paths.count }
                if !named.names.isEmpty { fields["file_names"] = named.names }
                let style = PersonalizationStore.shared.profile.promptDescription(for: category)
                let trial = settings.styleTrialEngine.flatMap { engine in
                    style.map { StyleTrial(style: $0, place: StyleTrial.Place(category: category, appName: appName), languages: [lang], engine: engine) }
                }
                let polish = PolishRequest(
                    transcript: named.text, mode: mode, sourceLanguages: [lang],
                    targetLanguage: mode == .translate ? (value("--target") ?? settings.currentTranslationTarget) : nil,
                    appName: appName, category: category, styleDescription: category.defaultStyleDescription,
                    personalStyle: style,
                    vocabulary: named.names + vocabulary, corrections: PersonalizationStore.shared.corrections, aliases: aliases, aliasHints: aliasHints,
                    notation: settings.japaneseNotation, chatPunctuation: settings.chatPunctuation,
                    codingAgent: category == .ai && CodingAgent.isLabel(appName),
                    styleKeepsShortText: trial.flatMap { PersonalizationStore.shared.styleKeepsShortText($0.key) } == true
                )
                let out = try await Polisher.run(polish, engine: engine)
                fields["out"] = agent == .t3Code ? T3Code.textToInsert(out.text, isCommand: false, submit: submit) : out.text
                fields["out_sec"] = Date().timeIntervalSince(t1)
                fields["out_engine"] = engine?.name ?? "basic"
                if let w = out.warning { fields["warning"] = w }
            }
            report(fields)
            return 0
        } catch {
            fields["error"] = error.localizedDescription
            if json { report(fields) } else { print("ERROR: \(error.localizedDescription)") }
            return 1
        }
    }

    private static func commands(for agent: CodingAgent, directory: String?, ssh: String?) -> [String] {
        guard let ssh else { return AgentWorkspace.commands(for: agent, directory: directory) }
        return AgentWorkspace.remoteCommands(for: agent, on: RemoteHost(arguments: [ssh], directory: directory))
            ?? AgentWorkspace.builtInCommands(for: agent)
    }

    private static func projectFiles(directory: String?, ssh: String?) -> ProjectFiles {
        if let ssh { return RemoteFiles.read(RemoteHost(arguments: [ssh], directory: directory))?.projectFiles ?? ProjectFiles() }
        return directory.map { ProjectFiles.read(directory: $0) } ?? ProjectFiles()
    }

    /// "Claude Code=クロードコード|クロード・コード,田中~棚香,Koebumi" → 単語の一覧、置き換える聞き取られ方、AI へのヒントにする聞き取られ方。
    /// "=" は認識結果をそのまま置き換え、"~" は自動追加した漢字の語と同じく AI に文脈を見て直してもらう。
    static func parseVocabulary(_ spec: String) -> ([String], [String: String], [String: String]) {
        var terms: [String] = []
        var aliases: [String: String] = [:]
        var hints: [String: String] = [:]
        for item in spec.split(separator: ",") {
            let hint = item.contains("~")
            let parts = item.split(maxSplits: 1, whereSeparator: { $0 == "=" || $0 == "~" }).map { $0.trimmingCharacters(in: .whitespaces) }
            guard let term = parts.first, !term.isEmpty else { continue }
            terms.append(term)
            guard parts.count == 2 else { continue }
            for a in parts[1].split(separator: "|") {
                let alias = a.trimmingCharacters(in: .whitespaces)
                if hint { hints[alias] = term } else { aliases[alias] = term }
            }
        }
        return (terms, aliases, hints)
    }

    /// 任意の音声ファイルを 16 kHz モノラルに変換して読み込む
    static func loadAudio(_ url: URL) throws -> RecordedAudio {
        let file = try AVAudioFile(forReading: url)
        let inFormat = file.processingFormat
        guard let input = AVAudioPCMBuffer(pcmFormat: inFormat, frameCapacity: AVAudioFrameCount(file.length)) else { return RecordedAudio(samples: []) }
        try file.read(into: input)
        guard let converter = AVAudioConverter(from: inFormat, to: AudioRecorder.format) else { return RecordedAudio(samples: []) }
        let capacity = AVAudioFrameCount(Double(input.frameLength) * 16000 / inFormat.sampleRate) + 1024
        guard let out = AVAudioPCMBuffer(pcmFormat: AudioRecorder.format, frameCapacity: capacity) else { return RecordedAudio(samples: []) }
        var consumed = false
        var error: NSError?
        converter.convert(to: out, error: &error) { _, status in
            if consumed {
                status.pointee = .endOfStream
                return nil
            }
            consumed = true
            status.pointee = .haveData
            return input
        }
        if let error { throw error }
        return RecordedAudio(samples: Array(UnsafeBufferPointer(start: out.floatChannelData![0], count: Int(out.frameLength))))
    }
}
