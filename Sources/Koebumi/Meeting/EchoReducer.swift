import Accelerate
import Foundation

/// スピーカーから出た相手の声が、自分のマイクに回り込んだ分を除く。
/// 回り込んだままだと、相手の発言が「自分」の発言としても書き起こされる
protocol EchoReducer: AnyObject {
    /// 同じ時刻の、同じ長さの音声（16 kHz モノラル）を順に渡し、相手の声を除いたマイクの音声を受け取る。
    /// 先の音声を見てから決めるために、渡した分より遅れて返してよい。返す音声の位置は、渡したマイクの音声とずらさない
    func process(microphone: [Float], system: [Float]) -> [Float]
    /// 終わり。まだ返していない残りを返す。返した長さの合計は、渡したマイクの音声と同じになる
    func finish() -> [Float]
    /// 回り込みがあるかを測るたびに呼ぶ
    var onJudge: ((EchoPresence.Judgement) -> Void)? { get set }
}

extension EchoReducer {
    var onJudge: ((EchoPresence.Judgement) -> Void)? { get { nil } set {} }
}

/// 会議の録音から、相手の声の回り込みを除く。3 段で行う。
/// 1. EchoCanceller: Mac で鳴った音から、マイクに回り込んだ音を作って引く。自分の声には触らない
/// 2. EchoGate: 引き残しは、部屋の響き・スピーカーのひずみ・時計のずれでゼロにならない。10 ミリ秒ほどの残りでも書き起こされるので、
///    自分が話していないところは、その場の雑音と同じ大きさの雑音に置き換える。無音にすると、書き起こしの側が、残った雑音を声と取り違える
/// 3. 回り込みがないとき（ヘッドホンなど）は、マイクの音声をそのまま返す
///
/// 先を見て決めるので、渡した分より 5.5〜8.5 秒ほど遅れて返す。途中から読み直すときは、手前の 10 秒ほどを先に渡して慣らす
/// （慣らした分の結果は捨てる）
final class MeetingEchoReducer: EchoReducer {
    private let canceller = EchoCanceller()
    private let gate = EchoGate()
    private var microphone: [Float] = [], system: [Float] = []
    private var received = 0, returned = 0
    /// gate の結果の先頭にある、余分な 1 ブロック
    private var skipped = EchoCanceller.block
    /// 次に調べる位置
    private var position = 0
    var onJudge: ((EchoPresence.Judgement) -> Void)?

    func process(microphone: [Float], system: [Float]) -> [Float] {
        received += microphone.count
        self.microphone += microphone.map { $0.isFinite ? $0 : 0 }
        // Mac の音のほうが短ければ、足りない分は鳴っていなかったとみなす
        self.system += system.prefix(microphone.count).map { $0.isFinite ? $0 : 0 }
        self.system += [Float](repeating: 0, count: max(0, microphone.count - system.count))
        var output: [Float] = []
        while self.microphone.count >= EchoCanceller.needed { output += step() }
        returned += output.count
        return output
    }

    func finish() -> [Float] {
        var output: [Float] = []
        while returned + output.count < received {
            let missing = max(0, EchoCanceller.needed - microphone.count)
            microphone += [Float](repeating: 0, count: missing)
            system += [Float](repeating: 0, count: missing)
            output += step()
        }
        output.removeLast(returned + output.count - received)
        returned = received
        microphone = []
        system = []
        return output
    }

    private func step() -> [Float] {
        let cancelled = canceller.process(microphone, system), output = gate.process(cancelled)
        onJudge?(.init(range: position..<position + EchoCanceller.chunk, weight: cancelled.weight, isAbsent: gate.isAbsent))
        position += EchoCanceller.chunk
        microphone.removeFirst(EchoCanceller.chunk)
        system.removeFirst(EchoCanceller.chunk)
        let skip = min(skipped, output.count)
        skipped -= skip
        return Array(output.dropFirst(skip))
    }
}

/// 長さ 512 の実数の FFT。直流と 8 kHz ちょうどの成分は使わない（0 にする）
final class EchoFFT {
    static let size = 512, bins = 256
    private let setup = vDSP_create_fftsetup(9, FFTRadix(kFFTRadix2))!
    private var re = [Float](repeating: 0, count: bins), im = [Float](repeating: 0, count: bins)

    deinit { vDSP_destroy_fftsetup(setup) }

    func forward(_ input: UnsafePointer<Float>, _ outRe: UnsafeMutablePointer<Float>, _ outIm: UnsafeMutablePointer<Float>) {
        var split = DSPSplitComplex(realp: outRe, imagp: outIm)
        input.withMemoryRebound(to: DSPComplex.self, capacity: Self.bins) { vDSP_ctoz($0, 2, &split, 1, vDSP_Length(Self.bins)) }
        vDSP_fft_zrip(setup, &split, 1, 9, FFTDirection(FFT_FORWARD))
        var half: Float = 0.5
        vDSP_vsmul(outRe, 1, &half, outRe, 1, vDSP_Length(Self.bins))
        vDSP_vsmul(outIm, 1, &half, outIm, 1, vDSP_Length(Self.bins))
        outRe[0] = 0
        outIm[0] = 0
    }

