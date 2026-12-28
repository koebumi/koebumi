import AVFoundation
import AppKit
import CoreAudio
// 短い音（音声入力アプリの開始音など）を鳴らしたとき、「音の出力を使っている」が何秒続いて見えるかを測る。
// 無音のファイルを音量 0 で再生するので、音は出ない。録音もしない
func addr(_ s: AudioObjectPropertySelector) -> AudioObjectPropertyAddress { .init(mSelector: s, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain) }
func read<T>(_ o: AudioObjectID, _ s: AudioObjectPropertySelector, _ v: T) -> T? { var a = addr(s), v = v, n = UInt32(MemoryLayout<T>.size); return AudioObjectGetPropertyData(o, &a, 0, nil, &n, &v) == noErr ? v : nil }
func objects() -> [AudioObjectID] {
    var a = addr(kAudioHardwarePropertyProcessObjectList), size: UInt32 = 0
    AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &size)
    var ids = [AudioObjectID](repeating: 0, count: Int(size) / 4)
    AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &size, &ids)
    return ids
}
func isOutput() -> Bool { objects().contains { read($0, kAudioProcessPropertyPID, pid_t(0)) == getpid() && read($0, kAudioProcessPropertyIsRunningOutput, UInt32(0)) == 1 } }
/// 10 秒見て、出力を使って見えた区間を返す
func watch(_ name: String, _ play: () -> Void) {
    let start = Date(); var on: Double?, spans: [String] = []
    play()
    while Date().timeIntervalSince(start) < 10 {
        let t = Date().timeIntervalSince(start), now = isOutput()
        if now, on == nil { on = t }
        if !now, let from = on { spans.append(String(format: "%.2f-%.2f (%.2f 秒)", from, t, t - from)); on = nil }
        RunLoop.current.run(until: Date().addingTimeInterval(0.02))
    }
    if let on { spans.append(String(format: "%.2f- 10 秒後もまだ", on)) }
    print(name, spans.isEmpty ? "見えない" : spans.joined(separator: ", "))
}
let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
let url = URL(fileURLWithPath: CommandLine.arguments[1]).appendingPathComponent("silence.wav")
let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 24_000)!; buffer.frameLength = 24_000
do { let f = try AVAudioFile(forWriting: url, settings: format.settings); try f.write(from: buffer) }
let player = try AVAudioPlayer(contentsOf: url); player.volume = 0
let sound = NSSound(contentsOf: url, byReference: true)!; sound.volume = 0
let engine = AVAudioEngine(), node = AVAudioPlayerNode()
engine.attach(node); engine.connect(node, to: engine.mainMixerNode, format: format); engine.mainMixerNode.outputVolume = 0
switch CommandLine.arguments[2] {
case "player": watch("AVAudioPlayer") { player.play() }
case "nssound": watch("NSSound") { sound.play() }
case "engine": watch("AVAudioEngine（止めない）") { try? engine.start(); node.scheduleBuffer(buffer); node.play() }
default:
    // いま出力を使っているアプリを 20 秒見る。名前は、数を数えるためだけに出す
    var seen: [String: Int] = [:]
    for _ in 0..<20 {
        for id in objects() where read(id, kAudioProcessPropertyIsRunningOutput, UInt32(0)) == 1 {
            var a = addr(kAudioProcessPropertyBundleID), n = UInt32(MemoryLayout<CFString?>.size), s: CFString?
            _ = withUnsafeMutablePointer(to: &s) { AudioObjectGetPropertyData(id, &a, 0, nil, &n, $0) }
            seen[s as String? ?? "?", default: 0] += 1
        }
        Thread.sleep(forTimeInterval: 1)
    }
    print("出力を使っているアプリ（20 回中）", seen)
}
