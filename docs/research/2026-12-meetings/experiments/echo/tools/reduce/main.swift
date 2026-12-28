import Foundation
func wav(_ p: String) -> [Float] { let d = FileManager.default.contents(atPath: p)!.dropFirst(44); return Data(d).withUnsafeBytes { $0.bindMemory(to: Int16.self).map { Float($0) / 32768 } } }
func u32(_ v: Int) -> Data { withUnsafeBytes(of: UInt32(v).littleEndian) { Data($0) } }
func save(_ p: String, _ x: [Float]) {
  var d = Data("RIFF".utf8)
  d += u32(36 + x.count*2); d += Data("WAVEfmt ".utf8); d += u32(16); d += Data([1,0,1,0] as [UInt8])
  d += u32(16000); d += u32(32000); d += Data([2,0,16,0] as [UInt8]); d += Data("data".utf8); d += u32(x.count*2)
  x.map { Int16(max(-1, min(1, $0)) * 32767) }.withUnsafeBytes { d.append(contentsOf: $0) }
  try! d.write(to: URL(fileURLWithPath: p)) }
// 引数: <出力先> <simulate.py が作ったフォルダ>...
let a = CommandLine.arguments
for dir in a[2...] {
  let mic = wav(dir + "/mic.wav"), sys = wav(dir + "/system.wav"), r = MeetingEchoReducer()
  var out: [Float] = [], i = 0
  while i < mic.count { let j = min(i + 8000, mic.count); out += r.process(microphone: Array(mic[i..<j]), system: Array(sys[i..<j])); i = j }
  out += r.finish(); precondition(out.count == mic.count)
  save(a[1] + "/" + (dir as NSString).lastPathComponent + ".wav", out)
}
