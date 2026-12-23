import AppKit
import SwiftUI

/// 開発用: `Koebumi --snapshot <出力フォルダ>` で各画面を PNG に書き出す（画面収録の許可なしで UI を確認できる）
@MainActor
enum Snapshot {
    static func run(_ args: [String]) async -> Int32 {
        guard let i = args.firstIndex(of: "--snapshot"), i + 1 < args.count else { return 2 }
        let dir = URL(fileURLWithPath: args[i + 1])
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        let controller = DictationController()
        if args.contains("--en") { L10n.current = .en }
        let width = args.firstIndex(of: "--width").flatMap { $0 + 1 < args.count ? Double(args[$0 + 1]) : nil } ?? 1100

        func render<V: View>(_ view: V, _ name: String, size: NSSize, titled: Bool = false) async {
            let hosting = NSHostingView(rootView: view.environment(\.isSnapshot, true))
            hosting.frame = NSRect(origin: .zero, size: size)
            let window = NSWindow(contentRect: hosting.frame, styleMask: titled ? [.titled, .fullSizeContentView] : [.borderless], backing: .buffered, defer: false)
            window.titlebarAppearsTransparent = true
            window.contentView = hosting
            window.appearance = NSAppearance(named: args.contains("--dark") ? .darkAqua : .aqua)
            window.orderBack(nil)
            try? await Task.sleep(for: .milliseconds(900))
            hosting.layoutSubtreeIfNeeded()
            guard let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) else { return }
            hosting.cacheDisplay(in: hosting.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?.write(to: dir.appendingPathComponent("\(name).png"))
            window.orderOut(nil)
        }

        func renderVoiceBar() async {
            let states: [(String, DictationController.Phase, Mode)] = [
                ("voicebar-dictate", .recording, .dictate),
                ("voicebar-translate", .recording, .translate),
                ("voicebar-ask", .recording, .ask),
                ("voicebar-processing", .processing, .ask),
                ("voicebar-error", .message(t("API キーが無効です (401)", "The API key was rejected (401)"), isError: true), .dictate),
                ("voicebar-retry-failed", .message(DictationController.retryFailedMessage(TranscriptionError.empty), isError: true), .dictate),
                ("voicebar-not-replaced", .message(DictationController.notReplacedMessage, isError: false), .ask),
                ("voicebar-error-long", .message(TranscriptionError.unsupportedLocale("th-TH").errorDescription ?? "", isError: true), .dictate),
            ]
            for (name, phase, mode) in states {
                controller.setPreviewState(phase, mode: mode)
                await render(VoiceBarView(controller: controller, settings: SettingsStore.shared).padding(24 - VoiceBarView.margin).frame(width: 560, height: 96).background(SnapshotWallpaper()), name, size: NSSize(width: 560, height: 96))
            }
            // ポインタを載せたときのボタンと、知らせ
            let notices: [(String, DictationController.Phase, Mode, RecordingNotice, Bool)] = [
                ("voicebar-hover", .recording, .dictate, .none, true),
                ("voicebar-hover-chip", .recording, .translate, .none, true),
                ("voicebar-elapsed", .recording, .dictate, .elapsed(83), false),
                ("voicebar-elapsed-hover", .recording, .dictate, .elapsed(83), true),
                ("voicebar-remaining", .recording, .dictate, .remaining(42), false),
                ("voicebar-remaining-chip", .recording, .translate, .remaining(42), false),
                ("voicebar-novoice", .recording, .dictate, .noVoice, false),
                ("voicebar-novoice-hover", .recording, .dictate, .noVoice, true),
                ("voicebar-done", .done, .dictate, .none, false),
                ("voicebar-done-chip", .done, .translate, .none, false),
            ]
            for (name, phase, mode, notice, hover) in notices {
                controller.setPreviewState(phase, mode: mode, notice: notice)
                await render(VoiceBarView(controller: controller, settings: SettingsStore.shared).environment(\.previewsBarControls, hover).padding(24 - VoiceBarView.margin).frame(width: 560, height: 96).background(SnapshotWallpaper()), name, size: NSSize(width: 560, height: 96))
            }
            // この Mac のモデルで、録音中に書き起こした内容をバーの上に出す。札の光は、決まった時点で止めて描く
            let short = t("明日の会議は3時から", "Let's move tomorrow's meeting")
            let longer = t("明日の会議は3時からでお願いします", "Let's move tomorrow's meeting to three")
            let long = t("えーと、明日の会議なんですけど、資料はまだできていないので、先に議題だけ共有しておきます。それと、来週の打ち合わせの日程も決めたいので、候補を3つくらい出してもらえますか",
                         "So about tomorrow's meeting, the slides aren't ready yet, so I'll share the agenda first. Also, could you send me three possible times for next week's sync")
            let start = Date(timeIntervalSinceReferenceDate: 0)
            // 1 秒おきに届いたことにする
            func live(_ events: [LiveTranscriptEvent]) -> LiveTranscript {
                var live = LiveTranscript()
                for (i, event) in events.enumerated() { live.receive(event, at: start + Double(i)) }
                return live
            }
            // 名前、録音中か処理中か、届いたもの、最後に届いてから何秒後を描くか
            let partials: [(String, DictationController.Phase, LiveTranscript, TimeInterval)] = [
                ("voicebar-partial", .recording, live([.partial(short)]), 2),
                ("voicebar-partial-long", .recording, live([.partial(long)]), 2),
                // Apple の音声認識。確定した文に、まだ確定していない部分を続けて出す
                ("voicebar-live-tentative", .recording, live([.progress(confirmed: short, tentative: String(longer.dropFirst(short.count)))]), 2),
                ("voicebar-live-tentative-long", .recording, live([.progress(confirmed: String(long.prefix(60)), tentative: String(long.dropFirst(60)))]), 2),
                // 書き起こしを始めて、末尾を虹が通っているところと、2 回通って薄いまま待っているところ
                ("voicebar-live-transcribing", .recording, live([.partial(short), .transcribing]), 0.2),
                ("voicebar-live-waiting", .recording, live([.partial(long), .transcribing]), 1.5),
                // 届いた字を虹がなでているところ
                ("voicebar-live-arrived", .recording, live([.partial(short), .transcribing, .partial(longer)]), 0.3),
                // 話し終えて、AI で整えている間に全文に虹を流しているところ
                ("voicebar-live-polishing", .processing, live([.partial(short), .transcribing, .final(longer)]), 1.5),
            ]
            for (name, phase, live, after) in partials {
                controller.setPreviewState(phase, mode: .dictate, live: live)
                let last = [live.arrivedAt, live.transcribingSince, live.finalAt].compactMap { $0 }.max() ?? start
                let now = last + after
                await render(VoiceBarView(controller: controller, settings: SettingsStore.shared).environment(\.liveTextNow, now).padding(24 - VoiceBarView.margin).frame(width: 560, height: 150).background(SnapshotWallpaper()), name, size: NSSize(width: 560, height: 150))
            }
            controller.setPreviewState(.idle, mode: .dictate)
        }

        /// 音声バーの動きの途中を、同じ画面のまま順に撮る（名前の数字は、状態を変えてからのミリ秒）
        func renderVoiceBarMotion() async {
            let size = NSSize(width: 560, height: 150)
            let start = Date(timeIntervalSinceReferenceDate: 0)
            func live(_ confirmed: String, _ tentative: String = "") -> LiveTranscript {
                var live = LiveTranscript()
                live.receive(.progress(confirmed: confirmed, tentative: tentative), at: start)
                return live
            }
            let one = live(t("明日の会議なんですけど、資料は", "So about tomorrow's meeting,"))
            let two = live(t("明日の会議なんですけど、資料はまだできていないので、先に議題だけ共有", "So about tomorrow's meeting, the slides aren't ready yet, so I'll share"))
            let done = live(t("明日の会議なんですけど、", "So about tomorrow's meeting,"))
            let hover = HoverPreview<VoiceBarView>.Hover()
            typealias Step = (String, () -> Void, [Int])
            let steps: [Step] = [
                ("0-first", { controller.setPreviewState(.recording, mode: .dictate, live: one) }, [400]),
                ("1-grow", { controller.setPreviewState(.recording, mode: .dictate, live: two) }, [60, 130, 400]),
                ("2-notice", { controller.setPreviewState(.recording, mode: .dictate, live: two, notice: .noVoice) }, [60, 130, 400]),
                ("3-processing", { controller.setPreviewState(.processing, mode: .dictate, live: done) }, [60, 130, 400]),
                ("4-done", { controller.setPreviewState(.done, mode: .dictate) }, [60, 130, 350]),
                ("5-next", { controller.setPreviewState(.recording, mode: .dictate) }, [30, 300]),
                ("6-idle", { controller.setPreviewState(.idle, mode: .dictate) }, [60]),
                // ポインタを載せて × を押す。消える間も、ボタンを出したまま
                ("7-hover", { controller.setPreviewState(.recording, mode: .dictate, notice: .elapsed(12)); hover.isOn = true }, [60, 400]),
                ("8-cancel", { controller.setPreviewState(.idle, mode: .dictate); hover.isOn = false }, [60, 180]),
            ]
            controller.setPreviewState(.idle, mode: .dictate)
            let view = HoverPreview(hover: hover, content: VoiceBarView(controller: controller, settings: SettingsStore.shared))
                .environment(\.liveTextNow, start + 5)
                .frame(width: size.width, height: size.height, alignment: .bottom).background(SnapshotWallpaper())
                .environment(\.isSnapshot, true)
            let hosting = NSHostingView(rootView: view)
            hosting.frame = NSRect(origin: .zero, size: size)
            let window = NSWindow(contentRect: hosting.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.contentView = hosting
            window.appearance = NSAppearance(named: args.contains("--dark") ? .darkAqua : .aqua)
            window.orderBack(nil)
            try? await Task.sleep(for: .milliseconds(700))
            for (name, change, times) in steps {
                let changed = Date()
                change()
                for ms in times {
                    try? await Task.sleep(for: .seconds(max(0, Double(ms) / 1000 - Date().timeIntervalSince(changed))))
                    guard let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) else { continue }
                    hosting.cacheDisplay(in: hosting.bounds, to: rep)
                    try? rep.representation(using: .png, properties: [:])?.write(to: dir.appendingPathComponent("motion-\(name)-\(ms).png"))
                }
            }
            window.orderOut(nil)
        }

        func renderAnswerCard() async {
            let fuji = AskTurn(question: "富士山の高さはどれくらい", answer: "富士山の標高は **3,776 m** です。日本で最も高い山で、山梨県と静岡県にまたがっています。")
            let answers: [(String, AnswerCardContent)] = [
                ("answer-card", AnswerCardContent(question: "富士山の高さはどれくらい", answer: "富士山の標高は **3,776 m** です。日本で最も高い山で、山梨県と静岡県にまたがっています。")),
                ("answer-card-markdown", AnswerCardContent(question: "Swift で配列を並べ替えるには", answer: Self.markdownSample)),
                ("answer-card-table", AnswerCardContent(question: "東京と大阪と札幌を比べて", answer: Self.tableSample)),
                ("answer-card-long", AnswerCardContent(question: "旅行の持ち物を挙げて", answer: Self.markdownSample + "\n\n" + Self.tableSample + "\n\n" + Self.markdownSample)),
                // 届いている途中で、コードが閉じていない
                ("answer-card-streaming", AnswerCardContent(question: "Swift で配列を並べ替えるには", answer: String(Self.markdownSample.prefix(while: { $0 != "}" })), isStreaming: true)),
                ("answer-card-follow-up", AnswerCardContent(question: "2 番目に高い山は", answer: "**北岳**（3,193 m）です。山梨県の南アルプスにあります。", previous: [fuji])),
                // 続きの回答を書いている途中。今の質問が見えるところまで送る
                ("answer-card-follow-up-streaming", AnswerCardContent(question: "大きい順に並べるには", answer: "`sorted(by: >)` を使います。\n\n1. 比べたい値を決める\n2. `sorted(by: >)` に渡", isStreaming: true,
                                                                      previous: [fuji, AskTurn(question: "Swift で配列を並べ替えるには", answer: Self.markdownSample)])),
                ("answer-card-interrupted", AnswerCardContent(question: "Swift で配列を並べ替えるには", answer: "元の配列を変えずに並べ替えるなら `sorted()`、配列そのものを並べ替えるなら",
                                                              interruption: DictationController.interruption(URLError(.networkConnectionLost)))),
            ]
            for (name, content) in answers {
                controller.answer = content
                await render(AnswerCardView(controller: controller).padding(30).frame(width: 520, height: 620, alignment: .bottom).background(SnapshotWallpaper()), name, size: NSSize(width: 520, height: 620))
            }
            // 続きの質問を話しているところ
            controller.answer = answers[0].1
            controller.setPreviewState(.recording, mode: .ask)
            await render(AnswerCardView(controller: controller).padding(30).frame(width: 520, height: 300, alignment: .bottom).background(SnapshotWallpaper()), "answer-card-follow-up-recording", size: NSSize(width: 520, height: 300))
            controller.setPreviewState(.idle, mode: .ask)
            controller.answer = nil
        }

        /// 定型文のシートと、履歴の AI の変更の表示
        func renderMail() async {
            let snippet = SnippetSheet(snippet: Snippet(trigger: "書き出し", text: "{宛名}\n\n{挨拶}\n株式会社ABCの矢野です。"))
                .environmentObject(SettingsStore.shared)
            await render(snippet, "sheet-snippet", size: NSSize(width: 520, height: 480))
            let changes = Text(HistoryRow.changes(from: "お客様が言ってた資料、見ました。明日持っていきます。",
                                                  to: "お客様がおっしゃっていた資料を拝見しました。明日お持ちします。"))
                .font(.ui(12.5)).padding(16).frame(width: 520, alignment: .leading).background(Palette.panel)
            await render(changes, "history-changes", size: NSSize(width: 520, height: 90))
        }

        /// AI エンジンの画面を、話す言語・選んだエンジン・ダウンロードの状態を変えて描く
        func renderEngines() async {
            typealias Models = [LocalSpeechModel: LocalModelStore.State]
            var verbatim = AppSettings()
            verbatim.removeFillersInTranscript = false
            verbatim.contextAwareness = .always
            let states: [(String, [String], SpeechEngineChoice, Models)] = [
                ("engines-japanese", ["ja-JP"], .apple, [:]),
                // 今のエンジンのまま、ダウンロードが終わるのを待っているところ
                ("engines-downloading", ["ja-JP"], .apple, [.haas15: .downloading(0.42), .kanaria: .downloading(0)]),
                // 前の版の Haas を使っている人
                ("engines-old-haas", ["ja-JP"], .local(.haas), [.haas: .ready, .haas15: .ready]),
                ("engines-haas-in-use", ["ja-JP"], .local(.haas15), [.haas15: .ready]),
                // 途中まで取ってきたファイルが残っている行と、失敗した行
                ("engines-partial", ["ja-JP"], .apple, [.kanaria: .failed(t("通信できませんでした", "Could not connect"))]),
                // フィラーを残し、画面の語をクラウドにも送る設定
                ("engines-verbatim", ["ja-JP"], .cloud(.elevenLabs), [:]),
                ("engines-multilingual", ["ja-JP", "en-US"], .cloud(.elevenLabs), [.qwen3Small: .ready]),
            ]
            for (name, languages, choice, models) in states {
                var settings = name == "engines-verbatim" ? verbatim : AppSettings()
                settings.dictationLanguages = languages
                choice.apply(to: &settings)
                let store = LocalModelStore(preview: models, partial: name == "engines-partial" ? [.haas15, .kanaria, .moss] : [],
                                            waiting: name == "engines-downloading" ? .haas15 : nil)
                let view = EngineSettingsPage(models: store)
                    .environmentObject(SettingsStore(preview: settings))
                    .background(Palette.panel)
                // 音声認識の一覧は長いので、最後の行まで入る高さで描く
                await render(view, name, size: NSSize(width: width - Metrics.sidebarWidth, height: 1900))
            }
        }

        let only = args.firstIndex(of: "--only").flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil }
        if only == "voicebar" {
            await renderVoiceBar()
            await renderVoiceBarMotion()
            await renderAnswerCard()
            return 0
        }
        if only == "mail" {
            await renderMail()
            return 0
        }
        for item in SidebarItem.allCases where only == nil || only == item.rawValue {
            Navigation.shared.selection = item
            Navigation.shared.showOnboarding = false
            let view = MainView()
                .environmentObject(SettingsStore.shared)
                .environmentObject(HistoryStore.shared)
                .environmentObject(DictionaryStore.shared)
                .environmentObject(PersonalizationStore.shared)
                .environmentObject(StatsStore.shared)
                .environmentObject(Navigation.shared)
                .environmentObject(controller)
            await render(view, item.rawValue, size: NSSize(width: width, height: args.contains("--tall") ? 1500 : 760), titled: true)
        }
        if only == nil || only == SidebarItem.engines.rawValue { await renderEngines() }
        // 本物と同じウィンドウを枠ごと描く（信号ボタンとタイトルバーの位置を確かめる）
        Navigation.shared.selection = .general
        let window = AppDelegate.makeMainWindow(controller: controller, snapshot: true)
        window.appearance = NSAppearance(named: args.contains("--dark") ? .darkAqua : .aqua)
        window.orderBack(nil)
        try? await Task.sleep(for: .milliseconds(900))
        if let frameView = window.contentView?.superview,
           let rep = frameView.bitmapImageRepForCachingDisplay(in: frameView.bounds) {
            frameView.cacheDisplay(in: frameView.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?.write(to: dir.appendingPathComponent("window.png"))
        }
        window.orderOut(nil)
        if only != nil { return 0 }
        let onboarding = OnboardingView()
            .environmentObject(SettingsStore.shared)
            .environmentObject(controller)
        await render(onboarding, "onboarding", size: NSSize(width: 600, height: 760))
        let sample = HistoryItem(mode: .dictate, rawTranscript: "えーと明日の会議は3時にいや4時に", output: "明日の会議は4時にしてください。", appName: "Slack")
        let feedback = FeedbackSheet(item: sample)
            .environmentObject(HistoryStore.shared)
            .environmentObject(DictionaryStore.shared)
            .environmentObject(PersonalizationStore.shared)
        await render(feedback, "sheet-feedback", size: NSSize(width: 540, height: 420))
        let report = PersonalizationReportView().environmentObject(PersonalizationStore.shared)
        await render(report, "sheet-report", size: NSSize(width: 540, height: 520))
        await renderMail()
        await renderVoiceBar()
        await renderVoiceBarMotion()
        await renderAnswerCard()
        print("snapshots written to \(dir.path)")
        return 0
    }

