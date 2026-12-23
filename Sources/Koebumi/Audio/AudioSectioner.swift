import Foundation

/// 認識に渡す 1 区間
struct AudioSection: Equatable {
    /// 認識に渡す音声。声の前後の無音は、少しだけ残して除いてある
    var samples: [Float]
    /// samples の始まりの、ファイルの先頭からの位置（サンプル数）
    var offset: Int
    /// 声が出ている範囲（ファイルの先頭からの位置）
    var voice: Range<Int>
    /// voice の中で、声が続いているところ。文字の時刻を、文の間の無音に置かないために使う
    var speech: [Range<Int>] = []
    /// この区間まで済んだら、次はここから読めばよい
    var resume: Int
}

/// 届いた音声を、話の切れ目で区切っていく。持っておくのは、まだ区切っていない 1 区間分だけ。
/// - 長い間（longPause）があれば、そこで区切る。間は認識に渡さないので、無音に作り話の文が付かず、字幕も間の上に出ない
/// - 間がないまま maxDuration を超えたら、RecordedAudio.split と同じ位置（後半で声が最も小さいところ）で区切る
struct AudioSectioner {
    /// 区間の長さの上限（秒）。
    /// JSUT の文をつないだ 18 分と 7.5 分の音声を読みに直して比べると、誤りはどの長さでもほぼ同じだった。
    ///   Haas v1.5: 10 秒 0.70%・0.81%、20 秒 0.72%・0.90%、30 秒 0.87%・0.93%
    ///   Kanaria:   10 秒 0.70%・0.95%、20 秒 0.69%・0.70%、30 秒 0.66%・0.76%
    ///   Apple:     10 秒 0.97%、20 秒 1.51%、30 秒 1.25%（7.5 分だけ）
    /// 短いほど、時刻を返さないエンジンの字幕がずれず、音声入力を待たせる時間も短い。10 秒にすると Haas と Kanaria の所要時間が 20 秒の約 2 倍になるので、20 秒にした
    static let defaultMaxDuration: TimeInterval = 20
    static let longPause: TimeInterval = 1.5
    /// 声の前後に残す無音（秒）。語の頭と終わりの小さな音を落とさない
    static let padding: TimeInterval = 0.2
    /// 声とみなす音の長さの合計の下限（10 ミリ秒の枠の数）。マイクに触れた音のような、一瞬の音だけの区間は認識しない
    static let minVoicedFrames = 5
    /// これより短い無音は、話の途中とみなす（秒）
    static let shortPause: TimeInterval = 0.2
    private static let frame = 160

    let maxDuration: TimeInterval
    /// まだ区切っていない音声と、その先頭の位置
    private var buffer: [Float] = []
    private(set) var position: Int
    /// 10 ミリ秒ごとの、声があるか（調べ終えた分）
    private var voiced: [Bool] = []
    private var firstVoiced: Int?
    private var lastVoiced = 0

    init(from position: Int = 0, maxDuration: TimeInterval = AudioSectioner.defaultMaxDuration) {
        self.position = position
        self.maxDuration = maxDuration
    }

    private static func frames(_ seconds: TimeInterval) -> Int { Int((seconds * Double(AudioFileReader.sampleRate) / Double(frame)).rounded()) }

    /// 音声を足して、区切れた区間を返す
    mutating func append(_ samples: [Float]) -> [AudioSection] {
        buffer += samples
        var sections: [AudioSection] = []
        while (voiced.count + 1) * Self.frame <= buffer.count {
            let i = voiced.count
            let isVoiced = buffer[i * Self.frame..<(i + 1) * Self.frame].contains { abs($0) >= RecordedAudio.silentPeak }
            voiced.append(isVoiced)
            if isVoiced {
                if firstVoiced == nil { firstVoiced = i }
                lastVoiced = i
            }
            if let firstVoiced {
                if i - lastVoiced >= Self.frames(Self.longPause) {
                    // 次の声の前に付ける無音だけ残す
                    if let section = cut(at: i + 1 - Self.frames(Self.padding)) { sections.append(section) }
                } else if i + 1 - max(0, firstVoiced - Self.frames(Self.padding)) > Self.frames(maxDuration) {
                    let from = max(0, firstVoiced - Self.frames(Self.padding)) * Self.frame
                    let head = RecordedAudio(samples: Array(buffer[from..<voiced.count * Self.frame])).split(maxDuration: maxDuration)[0]
                    if let section = cut(at: (from + head.samples.count) / Self.frame) { sections.append(section) }
                }
            } else if voiced.count > Self.frames(1) {
                drop(voiced.count - Self.frames(Self.padding))
            }
        }
        return sections
    }

    /// 音声の終わり。残りを最後の区間にする
    mutating func finish() -> AudioSection? {
        if buffer.count > voiced.count * Self.frame {
            // 10 ミリ秒に満たない残りも調べる
            let rest = buffer[(voiced.count * Self.frame)...].contains { abs($0) >= RecordedAudio.silentPeak }
            if rest {
                if firstVoiced == nil { firstVoiced = voiced.count }
                lastVoiced = voiced.count
            }
            voiced.append(rest)
        }
        return cut(at: voiced.count)
    }

    /// 先頭から end 枠までを 1 区間にして、残りを次の区間の始まりにする。声がなければ nil
    private mutating func cut(at end: Int) -> AudioSection? {
        let start = position
        let heard = voiced[..<min(end, voiced.count)]
        var section: AudioSection?
        if let first = heard.firstIndex(of: true), let last = heard.lastIndex(of: true), heard.count(where: { $0 }) >= Self.minVoicedFrames {
            let from = max(0, first - Self.frames(Self.padding)) * Self.frame
            let to = min(min(end, last + 1 + Self.frames(Self.padding)) * Self.frame, buffer.count)
            section = AudioSection(samples: Array(buffer[from..<to]), offset: start + from,
                                   voice: start + first * Self.frame..<start + min((last + 1) * Self.frame, buffer.count),
                                   speech: Self.speech(heard).map { start + $0.lowerBound * Self.frame..<start + min($0.upperBound * Self.frame, buffer.count) },
                                   resume: 0)
        }
        drop(end)
        section?.resume = position
        return section
    }

    /// 声が続いているところ（枠の番号）
    private static func speech(_ voiced: ArraySlice<Bool>) -> [Range<Int>] {
        var spans: [Range<Int>] = []
        for i in voiced.indices where voiced[i] {
            if let last = spans.last, i - last.upperBound < frames(shortPause) {
                spans[spans.count - 1] = last.lowerBound..<i + 1
            } else {
                spans.append(i..<i + 1)
            }
        }
        return spans
    }

    private mutating func drop(_ frames: Int) {
        let count = min(frames * Self.frame, buffer.count)
        buffer.removeFirst(count)
        position += count
        voiced.removeFirst(min(frames, voiced.count))
        firstVoiced = voiced.firstIndex(of: true)
        lastVoiced = voiced.lastIndex(of: true) ?? 0
    }
}
