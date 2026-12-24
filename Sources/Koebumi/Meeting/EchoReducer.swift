import Foundation

/// スピーカーから出た相手の声が、自分のマイクに回り込んだ分を除く。
/// 回り込んだままだと、相手の発言が「自分」の発言としても書き起こされる
protocol EchoReducer: AnyObject {
    /// 同じ時刻の、同じ長さの音声（16 kHz モノラル）を順に渡し、相手の声を除いたマイクの音声を受け取る。
    /// 先の音声を見てから決めるために、渡した分より遅れて返してよい。返す音声の位置は、渡したマイクの音声とずらさない
    func process(microphone: [Float], system: [Float]) -> [Float]
    /// 終わり。まだ返していない残りを返す。返した長さの合計は、渡したマイクの音声と同じになる
    func finish() -> [Float]
}

/// 何も除かない
final class NoEchoReducer: EchoReducer {
    func process(microphone: [Float], system: [Float]) -> [Float] { microphone }
    func finish() -> [Float] { [] }
}
