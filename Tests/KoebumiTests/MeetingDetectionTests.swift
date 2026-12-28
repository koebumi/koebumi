import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Koebumi

let zoom = MeetingApp(id: "us.zoom.xos", name: "Zoom")
let chrome = MeetingApp(id: "com.google.Chrome", name: "Google Chrome")

func both(_ app: MeetingApp) -> AppAudioUse { AppAudioUse(app: app, input: true, output: true) }
func mic(_ app: MeetingApp) -> AppAudioUse { AppAudioUse(app: app, input: true) }
func sound(_ app: MeetingApp) -> AppAudioUse { AppAudioUse(app: app, output: true) }

/// 作った時刻の並びで動かす。本物と同じように、判断が返した時刻ごとに tick を渡す
struct Timeline {
    var detection = MeetingDetection()
    private(set) var now: TimeInterval = 0
    private(set) var notice: MeetingDetection.Notice?
    private(set) var stops: [TimeInterval] = []
    /// 知らせが変わった時刻
    private(set) var log: [String] = []
    /// 止める前の読み直しに失敗する
    var failsToCheck = false
    private(set) var failedChecks: [TimeInterval] = []
    private var next: TimeInterval?
    private var uses: [AppAudioUse] = []

    mutating func send(_ event: MeetingDetection.Event) {
        let decision = detection.handle(event, at: now)
        if decision.notice != notice {
            switch decision.notice {
            case .started(let app): log.append("\(Int(now)) \(app.name ?? "?")")
            case .ending(let at): log.append("\(Int(now)) end@\(Int(at))")
            case nil: log.append("\(Int(now)) -")
            }
        }
        notice = decision.notice
        next = decision.next
        // 本物と同じように、止める前に読み直した結果を渡す
        if decision.needsCheck {
            if failsToCheck { failedChecks.append(now) }
            send(.checked(failsToCheck ? nil : uses))
        }
        // 本物では、止めるとその場で「録音していない」が届く
        if decision.stops {
            stops.append(now)
            send(.recording(.none))
        }
    }

    mutating func use(_ uses: AppAudioUse...) { use(uses) }

    mutating func use(_ uses: [AppAudioUse]) {
        self.uses = uses
        send(.use(uses))
    }

    mutating func run(to time: TimeInterval) {
        var turns = 0
        while let next, next <= time {
            now = max(now, next)
            send(.tick)
            turns += 1
            precondition(turns < 100, "同じ時刻を待ち続けている")
        }
        now = time
    }

    /// 時計だけを進める。スリープや、処理が遅れたとき
    mutating func skip(to time: TimeInterval) { now = time }

    mutating func record() {
        send(.record)
        send(.recording(.preparing))
        send(.recording(.online))
    }
}

@Suite struct MeetingStartTests {
    @Test func asksAfterFiveSecondsOfBoth() {
        var line = Timeline()
        line.use(both(zoom))
        line.run(to: 4.9)
        #expect(line.notice == nil)
        line.run(to: 5)
        #expect(line.notice == .started(zoom))
    }

    @Test func ignoresShortOrOneSidedUse() {
        var short = Timeline()
        short.use(both(zoom))
        short.run(to: 4.5)
        short.use()
        short.run(to: 60)
        #expect(short.log.isEmpty, "5 秒に満たない")

        for use in [mic(zoom), sound(zoom)] {
            var line = Timeline()
            line.use(use)
            line.run(to: 600)
            #expect(line.log.isEmpty)
        }

        // マイクを使う前に鳴っていた音は数えない
        var before = Timeline()
        before.use(sound(zoom))
        before.run(to: 10)
        before.use()
        before.run(to: 12)
        before.use(mic(zoom))
        before.run(to: 60)
        #expect(before.log.isEmpty)

        // 別々のアプリのマイクと出力は、合わせない
        var apart = Timeline()
        apart.use(mic(zoom), sound(chrome))
        apart.run(to: 60)
        #expect(apart.log.isEmpty)
    }

    /// 待合の画面ではマイクだけを使い、入ると音が鳴る
    @Test func asksWhenSoundStartsLater() {
        var line = Timeline()
        line.use(mic(zoom))
        line.run(to: 30)
        line.use(both(zoom))
        line.run(to: 34.5)
        #expect(line.notice == nil)
        line.run(to: 35)
        #expect(line.notice == .started(zoom), "同時に使った時間だけを数える")
    }

    @Test func aBlipDoesNotRestartTheCountButAGapDoes() {
        func after(gap: TimeInterval, _ left: AppAudioUse = sound(zoom)) -> Timeline {
            var line = Timeline()
            line.use(both(zoom))
            line.run(to: 3)
            line.use(left)
            line.run(to: 3 + gap)
            line.use(both(zoom))
            line.run(to: 5)
            return line
        }
        #expect(after(gap: 0.8).notice == .started(zoom))
        #expect(after(gap: 1.2).notice == nil)
        #expect(after(gap: 0.8, mic(zoom)).notice == .started(zoom), "出力の途切れも同じ")
        #expect(after(gap: 1.2, mic(zoom)).notice == nil)
        // 途切れている間に 5 秒が来ても、放したままなら出さない
        var line = Timeline()
        line.use(both(zoom))
        line.run(to: 4.8)
        line.use(sound(zoom))
        line.run(to: 5.3)
        #expect(line.notice == nil)
        line.use(both(zoom))
        #expect(line.notice == .started(zoom))
    }

    @Test func asksOncePerCall() {
        var line = Timeline()
        line.use(both(zoom))
        line.run(to: 5)
        line.send(.dismiss)
        // 通話の途中で、短く放すのを繰り返しても、同じ通話とみなす
        for time in stride(from: 10.0, to: 100, by: 10) {
            line.run(to: time)
            line.use()
            line.run(to: time + 9)
            line.use(both(zoom))
        }
        #expect(line.notice == nil && line.log == ["5 Zoom", "5 -"])
        line.run(to: 100)
        line.use()
        line.run(to: 111)
        line.use(both(zoom))
        line.run(to: 116)
        #expect(line.notice == .started(zoom), "次の通話では、また聞く")
    }

    @Test func theNoticeGoesAwayWithTheCall() {
        var line = Timeline()
        line.use(both(zoom))
        line.run(to: 20)
        line.use()
        line.run(to: 29)
        #expect(line.notice == .started(zoom))
        line.run(to: 30)
        #expect(line.notice == nil)
    }

    @Test func waitsForDictationToEnd() {
        var line = Timeline()
        line.send(.dictating(true))
        line.use(both(zoom))
        line.run(to: 20)
        #expect(line.notice == nil)
        line.send(.dictating(false))
        #expect(line.notice == .started(zoom))
        // 出た後に話し始めても、消さない
        line.send(.dictating(true))
        #expect(line.notice == .started(zoom))

        // 待っている間に終わった通話は知らせない
        var over = Timeline()
        over.send(.dictating(true))
        over.use(both(zoom))
        over.run(to: 20)
        over.use()
        over.run(to: 40)
        over.send(.dictating(false))
        #expect(over.log.isEmpty)
    }

    @Test(arguments: [MeetingDetection.Recording.preparing, .online, .inPerson]) func neverAsksWhileRecording(_ recording: MeetingDetection.Recording) {
        var line = Timeline()
        line.send(.recording(recording))
        line.use(both(zoom))
        line.run(to: 60)
        #expect(line.notice == nil)

        var shown = Timeline()
        shown.use(both(zoom))
        shown.run(to: 5)
        shown.send(.recording(recording))
        #expect(shown.notice == nil, "自分で始めたら消す")
    }

