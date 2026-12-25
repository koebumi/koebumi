import Foundation
import Testing
@testable import Koebumi

/// 会話で出た質問への答え：でたらめな順の操作でも、守ることを破らない
@MainActor @Suite struct MeetingCueRandomTests {
    private struct Dice: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    private static let totalLimit = 12, automaticLimit = 6

    /// 送ったものと、守ることを破ったところの記録
    @MainActor private final class Log {
        var kind = Meeting.Kind.online
        var isActive = false, isOn = true, isGeneral = false
        var hasVoice = false, asked = 0
        /// この会議で送った回数（呼び出しの数。通信の失敗での送り直しは含めない）
        var calls = 0, all = 0
        /// 一覧にある資料の名前
        var listed: Set<String> = []
        var problems: [String] = []
        /// 通信の失敗での送り直しと、送り直した件数
        var resent = 0
        /// この会議で使った金額と、使ってよい金額。超えた時刻と、その後に温めた回数
        var spent = 0.0, allowance = MeetingCues.spendLimit, crossed: ContinuousClock.Instant?, warmed = 0
        var crossings = 0
        nonisolated let meeting = Locked(0)
        weak var cues: MeetingCues?

        func begin() {
            meeting.withLock { $0 += 1 }
            (spent, allowance, crossed, warmed) = (0, MeetingCues.spendLimit, nil, 0)
        }

        func spend(_ dollars: Double, meeting: Int) {
            guard meeting == self.meeting.value else { return }
            spent += dollars
            if crossed == nil, spent >= allowance { (crossed, crossings) = (.now, crossings + 1) }
        }

        func keepSpending() { (allowance, crossed, warmed) = (spent + MeetingCues.spendLimit, nil, 0) }

        /// 上限を超える前に始めたものは、超えた後に届いてもよい
        private func checkMoney(_ request: CueRequest?) -> Bool {
            guard let crossed else { return true }
            guard let request else {
                warmed += 1
                return warmed <= 1
            }
            return cues?.cues.first { $0.isAutomatic && $0.state == .running && $0.request == request }?.started.map { $0 <= crossed } ?? true
        }

        func send(_ materials: CueMaterials, _ request: CueRequest?, attempt: Int) {
            let what = request.map { "\($0.kind)" } ?? "温め"
            func check(_ isGood: Bool, _ rule: String) { if !isGood { problems.append("\(rule)（\(what)）") } }
            if attempt == 0 { (calls, all) = (calls + 1, all + 1) } else { resent += 1 }
            let isByUser = request.map { $0.kind != .automatic } ?? false
            check(isActive && isOn, "録音していないか、オフのときに送った")
            check(hasVoice || isByUser, "声が聞こえる前に送った")
            check(kind == .online || (isByUser && asked > 0), "対面で、頼んでいないのに送った")
            check(calls <= MeetingCueRandomTests.totalLimit, "回数の上限を超えた")
            check(checkMoney(request), "金額の上限を超えた後に、自動で送った")
            check(isGeneral || !materials.documents.isEmpty, "資料も一般的な知識もないのに送った")
            let text = materials.numberedText + (request.map { $0.utterance + $0.context.map(\.text).joined() } ?? "")
            for name in 0..<8 where text.contains("秘密\(name)。") { check(listed.contains("\(name).md"), "外した資料を送った") }
        }
    }

    /// 遅い返事・失敗・送り直しを混ぜて返す
    private final class Engine: CueAnswering {
        let materials: CueMaterials, log: Log, meeting: Int, onSpend: @Sendable (Double) -> Void
        init(_ materials: CueMaterials, _ log: Log, _ onSpend: @escaping @Sendable (Double) -> Void) {
            (self.materials, self.log, self.onSpend, meeting) = (materials, log, onSpend, log.meeting.value)
        }

        /// 本物と同じく、取り消されていたら送らない
        @MainActor private func send(_ request: CueRequest?, attempt: Int = 0) -> Bool {
            guard !Task.isCancelled else { return false }
            log.send(materials, request, attempt: attempt)
            let dollars = Double.random(in: 0...0.5)
            onSpend(dollars)
            log.spend(dollars, meeting: meeting)
            return true
        }

        func warm() async throws {
            guard await send(nil) else { return }
            try? await Task.sleep(for: .milliseconds(.random(in: 0...4)))
            if .random(in: 0..<20) == 0 { throw OpenAIFailure(kind: .invalidKey) }
        }

        func run(_ request: CueRequest, onProgress: @escaping @Sendable (CueOutcome) -> Void) async -> CueOutcome {
            for attempt in 0..<3 {
                guard await send(request, attempt: attempt) else { return CueOutcome(isCancelled: true) }
                try? await Task.sleep(for: .milliseconds(Bool.random() ? .random(in: 0...3) : .random(in: 5...25)))
                if .random(in: 0..<4) > 0 { break }
                onProgress(CueOutcome(isQuestion: nil, isRetrying: true))
            }
            if Task.isCancelled, Bool.random() { return CueOutcome(isCancelled: true) }
            switch Int.random(in: 0..<10) {
            case 0: return .failed("切れました")
            case 1: return .failed("切れました", isQuestion: true)
            case 2: return .failed("キーが違います", needsUser: true)
            case 3, 4: return .none
            default:
                onProgress(CueOutcome(isQuestion: true, text: "答え", firstLine: 1))
                return .answered()
            }
        }
    }

