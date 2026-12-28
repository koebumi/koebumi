import Foundation
// マイクに 0 が多い録音を作り、自分の声が残った割合と、相手の声が漏れた秒数を測る。
// 使い方: zeros <stems のフォルダ> <after|gate|gatelong|start|chop|far|none|talk|talklong|pause> [粗く測るときの間引き]
//   after: 0 が 9・12・20 秒続いた直後に話す（話し始めを 30 ミリ秒刻みで 1 区切り分ずらす） gate: 自分の声だけを通す雑音除去
//   gatelong: 同じ雑音除去で、発言の間が 9 秒   start: 録音の始めから 0 で、0 が終わると同時に話す
//   chop: 短い 0 が繰り返し入る   far: 0 の後も相手だけが話す   none: 0 なし
//   talk: 自分が話す間だけ音が通るマイクで、5 秒と 15 秒、5 秒と 9 秒、8 秒と 2 秒、5 秒と 1.2 秒（話す長さと黙る長さ）を 4 回繰り返す。発言ごとに、続けて消えた最長の秒数も出す
//   talklong: 同じマイクで、12 秒と 2 秒、12 秒と 15 秒、20 秒と 3 秒、30 秒と 10 秒
//   pause: 相手だけが 100 秒話し、その間に 2〜10 秒の 0 が 1〜5 回入る（会議中に音声入力を使ったとき）
// 環境変数 ONLY: 名前の終わりが合う録音だけ。SAVE: 除いた後の音を WAV で書くフォルダ。BARE: 回り込みを入れない（同じところが 0 の、目標の音）
// 出力: 1 行に 1 発言（条件、残った割合 %）か 1 録音（条件、漏れた秒数）
let a = CommandLine.arguments, stems = a[1], kind = a[2], thin = a.count > 3 ? Int(a[3])! : 1
let rate = 16000
func stem(_ n: String) -> [Float] { FileManager.default.contents(atPath: "\(stems)/\(n).f32")!.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) } }
var far = (0..<2).map { stem("far-\($0)") }, echoes = (0..<2).map { stem("echo-\($0)") }
var near = (0..<3).map { v in (0..<8).map { stem("near-\(v)-\($0)") } }
// 声の高さと強弱だけを似せた、計算で作った声。本物に近い声（say）だけでは、同じ所が消えるかを確かめきれない
func synth(_ seconds: Double, _ pitch: Float, _ seed: UInt64) -> [Float] {
    var s = seed &* 0x9E37_79B9_7F4A_7C15 | 1, phase: Float = 0, wave: [Float] = [], last: Float = 0
    func u() -> Float { s ^= s << 13; s ^= s >> 7; s ^= s << 17; return Float(Int32(truncatingIfNeeded: s)) / Float(Int32.max) }
    let x = (0..<Int(seconds * Double(rate))).map { i -> Float in
        if i % 3200 == 0 { let tones = (0..<24).map { (0.3 + abs(u())) / Float($0 + 2) }; wave = (0..<512).map { p in tones.enumerated().reduce(0) { $0 + $1.element * sin(2 * .pi * Float(p * ($1.offset + 1)) / 512) } } }
        let time = Float(i) / Float(rate); phase += pitch * (1 + 0.1 * sin(time * 5)) / Float(rate); phase -= phase.rounded(.down)
        let breath = u(), y = wave[min(511, Int(phase * 512))] + (breath - last) * 0.15; last = breath
        return y * max(0.05, sin(time * 4 * .pi) * sin(time * 4 * .pi))
    }
    let g = 1 / (x.reduce(0) { $0 + $1 * $1 } / Float(x.count)).squareRoot()
    return x.map { $0 * g }
}
func gain(_ dB: Float) -> Float { pow(10, dB / 20) }

