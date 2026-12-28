import Foundation
func wav(_ p: String) -> [Float] { let d = FileManager.default.contents(atPath: p)!.dropFirst(44); return Data(d).withUnsafeBytes { $0.bindMemory(to: Int16.self).map { Float($0) / 32768 } } }
func u32(_ v: Int) -> Data { withUnsafeBytes(of: UInt32(v).littleEndian) { Data($0) } }
func save(_ p: String, _ x: [Float]) {
  var d = Data("RIFF".utf8)
  d += u32(36 + x.count*2); d += Data("WAVEfmt ".utf8); d += u32(16); d += Data([1,0,1,0] as [UInt8])
  d += u32(16000); d += u32(32000); d += Data([2,0,16,0] as [UInt8]); d += Data("data".utf8); d += u32(x.count*2)
  x.map { Int16(max(-1, min(1, $0)) * 32767) }.withUnsafeBytes { d.append(contentsOf: $0) }
  try! d.write(to: URL(fileURLWithPath: p)) }

let a = CommandLine.arguments
let q = try await LocalVQEEchoCanceller.fromPretrained(cacheDir: URL(fileURLWithPath: a[2]))
for dir in a[3...] {
  let mic = wav(dir + "/mic.wav") + [Float](repeating: 0, count: 256), sys = wav(dir + "/system.wav") + [Float](repeating: 0, count: 256)
  let t0 = Date()
  let out = try q.process(microphone: mic, reference: sys, sampleRate: 16000)
  FileHandle.standardError.write(Data("\(dir) \(Double(mic.count) / 16000) s in \(Date().timeIntervalSince(t0)) s\n".utf8))
  save(a[1] + "/" + (dir as NSString).lastPathComponent + ".wav", Array(out.dropFirst(256)))
}