    func inverse(_ inRe: UnsafePointer<Float>, _ inIm: UnsafePointer<Float>, _ output: UnsafeMutablePointer<Float>) {
        re.withUnsafeMutableBufferPointer { r in
            im.withUnsafeMutableBufferPointer { i in
                r.baseAddress!.update(from: inRe, count: Self.bins)
                i.baseAddress!.update(from: inIm, count: Self.bins)
                r[0] = 0
                i[0] = 0
                var split = DSPSplitComplex(realp: r.baseAddress!, imagp: i.baseAddress!)
                vDSP_fft_zrip(setup, &split, 1, 9, FFTDirection(FFT_INVERSE))
                output.withMemoryRebound(to: DSPComplex.self, capacity: Self.bins) { vDSP_ztoc(&split, 1, $0, 2, vDSP_Length(Self.bins)) }
                var scale = 1 / Float(Self.size)
                vDSP_vsmul(output, 1, &scale, output, 1, vDSP_Length(Self.size))
            }
        }
    }
}

/// 回り込みを引いた結果
struct EchoCancelled {
    var microphone: [Float]
    /// 引いた残り
    var residual: [Float]
    /// 引いた音
    var echo: [Float]
    /// 引いて小さくなった量と、引いた音の量（どちらも、周波数ごとにマイクの音の大きさで割って足したもの）。
    /// 比は、引いた音がそのまま入っていれば 1、関係のない音を足しただけなら -1 に近づく
    var gained: Float, weight: Float
    /// マイクの音が録れていないところ（ぴったり 0 が続く）。residual と echo も 0
    var muted: [Bool]
}

/// Mac で鳴った音に、部屋とスピーカーの響き方を表すフィルターを掛けて、マイクに回り込んだ音を作り、引く。
/// フィルターは、音を流しながら覚える（周波数領域のカルマンフィルター。Enzner と Vary の方法）。
/// NLMS と違い、自分の声の大きさに合わせて覚える速さが変わるので、同時に話している間もフィルターが崩れにくい
final class EchoCanceller {
    static let block = 256
    /// まとめて処理する長さ（約 3 秒）
    static let blocks = 188, chunk = blocks * block
    /// 2 つの音の位置は最大 40 ミリ秒ずれるので、マイクのほうが 64 ミリ秒早くても引ける
    private static let advance = 1024
    /// 1 回の処理に要る長さ。次の chunk まで聞いて、響き方を覚えてから引く
    static let needed = 2 * chunk + advance
    /// フィルターの長さ（ブロックの数）。-64〜+656 ミリ秒の回り込みを引ける
    private static let partitions = 45
    private static let bins = EchoFFT.bins
    /// 1 ブロックごとに、時間の長さを直すフィルターの数（全部を毎回直すと、FFT が 7 倍になる）
    private static let trimmed = 6
    /// 響き方が 1 ブロックごとにどれだけ変わるとみなすか。1 に近いほど、よく引けるが、変わったときに遅れる。
    /// 0.9999 は変わらない部屋で 3 dB よく引けたが、時計のずれ（50 ppm）で 5 dB 悪かった
    private static let stay: Float = 0.9995
    /// フィルターの始めの迷い。大きいと、-30 dB の小さい回り込みを覚えるのに 20 秒以上かかった
    private static let startingDoubt: Float = 0.0005
    /// フィルターが 0 のまま動かなくなるのを防ぐ
    private static let leastChange: Float = 1e-4

    private let fft = EchoFFT()
    private var filterRe = [Float](repeating: 0, count: partitions * bins), filterIm = [Float](repeating: 0, count: partitions * bins)
    /// フィルターの係数ごとの迷い（分散）
    private var doubt = [Float](repeating: startingDoubt, count: partitions * bins)
    private var pastRe = [Float](repeating: 0, count: partitions * bins), pastIm = [Float](repeating: 0, count: partitions * bins)
    private var tail = [Float](repeating: 0, count: block)
    private var turn = 0
    /// これまでに聞いた回り込みの量
    private var heard: Float = 0
    /// マイクの 0 がこれだけ続いたら、録れていないとみなす（8 ミリ秒）。会議中に音声入力を使っている間と、マイクをつなぎ直している間は、0 で埋めて録音される。
    /// そのまま覚えると「回り込みがなくなった」と学び、0 の間と、終わってから 1〜10 秒、相手の声が残った
    private static let mutedRun = 128
    /// 前の chunk の終わりで、0 が続いていた長さ
    private var zeros = 0