    @Test(arguments: 1...6)
    func でたらめに操作しても送ってよいものだけを送る(seed: Int) async throws {
        var dice = Dice(state: UInt64(seed))
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("cue-random-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        for name in 0..<8 { try "秘密\(name)。".write(to: folder.appendingPathComponent("\(name).md"), atomically: true, encoding: .utf8) }
        let log = Log(), materials = CueMaterialStore(file: nil, reader: MeetingCuesTests.Stage.read)
        var app = AppSettings()
        app.meetingCueOn = true
        let settings = SettingsStore(preview: app)
        // 温め直しが、テストの間にも起きるようにする
        let cues = MeetingCues(.init(settings: settings, materials: materials, key: { _ in "sk-fake" }, makeEngine: { materials, _, _, spend in Engine(materials, log, spend) }, announce: { _ in },
                                     automaticLimit: Self.automaticLimit, totalLimit: Self.totalLimit, cancelsWithin: 0.01, rewarmsAfter: 0.03))
        log.cues = cues
        var clock = 0.0, history: [String] = []
        func begin(_ kind: Meeting.Kind) {
            cues.begin(meeting: UUID(), kind: kind)
            log.begin()
            (log.kind, log.isActive, log.hasVoice, log.asked, log.calls, clock) = (kind, true, false, 0, 0, 0)
        }
        begin(.online)
        for _ in 0..<600 {
            // オフや録音していないままでは、何も送らず、何も確かめられない
            if !log.isOn, Int.random(in: 0..<4, using: &dice) == 0 {
                log.isOn = true
                cues.setOn(true)
            }
            if !log.isActive, Int.random(in: 0..<4, using: &dice) == 0 { begin(.online) }
            let roll = Int.random(in: 0..<100, using: &dice)
            history.append("\(roll)")
            switch roll {
            case 0..<40:
                // 文と終わりを、いろいろな順と間で渡す
                let start = clock + [0.1, 0.5, 1.5, 3, 60].randomElement(using: &dice)!
                let speaker: Utterance.Speaker = log.kind == .inPerson ? .room : (.random(using: &dice) ? .others : .me)
                clock = start + 1
                if log.isActive { log.hasVoice = true }
                switch Int.random(in: 0..<4, using: &dice) {
                case 0:
                    cues.hear(CueHeard(speaker: speaker, text: "", start: start, end: clock, endsTurn: true))
                    cues.hear(CueHeard(speaker: speaker, text: "発言 \(roll)", start: start, end: clock, endsTurn: false))
                case 1: cues.hear(CueHeard(speaker: speaker, text: "発言 \(roll)", start: start, end: clock, endsTurn: false))
                default: cues.hear(CueHeard(speaker: speaker, text: "発言 \(roll)", start: start, end: clock, endsTurn: true))
                }
            case 40..<44: cues.hear(CueHeard(speaker: .others, text: " ", start: clock, end: clock + 1, endsTurn: true))
            case 44..<52:
                log.asked += 1
                if .random(using: &dice) { cues.ask("質問") } else { cues.answerNow() }
            case 52..<58: if let cue = cues.cues.randomElement(using: &dice) { log.asked += 1; cues.retry(cue.id) }
            case 58..<62:
                if cues.pause?.isSpending == true, .random(using: &dice) {
                    cues.keepSpending()
                    log.keepSpending()
                } else {
                    cues.resume()
                }
            case 62..<64:
                log.isOn = false
                cues.setOn(false)
            case 64..<66:
                log.isGeneral.toggle()
                settings.settings.meetingCueGeneral = log.isGeneral
            case 66..<72:
                let name = "\(Int.random(in: 0..<8, using: &dice)).md"
                log.listed.insert(name)
                await materials.add([folder.appendingPathComponent(name)]).value
            case 72..<75:
                if let item = materials.items.randomElement(using: &dice) {
                    materials.remove(item.id)
                    log.listed.remove((item.path as NSString).lastPathComponent)
                }
            case 75..<76:
                cues.end()
                log.isActive = false
            case 76..<78: begin(.random(using: &dice) ? .online : .inPerson)
            default: try await Task.sleep(for: .milliseconds(Int.random(in: 1...20, using: &dice)))
            }
            if .random(using: &dice) { await Task.yield() }
            #expect(cues.cues.filter { !$0.isAutomatic && $0.state == .waiting && $0.request.kind != .automatic }.count <= MeetingCues.askingLimit + MeetingCues.concurrency)
            if !log.problems.isEmpty { break }
        }
        #expect(log.problems.isEmpty, "種 \(seed): \(Set(log.problems).sorted())、\(history.count) 手目")
        #expect(log.all > 10 && log.resent > 0 && log.crossings > 0, "送ったものがなければ、確かめたことにならない \(log.all) \(log.resent)")
        // どの札も、待ったままにならない
        cues.setOn(true)
        await MeetingCuesTests.wait { cues.cues.allSatisfy { $0.state == .finished } || cues.preparation.isBlocked }
        #expect(cues.cues.allSatisfy { $0.state == .finished })
        cues.end()
    }
}