    @Test func aRecordedCallIsNotAskedAboutAgain() {
        var line = Timeline()
        line.use(both(zoom))
        line.run(to: 5)
        line.record()
        line.run(to: 60)
        line.send(.recording(.none))
        line.run(to: 600)
        #expect(line.notice == nil && line.log == ["5 Zoom", "5 -"])

        // 手で始めた録音でも同じ
        var manual = Timeline()
        manual.send(.recording(.online))
        manual.use(both(zoom))
        manual.run(to: 60)
        manual.send(.recording(.none))
        manual.run(to: 600)
        #expect(manual.log.isEmpty)
    }

    @Test func silencedAppsAreNotAskedAbout() {
        var line = Timeline()
        line.send(.silenced([zoom.id]))
        line.use(both(zoom))
        line.run(to: 10)
        #expect(line.notice == nil)
        line.use(both(zoom), both(chrome))
        line.run(to: 15)
        #expect(line.notice == .started(chrome))
        line.send(.silenced([zoom.id, chrome.id]))
        #expect(line.notice == nil, "出ている知らせも消す")
    }

    @Test func twoAppsAreAskedOneAtATime() {
        var line = Timeline()
        line.use(both(zoom), both(chrome))
        line.run(to: 5)
        #expect(line.notice == .started(zoom))
        line.send(.dismiss)
        #expect(line.notice == .started(chrome))
        line.send(.dismiss)
        line.run(to: 60)
        #expect(line.notice == nil)

        // 続けて使う
        var next = Timeline()
        next.use(both(zoom))
        next.run(to: 20)
        next.use(both(chrome))
        next.run(to: 60)
        #expect(next.log == ["5 Zoom", "30 Google Chrome"])
    }

    /// スリープの前の 3 秒と、戻った後の 2 秒をつながない
    @Test func sleepDoesNotJoinTheTimeBeforeAndAfter() {
        var line = Timeline()
        line.use(both(zoom))
        line.run(to: 3)
        line.send(.woke)
        line.run(to: 7.9)
        #expect(line.notice == nil)
        line.run(to: 8)
        #expect(line.notice == .started(zoom))

        // 放した直後に眠り、戻ってすぐ使い直しても、数え始める
        var released = Timeline()
        released.use(both(zoom))
        released.run(to: 3)
        released.use(sound(zoom))
        released.send(.woke)
        released.use(both(zoom))
        released.run(to: 8)
        #expect(released.notice == .started(zoom))
    }
}

@Suite struct MeetingEndTests {
    /// Zoom の会議を、5 秒から録音している
    private func recordingZoom() -> Timeline {
        var line = Timeline()
        line.use(both(zoom))
        line.run(to: 5)
        line.record()
        line.run(to: 100)
        return line
    }

    @Test func stopsSixtySecondsAfterTheNotice() {
        var line = recordingZoom()
        line.use()
        line.run(to: 109.9)
        #expect(line.notice == nil)
        line.run(to: 110)
        #expect(line.notice == .ending(at: 170))
        line.run(to: 169.9)
        #expect(line.stops.isEmpty)
        line.run(to: 1000)
        #expect(line.stops == [170] && line.notice == nil)
    }

    /// ミュートでマイクだけを放す。相手が黙って、出力が止まる
    @Test func oneSideIsEnoughToKeepGoing() {
        for use in [mic(zoom), sound(zoom)] {
            var line = recordingZoom()
            line.use(use)
            line.run(to: 1000)
            #expect(line.notice == nil && line.stops.isEmpty)
        }
    }

    @Test func soundCancelsTheCountdown() {
        var line = recordingZoom()
        line.use()
        line.run(to: 165)
        line.use(sound(zoom))
        #expect(line.notice == nil)
        line.run(to: 166)
        line.use()
        line.run(to: 176)
        #expect(line.notice == .ending(at: 236), "また 10 秒使わなければ、60 秒から数え直す")
    }

    /// 止める時刻に遅れて呼ばれても、そのときアプリが音を使っていれば止めない
    @Test func aLateReturnStillCancels() {
        var line = recordingZoom()
        line.use()
        line.run(to: 160)
        line.skip(to: 171)
        line.use(both(zoom))
        #expect(line.stops.isEmpty && line.notice == nil)
    }

    @Test func keepWaitsForTheNextUse() {
        var line = recordingZoom()
        line.use()
        line.run(to: 120)
        line.send(.keepRecording)
        #expect(line.notice == nil)
        line.run(to: 1000)
        #expect(line.notice == nil && line.stops.isEmpty)
        line.use(both(zoom))
        line.run(to: 1004)
        line.use()
        line.run(to: 1100)
        #expect(line.notice == nil, "まだ会議とみなせない")
        line.use(both(zoom))
        line.run(to: 1105)
        line.use()
        line.run(to: 1115)
        #expect(line.notice == .ending(at: 1175))
    }

    @Test func aManualRecordingFollowsTheAppInUse() {
        // 始めたときに、もう会議だった
        var before = Timeline()
        before.use(both(zoom))
        before.run(to: 5)
        before.send(.dismiss)
        before.send(.recording(.online))
        before.run(to: 50)
        before.use()
        before.run(to: 60)
        #expect(before.notice == .ending(at: 120))

        // 録音中に会議が始まった
        var during = Timeline()
        during.send(.recording(.online))
        during.run(to: 100)
        #expect(during.notice == nil)
        during.use(both(zoom))
        during.run(to: 200)
        during.use()
        during.run(to: 210)
        #expect(during.notice == .ending(at: 270))

        // 会議とみなせるアプリがなければ、終わりは決めない
        var none = Timeline()
        none.send(.recording(.online))
        none.use(sound(chrome))
        none.run(to: 100)
        none.use()
        none.run(to: 1000)
        #expect(none.log.isEmpty && none.stops.isEmpty)
    }

    @Test func inPersonMeetingsAreNeverStopped() {
        var line = Timeline()
        line.use(both(zoom))
        line.run(to: 5)
        line.send(.recording(.inPerson))
        line.run(to: 50)
        line.use()
        line.run(to: 1000)
        #expect(line.notice == nil && line.stops.isEmpty)
    }

    @Test func twoAppsEndTogether() {
        var line = recordingZoom()
        line.use(both(zoom), both(chrome))
        line.run(to: 110)
        line.use(both(chrome))
        line.run(to: 300)
        #expect(line.notice == nil, "もう 1 つの会議が続いている")
        line.use()
        line.run(to: 310)
        #expect(line.notice == .ending(at: 370))
    }

    /// 前の会議が終わってすぐ、別のアプリで次の会議に入る
    @Test func theNextMeetingInAnotherAppCancelsTheCountdown() {
        var line = recordingZoom()
        line.use()
        line.run(to: 169)
        // 5 秒たつのを待たずに、マイクを使っただけで取り消す
        line.use(mic(chrome))
        #expect(line.notice == nil)
        line.use(both(chrome))
        line.run(to: 300)
        #expect(line.stops.isEmpty && line.notice == nil)
    }

    @Test func aSilencedAppAloneNeverStopsTheRecording() {
        var line = Timeline()
        line.send(.silenced([chrome.id]))
        line.send(.recording(.online))
        line.use(both(chrome))
        line.run(to: 100)
        line.use()
        line.run(to: 1000)
        #expect(line.log.isEmpty && line.stops.isEmpty)
    }

    @Test func stoppingByHandDuringTheCountdown() {
        var line = recordingZoom()
        line.use()
        line.run(to: 120)
        line.send(.recording(.none))
        #expect(line.notice == nil)
        // すぐに別の録音を始めても、前のカウントダウンで止めない
        line.send(.recording(.preparing))
        line.send(.recording(.online))
        line.run(to: 1000)
        #expect(line.stops.isEmpty && line.notice == nil)
    }

    /// 許可を待つ間などに、会議が先に終わった。数えるのは、録音が始まってから
    @Test func theCallEndsWhilePreparing() {
        var line = Timeline()
        line.use(both(zoom))
        line.run(to: 5)
        line.send(.record)
        line.send(.recording(.preparing))
        line.use()
        line.run(to: 50)
        #expect(line.notice == nil)
        line.send(.recording(.online))
        line.run(to: 60)
        #expect(line.notice == .ending(at: 120))
    }

