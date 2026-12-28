import Foundation

/// 認識の結果。時刻は、渡した音声の先頭からの秒数
enum RecognizedSpeech: Equatable, Sendable {
    /// 時刻を返さないエンジン
    case text(String)
    /// 語ごとの時刻が付くエンジン（Apple の音声認識）
    case timed([TimedText])

    var text: String {
        switch self {
        case .text(let text): return text
        case .timed(let words): return words.map(\.text).joined()
        }
    }
}

/// 書き起こした 1 区間。時刻は、ファイルの先頭からの秒数
struct TranscribedSection: Equatable, Identifiable, Sendable {
    /// 声が出ている範囲
    var start: TimeInterval
    var end: TimeInterval
    /// 表記と辞書の語をそろえた文
    var text: String
    /// 認識したままの語と時刻。空なら、時刻を返さないエンジンの結果
    var words: [TimedText] = []
    /// 声が続いているところ。空なら、start から end まで続いているとみなす
    var speech: [ClosedRange<TimeInterval>] = []

    var id: TimeInterval { start }
}

/// 音声・動画ファイルを、少しずつ読みながら書き起こす。画面（FileTranscriptionStore）と CLI（--transcribe-file）で同じ処理を使う
struct FileTranscriber: Sendable {
    /// 1 区間を認識する
    var recognize: @Sendable (RecordedAudio) async throws -> RecognizedSpeech
    /// 聞き取られ方 → 正しい表記
    var aliases: [String: String] = [:]
    /// 区間の長さの上限（秒）
    var maxDuration = AudioSectioner.defaultMaxDuration
    /// 区間を認識する前に毎回待つ。音声入力をしている間は、ここで順番を譲る
    var waitForTurn: @Sendable () async throws -> Void = {}
    /// ファイルを、指定した位置（秒）から読む
    var open: @Sendable (URL, TimeInterval) async throws -> any AudioSource = { try await AudioFileReader($0, from: $1) }
    /// サービスの回数制限や混雑で待つ。渡すのは秒数
    var pause: @Sendable (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }
    /// pause で待ち始めたとき（true）と、待ち終えたとき（false）に呼ばれる
    var onPause: @Sendable (Bool) async -> Void = { _ in }
    /// 認識に失敗して止まる区間。エラーを投げる前に呼ばれる
    var onFailure: @Sendable (AudioSection) async -> Void = { _ in }

    /// これより小さい音しかない区間は、認識に渡す前に大きくする（ピーク）
    private static let quietPeak: Float = 0.05

    /// start 秒の位置から終わりまで書き起こす。
    /// onAdvance には、済んだ位置（次に続きから始めるならここ）と、書き起こせた区間を渡す。声のない所を読み飛ばしたときは、区間が nil になる。
    /// 途中で読めなくなったら AudioFileError.readFailed を投げる。続きからやり直すときに、その位置を lastFailure に渡すと、
    /// 同じところでまた読めなければ壊れているとみなし、読めた分を最後まで書き起こす
    func run(_ url: URL, from start: TimeInterval = 0, lastFailure: TimeInterval? = nil, onAdvance: @Sendable (TimeInterval, TranscribedSection?) async -> Void) async throws {
        // 前に読めなくなったところと同じか。読み始める位置で、届く音声の切れ目が少し変わるので、近ければ同じとみなす
        func failedAgain(_ time: TimeInterval) -> Bool { lastFailure.map { abs(time - $0) <= 1 } ?? false }
        let reader: any AudioSource
        do {
            reader = try await open(url, start)
        } catch AudioFileError.readFailed(let time) where failedAgain(time) {
            throw time < 1 ? AudioFileError.damaged : .brokenAfter(time)
        }
        let queue = DispatchQueue(label: "io.github.koebumi.file-reading", qos: .userInitiated)
        var sectioner = AudioSectioner(from: reader.position, maxDuration: maxDuration)
        var reported = start
        var broken: AudioFileError?
        while true {
            try Task.checkCancellation()
            let samples: [Float]?
            do {
                samples = try await Self.read(reader, on: queue)
            } catch AudioFileError.brokenAfter(let time) {
                // 壊れたところの手前まで読めた分は、書き起こしてから知らせる
                broken = .brokenAfter(time)
                break
            } catch AudioFileError.readFailed(let time) {
                guard failedAgain(time) else { throw AudioFileError.readFailed(time) }
                broken = .brokenAfter(time)
                break
            }
            guard let samples else { break }
            for section in sectioner.append(samples) {
                try await transcribe(section, onAdvance)
                reported = Self.seconds(section.resume)
            }
            let position = Self.seconds(sectioner.position)
            if position - reported >= 5 {
                reported = position
                await onAdvance(position, nil)
            }
        }
        for section in sectioner.finish() { try await transcribe(section, onAdvance) }
        if let broken { throw broken }
        await onAdvance(reader.duration, nil)
    }

