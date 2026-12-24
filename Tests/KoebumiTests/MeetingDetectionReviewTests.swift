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

    private typealias Used = [(at: TimeInterval, uses: [AppAudioUse])]
    private struct Found {
        var stops = 0, keeps = 0
        /// 決まりを破った並びの種
        var early: [UInt64] = [], afterKeep: [UInt64] = []
    }

    /// 使い方と操作を乱数で変える。判断の中身は見ずに、渡した使い方の記録だけから、止めてはいけなかったかを調べる
    private func violations(_ count: Int, seed: UInt64) -> Found {
        var found = Found()
        let apps = [zoom, chrome, voice], waits: [TimeInterval] = [0.5, 1, 1.5, 3, 5.5, 9.5, 12, 40, 75]
        for number in 0..<UInt64(count) {
            var random = Random(state: seed &+ number)
            var line = Timeline(), used: Used = [], now = apps.map { AppAudioUse(app: $0) }
            var isRecording = false, keptAt: TimeInterval?, silenced: Set<String> = []
            for _ in 0..<60 {
                let before = line.stops.count, recorded = line.detection.recorded
                line.run(to: line.now + waits[Int(random.next() % UInt64(waits.count))])
                if line.stops.count > before, let stop = line.stops.last {
                    found.stops += 1
                    if Self.isEarly(used, recorded) { found.early.append(seed &+ number) }
                    if let keptAt, !apps.contains(where: { Self.isMeeting($0, used, from: keptAt, to: stop) }) { found.afterKeep.append(seed &+ number) }
                    (isRecording, keptAt) = (false, nil)
                }
                if random.chance(0.6) {
                    let i = Int(random.next() % 3)
                    now[i] = AppAudioUse(app: apps[i], input: random.chance(0.4), output: random.chance(0.5))
                } else if random.chance(0.4) {
                    now = apps.map { AppAudioUse(app: $0) }
                }
                line.use(now)
                used.append((line.now, now))
                if !isRecording, random.chance(0.3) {
                    line.record()
                    isRecording = true
                } else if isRecording, random.chance(0.02) {
                    line.send(.recording(.none))
                    (isRecording, keptAt) = (false, nil)
                }
                if case .ending = line.notice, random.chance(0.25) {
                    line.send(.keepRecording)
                    found.keeps += 1
                    keptAt = line.now
                }
                if random.chance(0.03) { line.send(.woke) }
                if random.chance(0.03) {
                    silenced.formSymmetricDifference([apps[Int(random.next() % 3)].id])
                    line.send(.silenced(silenced))
                }
            }
        }
        return found
    }

    /// 止めたときに、ほかのアプリがマイクを使っていたか、会議のアプリが静かになる前から音を使い続けていた
    private static func isEarly(_ used: Used, _ recorded: Set<String>) -> Bool {
        func isActive(_ use: AppAudioUse) -> Bool { use.input || use.output }
        guard let last = used.last else { return false }
        // 会議のアプリの、どれかが最後に音を使っていた区切り
        let over = used.lastIndex { $0.uses.contains { recorded.contains($0.app.id) && isActive($0) } } ?? -1
        return last.uses.contains { use in
            guard isActive(use) else { return false }
            return use.input || used.indices.dropFirst(max(over, 0)).allSatisfy { i in used[i].uses.contains { $0.app == use.app && isActive($0) } }
        }
    }

    /// from から to までに、マイクと出力を同時に 5 秒続けて使ったか。1 秒までの途切れは、続けて使っているとみなす
    private static func isMeeting(_ app: MeetingApp, _ used: Used, from: TimeInterval, to: TimeInterval) -> Bool {
        func spans(_ isOn: (AppAudioUse) -> Bool) -> [(TimeInterval, TimeInterval)] {
            var spans: [(TimeInterval, TimeInterval)] = []
            for (i, step) in used.enumerated() where step.uses.contains(where: { $0.app == app && isOn($0) }) {
                let end = i + 1 < used.count ? used[i + 1].at : to
                if let last = spans.last, step.at - last.1 <= 1 { spans[spans.count - 1].1 = end } else { spans.append((step.at, end)) }
            }
            return spans
        }
        let outputs = spans(\.output)
        return spans(\.input).contains { a in outputs.contains { b in min(a.1, b.1) - max(a.0, b.0, from) >= 5 } }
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
        if count > 1000 { print("lines \(count) stops \(stops) keeps \(keeps)") }
        #expect(stops > count / 4 && keeps > count / 4, "止まる並びと「続ける」がなければ、確かめたことにならない")
        #expect(all.flatMap(\.early).prefix(5).isEmpty)
        #expect(all.flatMap(\.afterKeep).prefix(5).isEmpty)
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
        #expect(MeetingNoticeView.menu(zoom) == [.silence, .turnOff])
        #expect(MeetingNoticeView.menu(MeetingApp(id: "com.apple.WebKit.GPU")) == [.turnOff])
        #expect(MeetingNoticeView.menu(MeetingApp(id: "x", name: "")) == [.turnOff])
    }
}

/// Core Audio の読み取りに失敗したとき
@Suite struct AudioUseMonitorReadingTests {
    private final class Fake: Sendable {
        let list = Locked<[AudioObjectID]?>([1, 2])
        let pid = Locked<[AudioObjectID: pid_t]>([1: 101, 2: 102])
        let started = Locked<UInt64?>(7)
        let use = Locked<[AudioObjectID: (input: Bool, output: Bool)]>([1: (true, true), 2: (false, false)])
        let monitor: AudioUseMonitor

        init() {
            let resolver = AudioAppResolver(bundle: { path in (path, path) }, installed: { _ in nil }, processName: { _ in nil }, running: { [] })
            let source = AudioUseMonitor.Source(list: { [list] in list.value }, pid: { [pid] in pid.value[$0] }, started: { [started] _ in started.value },
                                                path: { "/Applications/\($0).app/Contents/MacOS/x" }, bundleID: { _ in "" }, use: { [use] in use.value[$0] })
            monitor = AudioUseMonitor(resolver: resolver, source: source, onChange: { _ in })
        }

        func read() async -> [String]? {
            await withCheckedContinuation { done in
                monitor.check { uses in done.resume(returning: uses?.map { "\($0.app.id.dropFirst(14)) \($0.input) \($0.output)" }) }
            }
        }
    }

    @Test func aFailedReadKeepsTheLastValue() async {
        let fake = Fake(), using = ["101.app true true"]
        #expect(await fake.read() == using)
        fake.use.value[1] = nil
        #expect(await fake.read() == using)
        fake.pid.value[1] = nil
        fake.started.value = nil
        #expect(await fake.read() == using, "番号や始まった時刻が読めなくても、一覧にあれば同じプロセス")
        fake.list.value = nil
        #expect(await fake.read() == nil, "一覧が読めなければ、何も渡さない")
        fake.list.value = [1, 2]
        #expect(await fake.read() == using)
        fake.list.value = [2]
        #expect(await fake.read() == [], "一覧から消えたら終わり")
    }

    @Test func aReusedNumberStartsOver() async {
        let fake = Fake()
        #expect(await fake.read() == ["101.app true true"])
        fake.use.value[1] = nil
        fake.started.value = 8
        #expect(await fake.read() == [], "別のプロセスに、前の値を引き継がない")
    }

    @Test func aStoppedMonitorTellsItCannotRead() async {
        let fake = Fake()
        fake.monitor.stop()
        #expect(await fake.read() == nil)
    }
}