    @Test func sleepIsNotCountedAsQuiet() {
        // 8 秒使わずに眠り、戻ってから使い直すまでに 4 秒かかる
        var line = recordingZoom()
        line.use()
        line.run(to: 108)
        line.send(.woke)
        line.run(to: 112)
        #expect(line.notice == nil)
        line.use(both(zoom))
        line.run(to: 200)
        #expect(line.notice == nil)

        // カウントダウンの途中で眠ったら、10 秒から数え直す
        var counting = recordingZoom()
        counting.use()
        counting.run(to: 165)
        counting.send(.woke)
        #expect(counting.notice == nil)
        counting.run(to: 175)
        #expect(counting.notice == .ending(at: 235))
    }
}

@Suite struct AudioAppResolverTests {
    private let resolver = AudioAppResolver(
        bundle: { path in
            ["/Applications/Google Chrome.app": ("com.google.Chrome", "Google Chrome"), "/Applications/zoom.us.app": ("us.zoom.xos", "zoom.us"),
             "/Applications/Nameless.app": ("com.example.nameless", nil), "/Applications/Example.app": ("com.example.App", "Example")][path]
        },
        installed: { $0 == "com.example.App" ? "/Applications/Example.app" : nil },
        processName: { [1: "Safari Graphics and Media", 2: "Notes Pro Graphics and Media", 3: "??"][$0] },
        running: { [MeetingApp(id: "com.apple.Safari", name: "Safari"), MeetingApp(id: "n", name: "Notes"), MeetingApp(id: "np", name: "Notes Pro"), MeetingApp(id: "x", name: "")] })

    @Test func helpersBelongToTheirApp() {
        func app(_ path: String, _ id: String, pid: pid_t = 9) -> MeetingApp { resolver.app(pid: pid, path: path, bundleID: id) }
        let helper = "/Applications/Google Chrome.app/Contents/Frameworks/Google Chrome Framework.framework/Versions/1/Helpers/Google Chrome Helper.app/Contents/MacOS/Google Chrome Helper"
        #expect(app(helper, "com.google.Chrome.helper") == chrome)
        #expect(app("/Applications/zoom.us.app/Contents/MacOS/zoom.us", "us.zoom.xos") == zoom)
        #expect(app("/opt/example/helper", "com.example.App.helper.Renderer") == MeetingApp(id: "com.example.App", name: "Example"))
        #expect(app("/opt/other/helper", "com.other.helper") == MeetingApp(id: "com.other.helper"))
        #expect(app("/Applications/Nameless.app/Contents/MacOS/x", "com.example.nameless").name == nil)
        #expect(app("/usr/libexec/avconferenced", "com.apple.avconferenced").name == "FaceTime")
        #expect(app("", "com.apple.WebKit.GPU", pid: 1).id == "com.apple.Safari")
        #expect(app("", "com.apple.WebKit.GPU", pid: 2).id == "np")
        #expect(app("", "com.apple.WebKit.GPU", pid: 3) == MeetingApp(id: "com.apple.WebKit.GPU"))
    }

    @Test func systemPartsAndKoebumiAreNotWatched() {
        func isWatched(_ path: String, _ id: String = "", pid: pid_t = 9) -> Bool { AudioAppResolver.isWatched(pid: pid, path: path, bundleID: id) }
        #expect(isWatched("/Applications/zoom.us.app/Contents/MacOS/zoom.us", "us.zoom.xos"))
        #expect(isWatched("/System/Applications/FaceTime.app/Contents/MacOS/FaceTime", "com.apple.FaceTime"))
        #expect(isWatched("/System/Volumes/Preboot/Cryptexes/OS/System/Library/Frameworks/WebKit.framework/GPU", "com.apple.WebKit.GPU"))
        #expect(isWatched("/usr/libexec/avconferenced", "com.apple.avconferenced"))
        #expect(!isWatched("/System/Library/CoreServices/Siri.app/Contents/MacOS/Siri", "com.apple.Siri"))
        #expect(!isWatched("/System/Library/PrivateFrameworks/CoreSpeech.framework/corespeechd", "com.apple.CoreSpeech"))
        #expect(!isWatched("/opt/homebrew/bin/sox"))
        #expect(!isWatched("/x/Devices/CoreSimulator/Devices/1/Example.app/Example", "com.example"))
        #expect(!isWatched("/Applications/Koebumi.app/Contents/MacOS/Koebumi", "io.github.koebumi.Koebumi"))
        #expect(!isWatched("/somewhere/.build/debug/Koebumi"))
        #expect(!isWatched("/Applications/zoom.us.app/Contents/MacOS/zoom.us", pid: getpid()))
    }

    /// 番号が使い回されても、始まった時刻で見分ける
    @Test func reusedNumbersAreDifferentProcesses() {
        #expect(AudioUseMonitor.Process(object: 100, pid: 500, started: 1) != AudioUseMonitor.Process(object: 100, pid: 500, started: 2))
        #expect((AudioAppResolver.started(getpid()) ?? 0) > 0)
        #expect(AudioAppResolver.path(getpid()).hasPrefix("/"))
    }
}

// MARK: - 本物の MeetingController とつなぐ

private final class SilentCapture: MeetingCapture, @unchecked Sendable {
    var now: TimeInterval { 5 }
    var isOtherAppPlaying: Bool { false }
    func selectMicrophone(_ uid: String?) {}
    func start(_ kind: Meeting.Kind, deliver: @escaping @Sendable (MeetingChannel, [Float], TimeInterval) -> Void) async throws {}
    func stop() async {}
}

private final class FakeMonitor: AudioUseMonitoring, @unchecked Sendable {
    let onChange: @Sendable ([AppAudioUse]) -> Void
    let isRunning = Locked(false)
    init(_ onChange: @escaping @Sendable ([AppAudioUse]) -> Void) { self.onChange = onChange }
    func start() { isRunning.value = true }
    func stop() { isRunning.value = false }
    /// 止める直前に読んだことにする値
    let checked = Locked<[AppAudioUse]?>([])
    let checks = Locked(0)
    /// true にすると返事をためておき、古いものから answer で返す
    let holdsAnswers = Locked(false)
    private let held = Locked<[@Sendable ([AppAudioUse]?) -> Void]>([])
    func answer(_ uses: [AppAudioUse]?) {
        held.withLock { $0.removeFirst() }(uses)
    }
    func check(_ done: @escaping @Sendable ([AppAudioUse]?) -> Void) {
        checks.withLock { $0 += 1 }
        if holdsAnswers.value { held.withLock { $0.append(done) } } else { done(checked.value) }
    }
}

@MainActor
@Suite(.serialized) struct MeetingDetectorTests {
    init() { TestHome.use() }

    @MainActor
    private final class Bench {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("koebumi-detect-\(UUID().uuidString)", isDirectory: true)
        let settings = SettingsStore(preview: AppSettings())
        let store: MeetingStore
        let dictation = DictationController()
        var allowsMicrophone = true
        var now: TimeInterval = 1000
        var monitors: [FakeMonitor] = []
        var finished: [UUID] = []
        private(set) var controller: MeetingController!
        private(set) var detector: MeetingDetector!

