import CoreAudio
import Foundation
import Testing
@testable import Koebumi

private let voice = MeetingApp(id: "com.example.voice", name: "Voice Chat")
private let music = MeetingApp(id: "com.example.music", name: "Music")

/// 録音を誤って止めると、会議の残りは戻らない。迷ったら止めない
@Suite struct MeetingKeepsRecordingTests {
    /// 手で録音している間に、別のアプリが会議のように音を使って終わる。どれも、本当の会議は続いている
    enum Case: CaseIterable { case voiceChat, chime, silencedZoom, turnedBackOn }

    @Test(arguments: Case.allCases) func anotherMeetingIsStillGoing(_ what: Case) {
        var line = Timeline()
        let real: AppAudioUse
        switch what {
        case .voiceChat, .chime:
            real = sound(chrome)
            line.use(real)
            line.send(.recording(.online))
        case .silencedZoom:
            real = both(zoom)
            line.send(.silenced([zoom.id]))
            line.use(real)
            line.send(.recording(.online))
        case .turnedBackOn:
            // 録音中に検知を入れ直すと、Zoom が会議だったことは分からない
            real = sound(zoom)
            line.send(.recording(.online))
            line.use(real)
        }
        line.run(to: 600)
        line.use(real, both(what == .silencedZoom ? chrome : voice))
        if what == .chime {
            line.run(to: 602.7)
            line.use(real, mic(voice))
            line.run(to: 606)
        } else {
            line.run(to: 630)
        }
        line.use(real)
        line.run(to: 5000)
        #expect(line.stops.isEmpty && line.notice == nil)
        guard what != .chime else { return }
        // 本当の会議も終われば、10 秒静かになってから知らせる
        line.use()
        line.run(to: 5009.5)
        #expect(line.notice == nil)
        line.run(to: 5010)
        #expect(line.notice == .ending(at: 5070))
    }

    @Test func aNotificationSoundAfterKeepDoesNothing() {
        var line = Timeline()
        line.use(both(zoom))
        line.run(to: 5)
        line.record()
        line.run(to: 100)
        line.use()
        line.run(to: 120)
        line.send(.keepRecording)
        line.run(to: 1000)
        line.use(sound(zoom))
        line.run(to: 1002.7)
        line.use()
        line.run(to: 5000)
        #expect(line.stops.isEmpty && line.notice == nil)
    }

    @Test func whatStartsAfterTheMeetingCountsOnlyWithTheMicrophone() {
        func after(_ use: AppAudioUse) -> Timeline {
            var line = Timeline()
            line.use(both(zoom))
            line.run(to: 5)
            line.record()
            line.run(to: 100)
            line.use()
            line.run(to: 115)
            line.use(use)
            line.run(to: 1000)
            return line
        }
        #expect(after(sound(music)).stops == [170])
        #expect(after(mic(music)).stops.isEmpty)
    }

    /// 聞くだけの会議では、相手が黙ると音が途切れる。静かになった後にまた鳴っても、前から使っていたアプリなので待つ
    @Test func anAppFromBeforeStillCountsAfterAPause() {
        var line = Timeline()
        line.use(sound(chrome), both(zoom))
        line.run(to: 5)
        line.record()
        line.run(to: 100)
        line.use()
        line.run(to: 160)
        #expect(line.notice == .ending(at: 170))
        line.use(sound(chrome))
        #expect(line.notice == nil)
        line.run(to: 1000)
        #expect(line.stops.isEmpty)
    }

    /// Chrome で聞くだけの会議を録音し、その間に別のアプリで音声会話をする。Chrome の音は 10 秒より長く途切れることがある
    @Test(arguments: ["通知音", "通知音なし", "会話の終わりをまたぐ"]) func aListeningMeetingWithLongPauses(_ what: String) {
        var line = Timeline()
        line.record()
        line.use(sound(chrome))
        line.run(to: 600)
        line.use(sound(chrome), both(voice))
        if what == "会話の終わりをまたぐ" {
            line.run(to: 615)
            line.use(both(voice))
            line.run(to: 630)
            line.use()
            line.run(to: 640)
        } else {
            line.run(to: 630)
            line.use(sound(chrome))
            line.run(to: 700)
            line.use()
            if what == "通知音" {
                line.run(to: 712)
                line.use(sound(voice))
                line.run(to: 714.7)
                line.use()
            }
            line.run(to: 716)
        }
        line.use(sound(chrome))
        line.run(to: 5000)
        #expect(line.stops.isEmpty && line.notice == nil)
        line.use()
        line.run(to: 6000)
        #expect(line.stops == [5070])
    }

