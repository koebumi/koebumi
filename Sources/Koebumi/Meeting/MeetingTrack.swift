import Foundation

/// 会議のフォルダの中のファイル
enum MeetingFiles {
    static let meeting = "meeting.json", transcript = "transcript.jsonl", notes = "notes.md", minutes = "minutes.json"
    static let microphone = "mic.pcm", system = "system.pcm"

    static func audio(in folder: URL) -> [URL] { [microphone, system].map(folder.appendingPathComponent) }

    /// 録音の長さ（サンプル数）。ファイルがなければ nil。書いている途中で落ちて 1 バイト余っていれば、数えない
    static func samples(_ url: URL) -> Int? {
        ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int).map { $0 / 2 }
    }
}

/// 録音の 1 本がどこまで書けたか。書く側が進め、読む側が待つ
final class MeetingTrack: @unchecked Sendable {
    let url: URL
    private let condition = NSCondition()
    private var written: Int
    private var isFinished: Bool

    /// 録音中のファイル
    init(recording url: URL) {
        self.url = url
        written = 0
        isFinished = false
    }

    /// 録り終えたファイル。なければ長さ 0 とみなす
    init(recorded url: URL) {
        self.url = url
        written = MeetingFiles.samples(url) ?? 0
        isFinished = true
    }

    var count: Int { condition.withLock { written } }

    func advance(to count: Int) {
        condition.withLock {
            written = count
            condition.broadcast()
        }
    }

    func finish() {
        condition.withLock {
            isFinished = true
            condition.broadcast()
        }
    }

    /// 待っている読み手に、取り消されたかを確かめさせる
    func wake() { condition.withLock { condition.broadcast() } }

    /// position まで書かれるか、録音が終わるまで待って、書けた長さを返す
    func wait(for position: Int, isCancelled: () -> Bool) throws -> (count: Int, isFinished: Bool) {
        condition.lock()
        defer { condition.unlock() }
        while !isCancelled(), written < position, !isFinished { condition.wait() }
        if isCancelled() { throw CancellationError() }
        return (written, isFinished)
    }
}

/// 16 kHz モノラルの Int16 を、ヘッダーなしで書き足す。途中で落ちても、書けた分をそのまま読める
final class MeetingTrackWriter {
    let track: MeetingTrack
    private let file: FileHandle
    private(set) var timeline = MeetingTimeline()

    init(_ url: URL) throws {
        try Data().write(to: url)
        file = try FileHandle(forWritingTo: url)
        track = MeetingTrack(recording: url)
    }

    /// 時刻に合わせて書き足す
    func append(_ samples: [Float], at time: TimeInterval) throws {
        let (silence, skip) = timeline.place(samples.count, at: time)
        try writeSilence(silence)
        if skip < samples.count { try write(Self.encode(samples[skip...])) }
        track.advance(to: timeline.written)
    }

    func catchUp(to now: TimeInterval) throws {
        let silence = timeline.catchUp(to: now)
        guard silence > 0 else { return }
        try writeSilence(silence)
        track.advance(to: timeline.written)
    }

    func finish(at end: TimeInterval) throws {
        try writeSilence(timeline.finish(at: end))
        track.advance(to: timeline.written)
    }

    /// これより後には書かない。書けなくなったときは、書けた分までで終わりにする
    func close() {
        try? file.close()
        track.finish()
    }

    private func writeSilence(_ count: Int) throws {
        var rest = count
        while rest > 0 {
            let part = min(rest, 160_000)
            try write(Data(count: part * 2))
            rest -= part
        }
    }

    private func write(_ data: Data) throws { try file.write(contentsOf: data) }

    static func encode(_ samples: ArraySlice<Float>) -> Data {
        samples.map { Int16((max(-1, min(1, $0.isFinite ? $0 : 0)) * Float(Int16.max)).rounded()).littleEndian }.withUnsafeBytes { Data($0) }
    }
}

