import AVFoundation
import Foundation
import SpeechVAD
// 使い方: diar <モデルの置き場所> <16 kHz mono の wav>...  → 1 行 1 ファイルの JSON
let args = CommandLine.arguments
let model = try Nemotron3Diarizer.fromCoreMLDirectory(URL(fileURLWithPath: args[1]))
for path in args.dropFirst(2) {
    let file = try AVAudioFile(forReading: URL(fileURLWithPath: path), commonFormat: .pcmFormatFloat32, interleaved: false)
    let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))!
    try file.read(into: buffer)
    let audio = Array(UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength)))
    let began = Date(), result = try model.diarize(audio: audio, sampleRate: Int(file.processingFormat.sampleRate))
    let segments = result.segments.map { [Double($0.startTime), Double($0.endTime), Double($0.speakerId)] }
    let data = try JSONSerialization.data(withJSONObject: ["file": (path as NSString).lastPathComponent, "seconds": Double(audio.count) / file.processingFormat.sampleRate, "took": Date().timeIntervalSince(began), "segments": segments])
    print(String(decoding: data, as: UTF8.self))
}