    /// 先頭の chunk を処理する。どちらの音声にも needed 以上の長さが要る
    func process(_ microphone: [Float], _ system: [Float]) -> EchoCancelled {
        let n = Self.bins, blocks = 2 * Self.blocks, parts = Self.partitions
        // Mac の音の、ブロックごとのスペクトル。先頭に、前の chunk の分が付く
        var xRe = pastRe + [Float](repeating: 0, count: blocks * n), xIm = pastIm + [Float](repeating: 0, count: blocks * n)
        let shifted = tail + system[Self.advance..<Self.needed]
        shifted.withUnsafeBufferPointer { s in
            xRe.withUnsafeMutableBufferPointer { r in xIm.withUnsafeMutableBufferPointer { i in
                for b in 0..<blocks { fft.forward(s.baseAddress! + b * n, r.baseAddress! + (parts + b) * n, i.baseAddress! + (parts + b) * n) }
            } }
        }
        tail = Array(shifted[Self.chunk..<Self.chunk + n])
        pastRe = Array(xRe[Self.blocks * n..<(Self.blocks + parts) * n])
        pastIm = Array(xIm[Self.blocks * n..<(Self.blocks + parts) * n])
        let power = vDSP.add(multiplication: (xRe, xRe), multiplication: (xIm, xIm))

        let muted = findMuted(microphone)
        // 少しでも録れていないブロックでは、覚えない
        let deaf = (0..<blocks).map { muted[$0 * n..<($0 + 1) * n].contains(true) }

        let now = 0..<Self.blocks, ahead = Self.blocks..<blocks
        // 相手が初めて話したときは、まだ何も覚えていないので、次の chunk で先に覚える
        if heard < 1000 { _ = run(microphone, muted, deaf, xRe, xIm, power, ahead) }
        let first = run(microphone, muted, deaf, xRe, xIm, power, now)
        _ = run(microphone, muted, deaf, xRe, xIm, power, ahead)
        // 2 回目は、先のブロックまで見て、自分の声の大きさを見積もる
        var result = run(microphone, muted, deaf, xRe, xIm, power, now, voice: Self.smoothed(first.spectrum, deaf))
        let d = Array(microphone[..<Self.chunk])
        // 2 回目は同じ音で覚えた後なので、回り込みがなくても小さくなる。回り込みがあるかは、1 回目で決める
        let (gained, weight) = evidence(d, first.residual, first.echo)
        heard += weight
        Self.takeQuieter(&result, first)
        return EchoCancelled(microphone: d, residual: result.residual, echo: result.echo, gained: gained, weight: weight, muted: Array(muted[..<Self.chunk]))
    }

    private func findMuted(_ microphone: [Float]) -> [Bool] {
        var muted = [Bool](repeating: false, count: 2 * Self.chunk), run = zeros
        for i in 0...muted.count {
            if i < muted.count, microphone[i] == 0 { run += 1; continue }
            if run >= Self.mutedRun { for k in max(0, i - run)..<i { muted[k] = true } }
            run = 0
        }
        let last = microphone[..<Self.chunk].reversed().prefix { $0 == 0 }.count
        zeros = last == Self.chunk ? zeros + last : last
        return muted
    }

    private typealias Pass = (residual: [Float], echo: [Float], spectrum: [Float])

    /// 前後 2 ブロックまでの平均。録れていないブロックは数えない
    private static func smoothed(_ s: [Float], _ deaf: [Bool]) -> [Float] {
        let n = bins
        var out = [Float](repeating: 0, count: s.count)
        out.withUnsafeMutableBufferPointer { o in s.withUnsafeBufferPointer { s in
            for b in 0..<blocks {
                let near = (max(0, b - 2)...min(blocks - 1, b + 2)).filter { !deaf[$0] }
                guard !near.isEmpty else { continue }
                var scale = 1 / Float(near.count)
                for k in near { vDSP_vsma(s.baseAddress! + k * n, 1, &scale, o.baseAddress! + b * n, 1, o.baseAddress! + b * n, 1, vDSP_Length(n)) }
            }
        } }
        return out
    }

    /// 途中で響き方が変わると、1 回目のほうがよく引けているところがある。残りがはっきり小さければ、そちらを使う
    private static func takeQuieter(_ a: inout Pass, _ b: Pass) {
        let n = block
        func energy(_ x: [Float]) -> [Float] {
            let e = (0..<blocks).map { vDSP.sumOfSquares(x[$0 * n..<($0 + 1) * n]) }
            return e.indices.map { e[max(0, $0 - 3)...min(blocks - 1, $0 + 3)].reduce(0, +) }
        }
        let ea = energy(a.residual), eb = energy(b.residual)
        var last: Float = eb[0] < ea[0] * 0.8 ? 1 : 0
        for k in 0..<blocks {
            let want: Float = eb[k] < ea[k] * 0.8 ? 1 : 0
            if last == 0, want == 0 { continue }
            for i in 0..<n {
                let w = last + (want - last) * Float(i + 1) / Float(n), j = k * n + i
                a.residual[j] += (b.residual[j] - a.residual[j]) * w
                a.echo[j] += (b.echo[j] - a.echo[j]) * w
            }
            last = want
        }
    }

