import AppKit
import SwiftUI

/// 開発用: `Koebumi --edge-demo [秒数] [--en] [--light|--dark]` で、録音をせずに、画面の端のつまみと窓を試す。
/// 作り物の会話を流し、秒数（初めは 120）が過ぎたら自分で終わる。マイク・許可・設定ファイル・ネットワークは使わない。
/// `--measure closed|open|peek [--utterances 1000]` を付けると、画面の外に出し、使った CPU を測って終わる
@MainActor
enum EdgeDemo {
    private static var parts: [Any] = []

    static func start(_ args: [String]) {
        func value(_ name: String) -> String? { args.firstIndex(of: name).flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil } }
        L10n.current = args.contains("--en") ? .en : .ja
        let seconds = value("--edge-demo").flatMap(Double.init) ?? 120
        let measured = value("--measure"), count = value("--utterances").flatMap(Int.init) ?? 6
        var settings = AppSettings()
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
        if measured != nil {
            environment.screens = { [EdgeScreen(id: "offscreen", frame: offscreen, visible: offscreen)] }
            environment.pointer = { CGPoint(x: offscreen.midX, y: offscreen.midY) }
            environment.isButtonDown = { false }
            environment.takesKeyboard = false
        }
        let dock = EdgeDock(environment)
        let indicator = MeetingIndicatorController(
            controller: controller, settings: SettingsStore(preview: settings), navigation: Navigation(), store: { store }, dock: dock, isPageInFront: { page.isInFront },
            stop: { leave("記録を止めました（見本なので、3 秒後にまた出ます）") }, open: { leave("議事録の画面を開きました（見本なので、3 秒後にまた出ます）") })
        page.indicator = indicator
        let answers = DemoAnswers(indicator.answers)
        indicator.answers.asking = .init(ask: { answers.answer($0); return true }, answerNow: {
            answers.answer(t("電源の数を会場に確かめる必要があります", "We need to ask the venue how many outlets we get"))
        })
        indicator.update()
        let talk = Task { await play(meeting.id, store, controller.drafts, from: count, answers: measured == nil ? answers : nil) }
        parts = [indicator, talk]

        guard let measured else {
            print("\(Int(seconds)) 秒で終わります。途中で終わるときは、ここで Control + C を押してください。")
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { exit(0) }
            return
        }
        switch measured {
        case "open": dock.setPinned(true)
        case "peek": answers.answer("パンフレット")
        default: break
        }
        // 出てくる動きが終わってから測る
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
            let start = cpu()
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds) {
                let used = cpu() - start
                print(measured, "\(count) 発言", String(format: "%.0f 秒で CPU %.2f 秒（1 コアの %.1f%%）", seconds, used, used / seconds * 100))
                exit(0)
            }
        }
    }

    private static let offscreen = CGRect(x: -30000, y: -30000, width: 1440, height: 900)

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
    private static func play(_ meeting: UUID, _ store: MeetingStore, _ drafts: MeetingDrafts, from first: Int, answers: DemoAnswers?) async {
        let lines: [(speaker: Utterance.Speaker, text: String, asks: Bool)] = [
            (.me, t("会場には私から連絡します。", "I'll contact the venue."), false),
            (.others, t("ありがとうございます。そういえば、パンフレットって何部刷る予定でしたっけ。", "Thank you. By the way, how many brochures were we going to print?"), true),
            (.me, t("500 部です。", "500 of them."), false),
            (.others, t("では、来週の月曜までに原稿をまとめておきます。印刷に 5 日かかるので、金曜には入稿したいです。",
                        "Then I'll put the draft together by next Monday. Printing takes five days, so I'd like to send it on Friday."), false),
            (.me, t("はい、それでお願いします。", "Yes, that works for me."), false),
        ]
        var id = first, time = 742.0
        while !Task.isCancelled {
            let line = lines[(id - first) % lines.count]
            for end in stride(from: 3, through: line.text.count + 2, by: 3) {
                drafts.show([DraftSpan(id: id, start: time, end: time + Double(end) / 7, text: String(line.text.prefix(end)))], for: line.speaker)
                try? await Task.sleep(for: .milliseconds(300))
            }
            if line.asks { answers?.answer(line.text.components(separatedBy: t("、", ", ")).last ?? line.text) }
            try? await Task.sleep(for: .milliseconds(1500))
            let end = time + Double(line.text.count) / 7
            drafts.show([], for: line.speaker)
            store.append(Utterance(id: id, speaker: line.speaker, start: time, end: end, text: line.text), to: meeting)
            (id, time) = (id + 1, end + 2)
        }
    }
}

/// 作り物の答え。本物では、質問に答える部品が MeetingWindowAnswers に渡す
@MainActor
private final class DemoAnswers {
    private weak var window: MeetingWindowAnswers?
    private var lowering: Task<Void, Never>?

    init(_ window: MeetingWindowAnswers) { self.window = window }

    func answer(_ question: String) {
        let known: [(word: String, answer: String, source: String)] = [
            (t("パンフ", "brochure"), t("500 部の予定です。", "500 copies are planned."), t("出典: 準備メモ.pdf　2 ページ", "Source: prep-notes.pdf, page 2")),
            (t("電源", "outlet"), t("電源の数は、これから会場に確かめます。", "We still have to ask the venue."), t("この会議で前に話したことから", "From earlier in this meeting")),
        ]
        let found = known.first { question.lowercased().contains($0.word) }
        window?.show(DemoAnswer(question: question, answer: found?.answer ?? t("資料にありません", "Not in your documents"),
                                source: found?.source ?? t("見本なので、パンフレットと電源のことだけに答えます", "This demo only knows about brochures and outlets"),
                                close: { [weak self] in self?.window?.clear() }))
        lowering?.cancel()
        lowering = Task { [weak self] in
            try? await Task.sleep(for: .seconds(9))
            // 読んでいる間は閉じない
            while !Task.isCancelled, self?.window?.isPointerInside == true { try? await Task.sleep(for: .milliseconds(200)) }
            if !Task.isCancelled { self?.window?.lower() }
        }
    }
}

struct DemoAnswer: View {
    var question: String
    var answer: String
    var source: String
    var close: @MainActor () -> Void = {}

    var body: some View {
        HStack(alignment: .top, spacing: 4) {
            VStack(alignment: .leading, spacing: 3) {
                Text(t("「\(question)」", "“\(question)”")).font(.ui(12)).foregroundStyle(Palette.textSecondary).lineLimit(1)
                Text(answer).font(.ui(14.5, .semibold)).foregroundStyle(Palette.text).fixedSize(horizontal: false, vertical: true)
                Text(source).font(.ui(12)).foregroundStyle(Palette.textSecondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            IconButton(symbol: "xmark", help: t("この答えを閉じる", "Close this answer"), size: 22, action: close).padding(.top, -4).padding(.trailing, -6)
        }
    }
}
