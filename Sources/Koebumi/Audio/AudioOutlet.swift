import AudioToolbox
import CoreAudio

/// アプリが音を出している装置 1 つの、今の様子。スピーカーの音がマイクに回り込みうるかを決めるのに使う。
/// Core Audio を呼ばないので、テストで確かめられる。読むのは AudioProcess.outlets
struct AudioOutlet: Equatable {
    var device: AudioObjectID
    var transport: UInt32?
    /// 端子。イヤホンを挿しても、装置は同じままで、これだけが替わる Mac がある
    var source: UInt32?
    /// イヤホンの端子が、スピーカーとは別の装置として出る Mac で、その装置か
    var isHeadphoneDevice = false
    /// 音を渡してから鳴るまで（秒）。読めなければ nil
    var latency: TimeInterval?
    /// 0〜1。音量のない装置では nil
    var volume: Float?
    var isMuted = false

    /// これより遅れて鳴る出口は、回り込みを測れない。EchoCanceller のフィルターは 0.656 秒より遅い回り込みを「ない」とみなす
    private static let maxLatency: TimeInterval = 0.5

    /// イヤホンかもしれないか。スピーカーと分かる出口と、何から鳴るか分からない出口は false。
    /// 測って「回り込みがない」と出ても、後から音量を上げたり、出口の先でスピーカーに替えたりすると、
    /// 気づくまでに相手の声が中央値 21 字、最大 50 字「自分」に出たので、測るだけでは決めない
    var mayBeEarphones: Bool {
        guard let latency, latency <= Self.maxLatency else { return false }
        switch transport {
        case kAudioDeviceTransportTypeBuiltIn: return source == Self.headphones || source == nil && isHeadphoneDevice
        // スピーカーのこともあるが、見分ける値がない
        case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE, kAudioDeviceTransportTypeUSB: return true
        default: return false
        }
    }

    /// 'hdpn'。ヘッダーに名前がない
    static let headphones: UInt32 = 0x6864_706E

    /// 前に測った結果を、もう使えないか。音量を下げたときと消音したときは、回り込みが増えないので使える
    static func hasChanged(from old: [AudioOutlet], to new: [AudioOutlet]) -> Bool {
        guard old.count == new.count else { return true }
        return zip(old, new).contains { old, new in
            old.device != new.device || old.source != new.source || old.mayBeEarphones != new.mayBeEarphones || old.isMuted && !new.isMuted
                // 読めたり読めなかったりしたら、上がったかもしれない
                || (old.volume == nil) != (new.volume == nil) || (new.volume ?? 0) > (old.volume ?? 0)
        }
    }
}