        init() {
            store = MeetingStore(root: root)
            var dependencies = MeetingController.Dependencies()
            dependencies.store = { [store] in store }
            dependencies.settings = { [settings] in settings }
            dependencies.makeCapture = { SilentCapture() }
            dependencies.obstacle = { _ in nil }
            dependencies.transcriber = { _ in FileTranscriber(recognize: { _ in .text("") }) }
            dependencies.isDictating = { false }
            dependencies.requestMicrophone = { [unowned self] in allowsMicrophone }
            dependencies.freeSpace = { _ in 10_000_000_000 }
            dependencies.onFinished = { [unowned self] id, _ in finished.append(id) }
            controller = MeetingController(dependencies)
            var detecting = MeetingDetector.Dependencies()
            detecting.now = { [unowned self] in now }
            detecting.checkLimit = 0.2
            detecting.makeMonitor = { [unowned self] onChange in
                let monitor = FakeMonitor(onChange)
                monitors.append(monitor)
                return monitor
            }
            detector = MeetingDetector(controller: controller, settings: settings, dictation: dictation.$phase, detecting)
        }

        deinit { try? FileManager.default.removeItem(at: root) }

        func pass(_ seconds: TimeInterval) {
            now += seconds
            detector.send(.tick)
        }

        func use(_ uses: AppAudioUse...) async {
            monitors.last?.onChange(uses)
            // 本物と同じように、メインキューを 1 回通る
            await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
        }

        func wait(_ condition: () -> Bool) async -> Bool {
            for _ in 0..<500 where !condition() { try? await Task.sleep(for: .milliseconds(10)) }
            return condition()
        }
    }

    @Test func recordsAndStopsLikeAManualRecording() async throws {
        let bench = Bench()
        await bench.use(both(zoom))
        bench.pass(5)
        #expect(bench.detector.notice == .started(zoom))
        bench.detector.record()
        #expect(bench.detector.notice == nil)
        #expect(await bench.wait { bench.controller.phase == .recording })
        let id = try #require(bench.controller.meetingID)
        #expect(bench.store.meeting(id)?.kind == .online)
        await bench.use()
        bench.pass(10)
        guard case .ending(let end) = bench.detector.notice else { Issue.record("終わりを知らせていない"); return }
        #expect(abs(end.timeIntervalSinceNow - 60) < 2)
        bench.pass(59)
        #expect(bench.controller.phase == .recording)
        bench.pass(1)
        #expect(await bench.wait { bench.controller.phase == .idle })
        #expect(bench.detector.notice == nil && bench.monitors[0].checks.value == 1)
        await bench.controller.finishWork(id)
        #expect(bench.finished == [id])
        #expect(bench.controller.stopReason == t("会議が終わったようなので、録音を止めました。", "Recording stopped because the meeting seems to be over."))
    }

    @Test func aFailureShowsTheUsualReason() async {
        let bench = Bench()
        bench.allowsMicrophone = false
        await bench.use(both(zoom))
        bench.pass(5)
        bench.detector.record()
        #expect(await bench.wait { bench.controller.startError != nil })
        bench.pass(20)
        #expect(bench.controller.phase == .idle && bench.detector.notice == nil, "同じ通話では、もう聞かない")
    }

    @Test func buttonsChangeTheSettings() async {
        let bench = Bench()
        await bench.use(both(zoom))
        bench.pass(5)
        bench.detector.silence(zoom)
        #expect(bench.detector.notice == nil && bench.settings.settings.silencedMeetingApps == [zoom.id: "Zoom"])
        await bench.use(both(zoom), both(chrome))
        bench.pass(5)
        #expect(bench.detector.notice == .started(chrome))
        bench.detector.turnOff()
        #expect(bench.detector.notice == nil && !bench.settings.settings.detectMeetings)
        #expect(bench.monitors.map(\.isRunning.value) == [false], "見張りも止める")

        bench.settings.settings.detectMeetings = true
        #expect(bench.monitors.map(\.isRunning.value) == [false, true])
        // 前の見張りから遅れて届いたものは使わない
        bench.monitors[0].onChange([both(chrome)])
        await bench.use()
        bench.pass(5)
        #expect(bench.detector.notice == nil)
        await bench.use(both(zoom))
        bench.pass(5)
        #expect(bench.detector.notice == nil, "入れ直しても、聞かないアプリは覚えている")
    }

    @Test func turningOffDuringTheCountdownKeepsRecording() async throws {
        let bench = Bench()
        bench.controller.start(.online)
        #expect(await bench.wait { bench.controller.phase == .recording })
        await bench.use(both(zoom))
        bench.pass(5)
        await bench.use()
        bench.pass(10)
        #expect(bench.detector.notice != nil)
        bench.settings.settings.detectMeetings = false
        #expect(bench.detector.notice == nil)
        bench.pass(100)
        #expect(bench.controller.phase == .recording)
        // 入れ直すと、録音中だと分かっている
        bench.settings.settings.detectMeetings = true
        await bench.use(both(chrome))
        bench.pass(5)
        #expect(bench.detector.notice == nil)
        await bench.use()
        bench.pass(10)
        #expect(bench.detector.notice != nil)
        let id = try #require(bench.controller.meetingID)
        bench.detector.stopNow()
        #expect(bench.controller.phase == .idle && bench.detector.notice == nil)
        await bench.controller.finishWork(id)
        #expect(bench.finished == [id] && bench.controller.stopReason == nil, "自分で止めたときは、理由を出さない")
    }

    /// 知らせが届いていなくても、止める直前に読み直して気付く。読めなければ止めない
    @Test(arguments: [[both(zoom)], nil]) func theLastCheckCanKeepRecording(_ found: [AppAudioUse]?) async throws {
        let bench = Bench()
        bench.controller.start(.online)
        #expect(await bench.wait { bench.controller.phase == .recording })
        await bench.use(both(zoom))
        bench.pass(5)
        await bench.use()
        bench.pass(10)
        bench.monitors[0].checked.value = found
        #expect(bench.detector.isEnding, "メニューの「録音を続ける」を出す")
        bench.pass(60)
        #expect(bench.monitors[0].checks.value == 1)
        #expect(await bench.wait { bench.detector.notice == nil })
        #expect(bench.controller.phase == .recording)
        bench.pass(9)
        #expect(bench.detector.notice == nil)
        bench.controller.stop()
    }

    /// 返事が来なければ、読めなかったとみなす。後から届いた返事では止めない
    @Test func aLateAnswerIsThrownAway() async throws {
        let bench = Bench()
        bench.controller.start(.online)
        #expect(await bench.wait { bench.controller.phase == .recording })
        await bench.use(both(zoom))
        bench.pass(5)
        await bench.use()
        bench.pass(10)
        bench.monitors[0].holdsAnswers.value = true
        bench.pass(60)
        #expect(bench.detector.isEnding && bench.monitors[0].checks.value == 1)
        #expect(await bench.wait { bench.detector.notice == nil })
        // 次の会議の後の、別の読み直しを待っているときに、前の返事が届く
        await bench.use(both(zoom))
        bench.pass(5)
        await bench.use()
        bench.pass(10)
        bench.pass(60)
        #expect(bench.detector.isEnding && bench.monitors[0].checks.value == 2)
        bench.monitors[0].answer([])
        #expect(await bench.wait { bench.detector.notice == nil })
        #expect(bench.controller.phase == .recording)
        bench.controller.stop()
    }

    @Test func inPersonMeetingsAreLeftAlone() async throws {
        let bench = Bench()
        await bench.use(both(zoom))
        bench.controller.start(.inPerson)
        #expect(await bench.wait { bench.controller.phase == .recording })
        bench.pass(20)
        await bench.use()
        bench.pass(200)
        #expect(bench.detector.notice == nil && bench.controller.phase == .recording)
        let id = try #require(bench.controller.meetingID)
        bench.controller.stop()
        await bench.controller.finishWork(id)
    }

    @Test func theTimerRunsByItself() async {
        let bench = Bench()
        bench.now = ProcessInfo.processInfo.systemUptime
        await bench.use(both(zoom))
        // 5 秒を待たずに済むように、4.8 秒前から使っていたことにする
        bench.now += 4.8
        bench.detector.send(.tick)
        #expect(bench.detector.notice == nil)
        bench.now += 0.3
        #expect(await bench.wait { bench.detector.notice == .started(zoom) })
    }

