import Accelerate
import Foundation

/// 仮の文のために、届いたところまでの声を見分ける。確定の側の VoiceDetector は 3 秒先まで聞いてから決めるので、仮の文には使えない。
/// 間違えても、確定の文が届けば消える
struct LiveVoice {
    /// 1 枠のサンプル数（10 ミリ秒）
    static let frame = 160
    /// 近くの静かなところより、これだけ大きければ声とみなす（dB）
    private static let margin: Float = 8
    /// 雑音の見積もりの上限と、声とみなす大きさの下限（dBFS）。話し続けている間に、声を雑音と取り違えない
    private static let loudestNoise: Float = -46, quietestVoice: Float = -56
    /// 雑音の見積もりに使う枠の数（20 秒）と、見積もり直す間隔
    private static let history = 2000, interval = 25
    /// 静かなほうからこの割合にある枠を、雑音とみなす。0.1（10 秒）では、大きい声が続いた後の小さい声の半分を落とした
    private static let quietest = 0.03
    /// 続く 8 枠のうち 5 枠が大きければ声。キーを打つ音のような一瞬の音は数えない
    private static let run = 8, enough = 5

    private var rest: [Float] = []
    private var levels: [Float] = []
    private var untilEstimate = 0
    private var threshold: Float = -45
    private var recent: [Bool] = []

    /// 足した音声のうち、声のある枠の始まり（rest を含む、これまでに渡したサンプルの先頭からの位置）を返す
    private(set) var position = 0

    static func level(_ samples: ArraySlice<Float>) -> Float {
        // 会議の間ずっと、2 人分を 10 ミリ秒ごとに計算する
        10 * log10(max(samples.isEmpty ? 0 : vDSP.meanSquare(samples), 1e-12))
    }

    init(from position: Int = 0) { self.position = position }

    mutating func append(_ samples: [Float]) -> [Int] {
        rest += samples
        var voiced: [Int] = [], i = 0
        while rest.count - i >= Self.frame {
            let level = Self.level(rest[i..<i + Self.frame])
            // 音声入力の間や、相手が話している間は 0 で埋めてある。雑音の見積もりに入れると、その後の雑音を声とみなす
            if level > -100 {
                levels.append(level)
                untilEstimate -= 1
                if untilEstimate <= 0, levels.count >= 100 { estimate() }
            }
            recent.append(level > threshold)
            if recent.count > Self.run { recent.removeFirst() }
            if recent.last == true, recent.reduce(0, { $0 + ($1 ? 1 : 0) }) >= Self.enough { voiced.append(position) }
            i += Self.frame
            position += Self.frame
        }
        rest.removeFirst(i)
        return voiced
    }

    private mutating func estimate() {
        untilEstimate = Self.interval
        if levels.count > Self.history { levels.removeFirst(levels.count - Self.history) }
        var sorted = levels
        vDSP.sort(&sorted, sortOrder: .ascending)
        let noise = sorted[Int(Double(sorted.count) * Self.quietest)]
        threshold = max(min(noise, Self.loudestNoise) + Self.margin, Self.quietestVoice)
    }
}

