import Foundation
import Accelerate
func wav(_ p: String) -> [Float] { let d = FileManager.default.contents(atPath: p)!.dropFirst(44); return Data(d).withUnsafeBytes { $0.bindMemory(to: Int16.self).map { Float($0) / 32768 } } }
// 発言の前後だけで、新しいフィルターを Mac の音からマイクの音へ合わせ、枠ごとに（マイク, 残り）の大きさを出す
func fit(_ mic: [Float], _ sys: [Float], _ rounds: Int) -> [Float] {
  let c = EchoCanceller(), pad = [Float](repeating: 0, count: 2*EchoCanceller.needed)
  var res: [Float] = []
  for r in 0..<rounds { var m = mic + pad, s = sys + pad; res = []
    while res.count < mic.count { let o = c.process(m, s); res += o.residual; m.removeFirst(EchoCanceller.chunk); s.removeFirst(EchoCanceller.chunk) } ; _ = r }
  return Array(res.prefix(mic.count))
}
let fft = EchoFFT(), win = (0..<512).map { sin(Float.pi*(Float($0)+0.5)/512) }
func power(_ x: [Float]) -> [Float] { var re=[Float](repeating:0,count:256), im=re
  return stride(from:0,to:x.count-511,by:256).map { fft.forward(vDSP.multiply(x[$0..<$0+512],win),&re,&im); return vDSP.sumOfSquares(re[6..<200])+vDSP.sumOfSquares(im[6..<200]) } }
struct Event: Decodable { var kind: String; var start, end: Double; var near_start, near_end: Double? }
struct File: Decodable { var events: [Event] }
let margin = Double(CommandLine.arguments[1])!, rounds = Int(CommandLine.arguments[2])!
for dir in CommandLine.arguments[3...] {
  let name = (dir as NSString).lastPathComponent, mic = wav(dir+"/mic.wav"), sys = wav(dir+"/system.wav")
  let f = try! JSONDecoder().decode(File.self, from: FileManager.default.contents(atPath: dir+"/events.json")!)
  for e in f.events {
    let from = e.near_start ?? e.start, to = min(e.near_end ?? e.end, from + 20)
    let a = max(0, Int((from-margin)*16000)), b = min(mic.count, Int((to+margin)*16000))
    let m = Array(mic[a..<b]), r = fit(m, Array(sys[a..<b]), rounds)
    let pm = power(m), pr = power(r), floor = pm.sorted()[pm.count/20]
    let lo = Int((from*16000 - Double(a))/256), hi = min(pm.count, Int((to*16000 - Double(a))/256))
    func sm(_ x:[Float],_ i:Int)->Float { vDSP.mean(x[max(0,i-3)...min(x.count-1,i+3)]) }
    var active=0, left=0; var ratios:[Float]=[]; var em:Float=0, er:Float=0
    for i in lo..<hi where sm(pm,i) > max(floor*8, 1e-9) { active += 1; let q=10*log10(sm(pr,i)/sm(pm,i)); ratios.append(q); em+=pm[i]; er+=pr[i]; if q > -5 { left += 1 } }
    ratios.sort(); func q(_ p:Double)->Float { ratios.isEmpty ? 0 : ratios[min(ratios.count-1,Int(Double(ratios.count)*p))] }
    print(name, e.kind, String(format:"%.1f %.1f", from, to-from), active, left, String(format:"%.1f %.1f %.1f %.1f %.1f", 10*log10(er/max(em,1e-9)), q(0.1), q(0.5), q(0.8), q(0.95)))
  }
}
