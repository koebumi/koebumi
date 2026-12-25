import Foundation
import Testing
@testable import Koebumi

/// 質問に添える会話。確定の文が届いている所は確定の文、まだの所は聞いた発言
@MainActor @Suite struct MeetingCueTalkTests {
    private typealias Stage = MeetingCuesTests.Stage
    private func said(_ text: String, _ speaker: Utterance.Speaker, _ start: Double, _ end: Double) -> Utterance { Utterance(id: 0, speaker: speaker, start: start, end: end, text: text) }

    private func begin(_ stage: Stage, _ recorded: @escaping () -> [Utterance]) async {
        stage.cues.begin(meeting: UUID(), kind: .online, recorded: recorded)
        await MeetingCuesTests.wait { stage.cues.preparation != .reading }
    }

    /// 質問とその前の話が 1 つの確定の文に入っているときは、どちらも聞いた発言のまま使う
    @Test func 答える発言を含む確定の文は使わない() async throws {
        let stage = try await Stage()
        await begin(stage) { [said("先週の話", .others, 0, 3), said("前置きです。料金はいくらですか", .others, 5, 10), said("ええと", .me, 10.5, 11)] }
        stage.say("前置きです", .others, at: 5, for: 2)
        stage.say("料金はいくらですか", .others, at: 9, for: 1)
        stage.say("ええと", .me, at: 10.5, for: 0.5)
        #expect(stage.cues.cues.last?.request.context.map(\.text) == ["先週の話", "前置きです", "ええと"])
        stage.cues.answerNow()
        #expect(stage.cues.cues.last?.request.utterance == "料金はいくらですか" && stage.cues.cues.last?.request.context.map(\.text) == ["先週の話", "前置きです", "ええと"])
        stage.cues.end()
    }

    @Test func 聞いた発言がなければ最後の確定の文に答える() async throws {
        let stage = try await Stage()
        await begin(stage) { [said("料金の話です", .others, 0, 3), said("上限はいくらですか", .others, 5, 10), said("ええと", .me, 10.5, 11)] }
        #expect(stage.cues.hasTalk)
        stage.cues.answerNow()
        #expect(stage.cues.cues.last?.request.utterance == "上限はいくらですか" && stage.cues.cues.last?.request.context.map(\.text) == ["料金の話です", "ええと"])
        stage.cues.end()
    }

    /// 途中でオンにした直後は、聞いた発言が自分のものだけのことがある
    @Test func 自分の発言しか聞いていなければ確定の文にある相手の話に答える() async throws {
        let stage = try await Stage()
        await begin(stage) { [said("上限はいくらですか", .others, 0, 3)] }
        stage.say("ええと", .me, at: 4, for: 1)
        stage.cues.answerNow()
        #expect(stage.cues.cues.last?.request.utterance == "上限はいくらですか" && stage.cues.cues.last?.request.context.map(\.text) == ["ええと"])
        stage.cues.end()
    }

    /// オフの間も会議は進む
    @Test func 聞いた発言より後の確定の文があればそちらに答える() async throws {
        let stage = try await Stage()
        await begin(stage) { [said("印刷の話です", .others, 0, 2), said("上限はいくらですか", .others, 20, 23)] }
        stage.say("印刷の話です", .others, at: 0, for: 2)
        stage.cues.answerNow()
        #expect(stage.cues.cues.last?.request.utterance == "上限はいくらですか" && stage.cues.cues.last?.request.context.map(\.text) == ["印刷の話です"])
        stage.cues.end()
    }

    /// 続けて話した所で区切った確定の文は、時刻が少し重なることがある
    @Test func 確定の文に答えるときも直前の確定の文は会話に残る() async throws {
        let stage = try await Stage()
        await begin(stage) { [said("年払いにします", .others, 0, 5.05), said("上限はいくらですか", .others, 5, 8)] }
        stage.cues.answerNow()
        #expect(stage.cues.cues.last?.request.utterance == "上限はいくらですか" && stage.cues.cues.last?.request.context.map(\.text) == ["年払いにします"])
        stage.cues.end()
    }

    /// 答えない発言をまたいでつなぐと、その発言が質問にも会話にも入らない
    @Test func 自動で答えなかった発言は次の質問の会話に入る() async throws {
        let stage = try await Stage()
        await begin(stage) { [] }
        stage.say("料金ですが", at: 0)
        stage.cues.hear(CueHeard(speaker: .others, text: "年払いの場合の", start: 1.6, end: 2.4, isAnswerable: false))
        stage.say("上限はいくらですか", at: 2.6)
        #expect(stage.cues.cues.last?.request.utterance == "上限はいくらですか" && stage.cues.cues.last?.request.context.map(\.text) == ["料金ですが", "年払いの場合の"])
        stage.cues.end()
    }

    /// 1 息で話した分。ボタンで区切ると、1 つの話が 2 つになる
    private struct Piece {
        var number: Int
        var speaker: Utterance.Speaker
        var start: Double
        var end: Double
        var isHeard = false
        /// 入っている確定の文。まだ届いていなければ nil
        var final: Range<Double>?
    }