struct Case { var name: String, seconds: Double, voice: Int, far: Int, echo: Float, level: Float, said: [(text: Int, at: Double)] = [], zeros: [ClosedRange<Double>] = [], gateFrom: Double? = nil, period: Double = 0, dead: Double = 0, random = false, seed: UInt64 = 1 }
func save(_ path: String, _ x: [Float]) {
    func u32(_ v: Int) -> Data { withUnsafeBytes(of: UInt32(v).littleEndian) { Data($0) } }
    var d = Data("RIFF".utf8)
    d += u32(36 + x.count * 2); d += Data("WAVEfmt ".utf8); d += u32(16); d += Data([1, 0, 1, 0] as [UInt8])
    d += u32(rate); d += u32(2 * rate); d += Data([2, 0, 16, 0] as [UInt8]); d += Data("data".utf8); d += u32(x.count * 2)
    x.map { Int16(max(-1, min(1, $0)) * 32767) }.withUnsafeBytes { d.append(contentsOf: $0) }
    try! d.write(to: URL(fileURLWithPath: path))
}
func noise(_ n: Int, _ seed: UInt64) -> [Float] {
    var s = seed &* 0x9E37_79B9_7F4A_7C15 | 1, last: Float = 0
    func u() -> Float { s ^= s << 13; s ^= s >> 7; s ^= s << 17; return Float(s >> 40) / Float(1 << 24) * 2 - 1 }
    // 一様な乱数 3 つの和を、低い音に少し寄せる。大きさは -62 dB
    return (0..<n).map { _ in last = 0.7 * last + 0.3 * (u() + u() + u()); return last * gain(-62) / 0.42 }
}
func run(_ c: Case) -> String {
    let n = Int(c.seconds * Double(rate)), far = far.map { x in (0..<n).map { x[$0 % x.count] } }, echoes = echoes.map { x in (0..<n).map { x[$0 % x.count] } }, g = gain(c.echo), l = gain(c.level)
    var mine = [Float](repeating: 0, count: n), spoken = [Bool](repeating: false, count: n), spans: [Range<Int>] = []
    for s in c.said { let x = near[c.voice][s.text], at = Int(s.at * Double(rate)); spans.append(at..<min(n, at + x.count)); for i in spans.last! { mine[i] += x[i - at] * l; spoken[i] = true } }
    let bg = noise(n, c.seed), system = far[c.far][..<n].map { $0 * gain(-24) }
    let bare = ProcessInfo.processInfo.environment["BARE"] != nil
    var mic = (0..<n).map { (bare ? 0 : echoes[c.far][$0] * g) + mine[$0] + bg[$0] }
    for z in c.zeros { for i in Int(z.lowerBound * Double(rate))..<min(n, Int(z.upperBound * Double(rate))) { mic[i] = 0 } }
    if let from = c.gateFrom, ProcessInfo.processInfo.environment["NOGATE"] == nil { for i in Int(from * Double(rate))..<n where !spoken[i] { mic[i] = 0 } }
    if c.period > 0 {
        var at = 5 * rate + Int(c.seed % 97) * 160, r = c.seed &* 2862933555777941757 | 1
        while at < n {
            func u() -> Double { r ^= r << 13; r ^= r >> 7; r ^= r << 17; return Double(r >> 40) / Double(1 << 24) }
            let p = c.random ? c.period * (0.2 + 1.6 * u()) : c.period, d = c.random ? p * min(1, 2 * c.dead / c.period * u()) : c.dead
            for i in at..<min(n, at + Int(d * Double(rate))) { mic[i] = 0 }
            at += max(160, Int(p * Double(rate)))
        }
    }
    // 録音のファイルと同じ 16 ビットに丸める。小さい音は 0 になる
    mic = mic.map { Float(Int16(max(-1, min(1, $0)) * 32767)) / 32768 }
    let r = MeetingEchoReducer(); var out: [Float] = [], i = 0
    while i < n { let j = min(i + 8000, n); out += r.process(microphone: Array(mic[i..<j]), system: Array(system[i..<j])); i = j }
    out += r.finish(); precondition(out.count == n)
    if let folder = ProcessInfo.processInfo.environment["SAVE"] { save("\(folder)/\(kind)_\(c.name.replacingOccurrences(of: " ", with: "_"))_text=\(c.said.first?.text ?? -1).wav", out) }
    var lines = ""
    // 40 ミリ秒ごとに、返ってきた音の中に自分の声が半分より大きく入っているかを見る。マイクが 0 のところは数えない
    for (k, span) in spans.enumerated() {
        let f = 640; var e: [Float] = [], w: [Float] = []
        for s in stride(from: span.lowerBound, to: span.upperBound - f, by: f) {
            var xx: Float = 0, xy: Float = 0
            for i in s..<s + f where mic[i] != 0 { xx += mine[i] * mine[i]; xy += mine[i] * out[i] }
            e.append(xx); w.append(xx > 0 ? xy / xx : 0)
        }
        let on = e.indices.filter { e[$0] > e.max()! * 0.01 }
        if kind.hasPrefix("talk") {
            // 0.5 秒ごとに、残った割合が半分未満なら消えたとみなす
            var longest = 0, here = 0
            for b in 0...(e.count / 12) {
                let part = on.filter { $0 / 12 == b }
                if part.isEmpty { continue }
                here = part.filter { w[$0] > 0.5 }.count * 2 < part.count ? here + 1 : 0; longest = max(longest, here)
            }
            lines += "lost \(c.name) n=\(k) \(Double(longest) * 0.48)\n"
        }
        lines += "kept \(c.name) text=\(c.said[k].text) \(Int((100 * Float(on.filter { w[$0] > 0.5 }.count) / Float(max(1, on.count))).rounded()))\n"
    }
    // 自分が話していないところ（前後 0.7 秒を除く）で、-55 dB を超えた時間。覚え始めの 8 秒は数えない
    var leak = 0
    for s in stride(from: 8 * rate, to: n - 1600, by: 1600) where !spans.contains(where: { $0.lowerBound - 11200 < s + 1600 && $0.upperBound + 11200 > s }) {
        if out[s..<s + 1600].reduce(0, { $0 + $1 * $1 }) / 1600 > gain(-55) * gain(-55) { leak += 1 }
    }
    return lines + "leak \(c.name) \(Double(leak) / 10)\n"
}