    private static let markdownSample = """
    ## 並べ替えの方法

    元の配列を**変えずに**並べ替えるなら `sorted()`、配列そのものを並べ替えるなら `sort()` を使います。**「大きい順」**にするには、比べ方を渡します。

    1. 比べたい値を決める
    2. `sorted(by:)` に渡す
       - 小さい順は `<`
       - 大きい順は `>`
    3. 結果を受け取る

    ```swift
    let scores = [72, 95, 88]
    let ranking = scores.sorted(by: >)
    for (rank, score) in ranking.enumerated() { print("\\(rank + 1) 位: \\(score) 点") }
    ```

    > 同じ値の順番は、元の並びのまま変わりません。

    詳しくは [Swift のドキュメント](https://developer.apple.com/documentation/swift/array) を見てください。
    """

    private static let tableSample = """
    ### 3 つの都市

    | 都市 | 人口 | 特徴 |
    |:--|--:|:--|
    | 東京 | 1,400 万人 | 政治と経済の中心。**夜間人口**より昼間人口が多い |
    | 大阪 | 275 万人 | 商業の町 |
    | 札幌 | 197 万人 | 冬は雪が多い |

    ---

    人口はおおよその数です。
    """
}

/// 音声バーにポインタを載せたり外したりしたことにする
private struct HoverPreview<Content: View>: View {
    @MainActor final class Hover: ObservableObject {
        @Published var isOn = false
    }

    @ObservedObject var hover: Hover
    var content: Content

    var body: some View { content.environment(\.previewsBarControls, hover.isOn) }
}
