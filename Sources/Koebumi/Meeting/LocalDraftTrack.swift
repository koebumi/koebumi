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
    /// 話し終わったのに、終わりまで認識していない区間。音声入力の間や、仮の文が必要とされない間にたまる
    private var waiting: [Section] = []
    private var voice: LiveVoice
    /// 声のある枠の始まり（section の中だけ）
    private var voiced: [Int] = []
    private var buffer: [Float] = []
    private var start: Int
    private let makeID: () -> Int

    private var end: Int { start + buffer.count }

    /// 話したのに、まだ字が出ていない
    var isUnheard: Bool { section.map { $0.text.text.isEmpty } ?? false || !waiting.isEmpty }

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
            if let known = section, frame - known.voice.upperBound >= Self.longPause {
                if needsRecognition(known, silence: Self.longPause) {
                    waiting.append(known)
                    section = nil
                } else {
                    close()
                }
            }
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
        let oldest = end - Self.maxWaiting
        waiting.removeAll { $0.from < oldest }
        drop(before: waiting.first?.from ?? section?.from ?? end - Self.padding)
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

    /// 話している途中の区間（voiced がその声の枠）に、認識していない声がたまったか
    private func needsRecognition(_ section: Section, silence: Int) -> Bool {
        let new = voiced.reversed().prefix { $0 >= section.heard }.count * LiveVoice.frame
        let isFirst = section.heard == section.from, enough = isFirst ? Self.firstVoice : section.text.text.isEmpty ? Self.moreVoice : Self.newVoice
        return section.isStale || new >= enough || (new >= (isFirst ? Self.shortVoice : 1) && silence >= Self.shortPause)
    }

    /// 今、認識したほうがよい区間。なければ nil。今話しているところを先にし、たまった区間は新しいほうから
    mutating func request() -> Request? {
        if let section {
            let silence = end - section.voice.upperBound
            // 話し終わってから長く認識できなかったときは、後ろの無音を渡さない
            if needsRecognition(section, silence: silence) { return request(section, until: silence >= Self.longPause ? section.voice.upperBound + Self.padding : end) }
            if silence >= Self.longPause { close() }
        }
        return waiting.last.map { request($0, until: min($0.voice.upperBound + Self.padding, end)) }
    }

    private func request(_ section: Section, until end: Int) -> Request {
        let samples = Array(buffer[(section.from - start)..<(end - start)])
        guard samples.count > Self.maxSection else { return Request(id: section.id, range: section.from..<end, samples: samples) }
        let head = RecordedAudio(samples: samples).split(maxDuration: AudioSectioner.defaultMaxDuration)[0].samples
        return Request(id: section.id, range: section.from..<section.from + head.count, samples: head, isHead: true)
    }

    mutating func receive(_ text: String, for request: Request) {
        // どちらにもなければ、認識している間に、確定の文が届いて区間が縮んだか、話し終わって次の声になった
        if let known = section, known.id == request.id, known.from == request.range.lowerBound {
            let next = receive(text, for: request, known)
            if let next { section = next } else { close() }
            if request.isHead { voiced.removeAll { $0 < request.range.upperBound } }
        } else if let i = waiting.firstIndex(where: { $0.id == request.id && $0.from == request.range.lowerBound }) {
            let next = receive(text, for: request, waiting[i])
            // 認識している間に話し終わったときは、終わりの声がまだ残っている
            if let next, request.isHead || next.heard < next.voice.upperBound { waiting[i] = next } else { waiting.remove(at: i) }
        }
    }

    /// 結果を行に置き、続きの区間を返す。続きがなければ nil
    private mutating func receive(_ text: String, for request: Request, _ section: Section) -> Section? {
        var known = section
        let start = max(known.from, known.voice.lowerBound)
        if request.isHead {
            // 出している文を、区切りの前と後ろに分ける。字は変えない
            let cut = request.range.upperBound, shown = known.text.text, rest = DraftText.remainder(of: shown, after: text)
            let head = rest.map { String(shown.dropLast($0.count)) } ?? text
            show(DraftSpan(id: known.id, start: Self.seconds(start), end: Self.seconds(cut), text: head))
            guard known.voice.upperBound > cut else { return nil }
            let next = Section(id: makeID(), from: cut, voice: cut..<known.voice.upperBound, heard: rest?.isEmpty == false ? max(cut, known.heard) : cut, text: DraftStabilizer(rest ?? ""))
            show(DraftSpan(id: next.id, start: Self.seconds(cut), end: Self.seconds(next.heard), text: next.text.text))
            return next
        }
        known.heard = request.range.upperBound
        // 一度聞き取れた文は、次に何も聞き取れなくても消さない
        if !text.isEmpty { known.text.receive(text) }
        if known.isStale, text.isEmpty { list.remove(known.id) }
        known.isStale = false
        show(DraftSpan(id: known.id, start: Self.seconds(start), end: Self.seconds(min(known.voice.upperBound, known.heard)), text: known.text.text))
        return known
    }

    private mutating func show(_ span: DraftSpan) { if !span.text.isEmpty { list.set(span) } }

    /// position 秒までの書き起こしが済んだ
    mutating func confirm(until position: TimeInterval, text: String?) {
        let confirmed = list.confirm(until: position, text: text)
        let cut = Int(position * MeetingTimeline.rate)
        let old = waiting
        waiting = old.compactMap { confirm($0, until: cut, confirmed) }
        guard let known = section else { return }
        if let rest = confirm(known, until: cut, confirmed) {
            section = rest
            if rest.from != known.from { voiced.removeAll { $0 < cut } }
        } else {
            close()
        }
    }

    /// 区間のうち、まだ確定していない続き。なければ nil
    private mutating func confirm(_ section: Section, until cut: Int, _ confirmed: DraftList.Confirmed) -> Section? {
        var known = section
        guard cut - known.from > Self.samples(DraftList.slack) else { return known }
        guard known.voice.upperBound > cut else {
            list.remove(known.id)
            return nil
        }
        known.from = min(cut, end)
        known.voice = max(cut, known.voice.lowerBound)..<known.voice.upperBound
        known.isStale = false
        if case .split(known.id, let rest) = confirmed {
            if let rest { known.text = DraftStabilizer(rest) } else { known.isStale = true }
            known.heard = rest?.isEmpty == false ? max(cut, known.heard) : cut
        } else if !list.spans.contains(where: { $0.id == known.id }) {
            known.text = DraftStabilizer()
            known.heard = cut
        }
        return known
    }
}