    /// 引いて小さくなった量と、引いた音の量（190 Hz〜6.2 kHz）
    private func evidence(_ microphone: [Float], _ residual: [Float], _ echo: [Float]) -> (gained: Float, weight: Float) {
        var re = [Float](repeating: 0, count: Self.bins), im = re
        func power(_ x: [Float], _ at: Int) -> [Float] {
            x.withUnsafeBufferPointer { fft.forward($0.baseAddress! + at, &re, &im) }
            return vDSP.add(multiplication: (re, re), multiplication: (im, im))
        }
        var gained: Float = 0, weight: Float = 0
        for b in 0..<Self.blocks - 1 {
            let d = power(microphone, b * Self.block)[6..<200], e = power(residual, b * Self.block)[6..<200], y = power(echo, b * Self.block)[6..<200]
            let whole = vDSP.add(1e-6, vDSP.add(d, e))
            gained += vDSP.sum(vDSP.divide(vDSP.subtract(d, e), whole))
            weight += vDSP.sum(vDSP.divide(y, whole))
        }
        return (gained, weight)
    }

    /// range のブロックを、覚えながら引く。muted のところは引かず、deaf のブロックでは覚えない。voice は、引いた残り（自分の声と雑音）の大きさの見積もり。なければ、流しながら見積もる
    private func run(_ microphone: [Float], _ muted: [Bool], _ deaf: [Bool], _ xRe: [Float], _ xIm: [Float], _ power: [Float], _ range: Range<Int>,
                     voice: [Float]? = nil) -> Pass {
        let n = Self.bins, len = vDSP_Length(n), blocks = range.count, parts = Self.partitions
        var residual = [Float](repeating: 0, count: blocks * n), echo = residual, spectrum = residual
        let zero = [Float](repeating: 0, count: n)
        var yRe = zero, yIm = zero, eRe = zero, eIm = zero, gain = zero, level = zero, tRe = zero, tIm = zero
        var time = [Float](repeating: 0, count: 2 * n)
        var keep = Self.stay * Self.stay, change = 1 - keep, least = change * Self.leastChange, minusHalf: Float = -0.5, one: Float = 1
        filterRe.withUnsafeMutableBufferPointer { wr in filterIm.withUnsafeMutableBufferPointer { wi in doubt.withUnsafeMutableBufferPointer { doubt in
        xRe.withUnsafeBufferPointer { xr in xIm.withUnsafeBufferPointer { xi in power.withUnsafeBufferPointer { xp in
        yRe.withUnsafeMutableBufferPointer { yr in yIm.withUnsafeMutableBufferPointer { yi in
        tRe.withUnsafeMutableBufferPointer { tr in tIm.withUnsafeMutableBufferPointer { ti in
            var y = DSPSplitComplex(realp: yr.baseAddress!, imagp: yi.baseAddress!), t = DSPSplitComplex(realp: tr.baseAddress!, imagp: ti.baseAddress!)
            func x(_ at: Int) -> DSPSplitComplex { DSPSplitComplex(realp: .init(mutating: xr.baseAddress! + at), imagp: .init(mutating: xi.baseAddress! + at)) }
            func w(_ at: Int) -> DSPSplitComplex { DSPSplitComplex(realp: wr.baseAddress! + at, imagp: wi.baseAddress! + at) }
            for b in 0..<blocks {
                vDSP_vclr(y.realp, 1, len)
                vDSP_vclr(y.imagp, 1, len)
                vDSP.clear(&gain)
                for p in 0..<parts {
                    let at = (parts + range.lowerBound + b - p) * n
                    var x = x(at), w = w(p * n)
                    vDSP_zvma(&x, 1, &w, 1, &y, 1, &y, 1, len)
                    vDSP_vma(doubt.baseAddress! + p * n, 1, xp.baseAddress! + at, 1, gain, 1, &gain, 1, len)
                }
                fft.inverse(y.realp, y.imagp, &time)
                for i in 0..<n {
                    let at = (range.lowerBound + b) * n + i, y = muted[at] ? 0 : time[n + i], e = microphone[at] - y
                    echo[b * n + i] = y
                    residual[b * n + i] = e
                    time[i] = 0
                    time[n + i] = e
                }
                if deaf[range.lowerBound + b] { continue }
                fft.forward(time, &eRe, &eIm)
                for i in 0..<n {
                    let s = eRe[i] * eRe[i] + eIm[i] * eIm[i]
                    spectrum[b * n + i] = s
                    level[i] = voice.map { $0[b * n + i] } ?? (level[i] == 0 ? s : 0.8 * level[i] + 0.2 * s)
                    gain[i] = 1 / (gain[i] + 2 * max(level[i], s * 0.3) + 1e-6)
                    eRe[i] *= gain[i]
                    eIm[i] *= gain[i]
                }
                for p in 0..<parts {
                    let at = (parts + range.lowerBound + b - p) * n, u = doubt.baseAddress! + p * n
                    var x = x(at), w = w(p * n)
                    vDSP_vmul(u, 1, eRe, 1, t.realp, 1, len)
                    vDSP_vmul(u, 1, eIm, 1, t.imagp, 1, len)
                    vDSP_zvcma(&x, 1, &t, 1, &w, 1, &w, 1, len)
                    // 覚えた分だけ迷いを減らし、響き方が変わる分を足す
                    vDSP_vmul(u, 1, gain, 1, t.realp, 1, len)
                    vDSP_vmul(t.realp, 1, xp.baseAddress! + at, 1, t.realp, 1, len)
                    vDSP_vsmsa(t.realp, 1, &minusHalf, &one, t.realp, 1, len)
                    vDSP_vmul(u, 1, t.realp, 1, u, 1, len)
                    vDSP_zvmags(&w, 1, t.imagp, 1, len)
                    vDSP_vsmsa(t.imagp, 1, &change, &least, t.imagp, 1, len)
                    vDSP_vsma(u, 1, &keep, t.imagp, 1, u, 1, len)
                }
                // フィルターの各ブロックを、1 ブロック分の長さに収める
                for _ in 0..<Self.trimmed {
                    turn = (turn + 1) % parts
                    let w = w(turn * n)
                    fft.inverse(w.realp, w.imagp, &time)
                    time.withUnsafeMutableBufferPointer { vDSP_vclr($0.baseAddress! + n, 1, len) }
                    fft.forward(time, w.realp, w.imagp)
                }
            }
        } } } } } } } } } }
        return (residual, echo, spectrum)
    }
}

