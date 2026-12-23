import AVFoundation
import Foundation
import Testing
@testable import Koebumi

private let rate = AudioFileReader.sampleRate

private func tone(_ seconds: Double, _ level: Float = 0.3) -> [Float] {
    (0..<Int(seconds * Double(rate))).map { level * sin(Float($0) * 0.2) }
}

private func silence(_ seconds: Double) -> [Float] { [Float](repeating: 0, count: Int(seconds * Double(rate))) }

private func near(_ a: Double, _ b: Double, _ tolerance: Double = 0.05) -> Bool { abs(a - b) <= tolerance }

/// 種を固定した白色雑音。level は実効値（dBFS）
private func noise(_ seconds: Double, _ level: Double, seed: UInt64 = 1) -> [Float] {
    var state = seed
    func uniform() -> Double {
        // SplitMix64
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return (Double((z ^ (z >> 31)) >> 11) + 0.5) / Double(1 << 53)
    }
    let scale = pow(10, level / 20)
    return (0..<Int(seconds * Double(rate))).map { _ in Float(scale * (-2 * log(uniform())).squareRoot() * cos(2 * .pi * uniform())) }
}

/// 話し声のように、1 秒に 4 回大きさが変わる音
private func speech(_ seconds: Double, _ level: Float = 0.3) -> [Float] {
    tone(seconds, level).enumerated().map { $1 * abs(sin(Float($0) / Float(rate) * 4 * .pi)) }
}

private func mix(_ a: [Float], _ b: [Float]) -> [Float] { zip(a, b).map(+) }

/// 一時フォルダに wav を書く
private func wav(_ samples: [Float], _ name: String = "\(UUID().uuidString).wav", isFloat: Bool = false) throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(name)
    let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Double(rate), channels: 1, interleaved: false)!
    let file = try AVAudioFile(forWriting: url, settings: [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate, AVNumberOfChannelsKey: 1,
                                                          AVLinearPCMBitDepthKey: isFloat ? 32 : 16, AVLinearPCMIsFloatKey: isFloat])
    guard !samples.isEmpty else { return url }
    let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count))!
    buffer.frameLength = AVAudioFrameCount(samples.count)
    samples.withUnsafeBufferPointer { buffer.floatChannelData![0].update(from: $0.baseAddress!, count: samples.count) }
    try file.write(from: buffer)
    return url
}

@Suite struct SubtitleTests {
    private func section(_ start: Double, _ end: Double, _ text: String, words: [TimedText] = [], speech: [ClosedRange<Double>] = []) -> TranscribedSection {
        TranscribedSection(start: start, end: end, text: text, words: words, speech: speech)
    }

    @Test func timestampsUseTheSRTFormat() {
        #expect(Subtitles.timestamp(0) == "00:00:00,000")
        #expect(Subtitles.timestamp(3723.4567) == "01:02:03,457")
        #expect(Subtitles.timestamp(59.9996) == "00:01:00,000")
        #expect(Subtitles.timestamp(-1) == "00:00:00,000")
    }

    @Test func srtNumbersTheCues() {
        let srt = Subtitles.srt([section(1, 3, "おはようございます。"), section(10, 12, "始めます。")])
        #expect(srt == "1\n00:00:01,000 --> 00:00:03,000\nおはようございます。\n\n2\n00:00:10,000 --> 00:00:12,000\n始めます。\n")
        #expect(Subtitles.srt([]).isEmpty)
    }