    /// 会議中に短く鳴ったアプリは、使い終われば邪魔をしない。後でまた鳴れば、数え直す
    @Test func aNotificationSoundOnlyRestartsTheCount() {
        var line = Timeline()
        line.use(both(zoom))
        line.run(to: 5)
        line.record()
        line.run(to: 50)
        line.use(both(zoom), sound(music))
        line.run(to: 52.7)
        line.use(both(zoom))
        line.run(to: 100)
        line.use()
        line.run(to: 130)
        #expect(line.notice == .ending(at: 170))
        line.use(sound(music))
        #expect(line.notice == nil)
        line.run(to: 132.7)
        line.use()
        line.run(to: 1000)
        #expect(line.stops == [202.7])
    }

    /// 会議のアプリがまた鳴ったら、そのとき鳴っているアプリも待つ
    @Test func whatPlaysWhenTheMeetingComesBackCounts() {
        var line = Timeline()
        line.use(both(zoom))
        line.run(to: 5)
        line.record()
        line.run(to: 100)
        line.use()
        line.run(to: 105)
        line.use(sound(music))
        line.run(to: 110)
        line.use(sound(music), sound(zoom))
        line.run(to: 113)
        line.use(sound(music))
        line.run(to: 1000)
        #expect(line.stops.isEmpty)
    }

    /// 読み直しに失敗したら、知らせを出し直さない。改めて会議とみなせば、また知らせる
    @Test func aFailedCheckWorksLikeKeep() {
        var line = Timeline()
        line.use(both(zoom))
        line.run(to: 5)
        line.record()
        line.run(to: 100)
        line.use()
        line.failsToCheck = true
        line.run(to: 1000)
        #expect(line.stops.isEmpty && line.log.suffix(2) == ["110 end@170", "170 -"])
        line.failsToCheck = false
        line.use(both(zoom))
        line.run(to: 1005)
        line.use()
        line.run(to: 2000)
        #expect(line.stops == [1075])
    }

    /// 会議とみなしていたアプリを、途中で「聞かない」にする
    @Test func silencingDuringARecordingNeverMakesItStopSooner() {
        var line = Timeline()
        line.use(both(chrome), both(zoom))
        line.run(to: 5)
        line.record()
        line.run(to: 100)
        line.use()
        line.run(to: 103)
        line.send(.silenced([chrome.id]))
        line.use(sound(chrome))
        line.run(to: 1000)
        #expect(line.stops.isEmpty && line.notice == nil)
    }

    // MARK: 乱数の並び

    private struct Found {
        var stops = 0, keeps = 0
        /// 録音を始めた後に会議があり、最後はどのアプリも鳴らなくなったので、止まるはずの並びの数
        var ends = 0
        /// 決まりを破った並びの種。missed は、止まるはずなのに止まらなかったもの
        var early: [UInt64] = [], afterKeep: [UInt64] = [], missed: [UInt64] = []
    }

    /// 起きたことの記録。決まりを破ったかは、判断の中身を見ずに、これだけから調べる
    private struct Record {
        typealias Span = (from: TimeInterval, to: TimeInterval)
        /// 次の区切りまで、この使い方が続く
        var steps: [(at: TimeInterval, uses: [AppAudioUse], silenced: Set<String>)] = []
        /// スリープから戻った時刻。その前後の時間はつながない
        var wokes: [TimeInterval] = []

        func spans(to end: TimeInterval, bridging gap: TimeInterval = 0, _ isOn: (AppAudioUse) -> Bool) -> [Span] {
            var spans: [Span] = []
            for (i, step) in steps.enumerated() where step.at < end && step.uses.contains(where: isOn) {
                let to = min(end, i + 1 < steps.count ? steps[i + 1].at : end)
                if let last = spans.last, step.at - last.to <= gap { spans[spans.count - 1].to = to } else { spans.append((step.at, to)) }
            }
            return spans
        }