/// 引いた残りのうち、自分が話しているところだけを残し、ほかは雑音に置き換える
final class EchoGate {
    private static let block = EchoCanceller.block, bins = EchoFFT.bins
    /// 1 枠は 32 ミリ秒の音で、16 ミリ秒ごとに並ぶ。決めるときに先を見る枠の数と、雑音の大きさを見積もるために覚えておく枠の数
    private static let lookahead = 156, history = 500
    /// 決めるときに、前後の枠も調べる数
    private static let context = 80
    /// 帯域の境（31.25 Hz の何番目か）。自分の声を見分けるのには、190 Hz〜6.9 kHz（voiceBands）を使う
    private static let edges = [1, 3, 6, 7, 9, 10, 12, 15, 18, 21, 25, 30, 36, 44, 53, 63, 76, 91, 109, 131, 157, 188, 220, 256]
    private static let bands = edges.count - 1, voiceBands = 2..<bands - 1
    /// 静かなほうから 1 割に当たる大きさを、雑音の平均に直す倍率。帯域に入る周波数が少ないほど、ばらつきが大きい
    private static let noiseScale: [Float] = (0..<bands).map {
        let k = 9 * Float(edges[$0 + 1] - edges[$0])
        return 1 / pow(1 - 1 / k - 1.2816 / k.squareRoot(), 3)
    }
    /// これより大きければ、回り込みがあるとみなす（EchoCancelled の gained / weight）。
    /// 回り込みがない録音では、録音の始めを除いて 0.07 以下。回り込みがあれば、-30 dB でも 0.15 以上になる
    private static let presence: Float = 0.12
    /// 引き残しの大きさは、引いた音に対する比で見積もる（帯域ごと、回り込みの音で約 30 秒分の分布）。
    /// 自分の声が重なったところは比が大きくなるので、小さいほうから 4 割の値を使い、分布の広がり（1 割の値との差）だけ余裕を足す。
    /// 広がりを足さないと、時計のずれでよく引けないときに、引き残しを自分の声と取り違えた
    private static let ratioShare: Float = 0.4, spreadShare: Float = 0.1
    /// 比は、1 割の値からこれだけ大きいところまでにする（dB）。同時に話した時間が長いと、4 割の値にも自分の声が入り、
    /// 相手より 2〜6 dB 小さい自分の声が、引き残しとして消えた（384 発言のうち 80）。6 なら 0、8 なら 2、10 なら 5 発言。
    /// 小さくするほど、時計がずれるときに相手の声が残る（しきい値を決める録音で 35 文字が、8 なら 76、6 なら 135 文字）
    private static let mostSpread: Float = 6
    /// 比の下限（dB）。-10 では、よく引けていても、相手より 6 dB 小さい自分の声が届かなかった
    private static let leastRatio: Float = -30
    /// 前 8 秒と先 2.5 秒の枠のうち、録れていない枠がこれより多く、しかも途切れ途切れなら、置き換えない。
    /// 雑音除去が、自分の話している間だけ音を通すと、比も雑音も、自分の声の入った枠だけで見積もることになる（384 発言のうち 93 が消えた）。
    /// 0 が 1 回だけ（会議中の音声入力など）なら、その前の見積もりが使えるので、いつもどおり置き換える
    private static let mostMuted: Float = 0.25
    /// 録音の始めから 0 が続くと、前の見積もりがない。録れている枠がこの数（8 秒）になるまでは、1 回だけの 0 でも置き換えない
    private static let enoughHeard = 500
    /// 上の 10.5 秒だけでは、5 秒話して 15 秒黙る、8 秒話して 2 秒黙るなどの並びを見落とし、発言が最大 8 秒続けて消えた（1152 発言のうち 138 で 1 秒以上）。
    /// 比を覚えている長さに近い 60 秒前まで見て、録れていない枠が 1 割を超えるかも調べる
    private static let remembered = 3750, mostMutedLately: Float = 0.1
    /// その 60 秒に、これだけ（10 秒）途切れずに録れたところがあれば、置き換える。相手だけの音も入っていて、見積もりを使えることが多い。
    /// この条件がないと、会議中に音声入力を使った後の漏れが、平均 0.3 秒から 2.9 秒に延びた（あれば 0.5 秒）
    private static let steady = 625
    /// ただし、10 秒より長い発言が続いただけのこともある。60 秒以内に 0 があれば、比をこの値までにする（dB）。
    /// 12〜30 秒の発言 576 のうち、1 秒以上消えたのは 65 から 20 に減った。-24 なら 11 まで減るが、音声入力の後の漏れが書き起こしに出た（2 文字）。
    /// 残りの 11 は同じ 2 人の声の組で、0 がなくても消える。相手だけの音から覚えた比は平均 -27〜-17 dB なので、漏れは少ししか増えない
    private static let mostRatioAfterGap: Float = -22
    /// 引き残しの見積もりと雑音より、これだけ大きい分を数える（dB）
    private static let margin: Float = 3
    /// 帯域で平均した、はみ出しの大きさ（dB）。自分の声とみなすのは voice を超えたところで、始まりと終わりは edge まで広げる
    private static let voice: Float = 3, edge: Float = 1.5
    /// 自分の声とみなす長さの下限、前後に足す長さ、これより短ければつなぐ間（枠の数）
    private static let shortest = 8, before = 16, after = 20, gap = 40