    /// 続きの音声を読む。読み終わるまでスレッドを止めるので、並行処理用のスレッドは使わない（いくつも同時に止めると、AVFoundation も進めなくなる）
    static func read(_ source: any AudioSource, on queue: DispatchQueue) async throws -> [Float]? {
        let source = UncheckedBox(source)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async {
                    // 読んだ音声の元のバッファは、読むたびに手放す
                    continuation.resume(with: Result { try autoreleasepool { try source.value.next() } })
                }
            }
        } onCancel: {
            // 録音中のファイルは、続きが書かれるまで待っている
            source.value.cancel()
        }
    }

    private func transcribe(_ section: AudioSection, _ onAdvance: (TimeInterval, TranscribedSection?) async -> Void) async throws {
        let transcribed: TranscribedSection?
        do { transcribed = try await transcribe(section) } catch {
            await onFailure(section)
            throw error
        }
        await onAdvance(Self.seconds(section.resume), transcribed)
    }

    /// 1 区間だけを書き起こす。何も聞き取れなければ nil
    func transcribe(_ section: AudioSection) async throws -> TranscribedSection? {
        var audio = RecordedAudio(samples: section.samples)
        // 声だけ小さい録音は、認識する前に無音とみなされないように持ち上げる
        if audio.peak < Self.quietPeak { audio = audio.normalized() }
        return Self.section(section, try await recognizeWaitingForService(audio), aliases: aliases)
    }

    /// 順番を待って認識する。サービスの回数制限や混雑を受けたら、待ってから同じ音声でやり直す
    private func recognizeWaitingForService(_ audio: RecordedAudio) async throws -> RecognizedSpeech {
        var retries = 0
        while true {
            try await waitForTurn()
            try Task.checkCancellation()
            do {
                let recognized = try await recognize(audio)
                // 取り消した後に届いた結果は使わない
                try Task.checkCancellation()
                return recognized
            } catch {
                guard let seconds = ServiceLimit.wait(error, retries: retries) else { throw error }
                retries += 1
                await onPause(true)
                try await pause(seconds)
                await onPause(false)
            }
        }
    }

    private static func seconds(_ samples: Int) -> TimeInterval { Double(samples) / Double(AudioFileReader.sampleRate) }

    /// 認識の結果に、ファイルの中での時刻を付ける。何も聞き取れなければ nil
    static func section(_ section: AudioSection, _ recognized: RecognizedSpeech, aliases: [String: String]) -> TranscribedSection? {
        let text = tidy(recognized.text, aliases: aliases)
        guard text.contains(where: { $0.isLetter || $0.isNumber }) else { return nil }
        let start = seconds(section.voice.lowerBound), end = seconds(section.voice.upperBound)
        let speech = section.speech.map { seconds($0.lowerBound)...seconds($0.upperBound) }
        guard case .timed(let words) = recognized else { return TranscribedSection(start: start, end: end, text: text, speech: speech) }
        let offset = seconds(section.offset)
        // 語の時刻が声の範囲の外に出ることがあるので、範囲の中に収める
        let shifted = words.map {
            let from = min(max($0.start + offset, start), end)
            return TimedText(text: $0.text, start: from, end: min(max($0.end + offset, from), end))
        }
        return TranscribedSection(start: start, end: end, text: text, words: shifted, speech: speech)
    }

    /// 音声入力と同じく、表記をそろえて、辞書の聞き取られ方を正しい表記に直す。
    /// 「改行」などの音声コマンドは、ファイルの中では話の中身なので、そのまま残す
    static func tidy(_ text: String, aliases: [String: String]) -> String {
        VocabularyReplacer.apply(TextNormalizer.normalize(text), aliases: aliases)
    }
}

extension FileTranscriber {
    /// 設定で選んでいるエンジンで書き起こす。使う設定と辞書は、始めたときのもの
    @MainActor
    init(settings: AppSettings, language: String, vocabulary: [String], dictionary: [DictionaryTerm], aliases: [String: String]) {
        let request = TranscriptionRequest(languages: settings.sttLanguages(current: language), vocabulary: vocabulary, dictionary: dictionary)
        let transcriber = TranscriberFactory.make(settings: settings, language: language)
        if let apple = transcriber as? AppleTranscriber {
            recognize = { .timed(try await apple.transcribeTimed($0, request)) }
            maxDuration = AudioSectioner.appleMaxDuration
        } else {
            recognize = { .text(try await transcriber.transcribe($0, request)) }
        }
        self.aliases = aliases
    }
}