    @Test func longTextIsSplitIntoReadableCuesWithoutLosingAnything() {
        let text = "来月の展示会については会場の都合で日程が変わる可能性があるので決まり次第あらためて全員に連絡しますから予定を空けておいてください。次の議題です。"
        let cues = Subtitles.cues([section(0, 20, text)])
        #expect(cues.count > 1)
        for cue in cues {
            #expect(cue.lines.count <= Subtitles.maxLines)
            for line in cue.lines { #expect(Subtitles.width(line) <= Subtitles.lineWidth, "\(line)") }
        }
        #expect(cues.flatMap(\.lines).joined() == text)
    }

    @Test func cuesNeverOverlapOrGoBack() {
        // 区間が重なっていたり、長さが 0 だったりしても
        let cues = Subtitles.cues([section(5, 5, "短い。"), section(0, 6, "一つ目の文です。二つ目の文がここにあります。"), section(5.1, 5.2, "はい。"), section(5.2, 8, "そうです。")])
        for cue in cues { #expect(cue.end > cue.start) }
        for (a, b) in zip(cues, cues.dropFirst()) { #expect(b.start >= a.end) }
    }

    @Test func wordTimesSurviveRewritingByTheDictionary() throws {
        let words = [TimedText(text: "クロードコード", start: 1, end: 2), TimedText(text: "を使います。", start: 2, end: 3), TimedText(text: "便利です。", start: 6, end: 7)]
        let cues = Subtitles.cues([section(1, 7, "Claude Codeを使います。便利です。", words: words)])
        try #require(cues.count == 2)
        #expect(near(cues[0].start, 1) && near(cues[0].end, 3))
        #expect(near(cues[1].start, 6) && near(cues[1].end, 7))
    }

    @Test func leadingSilenceIsNotPartOfAWord() {
        let speech = [0.0...2.0, 3.0...5.0]
        #expect(Subtitles.voiced(1.95...4.0, in: speech) == 3.0...4.0)
        #expect(Subtitles.voiced(0.5...1.5, in: speech) == 0.5...1.5)
        #expect(Subtitles.voiced(2.2...2.8, in: speech) == 2.2...2.8, "声のない所だけなら、そのまま")
        #expect(Subtitles.voiced(1...2, in: []) == 1...2)
    }

    @Test func estimatedSentenceEndsFollowThePauses() throws {
        // 文の長さの割合では 2 秒目にならないが、近くの無音に合わせる
        let cues = Subtitles.cues([section(0, 6, "最初の文はここまでで終わります。次の文もここで終わります。", speech: [0...2, 3...6])])
        try #require(cues.count == 2)
        #expect(near(cues[0].end, 2) && near(cues[1].start, 3) && near(cues[1].end, 6))
    }

    @Test func englishBreaksAtSpacesAndKeepsNumbersTogether() {
        let cues = Subtitles.cues([section(0, 9, "The new version is 3.5 and it lives at example.com for everyone who wants to try it. Thanks.")])
        #expect(cues.flatMap(\.lines).joined(separator: " ") == "The new version is 3.5 and it lives at example.com for everyone who wants to try it. Thanks.")
    }

    @Test func paragraphsBreakWithoutPunctuation() {
        // 句読点を付けないエンジン。区間は続けて話している
        let sections = (0..<40).map { section(Double($0) * 10, Double($0) * 10 + 9.8, String(repeating: "あ", count: 60)) }
        let paragraphs = Subtitles.paragraphs(sections)
        #expect(paragraphs.allSatisfy { $0.text.count <= 480 })
        #expect(paragraphs.map(\.text.count).reduce(0, +) == 2400)
    }

    @Test func paragraphsBreakAtLongPauses() {
        let paragraphs = Subtitles.paragraphs([section(0, 5, "一つ目。"), section(5.2, 9, "続き。"), section(12, 14, "別の話。")])
        #expect(paragraphs == [TranscriptParagraph(start: 0, text: "一つ目。続き。"), TranscriptParagraph(start: 12, text: "別の話。")])
        #expect(Subtitles.join("Hello.", "World.") == "Hello. World.")
    }
}

/// 時間のかかる計算を、並行処理用のスレッドの外で行う。同じスレッドを使う、時間を測るほかのテストを待たせない
private func compute<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
    await withCheckedContinuation { continuation in
        DispatchQueue.global().async { continuation.resume(returning: work()) }
    }
}

@Suite struct AudioSectionerTests {
    private func sections(_ samples: [Float], chunk: Int = 1000, max: Double = 20) -> [AudioSection] {
        var sectioner = AudioSectioner(maxDuration: max)
        var result: [AudioSection] = []
        for i in stride(from: 0, to: samples.count, by: chunk) { result += sectioner.append(Array(samples[i..<min(i + chunk, samples.count)])) }
        result += sectioner.finish()
        return result
    }

    @Test func longPausesSeparateSectionsAndAreNotRecognized() {
        let found = sections(silence(3) + tone(2) + silence(4) + tone(1) + silence(2))
        #expect(found.count == 2)
        #expect(near(Double(found[0].voice.lowerBound) / Double(rate), 3) && near(Double(found[0].voice.upperBound) / Double(rate), 5))
        #expect(near(Double(found[1].voice.lowerBound) / Double(rate), 9))
        for section in found { #expect(Double(section.samples.count) / Double(rate) < 3.5) }
    }

    @Test func chunkSizeDoesNotChangeTheSections() async {
        let audio = tone(3) + silence(0.5) + tone(4) + silence(2) + tone(1.234)
        #expect(sections(audio, chunk: 777) == sections(audio, chunk: 50_000))
        // 雑音が止むところと、揺れる雑音でも
        let isSame = await compute {
            let noisy = mix(noise(11, -32) + speech(2, 0.03) + silence(2) + swaying(12, -45, depth: 6, period: 15), noise(27, -70, seed: 2))
            return sections(noisy, chunk: 777) == sections(noisy, chunk: 2_000_000)
        }
        #expect(isSame)
    }

    @Test func continuousSpeechIsCutAtTheQuietPlaceWithinTheLimit() {
        let found = sections(tone(7) + silence(0.4) + tone(9), max: 10)
        #expect(found.count == 2)
        #expect(near(Double(found[0].resume) / Double(rate), 7.2, 0.25))
        // 切れ目のない音声でも、上限を超えない
        for section in sections(tone(35), max: 10) { #expect(Double(section.samples.count) / Double(rate) <= 10.05) }
    }

    /// 切れ目なく話したまま、10 ミリ秒の倍数でない長さで終わる
    @Test(arguments: [10.0, 20], [0.001, 0.005, 0.0099, 0.01, 0.5]) func aFileMayEndInTheMiddleOfAFrame(limit: Double, extra: Double) throws {
        var sectioner = AudioSectioner(maxDuration: limit)
        let audio = tone(limit + extra)
        let found = sectioner.append(audio) + sectioner.finish()
        #expect(found.last?.resume == audio.count && found.allSatisfy { Double($0.samples.count) <= limit * Double(rate) })
        #expect(found.map(\.samples.count).reduce(0, +) == audio.count)
    }

    @Test func silenceQuietNoiseAndClicksAreNotRecognized() {
        #expect(sections(silence(30)).isEmpty)
        #expect(sections(tone(30, 0.005)).isEmpty)
        #expect(sections(silence(2) + tone(0.02) + silence(3)).isEmpty)
        #expect(sections([]).isEmpty)
    }

    /// 区間の声の範囲（秒）
    private func voices(_ samples: [Float]) -> [ClosedRange<Double>] {
        sections(samples).map { Double($0.voice.lowerBound) / Double(rate)...Double($0.voice.upperBound) / Double(rate) }
    }

    @Test(arguments: [-60.0, -52, -45, -38]) func pausesAreFoundInNoise(level: Double) throws {
        let audio = silence(8) + speech(3) + silence(8) + speech(2) + silence(5)
        let found = voices(mix(audio, noise(26, level)))
        try #require(found.count == 2)
        #expect(near(found[0].lowerBound, 8, 0.1) && near(found[0].upperBound, 11, 0.1))
        #expect(near(found[1].lowerBound, 19, 0.1) && near(found[1].upperBound, 21, 0.1))
    }

    @Test(arguments: [-60.0, -52, -45, -38]) func noiseAloneIsNotRecognized(level: Double) {
        #expect(sections(noise(40, level)).isEmpty)
        // 途中で雑音が大きくなっても、小さくなっても
        #expect(sections(noise(20, level) + noise(20, min(level + 15, -32), seed: 2) + noise(20, level, seed: 3)).isEmpty)
    }

    /// 大きさが period 秒の周期で、上下に depth（dB）ずつ揺れる雑音
    private func swaying(_ seconds: Double, _ level: Double, depth: Double, period: Double, seed: UInt64 = 4) -> [Float] {
        noise(seconds, level, seed: seed).enumerated().map { $1 * Float(pow(10, depth * sin(2 * .pi * Double($0) / Double(rate) / period) / 20)) }
    }

    @Test(.serialized, arguments: [(-45.0, 3.0, 4.0), (-45, 6, 4), (-45, 6, 15), (-32, 6, 4), (-26, 6, 4)]) func mostSwayingNoiseIsNotRecognized(level: Double, depth: Double, period: Double) async {
        // 声を落とさないことを優先するので、少しは残る。見分けないと、30 秒のうち 6 秒以上が声とみなされる
        let voiced = await compute { sections(swaying(30, level, depth: depth, period: period)) }.flatMap(\.speech).map(\.count).reduce(0, +)
        #expect(Double(voiced) / Double(rate) < 3)
    }

    /// 揺れる雑音の中でも、声は落とさない。長く続く雑音に、短い声が 1 つだけあるときも
    @Test func aVoiceInSwayingNoiseIsKept() async {
        for start in [11.0, 13] {
            let found = await compute { voices(mix(silence(start) + speech(0.6, 0.06) + silence(16 - start), swaying(16.6, -45, depth: 6, period: 15))) }
            #expect(found.contains { $0.contains(start + 0.3) }, "\(start) 秒")
        }
    }

    /// 大きさがほとんど動かない声（倍音のある、伸ばした母音）が、揺れる雑音に埋もれているとき。波形の繰り返しで、雑音と見分ける
    @Test(.serialized, arguments: [-45.0, -30], [4, 5, 6, 7] as [UInt64]) func aSteadyVoiceBuriedInSwayingNoiseIsKept(level: Double, seed: UInt64) async {
        let vowel = (0..<2 * rate).map { i in (1...12).map { sin(2 * .pi * 140 * Double($0 * i) / Double(rate)) / Double($0) }.reduce(0, +) }
        let gain = pow(10, level / 20) / (vowel.map { $0 * $0 }.reduce(0, +) / Double(vowel.count)).squareRoot()
        let voice = silence(19) + vowel.map { Float($0 * gain) } + silence(3)
        let found = await compute { voices(mix(voice, swaying(24, level, depth: 6, period: 15, seed: seed))) }
        #expect(found.contains { $0.contains(20) }, "\(found)")
    }

    /// 大きい雑音が止んだ直後の、それより小さい声。頭を落とさず、雑音には文を付けない
    @Test(.serialized, arguments: [(-32.0, 0.03), (-30, 0.035)], [0.0, 0.4]) func aVoiceRightAfterLoudNoiseIsKept(noise loud: (level: Double, voice: Float), gap: Double) async throws {
        let start = 12 + gap
        let found = await compute {
            voices(mix(noise(12, loud.level) + silence(gap) + speech(3, loud.voice) + silence(2), noise(start + 5, -75, seed: 2)))
        }
        try #require(found.count == 1)
        #expect(near(found[0].lowerBound, start, 0.1) && near(found[0].upperBound, start + 3, 0.1), "\(found)、声は \(start)")
    }

    /// だんだん小さくなって消える雑音
    @Test(.serialized, arguments: [0.3, 1]) func noiseThatFadesOutIsNotRecognized(fade: Double) async {
        let found = await compute {
            let steady = noise(10, -32), n = Int(fade * Double(rate))
            let tail = noise(fade, -32, seed: 5).enumerated().map { $1 * Float(pow(10, -45 * Double($0) / Double(n) / 20)) }
            return sections(mix(steady + tail + silence(2), noise(12 + fade, -77, seed: 6)))
        }
        #expect(found.isEmpty)
    }

    @Test func aQuietVoiceInNoiseIsKept() throws {
        // 声のピークが 0.006 しかない録音
        let found = voices(mix(silence(5) + speech(3, 0.006) + silence(5), noise(13, -62)))
        try #require(found.count == 1)
        #expect(near(found[0].lowerBound, 5, 0.1) && near(found[0].upperBound, 8, 0.1))
    }

    @Test func aVoiceFromTheFirstSampleToTheLastIsKept() throws {
        // 間がなく、声だけのところから雑音の大きさを見積もっても、声を落とさない
        let voice = (0..<30).flatMap { _ in tone(0.4) + tone(0.1, 0.02) }
        let kept = sections(voice).map(\.voice.count).reduce(0, +)
        #expect(Double(kept) > Double(voice.count) * 0.98)
    }

    @Test func typingIsNotSpeech() {
        // キーを打つ音のような 20 ミリ秒の音が続く
        let typing = (0..<60).flatMap { _ in tone(0.02) + silence(0.23) }
        #expect(sections(mix(typing, noise(15, -58))).isEmpty)
    }

    @Test func speechSpansSkipThePausesInside() {
        let found = sections(tone(1) + silence(0.5) + tone(1) + silence(0.1) + tone(1))
        #expect(found.count == 1)
        #expect(found[0].speech.count == 2, "0.1 秒の間は、続いているとみなす")
    }
}

@Suite struct AudioFileReaderTests {
    private func readAll(_ url: URL, from: Double = 0) async throws -> [Float] {
        let reader = try await AudioFileReader(url, from: from)
        // アプリと同じく専用のキューで読む。並行処理用のスレッドで読むと、同時に走るテストが増えたときに全部が待ち合って止まる
        let queue = DispatchQueue(label: "test.file-reading")
        var all: [Float] = []
        while let next = try await FileTranscriber.read(reader, on: queue) { all += next }
        return all
    }

    @Test func readsAllOfTheAudioInPieces() async throws {
        let url = try wav(silence(1) + tone(2))
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(near(try await AudioFileReader.duration(of: url), 3))
        let all = try await readAll(url)
        #expect(abs(all.count - 3 * rate) < 200)
        #expect(all[..<(rate / 2)].allSatisfy { abs($0) < 0.001 })
        #expect(all[(rate * 2)...].contains { abs($0) > 0.2 })
        #expect(abs(try await readAll(url, from: 2).count - rate) < 200)
    }

    @Test(arguments: [Float.nan, .infinity, -.infinity, 1e30]) func brokenSamplesAreReadAsSilence(value: Float) async throws {
        var audio = tone(3)
        audio[rate] = value
        let url = try wav(audio, isFloat: true)
        defer { try? FileManager.default.removeItem(at: url) }
        let read = try await readAll(url)
        #expect(read.count == audio.count && read[rate] == 0 && read.allSatisfy { abs($0) <= 1 })
        var sectioner = AudioSectioner()
        let found = sectioner.append(read) + sectioner.finish()
        #expect(found.count == 1 && found.first?.voice.lowerBound == 0)
    }

    private func error(_ url: URL) async -> AudioFileError? {
        do {
            _ = try await AudioFileReader.duration(of: url)
            return nil
        } catch { return error as? AudioFileError }
    }

    @Test func unreadableFilesSayWhy() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        func file(_ name: String, _ data: Data) throws -> URL {
            let url = dir.appendingPathComponent(name)
            try data.write(to: url)
            return url
        }
        #expect(await error(dir) == .folder)
        #expect(await error(dir.appendingPathComponent("none.wav")) == .notFound)
        #expect(await error(try file("memo.txt", Data("hi".utf8))) == .unsupported("txt"))
        #expect(await error(try file("broken.m4a", Data(repeating: 7, count: 3000))) == .damaged)
        #expect(await error(try file("empty.mp4", Data())) == .damaged)
        // 入れ物は m4a だが、中の音声の圧縮形式がわからない
        let m4a = dir.appendingPathComponent("a.m4a")
        do {
            let settings: [String: Any] = [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 44100, AVNumberOfChannelsKey: 1]
            let output = try AVAudioFile(forWriting: m4a, settings: settings)
            let buffer = try #require(AVAudioPCMBuffer(pcmFormat: output.processingFormat, frameCapacity: 44100))
            buffer.frameLength = 44100
            try output.write(from: buffer)
        }
        #expect(await error(m4a) == nil)
        var data = try Data(contentsOf: m4a)
        while let range = data.range(of: Data("mp4a".utf8)) { data.replaceSubrange(range, with: Data("zzzz".utf8)) }
        #expect(await error(try file("codec.m4a", data)) == .undecodable)
    }

    @Test func playbackTimeAddsHoursOnlyWhenNeeded() {
        #expect(playbackTime(123.9) == "2:03")
        #expect(playbackTime(3723) == "1:02:03")
        #expect(playbackTime(.nan) == "0:00")
    }
}

/// audio を返し終えると、読めなくなる
private final class FailingSource: AudioSource {
    let duration: TimeInterval
    private(set) var position: Int
    private let audio: [Float]

    init(audio: [Float], duration: TimeInterval, from start: TimeInterval) {
        self.audio = audio
        self.duration = duration
        position = Int(start * Double(rate))
    }

    func next() throws -> [Float]? {
        guard position < audio.count else { throw AudioFileError.readFailed(Double(position) / Double(rate)) }
        defer { position = min(audio.count, position + 4000) }
        return Array(audio[position..<min(audio.count, position + 4000)])
    }
}

/// 録音しているかと、認識の呼び出しを、テストから動かす
@MainActor private final class Stage {
    var isDictating = false
    var calls = 0
    /// n 回目の認識で起こすこと
    var onCall: (Int) throws -> Void = { _ in }
    /// ファイルの代わりに読むもの。渡すのは始める位置（秒）
    var source: ((TimeInterval) -> any AudioSource)?
    var dependencies: FileTranscriptionStore.Dependencies {
        FileTranscriptionStore.Dependencies(
            transcriber: { _, _ in
                var transcriber = FileTranscriber(recognize: { audio in
                    try await MainActor.run {
                        self.calls += 1
                        try self.onCall(self.calls)
                        return .text("文\(self.calls)。")
                    }
                })
                if let source = self.source {
                    let box = UncheckedBox(source)
                    transcriber.open = { box.value($1) }
                }
                return transcriber
            },
            isDictating: { self.isDictating }, hasKey: { _ in false }, turnInterval: .milliseconds(5))
    }
}

@MainActor
@Suite struct FileTranscriptionStoreTests {
    /// 声の出ている所が 3 つある音声
    private func threeParts() throws -> URL { try wav(tone(1) + silence(2) + tone(1) + silence(2) + tone(1)) }

    private func opened(_ stage: Stage, _ url: URL) async -> FileTranscriptionStore {
        let store = FileTranscriptionStore(stage.dependencies)
        store.open(url)
        await store.finishWork()
        return store
    }

    private func wait(until condition: () -> Bool) async {
        for _ in 0..<1000 where !condition() { try? await Task.sleep(for: .milliseconds(5)) }
    }

    @Test func transcribesFromStartToFinish() async throws {
        let url = try threeParts(), stage = Stage()
        defer { try? FileManager.default.removeItem(at: url) }
        let store = await opened(stage, url)
        #expect(store.phase == .ready)
        #expect(stage.calls == 0, "ボタンを押すまで認識しない（クラウドなら、送らない）")
        store.start(SettingsStore(preview: AppSettings()))
        await store.finishWork()
        #expect(store.phase == .finished)
        #expect(store.sections.map(\.text) == ["文1。", "文2。", "文3。"])
        #expect(near(store.progress, 1))
        #expect(store.hasUnkeptResult && store.hasEstimatedTimes)
        store.markKept()
        #expect(!store.hasUnkeptResult)
    }

    @Test func failureKeepsTheResultAndResumesFromThere() async throws {
        let url = try threeParts(), stage = Stage()
        defer { try? FileManager.default.removeItem(at: url) }
        let store = await opened(stage, url)
        stage.onCall = { if $0 == 2 { throw TranscriptionError.http(500, "down") } }
        store.start(SettingsStore(preview: AppSettings()))
        await store.finishWork()
        #expect(store.phase == .stopped)
        #expect(store.problem != nil)
        #expect(store.sections.count == 1)
        store.start(SettingsStore(preview: AppSettings()))
        await store.finishWork()
        #expect(store.phase == .finished)
        #expect(store.problem == nil)
        #expect(store.sections.count == 3, "済んだ区間をくり返さず、抜けもない")
        #expect(zip(store.sections, [0.0, 3, 6]).allSatisfy { near($0.start, $1, 0.1) })
    }

    @Test func aReplacedFileIsNotMixedIn() async throws {
        let url = try threeParts(), stage = Stage()
        defer { try? FileManager.default.removeItem(at: url) }
        let store = await opened(stage, url)
        stage.onCall = { if $0 == 2 { throw TranscriptionError.http(500, "down") } }
        store.start(SettingsStore(preview: AppSettings()))
        await store.finishWork()
        // 止まっている間に、同じ場所に別の録音を置く
        let other = try wav(tone(5) + silence(3) + tone(4))
        try FileManager.default.removeItem(at: url)
        try FileManager.default.moveItem(at: other, to: url)
        store.start(SettingsStore(preview: AppSettings()))
        await store.finishWork()
        #expect(store.phase == .stopped && store.sections.count == 1 && stage.calls == 2, "別のファイルの続きを足さない")
        #expect(store.hasUnkeptResult, "できた分は、保存できるように残す")
        #expect(store.needsRestart && store.problem == AudioFileError.changed.localizedDescription)
        store.open(url)
        await store.finishWork()
        store.start(SettingsStore(preview: AppSettings()))
        await store.finishWork()
        #expect(store.phase == .finished && store.sections.count == 2 && !store.needsRestart, "最初からなら始められる")
    }

    @Test func aMissingFileIsNotCalledChanged() async throws {
        let url = try threeParts(), stage = Stage()
        let store = await opened(stage, url)
        try FileManager.default.removeItem(at: url)
        store.start(SettingsStore(preview: AppSettings()))
        await store.finishWork()
        #expect(store.phase == .stopped && !store.needsRestart && store.problem == AudioFileError.notFound.localizedDescription)
    }

    @Test func resumingWithAnotherEngineNamesBoth() async throws {
        let url = try threeParts(), stage = Stage()
        defer { try? FileManager.default.removeItem(at: url) }
        let store = await opened(stage, url)
        var settings = AppSettings()
        SpeechEngineChoice.local(.haas15).apply(to: &settings)
        let haas = settings.sttName
        stage.onCall = { if $0 == 2 { throw TranscriptionError.http(500, "down") } }
        store.start(SettingsStore(preview: settings))
        await store.finishWork()
        #expect(store.engineName == haas)
        SpeechEngineChoice.apple.apply(to: &settings)
        let apple = settings.sttName
        store.start(SettingsStore(preview: settings))
        #expect(store.engineName == haas + t("、", ", ") + apple)
        await store.finishWork()
        #expect(store.phase == .finished && store.sections.count == 3)
        #expect(store.engineName == haas + t("、", ", ") + apple)
        #expect(zip(store.sections, [0.0, 3, 6]).allSatisfy { near($0.start, $1, 0.1) })
    }

    @Test func quittingAsksOnlyWhenSomethingWouldBeLost() async throws {
        let url = try threeParts(), stage = Stage()
        defer { try? FileManager.default.removeItem(at: url) }
        let store = await opened(stage, url)
        #expect(!store.losesWorkOnQuit)
        store.start(SettingsStore(preview: AppSettings()))
        #expect(store.losesWorkOnQuit && !store.isUnseen)
        await store.finishWork()
        #expect(store.losesWorkOnQuit && store.isUnseen)
        store.markSeen()
        store.markKept()
        #expect(!store.losesWorkOnQuit && !store.isUnseen)
    }

    @Test func aReadFailureCanBeResumedOnceAndThenCountsAsDamage() async throws {
        let url = try threeParts(), stage = Stage()
        defer { try? FileManager.default.removeItem(at: url) }
        // 8 秒目までで読めなくなる
        stage.source = { FailingSource(audio: tone(1) + silence(6) + tone(1), duration: 12, from: $0) }
        let store = await opened(stage, url)
        store.start(SettingsStore(preview: AppSettings()))
        await store.finishWork()
        #expect(store.phase == .stopped)
        #expect(store.problem == AudioFileError.readFailed(8).localizedDescription)
        #expect(store.sections.count == 1, "読めなくなったところに掛かる区間は、やり直しに回す")
        store.start(SettingsStore(preview: AppSettings()))
        await store.finishWork()
        #expect(store.phase == .finished)
        #expect(store.problem == AudioFileError.brokenAfter(8).localizedDescription)
        #expect(store.sections.count == 2, "同じところで続けて読めなければ、読めた分で終わりにする")
    }

    /// 開くところで読めないときも、同じところで続けて失敗したら、読めた分で終わりにする
    @Test func aFileThatCannotBeOpenedAgainEnds() async throws {
        let audio = tone(1) + silence(6) + tone(1), calls = Locked(0)
        let transcriber = FileTranscriber(recognize: { _ in .text("文です。") }, open: { _, start in
            guard calls.withLock({ $0 += 1; return $0 }) == 1 else { throw AudioFileError.readFailed(start) }
            return FailingSource(audio: audio, duration: 12, from: start)
        })
        func run(from start: TimeInterval, _ last: TimeInterval?) async -> AudioFileError? {
            do {
                try await transcriber.run(URL(fileURLWithPath: "/x"), from: start, lastFailure: last) { _, _ in }
                return nil
            } catch { return error as? AudioFileError }
        }
        #expect(await run(from: 0, nil) == .readFailed(8))
        #expect(await run(from: 6.5, 8) == .readFailed(6.5))
        #expect(await run(from: 6.5, 6.5) == .brokenAfter(6.5))
        #expect(await run(from: 0, 0) == .damaged, "1 度も読めていなければ、壊れていると伝える")
    }

    @Test func resumingAfterAPassingReadFailureGetsEverything() async throws {
        let url = try threeParts(), stage = Stage()
        defer { try? FileManager.default.removeItem(at: url) }
        stage.source = { FailingSource(audio: tone(1) + silence(2) + tone(0.5), duration: 8, from: $0) }
        let store = await opened(stage, url)
        store.start(SettingsStore(preview: AppSettings()))
        await store.finishWork()
        stage.source = nil
        store.start(SettingsStore(preview: AppSettings()))
        await store.finishWork()
        #expect(store.phase == .finished && store.problem == nil)
        #expect(zip(store.sections, [0.0, 3, 6]).allSatisfy { near($0.start, $1, 0.1) } && store.sections.count == 3)
    }

    @Test func cancelingAndResumingNeverRunsTwoAtOnce() async throws {
        let url = try threeParts()
        defer { try? FileManager.default.removeItem(at: url) }
        final class Counter: @unchecked Sendable {
            let lock = NSLock()
            var active = 0, most = 0, started = 0
        }
        let counter = Counter()
        var dependencies = Stage().dependencies
        dependencies.transcriber = { _, _ in
            FileTranscriber(recognize: { _ in
                counter.lock.withLock {
                    counter.active += 1
                    counter.started += 1
                    counter.most = max(counter.most, counter.active)
                }
                // この Mac のモデルの認識は、取り消しても途中で止まらない
                await withCheckedContinuation { c in DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { c.resume() } }
                counter.lock.withLock { counter.active -= 1 }
                return .text("文。")
            })
        }
        let store = FileTranscriptionStore(dependencies)
        store.open(url)
        await store.finishWork()
        let settings = SettingsStore(preview: AppSettings())
        store.start(settings)
        await wait { counter.lock.withLock { counter.started > 0 } }
        for _ in 0..<5 {
            store.cancel()
            store.start(settings)
            try await Task.sleep(for: .milliseconds(80))
        }
        await store.finishWork()
        #expect(store.phase == .finished && store.sections.count == 3)
        #expect(counter.lock.withLock { counter.most } == 1)
    }

    @Test func dictationGoesFirst() async throws {
        let url = try threeParts(), stage = Stage()
        defer { try? FileManager.default.removeItem(at: url) }
        let store = await opened(stage, url)
        stage.onCall = { if $0 == 1 { stage.isDictating = true } }
        store.start(SettingsStore(preview: AppSettings()))
        await wait { store.isYielding }
        try await Task.sleep(for: .milliseconds(50))
        #expect(stage.calls == 1, "録音の間は、次の区間を認識しない")
        #expect(store.phase == .running)
        stage.isDictating = false
        await store.finishWork()
        #expect(store.phase == .finished && !store.isYielding && store.sections.count == 3)
    }

    @Test func cancelingWhileWaitingStopsRightAway() async throws {
        let url = try threeParts(), stage = Stage()
        defer { try? FileManager.default.removeItem(at: url) }
        let store = await opened(stage, url)
        stage.onCall = { if $0 == 1 { stage.isDictating = true } }
        store.start(SettingsStore(preview: AppSettings()))
        await wait { store.isYielding }
        store.cancel()
        #expect(store.phase == .stopped && !store.isYielding && store.problem == nil)
        await store.finishWork()
        #expect(store.phase == .stopped && store.sections.count == 1 && stage.calls == 1)
    }

    @Test func aResultThatArrivesAfterCancelingIsDropped() async throws {
        let url = try threeParts(), stage = Stage()
        defer { try? FileManager.default.removeItem(at: url) }
        let store = await opened(stage, url)
        stage.onCall = { _ in store.cancel() }
        store.start(SettingsStore(preview: AppSettings()))
        await wait { store.phase != .running }
        await store.finishWork()
        #expect(store.sections.isEmpty)
        #expect(store.phase == .ready, "何もできていなければ、始める前に戻る")
    }

    @Test func switchingTheLocalEngineStopsWithAReason() async throws {
        let url = try threeParts(), stage = Stage()
        defer { try? FileManager.default.removeItem(at: url) }
        let store = await opened(stage, url)
        var settings = AppSettings()
        SpeechEngineChoice.local(.kanaria).apply(to: &settings)
        let shared = SettingsStore(preview: settings)
        stage.onCall = { if $0 == 1 { SpeechEngineChoice.apple.apply(to: &shared.settings) } }
        store.start(shared)
        await store.finishWork()
        #expect(store.phase == .stopped)
        #expect(store.problem == TranscriptionError.modelUnloaded(LocalSpeechModel.kanaria.title).localizedDescription)
        #expect(store.sections.count == 1)
    }

    @Test func openingAnUnreadableFileShowsTheReason() async {
        let store = await opened(Stage(), URL(fileURLWithPath: "/nonexistent/a.mp3"))
        #expect(store.phase == .empty)
        #expect(store.problem?.hasPrefix("a.mp3: ") == true)
    }

    @Test func obstaclesAreFoundBeforeStarting() {
        let store = FileTranscriptionStore(Stage().dependencies)
        var s = AppSettings()
        s.dictationLanguages = ["en-US"]
        #expect(store.obstacle(s, models: LocalModelStore(preview: [:])) == nil)
        SpeechEngineChoice.local(.haas15).apply(to: &s)
        #expect(store.obstacle(s, models: LocalModelStore(preview: [:])) == .notDownloaded(LocalSpeechModel.haas15.title))
        #expect(store.obstacle(s, models: LocalModelStore(preview: [.haas15: .downloading(0.2)])) == .downloading(LocalSpeechModel.haas15.title))
        #expect(store.obstacle(s, models: LocalModelStore(preview: [.haas15: .ready]))
            == .unsupportedLanguage(engine: LocalSpeechModel.haas15.title, language: Languages.name("en-US")))
        // 言語を自動で判定するモデルでも、先頭の言語に対応していなければ、認識は始められない
        SpeechEngineChoice.local(.granite).apply(to: &s)
        s.dictationLanguages = ["ko-KR", "ja-JP"]
        #expect(store.obstacle(s, models: LocalModelStore(preview: [.granite: .ready]))
            == .unsupportedLanguage(engine: LocalSpeechModel.granite.title, language: Languages.name("ko-KR")))
        s.dictationLanguages = ["ja-JP", "ko-KR"]
        #expect(store.obstacle(s, models: LocalModelStore(preview: [.granite: .ready])) == nil)
        SpeechEngineChoice.cloud(.groq).apply(to: &s)
        #expect(store.obstacle(s, models: LocalModelStore(preview: [:])) == .missingKey("Groq"))
    }

    @Test func theDestinationNamesWhereTheAudioGoes() {
        var s = AppSettings()
        #expect(FileTranscriptionStore.destination(s) == nil)
        SpeechEngineChoice.cloud(.openai).apply(to: &s)
        #expect(FileTranscriptionStore.destination(s) == "OpenAI")
        s.sttBaseURLs["openai"] = "https://proxy.example.com/v1"
        #expect(FileTranscriptionStore.destination(s) == "proxy.example.com")
        SpeechEngineChoice.cloud(.custom).apply(to: &s)
        #expect(FileTranscriptionStore.destination(s) == "localhost")
    }

    @Test func dictionaryAndTimesAreAppliedToASection() {
        let audio = AudioSection(samples: [], offset: rate * 10, voice: rate * 10..<rate * 14, resume: rate * 15)
        let made = FileTranscriber.section(audio, .timed([TimedText(text: "クロードコード", start: -1, end: 9)]), aliases: ["クロードコード": "Claude Code"])
        #expect(made?.text == "Claude Code")
        #expect(made?.words.first?.start == 10 && made?.words.first?.end == 14, "声の範囲に収める")
        #expect(FileTranscriber.section(audio, .text("。"), aliases: [:]) == nil)
    }
}

@Suite struct SetupEngineStepTests {
    private let ready = SetupStatus(microphone: true, accessibility: true, fnUsage: .doNothing, offersEngine: true)

