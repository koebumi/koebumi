import Foundation
import SpeechVAD

// 話の終わりの検知。既存の VoiceDetector は 3 秒先まで見て決めるので、会議中の検知には使えない。
// 32 ミリ秒ごとに声かどうかを決める部品（VoiceGate）と、無音の長さで発言を区切る部品（SpeechEndpointer）に分ける

/// 512 サンプル（32 ミリ秒）ごとに、声かどうかを決める
protocol VoiceGate: AnyObject {
    func isVoice(_ chunk: [Float]) -> Bool
}

enum VoiceGates {
    /// Silero を読み込む。使えなければ音量だけで決める。
    /// 初めて使うときだけ、Hugging Face から約 1.3 MB（重みは 0.6 MB）を取ってくる。置き場所は、ほかの音声認識のモデルと同じ。
    /// つながらないときに会議の始まりを待たせないよう、limit 秒で諦める。音声は送らない
    static func make(limit: Double = 20, load: @escaping @Sendable () async throws -> VoiceGate = { try await silero() }) async -> VoiceGate {
        let loading = Task { UncheckedBox(try await load()) }
        // 読み込みは取り消しにすぐ応えないことがあるので、終わるのを待たずに先へ進む
        let first = AsyncStream<UncheckedBox<VoiceGate>?> { continuation in
            Task {
                continuation.yield(try? await loading.value)
                continuation.finish()
            }
            Task {
                try? await Task.sleep(for: .seconds(limit))
                loading.cancel()
                continuation.yield(nil)
                continuation.finish()
            }
        }
        for await gate in first { return gate?.value ?? LevelGate() }
        return LevelGate()
    }

    /// 音声認識は GPU を使うので、こちらは Neural Engine で動かす
    static func silero() async throws -> VoiceGate { SileroGate(try await SileroVADModel.fromPretrained(engine: .coreml)) }
}

final class SileroGate: VoiceGate {
    private let model: SileroVADModel
    private var isOn = false

    init(_ model: SileroVADModel) { self.model = model }

    func isVoice(_ chunk: [Float]) -> Bool {
        // 声とみなす値と、声が終わったとみなす値を分ける（境目で細かく切り替わらないように）
        isOn = model.processChunk(chunk) > (isOn ? 0.35 : 0.5)
        return isOn
    }
}

/// 音量だけで決める。前 10 秒の静かなところより margin だけ大きければ声とみなす
final class LevelGate: VoiceGate {
    private var levels: [Float] = []
    private let margin: Float = 10

    func isVoice(_ chunk: [Float]) -> Bool {
        let mean = chunk.reduce(0, +) / Float(chunk.count)
        let power = chunk.reduce(Float(0)) { $0 + ($1 - mean) * ($1 - mean) } / Float(chunk.count)
        let level = 10 * log10(power + 1e-8)
        levels.append(level)
        if levels.count > 312 { levels.removeFirst() }
        let noise = min(levels.sorted()[levels.count / 10], -35)
        return level > max(noise + margin, -55)
    }
}

/// 区切った 1 発言。時刻は、渡した音声の先頭からの秒数
struct SpokenSegment: Equatable {
    var samples: [Float]
    var start: Double
    /// 声が終わったとみなした時刻
    var voiceEnd: Double
    /// 終わったと決めた時刻（voiceEnd に無音の長さを足したもの）
    var decidedAt: Double
    /// 長すぎるので、話の途中で区切った
    var isForced: Bool
}

/// 無音が silence 秒続いたら、発言の終わりとみなす。0.5 秒は、短い間で切れる数と答えの速さを比べて決めた
final class SpeechEndpointer {
    static let chunk = 512
    static let chunkSeconds = Double(chunk) / 16_000

    private let gate: VoiceGate
    private let silence: Double
    /// 声の合計がこれより短い音は、発言とみなさない（秒）
    private let minVoice = 0.16
    /// 声の前と後ろに付ける音（秒）。語の頭と終わりを落とさない
    private let lead = 0.3, tail = 0.2
    private let maxLength: Double

    private var rest: [Float] = []
    private var history: [Float] = []
    private var current: [Float] = []
    private var isActive = false
    private var position = 0
    private var startChunk = 0, lastVoice = 0, voiced = 0

    init(gate: VoiceGate, silence: Double = 0.5, maxLength: Double = 25) {
        self.gate = gate
        self.silence = silence
        self.maxLength = maxLength
    }

    /// 声が続いているか
    var isSpeaking: Bool { isActive && Double(voiced) * Self.chunkSeconds >= minVoice }

    func append(_ samples: [Float]) -> [SpokenSegment] {
        rest += samples
        var segments: [SpokenSegment] = []
        var offset = 0
        while offset + Self.chunk <= rest.count {
            if let segment = step(Array(rest[offset..<offset + Self.chunk])) { segments.append(segment) }
            offset += Self.chunk
        }
        rest.removeFirst(offset)
        return segments
    }

    private func step(_ chunk: [Float]) -> SpokenSegment? {
        let isVoice = gate.isVoice(chunk)
        defer { position += 1 }
        if !isActive {
            guard isVoice else {
                history = (history + chunk).suffix(Int(lead * 16_000))
                return nil
            }
            isActive = true
            startChunk = position
            voiced = 0
            current = history
            history = []
        }
        current += chunk
        if isVoice {
            voiced += 1
            lastVoice = position + 1
        }
        let isForced = Double(position + 1 - startChunk) * Self.chunkSeconds >= maxLength
        guard Double(position + 1 - lastVoice) * Self.chunkSeconds >= silence - 1e-9 || isForced else { return nil }
        return finish(at: position + 1, isForced: isForced)
    }

    /// 話している途中で、ここまでを 1 つの発言として区切る。話していなければ nil
    func cut() -> SpokenSegment? { isSpeaking ? finish(at: position, isForced: true) : nil }

    /// end は、渡し終えた枠の数
    private func finish(at end: Int, isForced: Bool) -> SpokenSegment? {
        isActive = false
        let quiet = Double(end - lastVoice) * Self.chunkSeconds
        // 次の発言の頭に使う音。今の発言に入れた声は繰り返さない
        history = isForced ? [] : Array(current.suffix(min(Int(lead * 16_000), Int(max(0, quiet - tail) * 16_000))))
        guard Double(voiced) * Self.chunkSeconds >= minVoice else { return nil }
        let extra = max(0, Int((quiet - tail) * 16_000))
        return SpokenSegment(samples: Array(current.dropLast(extra)), start: Double(startChunk) * Self.chunkSeconds,
                             voiceEnd: Double(lastVoice) * Self.chunkSeconds, decidedAt: Double(end) * Self.chunkSeconds, isForced: isForced)
    }
}
