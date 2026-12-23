import Foundation

/// 履歴の音声の波形。ファイルをすべて読み込まず、間引いた点だけを見て作る（10 分の音声でも軽い）
struct Waveform: Equatable, Sendable {
    enum Failure: Error, Equatable { case missing, broken }

    /// 0〜1 の高さ。いちばん大きい所を 1 とする
    var peaks: [Float]
    var duration: TimeInterval

    /// 1 本の棒につき、最大でこの数の点を見る
    private static let samplesPerBar = 1200

    static func load(_ url: URL, bars: Int = 96) throws(Failure) -> Waveform {
        guard FileManager.default.fileExists(atPath: url.path) else { throw .missing }
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe), let layout = WAV.layout(data) else { throw .broken }
        let frames = layout.body.count / (2 * layout.channels)
        guard frames > 0, layout.sampleRate > 0, bars > 0 else { throw .broken }
        var peaks = [Float](repeating: 0, count: bars)
        data.withUnsafeBytes { raw in
            for bar in 0..<bars {
                let start = frames * bar / bars
                let end = max(start + 1, frames * (bar + 1) / bars)
                let step = max(1, (end - start) / samplesPerBar)
                var peak: Int32 = 0
                for frame in stride(from: start, to: min(end, frames), by: step) {
                    let value = raw.loadUnaligned(fromByteOffset: layout.body.lowerBound + frame * 2 * layout.channels, as: Int16.self)
                    peak = max(peak, abs(Int32(Int16(littleEndian: value))))
                }
                peaks[bar] = Float(peak) / Float(Int16.max)
            }
        }
        // 無音の雑音を大きく見せないよう、いちばん大きい所が小さすぎるときは引き伸ばしすぎない
        let scale = max(peaks.max() ?? 0, 0.05)
        return Waveform(peaks: peaks.map { min(1, $0 / scale) }, duration: Double(frames) / layout.sampleRate)
    }
}