    @Test func theStepAppearsOnlyWhenNoEngineWasChosen() {
        #expect(ready.current == .engine)
        #expect(ready.steps.contains(.engine))
        var other = ready
        other.offersEngine = false
        #expect(other.current == .tryOut)
        #expect(!other.steps.contains(.engine))
        #expect(other.step(after: .fnKey) == .tryOut)
        #expect(ready.step(after: .fnKey) == .engine)
    }

    @Test func downloadingLetsYouMoveOnButDoesNotJumpAhead() {
        var downloading = ready
        downloading.engineDownloading = true
        #expect(!downloading.isDone(.engine) && downloading.isPassed(.engine))
        #expect(downloading.current == .tryOut && downloading.canOpen(.tryOut))
        #expect(SetupStatus.next(from: .engine, before: ready, after: downloading) == nil)
        var done = ready
        done.engineChosen = true
        #expect(SetupStatus.next(from: .engine, before: downloading, after: done) == .tryOut)
        #expect(SetupStatus.next(from: .engine, before: ready, after: done) == .tryOut)
    }

    @Test func peopleWhoAlreadyChoseAreRecognized() throws {
        func decode(_ json: String) throws -> AppSettings { try JSONDecoder().decode(AppSettings.self, from: Data(json.utf8)) }
        #expect(!(try decode(#"{"onboardingCompleted":true}"#).hasChosenSpeechEngine))
        #expect(try decode(#"{"sttProvider":"groq"}"#).hasChosenSpeechEngine)
        #expect(try decode(#"{"sttProvider":"apple","sttModels":{"local":"kanaria-v1.0"}}"#).hasChosenSpeechEngine)
        var settings = AppSettings()
        #expect(!settings.hasChosenSpeechEngine)
        SpeechEngineChoice.apple.apply(to: &settings)
        #expect(settings.hasChosenSpeechEngine, "Apple のままを選んだ人にも、もう出さない")
        #expect(try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(settings)).hasChosenSpeechEngine)
    }
}
