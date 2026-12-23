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
    /// 短いほど、時刻を返さないエンジンの字幕がずれず、音声入力を待たせる時間も短い。10 秒にすると Haas と Kanaria の所要時間が 20 秒の約 2 倍になるので、20 秒にした
    static let defaultMaxDuration: TimeInterval = 20
    /// Apple の音声認識での上限（秒）。短いほうが誤りが少なく、所要時間もあまり変わらない。
    ///   10 秒 1.07%・1.00%（18 分に 26.7 秒）、20 秒 1.23%・1.36%（24.5 秒）
    static let appleMaxDuration: TimeInterval = 10
    static let longPause: TimeInterval = 1.5
    /// 声の前後に残す無音（秒）。雑音に埋もれた語の頭と終わりを落とさないように、長めに残す
    static let padding: TimeInterval = 0.7
    /// これより短い無音は、話の途中とみなす（秒）
    static let shortPause: TimeInterval = 0.2
    private static let frame = VoiceDetector.frame

    let maxDuration: TimeInterval
    /// まだ区切っていない音声と、その先頭の位置
    private var buffer: [Float] = []
    private(set) var position: Int
    private var detector = VoiceDetector()
    /// 10 ミリ秒ごとの音の種類（決まった分。buffer より短い）
    private var voiced: [VoiceDetector.Sound] = []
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
        return add(detector.append(samples))
    }

    /// 声があるかが決まった枠を足す
    private mutating func add(_ decided: [VoiceDetector.Sound]) -> [AudioSection] {
        var sections: [AudioSection] = []
        for sound in decided {
            let i = voiced.count
            voiced.append(sound)
            let isVoiced = sound != .none
            if isVoiced {
                if firstVoiced == nil { firstVoiced = i }
                lastVoiced = i
            }
            if let firstVoiced {
                if i - lastVoiced >= Self.frames(Self.longPause) {
                    // 次の声の前に付ける分だけ残す
                    if let section = cut(at: i + 1 - Self.frames(Self.padding)) { sections.append(section) }
                } else if i + 1 - max(0, firstVoiced - Self.frames(Self.padding)) > Self.frames(maxDuration) {
                    let from = max(0, firstVoiced - Self.frames(Self.padding)) * Self.frame
                    // ファイルの最後の枠は、1 枠に満たないことがある
                    let head = RecordedAudio(samples: Array(buffer[from..<min(voiced.count * Self.frame, buffer.count)])).split(maxDuration: maxDuration)[0]
                    if let section = cut(at: (from + head.samples.count) / Self.frame) { sections.append(section) }
                }
            } else if voiced.count > Self.frames(1) {
                drop(voiced.count - Self.frames(Self.padding))
            }
        }
        return sections
    }

    /// 音声の終わり。まだ区切っていない残りの区間を返す
    mutating func finish() -> [AudioSection] {
        var sections = add(detector.finish())
        if let last = cut(at: voiced.count) { sections.append(last) }
        return sections
    }

    /// 先頭から end 枠までを 1 区間にして、残りを次の区間の始まりにする。声がなければ nil
    private mutating func cut(at end: Int) -> AudioSection? {
        let start = position
        let heard = voiced[..<min(end, voiced.count)]
        var section: AudioSection?
        let speech = Self.speech(heard)
        // 音声は、一瞬の音も含めて端まで渡す。字幕の時刻には、声の続いたところだけを使う
        if let first = heard.firstIndex(where: { $0 != .none }), let last = heard.lastIndex(where: { $0 != .none }), let voiceStart = speech.first, let voiceEnd = speech.last {
            let from = max(0, first - Self.frames(Self.padding)) * Self.frame
            let to = min(min(end, last + 1 + Self.frames(Self.padding)) * Self.frame, buffer.count)
            func place(_ span: Range<Int>) -> Range<Int> { start + span.lowerBound * Self.frame..<start + min(span.upperBound * Self.frame, buffer.count) }
            section = AudioSection(samples: Array(buffer[from..<to]), offset: start + from,
                                   voice: place(voiceStart).lowerBound..<place(voiceEnd).upperBound, speech: speech.map(place), resume: 0)
        }
        drop(end)
        section?.resume = position
        return section
    }

    /// 声が続いているところ（枠の番号）。一瞬の音は除く
    private static func speech(_ voiced: ArraySlice<VoiceDetector.Sound>) -> [Range<Int>] {
        var spans: [Range<Int>] = []
        for i in voiced.indices where voiced[i] != .none {
            if let last = spans.last, i - last.upperBound < frames(shortPause) {
                spans[spans.count - 1] = last.lowerBound..<i + 1
            } else {
                spans.append(i..<i + 1)
            }
        }
        return spans.filter { voiced[$0].contains(.voice) }
    }

    private mutating func drop(_ frames: Int) {
        let count = min(frames * Self.frame, buffer.count)
        buffer.removeFirst(count)
        position += count
        voiced.removeFirst(min(frames, voiced.count))
        firstVoiced = voiced.firstIndex { $0 != .none }
        lastVoiced = voiced.lastIndex { $0 != .none } ?? 0
    }
}