    private struct Frame {
        /// 引いた残りと、引いた音の、帯域ごとの大きさ
        var residual: [Float], echo: [Float]
        var noise = [Float](repeating: 0, count: bands)
        var present: Bool
        /// マイクの音が録れていないところを含む。雑音と引き残しの見積もりに使わない
        var muted: Bool
    }

    /// 録れていたかどうかの累計。枠より長くさかのぼるので、分けて持つ
    private struct Record {
        /// 録音の始めからこの枠までに、録れていた枠の数と、録れていないところが始まった回数
        var heard = 0, gaps = 0
        /// この枠まで続けて録れている枠の数と、それが steady に届いていた最後の枠
        var run = 0, steadyAt = -1
    }

    private let fft = EchoFFT()
    private let window: [Float] = (0..<EchoFFT.size).map { sin(Float.pi * (Float($0) + 0.5) / Float(EchoFFT.size)) }
    /// 覚えている枠と、その先頭の番号
    private var frames: [Frame] = []
    private var first = 0
    /// 約 60 秒分の累計と、その先頭の番号
    private var records: [Record] = []
    private var firstRecord = 0
    /// 次に決める枠
    private var next = 0
    /// まだ決めていない音声。next の枠の始まりから。いちばん始めの枠の前半は、録音の始まる前なので無音にする
    private var microphone = [Float](repeating: 0, count: block), residual = [Float](repeating: 0, count: block), echo = [Float](repeating: 0, count: block)
    private var muted = [Bool](repeating: true, count: block)
    /// 前の枠の後半
    private var overlap = [Float](repeating: 0, count: block)
    /// 引き残しと引いた音の比（-40〜20 dB、1 dB ごと）の分布
    private static let ratioCount = 61, lowestRatio: Float = -40
    private var ratios = [Float](repeating: 0, count: bands * ratioCount)
    private var gained: Float = 0, weight: Float = 0, present = false
    /// いちばん新しい区切りだけの gained / weight
    private var latest: Float = 0
    /// 回り込みがないと、はっきり言えるか。引いても小さくならず、かえって大きくなっている。
    /// presence の線だけでは足りない。相手の側に雑音が続く小さい声では、回り込みがあっても 0.03〜0.12 になる。
    /// 1 区切りでも線を超えたら取り消す。これまでの値だけで決めると、ヘッドホンを外してから気づくまでに最大 42 秒かかった（こうすれば 24 秒）
    var isAbsent: Bool { gained < 0 && latest < Self.presence }
    private var random: UInt32 = 1

    /// 決まった分を返す。1 ブロック遅れて始まる
    func process(_ c: EchoCancelled) -> [Float] {
        microphone += c.microphone
        residual += c.residual
        echo += c.echo
        muted += c.muted
        // 相手がほとんど話していないところでは、前の判断を続ける
        if c.weight > 300 {
            gained = gained * 0.7 + c.gained
            weight = weight * 0.7 + c.weight
            present = gained > weight * Self.presence
            latest = c.gained / c.weight
            // まだ返していないところも、回り込みに気づいたら除く
            if present { for i in next - first..<frames.count { frames[i].present = true } }
        }
        let start = frames.count
        for t in first + start..<first + start + c.microphone.count / Self.block { measure(t) }
        estimateNoise(from: start)
        learnRatios(from: start)

        let until = first + frames.count - Self.lookahead
        guard until > next else { return [] }
        let kept = decide(next..<until)
        var output: [Float] = []
        for t in next..<until { output += render(t, keep: kept[t - next]) }
        // 録れていないところは、雑音も足さずに 0 のまま返す
        for i in output.indices where muted[i] { output[i] = 0 }
        let done = (until - next) * Self.block
        next = until
        microphone.removeFirst(done)
        residual.removeFirst(done)
        echo.removeFirst(done)
        muted.removeFirst(done)
        let old = next - Self.history - first
        if old > 0 {
            frames.removeFirst(old)
            first += old
        }
        let forgotten = next - Self.remembered - Self.context - firstRecord
        if forgotten > 0 {
            records.removeFirst(forgotten)
            firstRecord += forgotten
        }
        return output
    }