    // MARK: 窓

    @Test func theNoticeNeverTakesFocusAndLeavesTheIndicatorVisible() async throws {
        guard let screen = NSScreen.main?.visibleFrame else { return }
        let bench = Bench()
        let indicator = FloatingPanel()
        let notice = MeetingNoticeController(detector: bench.detector, settings: bench.settings, avoiding: [indicator], .init(others: { [] }, pointer: { away }))
        defer {
            notice.panel.orderOut(nil)
            indicator.orderOut(nil)
        }
        #expect(!notice.panel.isVisible)
        await bench.use(both(zoom))
        bench.pass(5)
        #expect(await bench.wait { notice.panel.isVisible && notice.panel.alphaValue == 1 })
        #expect(!notice.panel.isKeyWindow && !notice.panel.canBecomeKey && notice.panel.sharingType == .none)
        // 見える端は、画面の右と上から 16pt。画面の端が 0.5pt の位置にあると、窓は 1pt 単位に丸まる
        let visible = notice.panel.screen?.visibleFrame ?? screen, body = MeetingNoticePlacement.body(of: notice.panel.frame)
        #expect(abs(body.maxX - visible.maxX + 16) <= 0.5 && abs(body.maxY - visible.maxY + 16) <= 0.5 && body.size == CGSize(width: 380, height: 64))
        // 同じ場所に、録音中の小さな窓が後から出る
        indicator.setFrame(CGRect(x: visible.maxX - 40, y: body.minY, width: 36, height: 80), display: false)
        indicator.orderFrontRegardless()
        #expect(await bench.wait { !notice.panel.frame.intersects(indicator.frame) })
        bench.detector.dismiss()
        #expect(await bench.wait { !notice.panel.isVisible })
    }

    /// どの知らせにも重ならない所にある、ポインタ
    private let away = CGPoint(x: -99999, y: -99999)

    @Test func theNoticeMakesWayForNoticesOfOtherApps() async throws {
        guard NSScreen.main != nil else { return }
        final class Outside {
            var frames: [CGRect] = [], pointer = CGPoint(x: -99999, y: -99999), reads = 0
        }
        let bench = Bench(), outside = Outside()
        let notice = MeetingNoticeController(detector: bench.detector, settings: bench.settings, avoiding: [], .init(
            others: { outside.reads += 1; return outside.frames }, pointer: { outside.pointer }, isButtonDown: { false }, interval: 0.02))
        defer { notice.panel.orderOut(nil) }
        await bench.use(both(zoom))
        bench.pass(5)
        #expect(await bench.wait { notice.panel.isVisible })
        let first = notice.panel.frame, body = MeetingNoticePlacement.body(of: first)
        // ポインタが載っている間は動かさず、離れたら下へよける
        outside.pointer = CGPoint(x: body.midX, y: body.midY)
        outside.frames = [body]
        let before = outside.reads
        try await Task.sleep(for: .milliseconds(150))
        #expect(notice.panel.frame == first && outside.reads == before)
        outside.pointer = away
        #expect(await bench.wait { notice.panel.frame.maxY < first.maxY })
        let lowered = notice.panel.frame
        #expect(MeetingNoticePlacement.body(of: lowered).maxY == body.minY - 8 && lowered.minX == first.minX)
        // 相手が消えても戻さない。画面の並びが変わって置き直しても、同じ所に置く
        outside.frames = []
        let reads = outside.reads
        NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
        #expect(await bench.wait { outside.reads > reads + 3 })
        #expect(notice.panel.frame == lowered)
        // 消えたら見直しも止め、次の知らせは元の所に出す
        bench.detector.dismiss()
        #expect(await bench.wait { !notice.panel.isVisible })
        #expect(!notice.isWatching)
        let stopped = outside.reads
        try await Task.sleep(for: .milliseconds(100))
        #expect(outside.reads == stopped)
        await bench.use()
        bench.pass(200)
        await bench.use(both(zoom))
        bench.pass(5)
        #expect(await bench.wait { notice.panel.isVisible })
        #expect(notice.panel.frame == first)
    }

    /// ポインタを載せている間に Koebumi の窓が閉じても、動かさない。離れてから、1 回だけ動かす
    @Test(arguments: [false, true]) func aNoticeUnderThePointerDoesNotRunAway(_ isDragged: Bool) async throws {
        guard let screen = NSScreen.main?.visibleFrame else { return }
        final class Outside { var frames: [CGRect] = [], pointer = CGPoint(x: -99999, y: -99999) }
        let bench = Bench(), outside = Outside(), window = FloatingPanel()
        let notice = MeetingNoticeController(detector: bench.detector, settings: bench.settings, avoiding: [window], .init(
            others: { outside.frames }, pointer: { outside.pointer }, isButtonDown: { false }, interval: 0.02))
        defer {
            notice.panel.orderOut(nil)
            window.orderOut(nil)
        }
        await bench.use(both(zoom))
        bench.pass(5)
        #expect(await bench.wait { notice.panel.isVisible })
        let corner = notice.panel.frame
        if isDragged { (notice.panel.contentView as? FirstMouseHostingView<MeetingNoticeView>)?.rootView.actions.moved() }
        // 右上に会議の窓が開き、知らせは下へよける
        window.setFrame(CGRect(x: screen.maxX - 420, y: corner.minY - 200, width: 400, height: 300), display: false)
        window.orderFrontRegardless()
        #expect(await bench.wait { !notice.panel.frame.intersects(window.frame) })
        let low = notice.panel.frame
        outside.pointer = CGPoint(x: low.midX, y: low.midY)
        let granola = MeetingNoticePlacement.body(of: corner)
        outside.frames = [granola]
        var places: [CGRect] = []
        let moves = NotificationCenter.default.addObserver(forName: NSWindow.didMoveNotification, object: notice.panel, queue: nil) { [panel = notice.panel] _ in
            MainActor.assumeIsolated { places.append(panel.frame) }
        }
        defer { NotificationCenter.default.removeObserver(moves) }
        window.orderOut(nil)
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
        try await Task.sleep(for: .milliseconds(150))
        #expect(notice.panel.frame == low && places.isEmpty)
        outside.pointer = away
        #expect(await bench.wait { notice.panel.frame != low })
        try await Task.sleep(for: .milliseconds(100))
        #expect(places.count == 1, "\(places)")
        // 置いた所なら、そこへ戻す。そうでなければ、右上の知らせのすぐ下へ動かす
        if isDragged {
            #expect(notice.panel.frame == corner && !notice.isWatching)
        } else {
            #expect(MeetingNoticePlacement.body(of: notice.panel.frame).maxY == granola.minY - 8)
        }
    }

    @Test func aHeldNoticeStillLeavesTheScreenEdgeAndOurWindows() {
        let screen = CGRect(x: 0, y: 0, width: 1440, height: 800), size = CGSize(width: 404, height: 88), frame = CGRect(x: 500, y: 400, width: 404, height: 88)
        #expect(MeetingNoticePlacement.canStay(frame, size: size, in: screen, avoiding: [CGRect(x: 0, y: 0, width: 300, height: 300)]))
        #expect(!MeetingNoticePlacement.canStay(frame, size: size, in: screen, avoiding: [CGRect(x: 600, y: 450, width: 300, height: 300)]))
        #expect(!MeetingNoticePlacement.canStay(frame.offsetBy(dx: 900, dy: 0), size: size, in: screen, avoiding: []))
    }