        /// from から to までに、初めて会議とみなせる時刻。マイクと出力を同時に 5 秒続けて使ったとき
        func metAt(_ app: MeetingApp, from: TimeInterval, to: TimeInterval, bridging gap: TimeInterval) -> TimeInterval? {
            let inputs = spans(to: to, bridging: gap) { $0.app == app && $0.input }, outputs = spans(to: to, bridging: gap) { $0.app == app && $0.output }
            let cuts = [from] + wokes.filter { $0 > from && $0 < to } + [to]
            for (a, b) in zip(cuts, cuts.dropFirst()) {
                for input in inputs {
                    for output in outputs {
                        let start = max(a, input.from, output.from)
                        if min(b, input.to, output.to) - start >= 5 { return start + 5 }
                    }
                }
            }
            return nil
        }

        /// start から録音して stop に止めたのが、早すぎたか。chosen は、始まりの知らせで「記録する」を押したアプリ。
        /// 録音中に音を使ったアプリが、止める前の 70 秒の間に鳴っていたら違反。
        /// ただし、会議のアプリが鳴っていない間に出力だけを使ったことしかないアプリは、会議の後の音楽とみなして除く
        func isEarly(_ apps: [MeetingApp], chosen: MeetingApp?, start: TimeInterval, stop: TimeInterval) -> Bool {
            let firstMeeting = apps.compactMap { metAt($0, from: 0, to: stop, bridging: 1) }.min() ?? .infinity
            // 迷う並びを違反に数えないよう、「記録する」で決めたものと、途切れずに 5 秒続いたものだけを会議のアプリとする
            let met = apps.map { $0 == chosen ? start : metAt($0, from: start, to: stop, bridging: 0) ?? .infinity }
            return apps.contains { app in
                guard spans(to: stop, { $0.app == app && ($0.input || $0.output) }).contains(where: { $0.to > max(start, stop - 70) }) else { return false }
                return steps.indices.contains { i in
                    let from = max(start, steps[i].at), to = min(stop, i + 1 < steps.count ? steps[i + 1].at : stop)
                    guard from < to, let use = steps[i].uses.first(where: { $0.app == app }), use.input || use.output else { return false }
                    return use.input || from < firstMeeting || steps[i].uses.contains { other in
                        (other.input || other.output) && !steps[i].silenced.contains(other.app.id) && met[apps.firstIndex(of: other.app)!] <= to
                    }
                }
            }
        }
    }