    /// 確定の文が届く時刻と区切り、話し手、オンとオフを混ぜ、送った会話を、話した通りの並びと比べる
    @Test(arguments: 1...20) func でたらめな並びでも話が抜けず重ならず順番が変わらない(seed: UInt64) async throws {
        var dice = SplitMix(state: seed), pieces: [Piece] = [], recorded: [Utterance] = [], due: [(at: Double, said: Utterance, numbers: [Int])] = []
        let stage = try await Stage(isOn: seed % 3 != 0, automaticLimit: 1_000_000, totalLimit: 1_000_000, hasMaterials: true)
        await begin(stage) { recorded }
        func roll(_ range: ClosedRange<Double>) -> Double { .random(in: range, using: &dice) }
        func numbers(_ text: String) -> [Int] { text.split(separator: " ").compactMap { Int($0) } }
        var clock = 0.0, checked = 0, fromFinal = 0, lastCue = -1, isOn = seed % 3 != 0
        /// まだ確定の文にしていない話。話し手ごと
        var open: [Utterance.Speaker: [Int]] = [:]

        func close(_ speaker: Utterance.Speaker) {
            guard let group = open.removeValue(forKey: speaker), let first = group.first, let last = group.last else { return }
            // 区切りの時刻は、聞いた発言と少しずれる
            let range = max(0, pieces[first].start + roll(-0.1...0.1))..<(pieces[last].end + roll(-0.1...0.1))
            due.append((clock + roll(2...25), Utterance(id: 0, speaker: speaker, start: range.lowerBound, end: range.upperBound, text: group.map(String.init).joined(separator: " ")), group))
        }
        func check(_ what: String) {
            for cue in stage.cues.cues where cue.id > lastCue {
                lastCue = cue.id
                let request = cue.request, asked = request.kind == .typed ? [] : numbers(request.utterance), context = request.context.map { numbers($0.text) }
                let all = asked + context.flatMap { $0 }, ends = context.map { pieces[$0.last!].end }
                checked += 1
                fromFinal += context.count { $0.count > 1 }
                #expect(Set(all).count == all.count, "種 \(seed) \(what): 同じ話が 2 回 \(all)")
                #expect(zip(ends, ends.dropFirst()).allSatisfy { $0 < $1 + 0.25 }, "種 \(seed) \(what): 順番が違う \(context)")
                let oldest = context.count == 12 ? ends[0] : -1, answer = asked.first.map { pieces[$0] }
                let missing = pieces.filter { piece in
                    guard piece.isHeard || piece.final != nil, !all.contains(piece.number), piece.end > oldest + 0.25 else { return false }
                    // 答える発言を含む確定の文にしかない話だけは、入らない
                    if !piece.isHeard, let answer, answer.speaker == piece.speaker, let final = piece.final, final.upperBound > answer.start { return false }
                    return true
                }
                #expect(missing.isEmpty, "種 \(seed) \(what): 抜けた \(missing)、送った \(asked) \(context)")
            }
        }

        for _ in 0..<300 {
            // 2 つに切っても 0.45 秒はある長さ。0.3 秒ほどの一言は、時刻のずれだけで半分以上が確定の文から外れ、2 回入ることがある
            let speaker: Utterance.Speaker = Bool.random(using: &dice) ? .me : .others, length = roll(0.9...6)
            // ときどき、2 人の話が重なる
            let start = max(pieces.last { $0.speaker == speaker }.map { $0.end + 0.55 } ?? 0, clock + (roll(0...1) < 0.2 ? -0.5 : roll(0.55...3))), isCut = roll(0...1) < 0.15
            for part in isCut ? [0..<0.5, 0.5..<1] : [0..<1.0] {
                pieces.append(Piece(number: pieces.count, speaker: speaker, start: start + length * part.lowerBound, end: start + length * part.upperBound))
            }
            clock = max(clock, start + length)
            for said in due.filter({ $0.at <= clock }) {
                recorded.insert(said.said, at: recorded.lastIndex { $0.start <= said.said.start }.map { $0 + 1 } ?? 0)
                for number in said.numbers { pieces[number].final = said.said.start..<said.said.end }
            }
            due.removeAll { $0.at <= clock }
            for piece in pieces.suffix(isCut ? 2 : 1) {
                if let first = open[speaker]?.first, piece.end - pieces[first].start > 20 || roll(0...1) < 0.3 { close(speaker) }
                open[speaker, default: []].append(piece.number)
                // 無音にした発言や、認識できなかった発言は、届かない
                if isOn, roll(0...1) > 0.25 {
                    pieces[piece.number].isHeard = true
                    stage.cues.hear(CueHeard(speaker: speaker, text: "\(piece.number)", start: piece.start, end: piece.end, isAnswerable: roll(0...1) > 0.2))
                }
                check("自動")
            }
            switch Int.random(in: 0..<10, using: &dice) {
            case 0, 1: stage.cues.answerNow(); check("直前の話")
            case 2: stage.cues.ask("打った質問"); check("打った質問")
            case 3:
                isOn.toggle()
                stage.cues.setOn(isOn)
                await MeetingCuesTests.wait { !isOn || stage.cues.preparation == .ready }
            default: break
            }
            await Task.yield()
            for (index, call) in stage.answers.calls.value.enumerated() where call.reply != nil && roll(0...1) < 0.7 { stage.answers.answer(index, .none) }
        }
        #expect(checked > 30 && fromFinal > 10, "確かめたことにならない: \(checked) 件、確定の文 \(fromFinal)")
        stage.cues.end()
    }
}

/// 種から決まる乱数
private struct SplitMix: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