var cases: [Case] = []
func sequence(_ from: Double, _ v: Int, pause: Double = 2.2, only: Int = 8) -> ([(text: Int, at: Double)], Double) {
    var at = from, out: [(text: Int, at: Double)] = []
    for t in 0..<only { out.append((t, at)); at += Double(near[v][t].count) / Double(rate) + pause }
    return (out, at)
}
for echo in [-28, -40] as [Float] { for level in [-34, -30] as [Float] { for v in 0..<3 {
    let f = v % 2, tag = "echo=\(Int(echo)) mine=\(Int(level)) voice=\(v)"
    switch kind {
    case "after": if v < 2 { for d in [9, 12, 20] as [Double] { for t in [0, 1] { for k in stride(from: 0, to: 101, by: 1) {
        let end = 9 + d + Double(k) * 0.03
        cases.append(Case(name: "\(tag) zero=\(Int(d)) k=\(k)", seconds: end + 7, voice: v, far: f, echo: echo, level: level, said: [(t, end)], zeros: [end - d...end], seed: UInt64(k + 1)))
    } } } }
    case "gate": for lead in [0, 10] as [Double] { for k in 0..<6 { let (s, end) = sequence(1 + lead + Double(k) * 0.5, v)
        cases.append(Case(name: "\(tag) lead=\(Int(lead)) k=\(k)", seconds: end + 1, voice: v, far: f, echo: echo, level: level, said: s, gateFrom: lead, seed: UInt64(k + 1))) } }
    case "gatelong": for k in 0..<6 { let (s, end) = sequence(10 + Double(k) * 0.5, v, pause: 9, only: 4)
        cases.append(Case(name: "\(tag) k=\(k)", seconds: end - 7, voice: v, far: f, echo: echo, level: level, said: s, gateFrom: 0, seed: UInt64(k + 1))) }
    case "start": for t in 0..<4 { for k in 0..<13 { let end = 4 + Double(k) * 0.25
        cases.append(Case(name: "\(tag) k=\(k)", seconds: end + 9, voice: v, far: f, echo: echo, level: level, said: [(t, end)], zeros: [0...end], seed: UInt64(k + 1))) } }
    case "chop": for (p, d, r) in [(0.1, 0.05, false), (0.1, 0.02, false), (0.2, 0.1, false), (0.5, 0.25, false), (0.4, 0.1, true), (0.4, 0.2, true)] as [(Double, Double, Bool)] { for k in 0..<2 { let (s, end) = sequence(9 + Double(k) * 1.5, v)
        cases.append(Case(name: "\(tag) every=\(Int(p * 1000)) zero=\(Int(d * 1000))\(r ? " random" : "") k=\(k)", seconds: end + 1, voice: v, far: f, echo: echo, level: level, said: s, period: p, dead: d, random: r, seed: UInt64(k * 7 + 1))) } }
    case "far": if v < 2, level == -34 { for d in [2, 5, 9, 20, 25] as [Double] { for k in 0..<10 { let end = 9 + d + Double(k) * 0.31
        cases.append(Case(name: "\(tag) zero=\(Int(d)) k=\(k)", seconds: end + 14, voice: v, far: f, echo: echo, level: level, zeros: [end - d...end], seed: UInt64(k + 1))) } } }
    case "talk", "talklong", "pause": break
    default: for k in 0..<4 { let (s, end) = sequence(9 + Double(k) * 0.7, v); cases.append(Case(name: "\(tag) k=\(k)", seconds: end + 1, voice: v, far: f, echo: echo, level: level, said: s, seed: UInt64(k + 1))) }
    }
} } }
if kind.hasPrefix("talk") {
    // 計算で作った声どうしの組では、相手の声も作る。回り込みは、直接の音と壁からの反射
    let x = synth(70, 210, 31), paths = [(0.06, 1), (0.0631, -0.5), (0.0674, 0.4), (0.0763, -0.3), (0.0891, 0.2), (0.1122, 0.1), (0.1471, -0.05)] as [(Double, Float)]
    var y = [Float](repeating: 0, count: x.count)
    for (time, size) in paths { let d = Int(time * Double(rate)); for i in d..<y.count { y[i] += x[i - d] * size } }
    let g = 1 / (y.reduce(0) { $0 + $1 * $1 } / Float(y.count)).squareRoot()
    far.append(x); echoes.append(y.map { $0 * g })
}
if kind.hasPrefix("talk") { for (talk, rest) in (kind == "talk" ? [(5, 15), (5, 9), (8, 2), (5, 1.2)] : [(12, 2), (12, 15), (20, 3), (30, 10)]) as [(Double, Double)] { for level in [-34, -31, -28] as [Float] { for v in 0..<6 { for k in 0..<(kind == "talk" ? 4 : 2) {
    // 0〜2 は say の短い文をつないだもの、3〜5 は計算で作った声
    let id = near.count; var x: [[Float]] = []
    for u in 0..<4 {
        if v > 2 { x.append(synth(talk, [120, 155, 190][v - 3], UInt64(100 * v + 10 * k + u + 1))); continue }
        var y: [Float] = [], t = 3 * k + 5 * u
        while y.count < Int(talk * Double(rate)) { y += near[v][t % 8]; t += 1 }
        x.append(Array(y[..<Int(talk * Double(rate))]))
    }
    near.append(x)
    let said = (0..<4).map { (text: $0, at: 2 + Double(k) * 0.37 + Double($0) * (talk + rest)) }
    cases.append(Case(name: "talk=\(talk) rest=\(rest) echo=-28 mine=\(Int(level)) voice=\(v) k=\(k)", seconds: said[3].at + talk + 3, voice: id, far: v > 2 ? 2 : (v + k) % 2, echo: -28, level: level, said: said, gateFrom: 0, seed: UInt64(k + 1)))
} } } } }
if kind == "pause" { cases = []; for echo in [-28, -40] as [Float] { for f in 0..<2 { for count in 1...5 { for d in [2, 5, 10] as [Double] { for k in 0..<2 {
    // 0 の始まりは、等間隔から最大 4 秒ずらす
    let zeros = (0..<count).map { i -> ClosedRange<Double> in let at = 12 + Double(i) * 84 / Double(count) + Double((i * 7 + k * 3 + f) % 5); return at...at + d }
    cases.append(Case(name: "echo=\(Int(echo)) far=\(f) times=\(count) zero=\(Int(d)) k=\(k)", seconds: 100, voice: 0, far: f, echo: echo, level: -34, zeros: zeros, seed: UInt64(k + 1)))
} } } } } }
cases = cases.enumerated().filter { $0.offset % thin == 0 }.map { $0.element }
if let only = ProcessInfo.processInfo.environment["ONLY"] { cases = cases.filter { $0.name.hasSuffix(only) } }
var results = [String](repeating: "", count: cases.count); let lock = NSLock()
let queue = OperationQueue(); queue.maxConcurrentOperationCount = 5
for i in cases.indices { queue.addOperation { let r = run(cases[i]); lock.withLock { results[i] = r } } }
queue.waitUntilAllOperationsAreFinished()
print(results.joined(), terminator: "")