    private func press(_ panel: NSPanel, _ types: [NSEvent.EventType] = [.leftMouseDown, .leftMouseUp], x: CGFloat, top: CGFloat = 44) throws {
        for type in types {
            panel.sendEvent(try #require(NSEvent.mouseEvent(with: type, location: NSPoint(x: x, y: panel.frame.height - top), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                            windowNumber: panel.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)))
        }
    }

    private func controller(_ bench: Bench) -> MeetingNoticeController {
        MeetingNoticeController(detector: bench.detector, settings: bench.settings, avoiding: [], .init(others: { [] }, pointer: { away }, isButtonDown: { false }))
    }

    /// 画面のボタンを本当に押す。左が「続ける」、右が「今すぐ止める」
    @Test(arguments: [UILanguage.ja, .en]) func theEndingButtonsDoWhatTheySay(_ language: UILanguage) async throws {
        guard NSScreen.main != nil else { return }
        let old = L10n.current
        defer { L10n.current = old }
        L10n.current = language
        for (x, keeps) in [(250.0, true), (350, false)] {
            let bench = Bench(), notice = controller(bench)
            defer { notice.panel.orderOut(nil) }
            bench.controller.start(.online)
            #expect(await bench.wait { bench.controller.phase == .recording })
            await bench.use(both(zoom))
            bench.pass(5)
            await bench.use()
            bench.pass(10)
            #expect(bench.detector.isEnding)
            #expect(await bench.wait { notice.panel.isVisible && notice.panel.alphaValue == 1 })
            let id = try #require(bench.controller.meetingID)
            try press(notice.panel, x: x)
            #expect(await bench.wait { bench.detector.notice == nil })
            #expect(bench.controller.phase == (keeps ? .recording : .idle))
            if bench.controller.phase == .recording { bench.controller.stop() }
            await bench.controller.finishWork(id)
        }
    }

    /// 前の会議の知らせで始めた操作は、替わった後の会議には効かない
    @Test func actionsBelongToTheMeetingTheyStartedIn() async throws {
        guard NSScreen.main != nil else { return }
        let bench = Bench(), notice = controller(bench)
        defer { notice.panel.orderOut(nil) }
        var view: MeetingNoticeView? { (notice.panel.contentView as? FirstMouseHostingView<MeetingNoticeView>)?.rootView }
        await bench.use(both(zoom))
        bench.pass(5)
        #expect(await bench.wait { notice.panel.isVisible && notice.panel.alphaValue == 1 })
        let first = try #require(view)
        // Zoom のメニューを開き、「記録する」も押したまま、Chrome の会議に替わる
        first.actions.presenting(true)
        await bench.use(both(chrome))
        bench.pass(5)
        await bench.use(both(chrome))
        bench.pass(60)
        #expect(bench.detector.notice == .started(chrome))
        #expect(view?.number == first.number, "メニューが出ているボタンは、作り直さない")
        first.actions.dismiss()
        first.actions.record()
        #expect(bench.detector.notice == .started(chrome) && bench.controller.phase == .idle)
        first.actions.presenting(false)
        #expect(view?.number != first.number)
        view?.actions.dismiss()
        #expect(bench.detector.notice == nil)
    }

    @Test func aPressDoesNotCarryOverToTheNextMeeting() async throws {
        guard NSScreen.main != nil else { return }
        let bench = Bench(), notice = controller(bench)
        defer { notice.panel.orderOut(nil) }
        await bench.use(both(zoom))
        bench.pass(5)
        #expect(await bench.wait { notice.panel.isVisible && notice.panel.alphaValue == 1 })
        try press(notice.panel, [.leftMouseDown], x: 290)
        await bench.use(both(chrome))
        bench.pass(60)
        #expect(bench.detector.notice == .started(chrome))
        try await Task.sleep(for: .milliseconds(50))
        try press(notice.panel, [.leftMouseUp], x: 290)
        try await Task.sleep(for: .milliseconds(100))
        #expect(bench.detector.notice == .started(chrome) && bench.controller.phase == .idle)
        // 改めて押せば、今の会議を記録する
        try press(notice.panel, x: 290)
        #expect(await bench.wait { bench.controller.phase == .recording })
        let id = try #require(bench.controller.meetingID)
        bench.controller.stop()
        await bench.controller.finishWork(id)
    }

    /// 消える間は中身を見せ、消えたら外す。消える途中で次が出たら外さず、「×」は隠した状態から始める
    @Test func theContentLeavesWithTheNoticeAndTheCloseButtonStartsHidden() async throws {
        guard NSScreen.main != nil else { return }
        func tracker(in view: NSView?) -> PointerTracker.TrackingView? {
            guard let view else { return nil }
            return view as? PointerTracker.TrackingView ?? view.subviews.lazy.compactMap { tracker(in: $0) }.first
        }
        let bench = Bench(), notice = controller(bench)
        defer { notice.panel.orderOut(nil) }
        await bench.use(both(zoom), both(chrome))
        bench.pass(5)
        #expect(bench.detector.notice == .started(zoom))
        #expect(await bench.wait { notice.panel.isVisible && notice.panel.alphaValue == 1 })
        // 載せていなければ、「×」の所を押しても何も起きない
        try press(notice.panel, x: 16, top: 16)
        #expect(bench.detector.notice == .started(zoom))
        try #require(tracker(in: notice.panel.contentView)).onChange(true)
        try await Task.sleep(for: .milliseconds(200))
        try press(notice.panel, x: 16, top: 16)
        #expect(await bench.wait { bench.detector.notice != .started(zoom) }, "載せると「×」が出て、押せる")
        // Chrome の会議が続けて出る。ポインタは動いていない
        #expect(await bench.wait { bench.detector.notice == .started(chrome) })
        try await Task.sleep(for: .milliseconds(200))
        try press(notice.panel, x: 16, top: 16)
        try await Task.sleep(for: .milliseconds(50))
        #expect(bench.detector.notice == .started(chrome))
        // 消える途中で、次が出る
        bench.detector.dismiss()
        #expect(notice.panel.contentView != nil && notice.panel.isVisible)
        await bench.use()
        bench.pass(200)
        await bench.use(both(zoom))
        bench.pass(5)
        #expect(bench.detector.notice == .started(zoom))
        try await Task.sleep(for: .milliseconds(400))
        #expect(notice.panel.isVisible && notice.panel.alphaValue == 1 && notice.panel.contentView is FirstMouseHostingView<MeetingNoticeView>)
        bench.detector.dismiss()
        #expect(await bench.wait { !notice.panel.isVisible })
        #expect(notice.panel.contentView == nil)
    }

    @Test func aNoticeThatWasDraggedOrIsShowingItsMenuStaysPut() async throws {
        guard NSScreen.main != nil else { return }
        final class Outside { var frames: [CGRect] = [] }
        let bench = Bench(), outside = Outside(), pointer = away
        let notice = MeetingNoticeController(detector: bench.detector, settings: bench.settings, avoiding: [], .init(
            others: { outside.frames }, pointer: { pointer }, isButtonDown: { false }, interval: 0.02))
        defer { notice.panel.orderOut(nil) }
        await bench.use(both(zoom))
        bench.pass(5)
        #expect(await bench.wait { notice.panel.isVisible })
        let first = notice.panel.frame, hosting = try #require(notice.panel.contentView as? FirstMouseHostingView<MeetingNoticeView>)
        hosting.rootView.actions.presenting(true)
        outside.frames = [first]
        try await Task.sleep(for: .milliseconds(150))
        #expect(notice.panel.frame == first)
        hosting.rootView.actions.presenting(false)
        #expect(await bench.wait { notice.panel.frame != first })
        // 利用者が、ほかの知らせの上に置いた
        notice.panel.setFrameOrigin(first.origin)
        hosting.rootView.actions.moved()
        #expect(!notice.isWatching && notice.panel.frame == first)
        try await Task.sleep(for: .milliseconds(150))
        #expect(notice.panel.frame == first)
    }

    @Test func theNoticeGoesRightBelowOtherNotices() {
        let screen = CGRect(x: 0, y: 0, width: 1440, height: 800), size = CGSize(width: 404, height: 88)
        func spot(_ others: [CGRect], own: [CGRect] = [], lowered: CGFloat = 0) -> (frame: CGRect, lowered: CGFloat) {
            MeetingNoticePlacement.spot(size: size, in: screen, avoiding: own, others: others, lowered: lowered)
        }
        func body(_ others: [CGRect], own: [CGRect] = [], lowered: CGFloat = 0) -> CGRect { MeetingNoticePlacement.body(of: spot(others, own: own, lowered: lowered).frame) }
        let usual = CGRect(x: 1440 - 16 - 380, y: 800 - 16 - 64, width: 380, height: 64)
        #expect(body([]) == usual)
        #expect(body([CGRect(x: 0, y: 700, width: 300, height: 80)]) == usual, "離れていれば動かさない")
        #expect(body([CGRect(x: 1000, y: 500, width: 400, height: 100)]) == usual, "下にあるだけなら動かさない")
        // Granola の窓は 404×104 で、まわりに余白がある。Zoom の知らせが、少しずれて重なっている
        let granola = CGRect(x: 1032, y: 692, width: 404, height: 104), zoom = CGRect(x: 1050, y: 670, width: 370, height: 90)
        #expect(body([granola]).maxY == granola.minY - 8)
        for others in [[granola, zoom], [zoom, granola]] {
            #expect(body(others) == CGRect(x: usual.minX, y: zoom.minY - 8 - 64, width: 380, height: 64))
        }
        // すぐ下にも、もう 1 つ並んでいる
        let next = CGRect(x: 1032, y: 580, width: 404, height: 104)
        #expect(body([next, granola]).maxY == next.minY - 8)
        // 下げた所に録音中のつまみがあれば、それも避ける
        let tab = EdgePlacement.tab(CGSize(width: 36, height: 80), at: nil, in: screen), both = spot([granola], own: [tab])
        #expect(!both.frame.intersects(tab) && !MeetingNoticePlacement.body(of: both.frame).intersects(granola) && screen.contains(both.frame))
        // 相手が消えても、上へは戻さない
        let lowered = spot([granola])
        #expect(spot([], lowered: lowered.lowered).frame == lowered.frame)
        #expect(spot([granola], lowered: lowered.lowered).frame == lowered.frame)
        // 空きがなければ、画面の中に収める
        #expect(body([CGRect(x: 1000, y: 0, width: 440, height: 800)]) == usual)
        #expect(screen.contains(spot([CGRect(x: 1000, y: 100, width: 440, height: 680)], lowered: 600).frame))
    }

    @Test func onlySmallFloatingWindowsOfOtherAppsCount() {
        func window(_ rect: CGRect, layer: Int = 1000, owner: Int = 42, alpha: Double = 1) -> [String: Any] {
            [kCGWindowOwnerPID as String: owner, kCGWindowLayer as String: layer, kCGWindowAlpha as String: alpha,
             kCGWindowBounds as String: rect.dictionaryRepresentation as NSDictionary]
        }
        func frames(_ list: [String: Any]...) -> [CGRect] { OtherNotices.frames(list, besides: 7, mainHeight: 1112) }
        let rect = CGRect(x: 1302, y: 41, width: 404, height: 104)
        #expect(frames(window(rect)) == [CGRect(x: 1302, y: 967, width: 404, height: 104)])
        for layer in [3, 25, 1000] { #expect(frames(window(rect, layer: layer)).count == 1) }
        #expect(frames(window(rect, layer: 0)).isEmpty, "普通の窓")
        #expect(frames(window(rect, layer: 101)).isEmpty, "開いているメニュー")
        #expect(frames(window(rect, owner: 7)).isEmpty, "Koebumi の窓")
        #expect(frames(window(rect, alpha: 0)).isEmpty)
        for other in [CGRect(x: 0, y: 0, width: 1710, height: 1112), CGRect(x: 0, y: 0, width: 1710, height: 38), CGRect(x: 1400, y: 0, width: 200, height: 38),
                      CGRect(x: 1709, y: 37, width: 1, height: 1075)] {
            #expect(frames(window(other, layer: 25)).isEmpty, "\(other)")
        }
        #expect(frames([:]).isEmpty)
    }

    /// 通知センターの窓は画面いっぱい。出ている間だけ、その画面の右上を避ける
    @Test func theNoticeGoesBelowSystemNotifications() {
        let main = EdgeScreen(id: "main", frame: CGRect(x: 0, y: 0, width: 1710, height: 1112), visible: CGRect(x: 0, y: 0, width: 1710, height: 1074.5))
        let left = EdgeScreen(id: "left", frame: CGRect(x: -1920, y: 200, width: 1920, height: 1080), visible: CGRect(x: -1920, y: 200, width: 1920, height: 1050))
        let size = CGSize(width: 404, height: 88)
        for (screen, other) in [(main, left), (left, main)] {
            let bounds = CGRect(x: screen.frame.minX, y: main.frame.height - screen.frame.maxY, width: screen.frame.width, height: screen.frame.height)
            func frames(owner: Int, layer: Int = 23) -> [CGRect] {
                OtherNotices.frames([[kCGWindowOwnerPID as String: owner, kCGWindowLayer as String: layer, kCGWindowAlpha as String: 1.0, kCGWindowBounds as String: bounds.dictionaryRepresentation as NSDictionary]],
                                    besides: 7, mainHeight: main.frame.height, screens: [main, left], isNotificationCenter: { $0 == 99 })
            }
            #expect(frames(owner: 42).isEmpty, "ほかのアプリの、画面いっぱいの窓")
            #expect(frames(owner: 99, layer: 0).isEmpty)
            let area = frames(owner: 99)
            #expect(area == [CGRect(x: screen.visible.maxX - 360, y: screen.visible.maxY - 100, width: 360, height: 100)])
            // 実測した通知（右の端から 16pt、メニューバーの下 8.5〜82.5pt、幅 344pt）が入る
            #expect(area.first?.contains(CGRect(x: screen.visible.maxX - 360, y: screen.visible.maxY - 82.5, width: 344, height: 74)) == true)
            let place = MeetingNoticePlacement.spot(size: size, in: screen.visible, avoiding: [], others: area)
            #expect(MeetingNoticePlacement.body(of: place.frame).maxY == screen.visible.maxY - 108)
            #expect(MeetingNoticePlacement.spot(size: size, in: other.visible, avoiding: [], others: area).lowered == 0, "ほかの画面では動かない")
        }
        #expect(!OtherNotices.isNotificationCenter(ProcessInfo.processInfo.processIdentifier))
    }

    /// メニューバーを自動で隠していても、出てきたメニューバーを覆わない
    @Test func theNoticeLeavesRoomForAHiddenMenuBar() {
        let size = CGSize(width: 404, height: 88)
        for screen in [CGRect(x: 0, y: 0, width: 1710, height: 1112), CGRect(x: -1280, y: 300, width: 1280, height: 720)] {
            let shown = CGRect(x: screen.minX, y: screen.minY, width: screen.width, height: screen.height - 37.5)
            #expect(MeetingNoticePlacement.area(shown, on: screen, menuBar: 37.5) == shown, "見えていれば、もう除かれている")
            for visible in [screen, CGRect(x: screen.minX, y: screen.minY + 70, width: screen.width, height: screen.height - 70)] {
                let area = MeetingNoticePlacement.area(visible, on: screen, menuBar: 37.5)
                let body = MeetingNoticePlacement.body(of: MeetingNoticePlacement.spot(size: size, in: area, avoiding: [], others: []).frame)
                #expect(body.maxY == screen.maxY - 37.5 - 16 && body.maxX == screen.maxX - 16 && screen.contains(body))
            }
        }
    }

    /// 相手の座標は主画面の左上が原点で、下が大きい。主画面の左と上に、大きさの違う画面があるとき
    @Test func otherNoticesAreFoundOnEveryScreen() {
        let main = CGRect(x: 0, y: 0, width: 1710, height: 1112)
        let left = CGRect(x: -1920, y: 200, width: 1920, height: 1080), above = CGRect(x: 100, y: 1112, width: 2560, height: 1440)
        for screen in [main, left, above] {
            // メニューバーの下、右上の角から 16pt の所を、左上が原点の座標で書く
            let top = main.height - screen.maxY
            let bounds = CGRect(x: screen.maxX - 16 - 380, y: top + 37 + 16, width: 380, height: 64)
            let frame = OtherNotices.flipped(bounds, mainHeight: main.height), visible = CGRect(x: screen.minX, y: screen.minY, width: screen.width, height: screen.height - 37)
            #expect(screen.contains(frame))
            let size = CGSize(width: 404, height: 88), usual = MeetingNoticePlacement.spot(size: size, in: visible, avoiding: [], others: []).frame
            #expect(MeetingNoticePlacement.body(of: usual) == frame, "同じ所を指す")
            let place = MeetingNoticePlacement.body(of: MeetingNoticePlacement.spot(size: size, in: visible, avoiding: [], others: [frame]).frame)
            #expect(place.maxY == frame.minY - 8 && screen.contains(place))
            // ほかの画面の知らせでは動かない
            for other in [main, left, above] where other != screen {
                let far = CGRect(x: other.maxX - 396, y: other.maxY - 117, width: 380, height: 64)
                #expect(MeetingNoticePlacement.spot(size: size, in: visible, avoiding: [], others: [far]).frame == usual)
            }
        }
    }

    @Test func theNoticeAvoidsTheIndicator() {
        let screen = CGRect(x: 0, y: 0, width: 1440, height: 800), size = CGSize(width: 404, height: 88)
        let place = { (moved: CGPoint?, other: CGRect?) in MeetingNoticePlacement.frame(size: size, in: screen, moved: moved, avoiding: other.map { [$0] } ?? []) }
        let usual = place(nil, nil)
        #expect(MeetingNoticePlacement.body(of: usual).maxX == screen.maxX - 16 && MeetingNoticePlacement.body(of: usual).maxY == screen.maxY - 16)
        #expect(place(nil, CGRect(x: 0, y: 0, width: 130, height: 60)) == usual, "離れていれば動かさない")
        for y in stride(from: 0.0, through: 740, by: 20) {
            for x in [0.0, 500, 655, 1000, 1310] {
                let indicator = CGRect(x: x, y: y, width: 130, height: 60)
                for moved in [nil, CGPoint(x: x, y: y)] {
                    let frame = place(moved, indicator)
                    #expect(screen.contains(frame) && !frame.intersects(indicator), "\(indicator) \(frame)")
                }
            }
        }
        // 開いた窓とも重ならない。窓が高くて上下に入らなければ、横に置く
        for height in [290.0, 560, 780] {
            for position in stride(from: 0.0, through: 1, by: 0.1) {
                let tab = EdgePlacement.tab(CGSize(width: 36, height: 80), at: EdgePosition(side: .right, height: position, screen: ""), in: screen)
                let window = EdgePlacement.window(CGSize(width: 340, height: height), tab: tab, side: .right, in: screen)
                let frame = MeetingNoticePlacement.frame(size: size, in: screen, moved: nil, avoiding: [tab, window])
                #expect(screen.contains(frame) && !frame.intersects(tab) && !frame.intersects(window), "\(height) \(position) \(frame)")
            }
        }
    }

    // MARK: 文と設定

    @Test func textReadsNaturallyWithoutAName() {
        let old = L10n.current
        defer { L10n.current = old }
        L10n.current = .ja
        #expect(MeetingNoticeView.announcement(.started(zoom)) == "Zoom で会議が始まったようです。記録しますか？")
        #expect(MeetingNoticeView.announcement(.started(MeetingApp(id: "x"))) == "会議が始まったようです。記録しますか？")
        #expect(MeetingNoticeView.startedTitle(MeetingApp(id: "x", name: "")) == "会議が始まったようです")
        #expect(MeetingNoticeView.remaining(60) == "60 秒後に録音を止めます")
        // 画面の 2 行目は、アプリの名前。分からなければ聞く
        #expect(MeetingNoticeView.detail(zoom) == "Zoom" && MeetingNoticeView.detail(MeetingApp(id: "x")) == "記録しますか？" && MeetingNoticeView.detail(MeetingApp(id: "x", name: "")) == "記録しますか？")
        L10n.current = .en
        #expect(MeetingNoticeView.remaining(1) == "Recording stops in 1 second")
        let now = Date()
        #expect(MeetingNoticeView.seconds(until: now.addingTimeInterval(59.2), from: now) == 60)
        #expect(MeetingNoticeView.seconds(until: now, from: now.addingTimeInterval(3)) == 0)
    }

    /// 下の線は、止めるまでの残り時間と合う
    @Test func theLineShowsTheTimeLeft() {
        let now = Date()
        for (left, fraction) in [(60.0, 1.0), (45, 0.75), (15, 0.25), (0, 0), (-3, 0), (70, 1)] {
            #expect(abs(MeetingNoticeView.fraction(until: now.addingTimeInterval(left), from: now) - fraction) < 0.0001)
        }
    }

    /// ボタンの横に、文が切れずに入る
    @Test(arguments: [UILanguage.ja, .en]) func theTextFitsBesideTheButtons(_ language: UILanguage) {
        let old = L10n.current
        defer { L10n.current = old }
        L10n.current = language
        func width(_ view: some View) -> CGFloat { NSHostingView(rootView: view.fixedSize()).fittingSize.width }
        let view = MeetingNoticeView(notice: .started(zoom), settings: SettingsStore(preview: AppSettings()))
        let started = MeetingNoticeView.textRoom(besides: width(view.startedButtons(zoom))), ending = MeetingNoticeView.textRoom(besides: width(view.endingButtons))
        for app in [zoom, chrome, MeetingApp(id: "x")] {
            let text = width(view.lines(MeetingNoticeView.detected, detail: MeetingNoticeView.detail(app)))
            #expect(text > 50 && text <= started, "\(text) \(started)")
        }
        let text = width(view.lines(MeetingNoticeView.shortEndingTitle, detail: MeetingNoticeView.shortRemaining(60)))
        #expect(text > 50 && text <= ending, "\(text) \(ending)")
    }

    /// どの知らせも、日本語でも英語でも同じ大きさ
    @Test func everyNoticeHasTheSameSize() {
        let old = L10n.current
        defer { L10n.current = old }
        for language in [UILanguage.ja, .en] {
            L10n.current = language
            for notice in [MeetingDetector.Notice.started(zoom), .started(MeetingApp(id: "x")), .started(MeetingApp(id: "x", name: String(repeating: "長い名前", count: 30))), .ending(Date().addingTimeInterval(60))] {
                let hosting = NSHostingView(rootView: MeetingNoticeView(notice: notice, settings: SettingsStore(preview: AppSettings())))
                #expect(hosting.fittingSize == CGSize(width: 404, height: 88))
            }
        }
    }

    @Test func settingsFromAnOlderVersionStillLoad() throws {
        func decode(_ json: String) throws -> AppSettings { try JSONDecoder().decode(AppSettings.self, from: Data(json.utf8)) }
        let old = try decode(#"{"keepMeetingAudio": true}"#)
        #expect(old.keepMeetingAudio && old.detectMeetings && old.silencedMeetingApps.isEmpty)
        let broken = try decode(#"{"keepMeetingAudio": true, "detectMeetings": "x", "silencedMeetingApps": 3}"#)
        #expect(broken.keepMeetingAudio && broken.detectMeetings && broken.silencedMeetingApps.isEmpty)
        var changed = AppSettings()
        changed.detectMeetings = false
        changed.silencedMeetingApps = [zoom.id: "Zoom"]
        let again = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(changed))
        #expect(!again.detectMeetings && again.silencedMeetingApps == [zoom.id: "Zoom"])
    }
}