    private func spectrum(_ x: [Float], _ t: Int) -> (re: [Float], im: [Float]) {
        let at = (t - next) * Self.block
        var re = [Float](repeating: 0, count: Self.bins), im = re
        fft.forward(vDSP.multiply(x[at..<at + EchoFFT.size], window), &re, &im)
        return (re, im)
    }

    private func measure(_ t: Int) {
        func banded(_ x: [Float]) -> [Float] {
            let s = spectrum(x, t), power = vDSP.add(multiplication: (s.re, s.re), multiplication: (s.im, s.im))
            return (0..<Self.bands).map { vDSP.mean(power[Self.edges[$0]..<Self.edges[$0 + 1]]) }
        }
        // 残響は、フィルターの長さを超えても少し続く
        let echo = banded(echo), tail = frames.last?.echo ?? echo
        let muted = muted[(t - next) * Self.block..<(t - next) * Self.block + EchoFFT.size].contains(true)
        var record = records.last ?? Record()
        if muted, frames.last?.muted != true { record.gaps += 1 }
        if !muted { record.heard += 1 }
        record.run = muted ? 0 : record.run + 1
        if record.run >= Self.steady { record.steadyAt = t }
        records.append(record)
        frames.append(Frame(residual: banded(residual), echo: zip(echo, tail).map { max($0, $1 * 0.7) }, present: present, muted: muted))
    }

    /// その場の雑音の大きさ。前 8 秒と先 2.5 秒のうち、静かなほうから 1 割の値を使う。
    /// 自動音量調整で雑音が急に大きくなったときのために、前後 0.6 秒の静かなところも見る。これがないと、大きくなった雑音を自分の声と取り違えた
    private func estimateNoise(from start: Int) {
        let step = 25
        func quiet(_ range: Range<Int>, every: Int, _ b: Int) -> Float {
            var sorted = stride(from: range.lowerBound, to: range.upperBound, by: every).filter { !frames[$0].muted }.map { frames[$0].residual[b] }
            guard !sorted.isEmpty else { return 0 }
            vDSP.sort(&sorted, sortOrder: .ascending)
            return sorted[sorted.count / 10]
        }
        for t in stride(from: start, to: frames.count, by: step) {
            let long = max(0, t - Self.history)..<min(frames.count, t + Self.lookahead), short = max(0, t + step / 2 - 40)..<min(frames.count, t + step / 2 + 40)
            let level = (0..<Self.bands).map { max(quiet(long, every: 3, $0) * Self.noiseScale[$0] + 1e-7, quiet(short, every: 1, $0) * 1.5) }
            for i in t..<min(t + step, frames.count) { frames[i].noise = level }
        }
    }

    private func learnRatios(from start: Int) {
        for f in frames[start...] {
            for b in 0..<Self.bands where !f.muted && f.echo[b] > 4 * f.noise[b] {
                let at = b * Self.ratioCount
                vDSP.multiply(1 - 1 / 2000, ratios[at..<at + Self.ratioCount], result: &ratios[at..<at + Self.ratioCount])
                let ratio = 10 * log10((f.residual[b] + 1e-9) / f.echo[b]) - Self.lowestRatio
                ratios[at + Int(min(max(ratio, 0), Float(Self.ratioCount - 1)))] += 1
            }
        }
    }

    /// 引いた音に対する、引き残しの大きさの見積もり（帯域ごと）
    private func leftover() -> [Float] {
        (0..<Self.bands).map { b in
            let counts = ratios[b * Self.ratioCount..<(b + 1) * Self.ratioCount], total = vDSP.sum(counts)
            guard total > 40 else { return 0.1 }
            func level(_ share: Float) -> Float {
                var sum: Float = 0, i: Float = 0
                for c in counts {
                    sum += c
                    if sum >= total * share { break }
                    i += 1
                }
                return i + 0.5 + Self.lowestRatio
            }
            let middle = level(Self.ratioShare)
            let low = level(Self.spreadShare)
            return pow(10, min(max(min(2 * middle - low, low + Self.mostSpread), Self.leastRatio), 0) / 10)
        }
    }

    /// 前の back 枠と先 2.5 秒のうち、録れていない枠の割合と、録れていないところの数
    private func missing(_ t: Int, back: Int) -> (share: Float, gaps: Int) {
        // いちばん始めの枠は、録音の始まる前を含むので数えない
        let from = max(firstRecord, t - back, 1), to = min(first + frames.count, t + Self.lookahead)
        let start = records[from - firstRecord], end = records[to - 1 - firstRecord], recorded = start.run > 0
        return (1 - Float(end.heard - start.heard + (recorded ? 1 : 0)) / Float(to - from), end.gaps - start.gaps + (recorded ? 0 : 1))
    }

