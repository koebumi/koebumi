import AppKit
import SwiftUI

/// 開発用: `Koebumi --edge-demo [秒数] [--en] [--light|--dark]` で、録音をせずに、画面の端のつまみと窓を試す。
/// 作り物の会話を流し、秒数（初めは 120）が過ぎたら自分で終わる。マイク・許可・設定ファイル・ネットワークは使わない。
/// `--measure closed|light|open|peek [--utterances 1000] [--voice]` を付けると、画面の外に出し、使った CPU を測って終わる。--voice は、ずっと声が続く場合、light は、光が回り続ける場合。
/// `--measure frames` は、窓を何度も開け閉めして、1 コマを作るのにかかる時間を測るのと、コマとコマの間隔を測る。`--onscreen` を付けると、実際の画面に出す（ポインタは動かさない）。`--times` は、開け閉めの回数（初めは 12）
@MainActor
enum EdgeDemo {
    private static var parts: [Any] = []

    static func start(_ args: [String]) {
        func value(_ name: String) -> String? { args.firstIndex(of: name).flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil } }
        L10n.current = args.contains("--en") ? .en : .ja
        let seconds = value("--edge-demo").flatMap(Double.init) ?? 120
        let measured = value("--measure"), count = value("--utterances").flatMap(Int.init) ?? 6
        var settings = SnapshotCues.settings(isOn: true, isGeneral: true)
        settings.voiceBarAppearance = args.contains("--light") ? .light : args.contains("--dark") ? .dark : .theme