    /// 使い方と操作を乱数で変える
    private func violations(_ count: Int, seed: UInt64) -> Found {
        var found = Found()
        let apps = [zoom, chrome, voice], waits: [TimeInterval] = [0.5, 1, 1.5, 3, 5.5, 9.5, 12, 20, 40, 75]
        for number in 0..<UInt64(count) {
            var random = Random(state: seed &+ number)
            var line = Timeline(), record = Record(), now = apps.map { AppAudioUse(app: $0) }
            var startedAt: TimeInterval?, keptAt: TimeInterval?, chosen: MeetingApp?, silenced: Set<String> = [], everSilenced: Set<String> = []
            // 録音の終わりまで、違反がないかを見ながら進める
            func run(_ seconds: TimeInterval) {
                let stops = line.stops.count, failed = line.failedChecks.count
                line.run(to: line.now + seconds)
                if line.failedChecks.count > failed { keptAt = line.failedChecks.last }
                guard line.stops.count > stops, let stop = line.stops.last, let start = startedAt else { return }
                found.stops += 1
                if record.isEarly(apps, chosen: chosen, start: start, stop: stop) { found.early.append(seed &+ number) }
                if let keptAt, !apps.contains(where: { record.metAt($0, from: keptAt, to: stop, bridging: 1) != nil }) { found.afterKeep.append(seed &+ number) }
                (startedAt, keptAt) = (nil, nil)
            }
            for _ in 0..<60 {
                run(waits[Int(random.next() % UInt64(waits.count))])
                if random.chance(0.6) {
                    let i = Int(random.next() % 3)
                    now[i] = AppAudioUse(app: apps[i], input: random.chance(0.4), output: random.chance(0.5))
                } else if random.chance(0.4) {
                    now = apps.map { AppAudioUse(app: $0) }
                }
                line.use(now)
                if startedAt == nil, random.chance(0.3) {
                    chosen = if case .started(let app) = line.notice { app } else { nil }
                    line.record()
                    startedAt = line.now
                } else if startedAt != nil, random.chance(0.02) {
                    line.send(.recording(.none))
                    (startedAt, keptAt) = (nil, nil)
                }
                if case .ending = line.notice, random.chance(0.15) {
                    line.send(.keepRecording)
                    found.keeps += 1
                    keptAt = line.now
                }
                line.failsToCheck = random.chance(0.1)
                if random.chance(0.03) {
                    line.send(.woke)
                    record.wokes.append(line.now)
                }
                if random.chance(0.03) {
                    silenced.formSymmetricDifference([apps[Int(random.next() % 3)].id])
                    everSilenced.formUnion(silenced)
                    line.send(.silenced(silenced))
                }
                record.steps.append((line.now, now, silenced))
            }
            // 最後にどのアプリも鳴らなくなったら、70 秒までに止まる
            guard let start = startedAt else { continue }
            line.failsToCheck = false
            now = apps.map { AppAudioUse(app: $0) }
            line.use(now)
            record.steps.append((line.now, now, silenced))
            guard apps.contains(where: { app in
                !everSilenced.contains(app.id) && (app == chosen && keptAt == nil || record.metAt(app, from: max(start, keptAt ?? 0), to: line.now, bridging: 0) != nil)
            }) else { continue }
            found.ends += 1
            run(70)
            if startedAt != nil { found.missed.append(seed &+ number) }
        }
        return found
    }

    private struct Random {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
        mutating func chance(_ p: Double) -> Bool { Double(next() >> 11) / Double(1 << 53) < p }
    }

    /// 手元で多く流すときは、KOEBUMI_RANDOM_LINES に本数を入れる
    @Test func randomLinesNeverStopALiveMeeting() {
        let count = ProcessInfo.processInfo.environment["KOEBUMI_RANDOM_LINES"].flatMap(Int.init) ?? 200
        let parts = count > 1000 ? 6 : 1
        let results = Locked<[Found]>([])
        DispatchQueue.concurrentPerform(iterations: parts) { part in
            let result = violations(count / parts, seed: UInt64(part) << 32)
            results.withLock { $0.append(result) }
        }
        let all = results.value
        let stops = all.map(\.stops).reduce(0, +), keeps = all.map(\.keeps).reduce(0, +)
        let ends = all.map(\.ends).reduce(0, +)
        if count > 1000 { print("lines \(count) stops \(stops) keeps \(keeps) ends \(ends) early \(all.flatMap(\.early).count)") }
        #expect(stops > count / 4 && keeps > count / 10 && ends > count / 10, "止まる並びと「続ける」がなければ、確かめたことにならない")
        #expect(all.flatMap(\.early).prefix(5).isEmpty)
        #expect(all.flatMap(\.afterKeep).prefix(5).isEmpty)
        #expect(all.flatMap(\.missed).prefix(5).isEmpty)
    }
}

@Suite struct MeetingStartReviewTests {
    /// 開始音は 0.5 秒でも、出力を使っていると見える時間は 2.7 秒ある（NSSound と AVAudioPlayer での実測）
    @Test func aStartingSoundIsNotAMeeting() {
        var line = Timeline()
        for start in [60.0, 120, 180] {
            line.run(to: start)
            line.use(both(voice))
            line.run(to: start + 2.7)
            line.use(mic(voice))
            line.run(to: start + 8)
            line.use()
        }
        line.run(to: 300)
        #expect(line.log.isEmpty)
    }