    /// 前 60 秒と先 2.5 秒に、長く途切れずに録れたところがある
    private func hasSteadyPart(_ t: Int) -> Bool {
        records[min(first + frames.count, t + Self.lookahead) - 1 - firstRecord].steadyAt >= max(0, t - Self.remembered)
    }

    /// それぞれの枠を残すか（true）、雑音に置き換えるか（false）
    private func decide(_ range: Range<Int>) -> [Bool] {
        let low = max(first, range.lowerBound - Self.context), high = min(first + frames.count, range.upperBound + Self.context), n = high - low
        let usual = leftover(), capped = usual.map { min($0, pow(10, Self.mostRatioAfterGap / 10)) }, margin = pow(10, Self.margin / 10)
        let lately = (low..<high).map { missing($0, back: Self.remembered) }
        var score: [Float] = [], echoed: [Bool] = []
        for t in low..<high {
            let f = frames[t - first], leftover = lately[t - low].gaps > 0 ? capped : usual
            var sum: Float = 0, loud = 0
            for b in Self.voiceBands {
                let expected = f.echo[b] * leftover[b]
                sum += min(max(10 * log10((f.residual[b] + 1e-9) / (expected * margin + f.noise[b])), -3), 15)
                if expected > 0.5 * f.noise[b] { loud += 1 }
            }
            score.append(sum / Float(Self.voiceBands.count))
            echoed.append(loud >= 2)
        }
        let smooth = (0..<n).map { vDSP.mean(score[max(0, $0 - 4)...min(n - 1, $0 + 4)]) }
        var mine: [ClosedRange<Int>] = [], i = 0
        while i < n {
            guard smooth[i] > Self.edge else { i += 1; continue }
            var end = i
            while end + 1 < n, smooth[end + 1] > Self.edge { end += 1 }
            if smooth[i...end].max()! > Self.voice, end - i + 1 >= Self.shortest {
                let span = max(0, i - Self.before)...min(n - 1, end + Self.after)
                // 話している途中の小さい声を消さないように、短い間はつなぐ
                if let last = mine.last, span.lowerBound - last.upperBound < Self.gap {
                    mine[mine.count - 1] = last.lowerBound...span.upperBound
                } else {
                    mine.append(span)
                }
            }
            i = end + 1
        }
        // 引き残しが雑音に埋もれているところは、置き換えなくてよい。小さい声や物音を残す
        var kept = (0..<n).map { !echoed[max(0, $0 - 6)...min(n - 1, $0 + 6)].contains(true) }
        for span in mine { for i in span { kept[i] = true } }
        // 見積もりに使える枠が足りないところは、自分の声を消すより、相手の声が漏れるほうを選ぶ
        for i in 0..<n {
            let t = low + i, near = missing(t, back: Self.history), few = records[t - firstRecord].heard < Self.enoughHeard
            if near.share > Self.mostMuted, near.gaps > 1 || few { kept[i] = true }
            if lately[i].share > Self.mostMutedLately, lately[i].gaps > 1 || few, !hasSteadyPart(t) { kept[i] = true }
        }
        return Array(kept[range.lowerBound - low..<range.upperBound - low])
    }

    /// 枠の前半の音を決める。後半は、次の枠と重ねる
    private func render(_ t: Int, keep: Bool) -> [Float] {
        let n = Self.block, at = (t - next) * n, f = frames[t - first], before = t > first ? frames[t - first - 1].present : f.present
        // 回り込みがなければ、マイクの音をそのまま返す。次の枠から除き始めるときは、重ねる後半が要る
        if !f.present, !before, !frames[t - first + 1].present {
            overlap = [Float](repeating: 0, count: n)
            return Array(microphone[at..<at + n])
        }
        var s = spectrum(residual, t)
        if !keep {
            for b in 0..<Self.bands {
                let size = f.noise[b].squareRoot()
                for i in Self.edges[b]..<Self.edges[b + 1] {
                    random = random &* 1664525 &+ 1013904223
                    let angle = Float(random >> 8) / Float(1 << 24) * 2 * .pi
                    s.re[i] = size * cos(angle)
                    s.im[i] = size * sin(angle)
                }
            }
        }
        var time = [Float](repeating: 0, count: EchoFFT.size)
        fft.inverse(s.re, s.im, &time)
        vDSP.multiply(time, window, result: &time)
        var output = vDSP.add(overlap, time[..<n])
        overlap = Array(time[n...])
        if !f.present, !before { return Array(microphone[at..<at + n]) }
        guard f.present != before else { return output }
        for i in 0..<n {
            let w = Float(i) / Float(n), m = microphone[at + i]
            output[i] = f.present ? m + (output[i] - m) * w : output[i] + (m - output[i]) * w
        }
        return output
    }
}