        let meeting = Meeting(start: Date().addingTimeInterval(-740), kind: .online, stage: .recording)
        let store = MeetingStore(preview: [(meeting, MeetingContent(utterances: utterances(count)))])
        let controller = MeetingController(preview: .recording, meetingID: meeting.id, startedAt: meeting.start)
        // 「止める」と「議事録の画面を開く」は、しばらく消して、また出す
        final class Page {
            var isInFront = false
            weak var indicator: MeetingIndicatorController?
        }
        let page = Page()
        func leave(_ message: String) {
            print(message)
            page.isInFront = true
            page.indicator?.update()
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                page.isInFront = false
                page.indicator?.update()
            }
        }
        var environment = EdgeDock.Environment()
        let hand = Hand()
        if measured != nil {
            if !args.contains("--onscreen") { environment.screens = { [EdgeScreen(id: NSScreen.main.map(EdgeScreen.id) ?? "offscreen", frame: offscreen, visible: offscreen)] } }
            environment.pointer = { hand.place }
            environment.now = { hand.now }
            environment.isButtonDown = { false }
            environment.takesKeyboard = false
        }
        let dock = EdgeDock(environment), preferences = SettingsStore(preview: settings)
        let indicator = MeetingIndicatorController(
            controller: controller, settings: preferences, navigation: Navigation(), store: { store }, dock: dock,
            guide: .init(isDone: { measured != nil }, finish: {}), isPageInFront: { page.isInFront },
            stop: { leave("記録を止めました（見本なので、3 秒後にまた出ます）") }, open: { leave("議事録の画面を開きました（見本なので、3 秒後にまた出ます）") })
        page.indicator = indicator
        let cues = MeetingCues(.init(settings: preferences, materials: CueMaterialStore(preview: []), key: { _ in "demo" }, makeEngine: { _, _, _, _ in DemoEngine() }, announce: { _ in }))
        indicator.connect(cues)
        cues.begin(meeting: meeting.id, kind: .online, now: { Date().timeIntervalSince(meeting.start) })
        indicator.update()
        let talk = Task { await play(meeting.id, store, controller.drafts, from: count, cues: measured == nil ? cues : nil) }
        let sound = Task { await hum(controller, always: args.contains("--voice")) }
        parts = [indicator, talk, sound]

        guard let measured else {
            print("\(Int(seconds)) 秒で終わります。途中で終わるときは、ここで Control + C を押してください。")
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { exit(0) }
            return
        }
        switch measured {
        case "open": dock.setPinned(true)
        case "peek": cues.ask("パンフレット")
        case "light": dock.think(true)
        case "frames":
            cues.ask("パンフレット")
            return frames(dock, hand, value("--times").flatMap(Int.init) ?? 12)
        default: break
        }
        // 出てくる動きが終わってから測る
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
            let start = cpu()
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds) {
                let used = cpu() - start
                print(measured, args.contains("--voice") ? "声あり" : "静か", "\(count) 発言", String(format: "%.0f 秒で CPU %.2f 秒（1 コアの %.1f%%）", seconds, used, used / seconds * 100))
                exit(0)
            }
        }
    }

    /// 測るときの、ポインタの場所と時刻。時刻は、自分で進めたときだけ進む
    private final class Hand {
        var place = CGPoint(x: offscreen.midX, y: offscreen.midY), now = 0.0
    }

    /// つまみに載せて開け閉めを繰り返し、1 コマごとの時間（形の計算・並べ直し・描画・影の作り直し）を出す
    private static func frames(_ dock: EdgeDock, _ hand: Hand, _ count: Int) {
        var times: [Double] = [], stamps: [Double] = [], marks: [(name: String, at: Double)] = [], touches: [Double] = [], opens: [Double] = []
        func time(_ body: () -> Void) -> Double {
            let start = CACurrentMediaTime()
            body()
            return (CACurrentMediaTime() - start) * 1000
        }
        Task {
            try? await Task.sleep(for: .seconds(1.5))
            dock.close()
            try? await Task.sleep(for: .seconds(1))
            dock.onFrame = { times.append($0); stamps.append(CACurrentMediaTime() - $0) }
            for _ in 0..<count {
                hand.place = CGPoint(x: dock.tabFrame.midX, y: dock.tabFrame.midY)
                marks.append(("載せる", CACurrentMediaTime()))
                touches.append(time { dock.pointerMoved() })
                try? await Task.sleep(for: .seconds(EdgeHover.openDelay))
                hand.now += EdgeHover.openDelay + 0.01
                marks.append(("開く", CACurrentMediaTime()))
                opens.append(time { dock.tick() })
                if dock.state.shown != .open { print("開いていません") }
                try? await Task.sleep(for: .seconds(0.9))
                hand.place = CGPoint(x: offscreen.midX, y: offscreen.midY)
                marks.append(("閉じる", CACurrentMediaTime()))
                dock.pointerMoved()
                dock.close()
                try? await Task.sleep(for: .seconds(0.7))
            }
            let made = times
            times.sort()
            func at(_ share: Double) -> Double { times[min(times.count - 1, Int(Double(times.count) * share))] * 1000 }
            print(String(format: "%d コマ: 真ん中 %.1f ms、95%% %.1f ms、99%% %.1f ms、最大 %.1f ms、16.7 ms を超えたコマ %d", times.count, at(0.5), at(0.95), at(0.99), at(1), times.filter { $0 > 1.0 / 60 }.count))
            // 0.2 秒より長い間隔は、動きと動きの間の休み
            let gaps = zip(zip(stamps, stamps.dropFirst()), made).map { (at: $0.0, ms: ($0.1 - $0.0) * 1000, made: $1 * 1000) }, moving = gaps.filter { $0.ms <= 200 }
            let sorted = moving.map(\.ms).sorted()
            print(String(format: "コマの間隔: 真ん中 %.1f ms、99%% %.1f ms、休み %d 回", sorted[sorted.count / 2], sorted[sorted.count * 99 / 100], gaps.count - moving.count))
            // 25 ms を超えた間隔が、どの操作の何秒後に終わったか。（）は、そのうち、コマを作っていた時間
            for name in ["載せる", "開く", "閉じる"] {
                let late = moving.filter { $0.ms > 25 }.compactMap { gap in marks.last { $0.at < gap.at + gap.ms / 1000 }.flatMap { $0.name == name ? (gap.at + gap.ms / 1000 - $0.at, gap.ms, gap.made) : nil } }
                print("\(name) \(late.count) 回:", late.map { String(format: "%.2f 秒 %.0f ms（%.0f）", $0.0, $0.1, $0.2) }.joined(separator: "、"))
            }
            // 中身を作って並べる時間は、上のコマに入らない
            for (name, list) in [("載せたとき", touches), ("開くとき", opens)] { print(name + ":", list.map { String(format: "%.1f", $0) }.joined(separator: " "), "ms") }
            exit(0)
        }
    }

    /// 録音中と同じ間隔で、音の大きさを変える。途中の文が出ている間は声、ほかは部屋の雑音にする
    private static func hum(_ controller: MeetingController, always: Bool) async {
        while !Task.isCancelled {
            let speaks = always || !controller.drafts.rows.isEmpty
            controller.levels.me = .random(in: 0.02...0.15)
            controller.levels.others = speaks ? .random(in: 0.25...0.75) : 0
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    private nonisolated static let offscreen = CGRect(x: -30000, y: -30000, width: 1440, height: 900)

    private static func cpu() -> Double {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        func seconds(_ t: timeval) -> Double { Double(t.tv_sec) + Double(t.tv_usec) / 1e6 }
        return seconds(usage.ru_utime) + seconds(usage.ru_stime)
    }

    static func utterances(_ count: Int) -> [Utterance] {
        let talk = SnapshotSamples.Meetings.content(minutes: false).utterances
        return (0..<count).map { i in
            var one = talk[i % talk.count]
            one.id = i
            one.start = 700 - Double(count - i) * 0.5
            one.end = one.start + 0.5
            return one
        }
    }

    /// 会話を、話している途中の文から順に流す
    private static func play(_ meeting: UUID, _ store: MeetingStore, _ drafts: MeetingDrafts, from first: Int, cues: MeetingCues?) async {
        let lines: [(speaker: Utterance.Speaker, text: String)] = [
            (.me, t("会場には私から連絡します。", "I'll contact the venue.")),
            (.others, t("ありがとうございます。そういえば、パンフレットって何部刷る予定でしたっけ。", "Thank you. By the way, how many brochures were we going to print?")),
            (.me, t("500 部です。", "500 of them.")),
            (.others, t("では、来週の月曜までに原稿をまとめておきます。印刷に 5 日かかるので、金曜には入稿したいです。",
                        "Then I'll put the draft together by next Monday. Printing takes five days, so I'd like to send it on Friday.")),
            (.me, t("はい、それでお願いします。", "Yes, that works for me.")),
        ]
        var id = first, time = 742.0
        while !Task.isCancelled {
            let line = lines[(id - first) % lines.count]
            for end in stride(from: 3, through: line.text.count + 2, by: 3) {
                drafts.show([DraftSpan(id: id, start: time, end: time + Double(end) / 7, text: String(line.text.prefix(end)))], for: line.speaker)
                try? await Task.sleep(for: .milliseconds(300))
            }
            let end = time + Double(line.text.count) / 7
            cues?.hear(CueHeard(speaker: line.speaker, text: line.text, start: time, end: end))
            try? await Task.sleep(for: .milliseconds(1500))
            drafts.show([], for: line.speaker)
            store.append(Utterance(id: id, speaker: line.speaker, start: time, end: end, text: line.text), to: meeting)
            (id, time) = (id + 1, end + 2)
        }
    }
}

/// 作り物の答え。何も送らない
private struct DemoEngine: CueAnswering {
    func warm() async throws {}

    func run(_ request: CueRequest, onProgress: @escaping @Sendable (CueOutcome) -> Void) async -> CueOutcome {
        try? await Task.sleep(for: .milliseconds(900))
        return await MainActor.run {
            let question = request.utterance.lowercased()
            if question.contains(t("パンフ", "brochure")) { return SnapshotCues.brochures.outcome }
            if question.contains(t("ブース", "booth")) { return SnapshotCues.booth.outcome }
            return request.kind == .automatic ? CueOutcome(isQuestion: false, completed: 0.9) : SnapshotCues.missing.outcome
        }
    }
}