    /// Meet を抜けた後も、同じブラウザで動画が鳴り続ける
    @Test(arguments: [true, false]) func theNextMeetingInTheSameBrowserIsAskedAbout(_ records: Bool) {
        var line = Timeline()
        line.use(both(chrome))
        line.run(to: 5)
        if records {
            line.record()
            line.run(to: 1000)
            line.send(.recording(.none))
        } else {
            line.send(.dismiss)
            line.run(to: 1000)
        }
        line.use(sound(chrome))
        line.run(to: 1599)
        #expect(line.notice == nil)
        line.run(to: 3000)
        line.use(both(chrome))
        line.run(to: 3005)
        #expect(line.notice == .started(chrome))
    }

    /// 朝に Meet を使ったブラウザは、午後の Zoom の会議のアプリではない
    @Test func anOldMeetingDoesNotJoinTheNextRecording() {
        var line = Timeline()
        line.use(both(chrome))
        line.run(to: 5)
        line.send(.dismiss)
        line.use(sound(chrome))
        line.run(to: 10_000)
        line.use(sound(chrome), both(zoom))
        line.run(to: 10_005)
        line.record()
        line.run(to: 12_000)
        #expect(line.detection.recorded == [zoom.id])
    }

    @Test func theNoticeGoesAwayAfterLeavingWhileAVideoPlays() {
        var line = Timeline()
        line.use(both(chrome))
        line.run(to: 100)
        line.use(sound(chrome))
        line.run(to: 129.5)
        #expect(line.notice == .started(chrome))
        line.run(to: 7300)
        #expect(line.log == ["5 Google Chrome", "130 -"])
        // まだ答えていないので、また会議になれば聞く
        line.use(both(chrome))
        line.run(to: 7305)
        #expect(line.notice == .started(chrome))
    }
}

@Suite struct MeetingNoticeReviewTests {
    @Test func recordingOneOfTwoMeetingsDoesNotAskAboutTheOther() {
        var line = Timeline()
        line.use(both(zoom), both(chrome))
        line.run(to: 5)
        line.record()
        line.run(to: 10)
        line.send(.recording(.none))
        line.run(to: 100)
        #expect(line.log == ["5 Zoom", "5 -"])
    }

    @Test func appsWithoutANameCannotBeSilenced() {
        #expect(MeetingNoticeView.menu(zoom) == [.dismiss, .silence, .turnOff])
        #expect(MeetingNoticeView.menu(MeetingApp(id: "com.apple.WebKit.GPU")) == [.dismiss, .turnOff])
        #expect(MeetingNoticeView.menu(MeetingApp(id: "x", name: "")) == [.dismiss, .turnOff])
    }
}

/// Core Audio の読み取りに失敗したとき
@Suite struct AudioUseMonitorReadingTests {
    private final class Fake: Sendable {
        let list = Locked<[AudioObjectID]?>([1, 2])
        let pid = Locked<[AudioObjectID: pid_t]>([1: 101, 2: 102])
        let started = Locked<UInt64?>(7)
        let use = Locked<[AudioObjectID: (input: Bool, output: Bool)]>([1: (true, true), 2: (false, false)])
        /// nil なら、番号から作った場所
        let path = Locked<String?>(nil)
        /// 一覧を 1 回読んだ後に、これに変わる
        let nextList = Locked<[AudioObjectID]?>(nil)
        let changes = Locked<[[AppAudioUse]]>([])
        let monitor: AudioUseMonitor

        init() {
            let resolver = AudioAppResolver(bundle: { path in (path, path) }, installed: { _ in nil }, processName: { _ in nil }, running: { [] })
            let source = AudioUseMonitor.Source(list: { [list, nextList] in
                let now = list.value
                if let next = nextList.value { (list.value, nextList.value) = (next, nil) }
                return now
            }, pid: { [pid] in pid.value[$0] }, started: { [started] _ in started.value },
                                                path: { [path] pid in path.value ?? "/Applications/\(pid).app/Contents/MacOS/x" }, bundleID: { _ in "" }, use: { [use] in use.value[$0] })
            monitor = AudioUseMonitor(resolver: resolver, source: source, retries: [0.01, 0.01, 0.01], onChange: { [changes] uses in changes.withLock { $0.append(uses) } })
        }