/// 録音中か、録り終えた録音を、書き起こしのために読む。まだ書かれていないところでは、書かれるか録音が終わるまで待つ
final class MeetingAudioSource: AudioSource, @unchecked Sendable {
    /// 1 回に読む長さの上限（サンプル数）。録音に追いついているときは minChunk ずつ、遅れているときはまとめて読む
    private static let maxChunk = 10 * AudioFileReader.sampleRate
    /// これだけたまってから読む。短くすると、書き起こしの区切りを確かめる回数だけが増える
    private static let minChunk = AudioFileReader.sampleRate / 2
    /// 途中から読むときに、エコーの除き方を音に慣らすために、手前から読む長さ
    private static let warmUp = 10 * AudioFileReader.sampleRate

    private let track: MeetingTrack
    private let file: FileHandle
    /// マイクの音から除く、この Mac の音
    private let echo: (track: MeetingTrack, file: FileHandle, reducer: EchoReducer)?
    /// 次に読む位置
    private var cursor: Int
    private(set) var position: Int
    /// 慣らすために読んだ分。返さずに捨てる
    private var discard: Int
    private var isDrained = false
    private let cancelled = Locked(false)

    var duration: TimeInterval { Double(track.count) / MeetingTimeline.rate }

    /// start 秒の位置から読む。system と reducer を渡すと、この Mac の音が回り込んだ分を除いて返す。
    /// 会議の本筋の読み手だけが presence を渡し、回り込みがあるかを知らせる。慣らすために読む分も、同じ会議の音なので数える
    init(_ track: MeetingTrack, from start: TimeInterval, system: MeetingTrack? = nil, reducer: EchoReducer? = nil, presence: EchoPresence? = nil) throws {
        self.track = track
        file = try FileHandle(forReadingFrom: track.url)
        position = Int((start * MeetingTimeline.rate).rounded())
        if let system, let reducer {
            echo = (system, try FileHandle(forReadingFrom: system.url), reducer)
            cursor = max(0, position - Self.warmUp)
        } else {
            echo = nil
            cursor = position
        }
        discard = position - cursor
        if let presence { reducer?.onJudge = presence.begin(from: cursor) }
    }

    func cancel() {
        cancelled.value = true
        track.wake()
        echo?.track.wake()
    }

    func next() throws -> [Float]? {
        while true {
            let isCancelled = { [cancelled] in cancelled.value }
            let (count, _) = try track.wait(for: cursor + Self.minChunk, isCancelled: isCancelled)
            var end = min(count, cursor + Self.maxChunk)
            var samples: [Float]
            if end > cursor {
                if let echo {
                    // もう片方が終わっていて短ければ、足りないところは無音とみなす
                    let other = try echo.track.wait(for: min(end, cursor + Self.minChunk), isCancelled: isCancelled)
                    if !other.isFinished { end = min(end, other.count) }
                    let microphone = try Self.read(file, from: cursor, count: end - cursor)
                    samples = echo.reducer.process(microphone: microphone, system: try Self.read(echo.file, from: cursor, count: end - cursor))
                } else {
                    samples = try Self.read(file, from: cursor, count: end - cursor)
                }
                cursor = end
            } else {
                guard !isDrained else { return nil }
                isDrained = true
                samples = echo?.reducer.finish() ?? []
                // 長さが合わなくても、後ろの位置をずらさない
                let missing = cursor - position + discard - samples.count
                if missing > 0 { samples += [Float](repeating: 0, count: missing) } else { samples.removeLast(-missing) }
            }
            let dropped = min(discard, samples.count)
            discard -= dropped
            samples.removeFirst(dropped)
            guard !samples.isEmpty else { continue }
            position += samples.count
            return samples
        }
    }

    /// 足りないところは無音にする（書けた長さより短く読めることは、もう片方が短いときのほかにはない）
    static func read(_ file: FileHandle, from start: Int, count: Int) throws -> [Float] {
        try file.seek(toOffset: UInt64(start * 2))
        let data = try file.read(upToCount: count * 2) ?? Data()
        var samples = [Float](repeating: 0, count: count)
        data.withUnsafeBytes { bytes in
            for i in 0..<min(count, bytes.count / 2) {
                samples[i] = Float(Int16(littleEndian: bytes.loadUnaligned(fromByteOffset: i * 2, as: Int16.self))) / Float(Int16.max)
            }
        }
        return samples
    }
}
