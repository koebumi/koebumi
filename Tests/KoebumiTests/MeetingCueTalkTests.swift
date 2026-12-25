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

    /// 聞き取れなかった質問も、確定の文には入っている
    @Test func 聞いた発言の後の話が入った確定の文に答える() async throws {
        let stage = try await Stage()
        await begin(stage) { [said("はい。それで上限はいくらですか", .others, 100, 112), said("ええと", .me, 113, 114)] }
        stage.say("はい", at: 100, for: 1)
        stage.cues.answerNow()
        #expect(stage.cues.cues.last?.request.utterance == "はい。それで上限はいくらですか" && stage.cues.cues.last?.request.context.map(\.text) == ["ええと"])
        stage.cues.end()
    }

    /// 話し続けると、確定の文は 20 秒までの所で、発言の途中でも区切れる
    @Test(arguments: [2.0, 5, 7, 10]) func 発言の途中で区切れた確定の文は続きだけを足す(cut: Double) async throws {
        let stage = try await Stage()
        let words = ["来月から", "料金の", "表示を", "変えて", "まず", "試しに", "二つの", "店舗で", "使って", "もらい", "その後で", "広げます"]
        let head = words.prefix(Int(cut)).joined(), tail = words.dropFirst(Int(cut)).joined()
        // 認識は 2 回とも少し違う
        var recorded = [said("先週の件です。" + head.replacingOccurrences(of: "まず", with: "先ず") + "。", .me, -8, cut)]
        await begin(stage) { recorded }
        stage.say(words.joined() + "。", .me, at: 0, for: 12)
        stage.say("分かりました", at: 13)
        #expect(stage.cues.cues.last?.request.context.map(\.text) == [recorded[0].text, tail + "。"])
        // 前の区切りは認識に失敗し、後ろだけが届いた
        recorded = [said(tail + "。それで終わりです。", .me, cut, 16)]
        stage.cues.ask("質問")
        #expect(stage.cues.cues.last?.request.context.map(\.text) == [head, "分かりました", recorded[0].text])
        stage.cues.end()
    }

    /// 確定の文には前の発言も入っているので、字だけで合わせると、「基本・A」が「A・B」に合って、まだない所まで切ってしまう
    @Test func 似た言い回しが続いてもまだ確定の文にない所を切らない() async throws {
        let stage = try await Stage(), basic = "基本プランは月1000円です。", a = "Aプランは月1200円で、", b = "Bプランは月1500円です。"
        var recorded = [said(basic + a, .me, 0, 4.5)]
        await begin(stage) { recorded }
        stage.say(basic, .me, at: 0, for: 1.9)
        stage.say(a + b, .me, at: 2.7, for: 3.7)
        stage.cues.ask("質問")
        #expect(stage.cues.cues.last?.request.context.map(\.text) == [basic + a, b])
        // 後ろだけが確定した
        recorded = [said(a + b, .me, 1.9, 6.4)]
        stage.cues.end()
        await begin(stage) { recorded }
        stage.say(basic + a, .me, at: 0, for: 3.7)
        stage.say(b, .me, at: 4.5, for: 1.9)
        stage.cues.ask("質問")
        #expect(stage.cues.cues.last?.request.context.first?.text.hasPrefix("基本プランは月1000円") == true)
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

    /// 0.25 秒の声。1 つを 1 字で表す（本物の会話は、0.25 秒に約 2 字）
    private struct Voice {
        static let length = 0.25
        var number: Int
        var speaker: Utterance.Speaker
        var start: Double
        var end: Double { start + Self.length }
        var isHeard = false
        /// 入っている確定の文。まだ届いていなければ nil
        var final: Range<Double>?
        static func text(_ numbers: some Sequence<Int>) -> String { String(String.UnicodeScalarView(numbers.map { Unicode.Scalar(0x4E00 + $0)! })) }
        static func numbers(_ text: String) -> [Int] { text.unicodeScalars.filter { $0 != " " }.map { Int($0.value) - 0x4E00 } }
    }

    /// 確定の文が届く時刻と区切り（発言の途中も）、話し手、オンとオフを混ぜ、送った会話を、話した通りの並びと比べる
    @Test(arguments: 1...20) func でたらめな並びでも話が抜けず重ならず順番が変わらない(seed: UInt64) async throws {
        var dice = SplitMix(state: seed), voices: [Voice] = [], recorded: [Utterance] = [], due: [(at: Double, said: Utterance, numbers: [Int])] = []
        let stage = try await Stage(isOn: seed % 3 != 0, automaticLimit: 1_000_000, totalLimit: 1_000_000, hasMaterials: true)
        await begin(stage) { recorded }
        func roll(_ range: ClosedRange<Double>) -> Double { .random(in: range, using: &dice) }
        var clock = 0.0, checked = 0, splits = 0, lastCue = -1, isOn = seed % 3 != 0, mostLost = 0.0, mostDoubled = 0.0
        /// まだ確定の文にしていない声と、話し手ごとの話の終わり
        var open: [Utterance.Speaker: [Int]] = [:], ends: [Utterance.Speaker: Double] = [:]

        func close(_ speaker: Utterance.Speaker) {
            guard let group = open.removeValue(forKey: speaker), let first = group.first, let last = group.last else { return }
            // 区切りの時刻は、聞いた発言と少しずれる
            let range = max(0, voices[first].start + roll(-0.1...0.1))..<(voices[last].end + roll(-0.1...0.1))
            due.append((clock + roll(2...25), Utterance(id: 0, speaker: speaker, start: range.lowerBound, end: range.upperBound, text: Voice.text(group)), group))
        }
        func check(_ what: String) {
            for cue in stage.cues.cues where cue.id > lastCue {
                lastCue = cue.id
                let request = cue.request, asked = request.kind == .typed ? [] : Voice.numbers(request.utterance), context = request.context.map { Voice.numbers($0.text) }
                let all = asked + context.flatMap { $0 }, ends = context.map { voices[$0.last!].end }, known = Set(all)
                checked += 1
                mostDoubled = max(mostDoubled, Double(all.count - known.count) * Voice.length)
                // 確定の文の頭は、0.5 秒までなら、前の発言の終わりを含んでいても切らない
                #expect(zip(ends, ends.dropFirst()).allSatisfy { $0 < $1 + 0.75 } && context.allSatisfy { $0 == $0.sorted() }, "種 \(seed) \(what): 順番が違う \(context)")
                let oldest = context.count == 12 ? ends[0] : -1, answer = asked.first.map { voices[$0] }
                for speaker in [Utterance.Speaker.me, .others] {
                    var lost = 0.0
                    for voice in voices where voice.speaker == speaker {
                        // 答える発言を含む確定の文にしかない話だけは、入らない
                        let isExcused = !voice.isHeard && answer?.speaker == speaker && (voice.final?.upperBound ?? 0) > answer?.start ?? 0
                        let isLost = voice.isHeard || voice.final != nil, isOld = voice.end <= oldest + 0.25
                        lost = isLost && !isExcused && !isOld && !known.contains(voice.number) ? lost + Voice.length : 0
                        mostLost = max(mostLost, lost)
                    }
                }
            }
        }

        for _ in 0..<300 {
            let speaker: Utterance.Speaker = Bool.random(using: &dice) ? .me : .others, count = Int.random(in: 4...40, using: &dice)
            // ときどき、2 人の話が重なる
            let start = max(ends[speaker].map { $0 + 0.55 } ?? 0, clock + (roll(0...1) < 0.2 ? -0.5 : roll(0.55...3)))
            // ボタンで区切ると、1 つの話が 2 つになる
            let first = voices.count, cut = roll(0...1) < 0.15 ? count / 2 : 0
            if let earliest = open[speaker]?.first, start + Double(count) * Voice.length - voices[earliest].start > 20 || roll(0...1) < 0.3 { close(speaker) }
            let split = roll(0...1) < 0.3 ? Int.random(in: 1..<count, using: &dice) : nil
            for i in 0..<count {
                if i == split { close(speaker); splits += 1 }
                open[speaker, default: []].append(voices.count)
                voices.append(Voice(number: voices.count, speaker: speaker, start: start + Double(i) * Voice.length))
            }
            ends[speaker] = voices.last!.end
            clock = max(clock, voices.last!.end)
            for said in due.filter({ $0.at <= clock }) {
                recorded.insert(said.said, at: recorded.lastIndex { $0.start <= said.said.start }.map { $0 + 1 } ?? 0)
                for number in said.numbers { voices[number].final = said.said.start..<said.said.end }
            }
            due.removeAll { $0.at <= clock }
            for part in cut > 0 ? [first..<first + cut, first + cut..<voices.count] : [first..<voices.count] {
                // 無音にした発言や、認識できなかった発言は、届かない
                if isOn, roll(0...1) > 0.25 {
                    for number in part { voices[number].isHeard = true }
                    stage.cues.hear(CueHeard(speaker: speaker, text: Voice.text(part), start: voices[part.lowerBound].start, end: voices[part.upperBound - 1].end, isAnswerable: roll(0...1) > 0.2))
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
        // 確定の文に入っていない所が 0.5 秒以下なら捨てる（区切りの時刻は 0.1 秒ずれるので、0.25 秒ごとの声では 0.75 秒まで）。字の合わない短い所は重なる。480 通りの実測は、どちらも最大 0.5 秒
        #expect(mostLost <= 0.75 && mostDoubled <= 0.5, "種 \(seed): 抜け \(mostLost) 秒、重なり \(mostDoubled) 秒")
        #expect(checked > 30 && splits > 30, "確かめたことにならない: \(checked) 件、発言の途中の区切り \(splits)")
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