        func read() async -> [String]? {
            await withCheckedContinuation { done in
                monitor.check { uses in done.resume(returning: uses.map(Self.text)) }
            }
        }

        /// ふだんの見張りで 1 回読み、最後に渡されたものを返す
        func watch() async -> [String]? {
            await withCheckedContinuation { done in monitor.readNow { done.resume() } }
            return changes.value.last.map(Self.text)
        }

        private static func text(_ uses: [AppAudioUse]) -> [String] { uses.map { "\($0.app.id.dropFirst(14)) \($0.input) \($0.output)" } }
    }

    /// 前の値で答えると、会議のアプリが使い始めたばかりのときに、止めてしまう
    @Test(arguments: ["使い方", "新しいプロセスの使い方", "新しいプロセスの番号", "新しいプロセスの場所", "一覧"]) func aCheckNeverGuesses(_ what: String) async {
        let fake = Fake()
        fake.use.value = [1: (false, false), 2: (false, false)]
        #expect(await fake.read() == [])
        switch what {
        case "使い方": fake.use.value[1] = nil
        case "一覧": fake.list.value = nil
        case "新しいプロセスの使い方": fake.list.value = [1, 2, 3]; fake.pid.value[3] = 103
        case "新しいプロセスの番号": fake.list.value = [1, 2, 3]; fake.use.value[3] = (true, true)
        default: fake.list.value = [1, 2, 3]; fake.pid.value[3] = 103; fake.use.value[3] = (true, true); fake.path.value = ""
        }
        #expect(await fake.read() == nil)
        // 読めるようになれば答える
        fake.path.value = nil
        fake.list.value = [1, 2, 3]
        fake.pid.value[3] = 103
        fake.use.value = [1: (false, false), 2: (false, false), 3: (true, true)]
        #expect(await fake.read() == ["103.app true true"])
    }

    /// 一瞬だけ読めないのは、プロセスが作られたり消えたりしているとき。一覧から読み直せば分かる
    @Test func aCheckTriesAgain() async {
        let fake = Fake()
        fake.list.value = [1, 2, 3]
        fake.nextList.value = [2]
        #expect(await fake.read() == [], "消えたプロセスは、終わり")
        #expect(AudioUseMonitor.retries.reduce(0, +) <= 2)
    }

    /// 始まった時刻は見分けるためのもの。ほかの利用者のプロセスでは、いつも読めない
    @Test func theStartTimeIsNotNeeded() async {
        let fake = Fake()
        fake.started.value = nil
        #expect(await fake.read() == ["101.app true true"])
    }

    /// check の返事は捨てられることがある。変わったことは、いつもの知らせでも届ける
    @Test func aCheckAlsoTellsTheChange() async {
        let fake = Fake()
        _ = await fake.read()
        _ = await fake.read()
        #expect(fake.changes.value.map { $0.map(\.input) } == [[true]])
    }

    /// ふだんの見張りでは、前の値を保つ
    @Test func watchingKeepsTheLastValue() async {
        let fake = Fake(), using = ["101.app true true"]
        #expect(await fake.watch() == using)
        fake.use.value[1] = nil
        #expect(await fake.watch() == using)
        fake.pid.value[1] = nil
        fake.started.value = nil
        #expect(await fake.watch() == using, "番号や始まった時刻が読めなくても、一覧にあれば同じプロセス")
        fake.list.value = nil
        #expect(await fake.watch() == using, "一覧が読めなければ、何も渡さない")
        fake.list.value = [2]
        #expect(await fake.watch() == [], "一覧から消えたら終わり")
    }

    @Test func aReusedNumberStartsOver() async {
        let fake = Fake()
        #expect(await fake.watch() == ["101.app true true"])
        fake.use.value[1] = nil
        fake.started.value = 8
        // 1 回目で読めないことに気付き、2 回目で一覧から読み直す
        _ = await fake.watch()
        #expect(await fake.watch() == [], "別のプロセスに、前の値を引き継がない")
    }

    @Test func aStoppedMonitorTellsItCannotRead() async {
        let fake = Fake()
        fake.monitor.stop()
        #expect(await fake.read() == nil)
    }
}
