import Foundation

/// この Mac のモデルで仮の文を作るときの、1 人分の音声と文。まだ確定していない区間を、少しずつ認識し直す。
/// 認識は外で行い、ここでは、いつ・どこを認識するかと、結果の置き方だけを決める
struct LocalDraftTrack {
    /// 認識する区間
    struct Request: Equatable {
        var id: Int
        /// 会議の始まりからの位置（サンプル数）
        var range: Range<Int>
        var samples: [Float]
        /// 長い区間を切った前半。区切りまでの文が分かったら、後半を別の行にする
        var isHead = false
    }

    /// 声の途中とみなす長さと、声の前に付ける長さ。確定の側（AudioSectioner）と同じ考え方
    private static let longPause = samples(AudioSectioner.longPause), padding = samples(0.3)
    /// これを超えたら、確定の側と同じ決め方で区切る
    private static let maxSection = samples(AudioSectioner.defaultMaxDuration)
    /// 認識できないまま（音声入力の間など）これだけたまったら、古い音声を捨てる。確定の文で埋まる
    private static let maxWaiting = samples(40)
    /// 初めて認識するのに要る声の長さと、認識し直すのに要る新しい声の長さ（moreVoice は、まだ字が出ていないとき）。短い返事は、少し黙ったら認識する
    private static let firstVoice = samples(0.4), moreVoice = samples(0.15), newVoice = samples(0.3), shortVoice = samples(0.1), shortPause = samples(0.35)

    private static func samples(_ seconds: TimeInterval) -> Int { Int(seconds * MeetingTimeline.rate) }
    private static func seconds(_ samples: Int) -> TimeInterval { Double(samples) / MeetingTimeline.rate }

    /// 話している途中の区間
    private struct Section {
        var id: Int
        var from: Int
        var voice: Range<Int>
        /// ここまで認識した
        var heard: Int
        var text = DraftStabilizer()
        /// 確定の文が届いたのに、どこまでが確定したか分からない。すぐに認識し直す
        var isStale = false
    }

    private(set) var list = DraftList()
    private var section: Section?
    private var voice: LiveVoice
    /// 声のある枠の始まり（section の中だけ）
    private var voiced: [Int] = []
    private var buffer: [Float] = []
    private var start: Int
    private let makeID: () -> Int

    private var end: Int { start + buffer.count }

    /// 話しているのに、まだ字が出ていない
    var isUnheard: Bool { section.map { $0.text.text.isEmpty } ?? false }

    init(from position: Int, makeID: @escaping () -> Int) {
        start = position
        voice = LiveVoice(from: position)
        self.makeID = makeID
    }

    mutating func append(_ samples: [Float]) {
        guard !samples.isEmpty else { return }
        buffer += samples
        for frame in voice.append(samples) {
            let span = frame..<frame + LiveVoice.frame
            if let known = section, frame - known.voice.upperBound >= Self.longPause { close() }
            if let known = section {
                section?.voice = known.voice.lowerBound..<span.upperBound
            } else {
                let from = max(start, frame - Self.padding)
                section = Section(id: makeID(), from: from, voice: span, heard: from)
                voiced = []
            }
            voiced.append(frame)
        }
        if let section, end - section.from > Self.maxWaiting { restart(at: end - Self.maxSection, section) }
        drop(before: section?.from ?? end - Self.padding)
    }

    private mutating func drop(before position: Int) {
        // 毎回詰めずに、1 秒分たまってから捨てる
        guard position - start >= AudioFileReader.sampleRate else { return }
        buffer.removeFirst(min(position - start, buffer.count))
        start = position
    }

    /// 話し終わった。文は、確定の文が届くまで残す
    private mutating func close() {
        if let section, section.isStale { list.remove(section.id) }
        section = nil
        voiced = []
    }

    private mutating func restart(at position: Int, _ old: Section) {
        close()
        guard old.voice.upperBound > position else { return }
        section = Section(id: makeID(), from: position, voice: position..<old.voice.upperBound, heard: position)
    }

    /// 今、認識したほうがよい区間。なければ nil
    mutating func request() -> Request? {
        guard let section else { return nil }
        let new = voiced.reversed().prefix { $0 >= section.heard }.count * LiveVoice.frame, silence = end - section.voice.upperBound
        let isFirst = section.heard == section.from, enough = isFirst ? Self.firstVoice : section.text.text.isEmpty ? Self.moreVoice : Self.newVoice
        let isDue = section.isStale || new >= enough || (new >= (isFirst ? Self.shortVoice : 1) && silence >= Self.shortPause)
        guard isDue else {
            if silence >= Self.longPause { close() }
            return nil
        }
        let samples = Array(buffer[(section.from - start)...])
        guard samples.count > Self.maxSection else { return Request(id: section.id, range: section.from..<end, samples: samples) }
        let head = RecordedAudio(samples: samples).split(maxDuration: AudioSectioner.defaultMaxDuration)[0].samples
        return Request(id: section.id, range: section.from..<section.from + head.count, samples: head, isHead: true)
    }

    mutating func receive(_ text: String, for request: Request) {
        // 認識している間に、確定の文が届いて区間が縮んだか、話し終わって次の声になった
        guard var known = section, known.id == request.id, known.from == request.range.lowerBound else { return }
        let start = max(known.from, known.voice.lowerBound)
        if request.isHead {
            // 出している文を、区切りの前と後ろに分ける。字は変えない
            let cut = request.range.upperBound, shown = known.text.text, rest = DraftText.remainder(of: shown, after: text)
            let head = rest.map { String(shown.dropLast($0.count)) } ?? text
            show(DraftSpan(id: known.id, start: Self.seconds(start), end: Self.seconds(cut), text: head))
            guard known.voice.upperBound > cut else { return close() }
            section = Section(id: makeID(), from: cut, voice: cut..<known.voice.upperBound, heard: rest?.isEmpty == false ? max(cut, known.heard) : cut, text: DraftStabilizer(rest ?? ""))
            voiced.removeAll { $0 < cut }
            if let section { show(DraftSpan(id: section.id, start: Self.seconds(cut), end: Self.seconds(section.heard), text: section.text.text)) }
            return
        }
        known.heard = request.range.upperBound
        // 一度聞き取れた文は、次に何も聞き取れなくても消さない
        if !text.isEmpty { known.text.receive(text) }
        if known.isStale, text.isEmpty { list.remove(known.id) }
        known.isStale = false
        section = known
        show(DraftSpan(id: known.id, start: Self.seconds(start), end: Self.seconds(min(known.voice.upperBound, known.heard)), text: known.text.text))
    }

    private mutating func show(_ span: DraftSpan) { if !span.text.isEmpty { list.set(span) } }

    /// position 秒までの書き起こしが済んだ
    mutating func confirm(until position: TimeInterval, text: String?) {
        let confirmed = list.confirm(until: position, text: text)
        let cut = Int(position * MeetingTimeline.rate)
        guard var known = section, cut - known.from > Self.samples(DraftList.slack) else { return }
        guard known.voice.upperBound > cut else {
            list.remove(known.id)
            return close()
        }
        known.from = min(cut, end)
        known.voice = max(cut, known.voice.lowerBound)..<known.voice.upperBound
        known.isStale = false
        voiced.removeAll { $0 < cut }
        if case .split(known.id, let rest) = confirmed {
            if let rest { known.text = DraftStabilizer(rest) } else { known.isStale = true }
            known.heard = rest?.isEmpty == false ? max(cut, known.heard) : cut
        } else if !list.spans.contains(where: { $0.id == known.id }) {
            known.text = DraftStabilizer()
            known.heard = cut
        }
        section = known
    }
}