/// マイクに回り込んだ相手の声を、「自分」の仮の文にしないための門。この Mac の音が鳴っている間と、その前後のマイクの音を無音にする。
/// 確定の文に使う MeetingEchoReducer は 5.5〜8.5 秒遅れるので、仮の文には使えない。
/// 回り込みがないと分かるまで（EchoPresence）は、ヘッドホンで同時に話しても、自分の仮の文が出ず、確定の文で埋まる。
/// 違う話し手で出すより、出さないほうを選ぶ。
///
/// 計算で作った 13 通りの録音（各 4〜5 分）を Haas で書き起こすと、相手だけが話している区間に出る字は 3,075 字から 0 字になった。
/// 自分だけが話した発言の誤りは、回り込みのない録音とほぼ同じ。重なって話した発言は、9 割以上が出ない。
/// 相手の声を平均 -46 と -51 dBFS まで小さくした 8 通りでは、threshold だけだと 65 字、声とみなしたところでも閉じると 23 字。
/// 相手の側に -52 dBFS の雑音が続く 8 通りでは、どちらも 0 字で、自分だけの発言の誤りも変わらない
/// （代わりに、間を空けずに交互に話す録音で、相手だけの区間に 3 字出るようになった）。
/// 余韻は、0.2 秒では 0.3 秒遅れて届く回り込みが漏れ、0.6 秒ではすぐ返した返事がほとんど消えた
struct LiveEchoGate {
    /// この Mac の音がこれより大きいか、声とみなせれば、鳴っているとみなす（dBFS、10 ミリ秒ごと）。
    /// 線を下げるだけにすると、相手の側に小さな雑音が続く間、閉じたままになる
    var threshold: Float = -50
    /// この Mac の音が faint より小さいときは、キーの音や呼吸かもしれない。マイクの音が ownVoice より大きいか、
    /// 近くで鳴ったこの Mac の音より margin 以上大きい間は、自分の声とみなして開けておく（dBFS）。小さい声の人のため、線を音に合わせて下げる。
    /// ownVoice を -31 にすると、上の 23 字が 27 字に増えた。faint を -50 にすると、-54 dBFS 前後で揺れるざわめきで半分閉じる
    /// 平均 -35 dBFS の声がキーの音で閉じる割合は、margin がなければ 56%、17 で 15%、18 で 20%、20 で 35%。
    /// 相手の声が「自分」に出る字は、上の 23 字が、17 で 24 字、15 で 62 字、12 で 231 字になる
    private static let faint: Float = -47, ownVoice: Float = -30, margin: Float = 17
    /// 線は、これより下げない。この Mac が静かな間の、部屋の雑音を声とみなさない
    private static let lowestVoice: Float = -45
    /// 自分の声とみなしたところの後ろも、開けておく長さ（秒）。語の間の小さい音で閉じない
    private static let hold: TimeInterval = 0.3
    /// 鳴り始める前と、鳴り終わった後に、無音にする長さ（秒）。2 本の録音の位置は最大 40 ミリ秒ずれる
    var before: TimeInterval = 0.1
    var after: TimeInterval = 0.4

    private static let frame = LiveVoice.frame
    private var rest: [Float] = []
    /// 鳴っているとみなした範囲（会議の始まりからの位置）。quiet は、faint より小さい音
    private var loud: [Range<Int>] = [], quiet: [Range<Int>] = []
    /// 自分の声とみなした範囲
    private var own: [Range<Int>] = []
    /// この Mac の音の、最近の大きさ
    private var levels: [(position: Int, level: Float)] = []
    private var position: Int
    /// 相手の声の見分け方。相手の仮の文が出るところでは、必ず閉じる
    private var voice: LiveVoice

    init(from position: Int = 0) {
        self.position = position
        voice = LiveVoice(from: position)
    }

    private var lead: Int { Int(before * MeetingTimeline.rate) }
    private var tail: Int { Int(after * MeetingTimeline.rate) }

    mutating func hear(_ system: [Float]) {
        rest += system
        let voiced = Set(voice.append(system))
        var i = 0
        while rest.count - i >= Self.frame {
            let level = LiveVoice.level(rest[i..<i + Self.frame])
            levels.append((position, level))
            if level > Self.faint { extend(&loud, position, by: tail) } else if level > threshold || voiced.contains(position) { extend(&quiet, position, by: tail) }
            i += Self.frame
            position += Self.frame
        }
        rest.removeFirst(i)
    }

    /// position の枠を、前後に広げて足す
    private func extend(_ spans: inout [Range<Int>], _ position: Int, by tail: Int) {
        let span = max(0, position - lead)..<position + Self.frame + tail
        if let last = spans.last, last.upperBound >= span.lowerBound { spans[spans.count - 1] = last.lowerBound..<span.upperBound } else { spans.append(span) }
    }

    /// start の位置から始まるマイクの音の、鳴っている間を 0 にし、その範囲（会議の始まりからの位置）を返す
    @discardableResult
    mutating func close(_ microphone: inout [Float], at start: Int) -> IndexSet {
        let old = start - tail
        levels.removeAll { $0.position <= old }
        for i in stride(from: 0, to: microphone.count, by: Self.frame) {
            let near = old + i + 1..<start + i + lead
            let sound = levels.reduce(-.infinity) { near.contains($1.position) ? max($0, $1.level) : $0 }
            guard LiveVoice.level(microphone[i..<min(i + Self.frame, microphone.count)]) > min(Self.ownVoice, max(Self.lowestVoice, sound + Self.margin)) else { continue }
            extend(&own, start + i, by: Int(Self.hold * MeetingTimeline.rate))
        }
        let all = start..<start + microphone.count
        var muted = IndexSet()
        func each(_ spans: inout [Range<Int>], _ body: (Range<Int>) -> Void) {
            spans.removeAll { $0.upperBound <= start }
            for span in spans where span.overlaps(all) { body(span.clamped(to: all)) }
        }
        each(&quiet) { muted.insert(integersIn: $0) }
        each(&own) { muted.remove(integersIn: $0) }
        each(&loud) { muted.insert(integersIn: $0) }
        for range in muted.rangeView { for i in range { microphone[i - start] = 0 } }
        return muted
    }
}

/// 録音しているファイルを、仮の文か、質問に答える部品（CueListener）のために読み進める。確定の側の読み手（MeetingAudioSource）とは別に読み、待たせも待ちもしない。
/// ディスクが詰まっても画面を止めないように、自分のキューで読む
final class LiveAudioReader: @unchecked Sendable {
    /// 1 回に読む長さの上限（サンプル数）。遅れていたら、続けて何度も読む
    private static let chunk = 2 * AudioFileReader.sampleRate
    /// この Mac の音が、マイクよりこれだけ遅れていたら、届くのを待たずに無音とみなす（サンプル数）。
    /// 音を鳴らしているアプリがなければ、無音も届かず、ファイルは 2 秒遅れて進む。待つと、自分の仮の文がその分遅れる
    private static let patience = AudioFileReader.sampleRate / 2

    struct Chunk: Sendable {
        var microphone: [Float]
        var system: [Float]
        /// microphone のうち、回り込みを消すために無音にした範囲（会議の始まりからの位置）
        var muted: IndexSet
        /// 続きがもう書けているか
        var hasMore: Bool
    }

    private let queue = DispatchQueue(label: "Koebumi.LiveAudioReader", qos: .userInitiated)
    private let microphone: (track: MeetingTrack, file: FileHandle)
    private let system: (track: MeetingTrack, file: FileHandle)?
    private let presence: EchoPresence?
    // ここから下は queue でだけ使う
    private var gate: LiveEchoGate
    private var microphonePosition: Int, systemPosition: Int

    /// position（サンプル数）より前は読まない。presence が、回り込みがないと分かっている間は、マイクを無音にしない
    init(microphone: MeetingTrack, system: MeetingTrack?, from position: Int = 0, presence: EchoPresence? = nil, after: TimeInterval? = nil) throws {
        gate = LiveEchoGate(from: position)
        if let after { gate.after = after }
        self.presence = presence
        (microphonePosition, systemPosition) = (position, position)
        self.microphone = (microphone, try FileHandle(forReadingFrom: microphone.url))
        self.system = try system.map { ($0, try FileHandle(forReadingFrom: $0.url)) }
    }

    func read() async throws -> Chunk {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { continuation.resume(with: Result { try autoreleasepool { try self.next() } }) }
        }
    }

    private func next() throws -> Chunk {
        var heard: [Float] = [], limit = microphone.track.count, hasMore = false
        if let system {
            let count = system.track.count, end = max(systemPosition, min(count, systemPosition + Self.chunk))
            heard = try MeetingAudioSource.read(system.file, from: systemPosition, count: end - systemPosition)
            systemPosition = end
            hasMore = end < count
            gate.hear(heard)
            // 鳴り始める少し前から無音にするので、その分だけ後ろを読む。読み切っていない間は、待つ
            let known = systemPosition - Int(gate.before * MeetingTimeline.rate)
            limit = min(limit, hasMore ? known : max(known, limit - Self.patience))
        }
        let end = max(microphonePosition, min(limit, microphonePosition + Self.chunk))
        var samples = try MeetingAudioSource.read(microphone.file, from: microphonePosition, count: end - microphonePosition), muted = IndexSet()
        if system != nil {
            // 開けている間も、いつ閉じてもよいように、鳴っている範囲を追い続ける
            var closed = samples
            let range = gate.close(&closed, at: microphonePosition)
            if presence?.isAbsent(at: end) != true { (samples, muted) = (closed, range) }
        }
        microphonePosition = end
        return Chunk(microphone: samples, system: heard, muted: muted, hasMore: hasMore || end < limit)
    }
}
