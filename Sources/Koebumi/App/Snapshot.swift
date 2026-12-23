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
            // 画面をここで片付ける。残しておくと、次の見本の再生や行き先を、前の画面が消してしまう
            window.contentView = nil
            try? await Task.sleep(for: .milliseconds(50))
        }

        func renderVoiceBar() async {
            let states: [(String, DictationController.Phase, Mode)] = [
                ("voicebar-dictate", .recording, .dictate),
                ("voicebar-translate", .recording, .translate),
                ("voicebar-ask", .recording, .ask),
                ("voicebar-processing", .processing, .ask),
                ("voicebar-error", .message(t("API キーが無効です (401)", "The API key was rejected (401)"), isError: true), .dictate),
            ]
            for (name, phase, mode) in states {
                controller.setPreviewState(phase, mode: mode)
                await render(VoiceBarView(controller: controller, settings: SettingsStore.shared).padding(24 - VoiceBarView.margin).frame(width: 560, height: 96).background(SnapshotWallpaper()), name, size: NSSize(width: 560, height: 96))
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

        /// セットアップの各段階。この Mac の許可は確かめず、決まった状態を見せる
        func renderOnboarding() async {
            var status = SetupStatus()
            func step(_ name: String, showing: SetupStep? = nil, tryText: String = "") async {
                let view = OnboardingView(preview: status, showing: showing, tryText: tryText)
                    .environmentObject(SettingsStore.shared)
                    .environmentObject(controller)
                await render(view, name, size: NSSize(width: 600, height: 519))
            }
            await step("onboarding-1-mic")
            status.microphoneDenied = true
            await step("onboarding-1-mic-denied")
            status.microphoneDenied = false
            status.microphone = true
            await step("onboarding-1-mic-done", showing: .microphone)
            await step("onboarding-2-accessibility")
            status.accessibility = true
            status.fnUsage = .emoji
            await step("onboarding-3-fn")
            status.fnSkipped = true
            await step("onboarding-3-fn-skipped", showing: .fnKey)
            status.fnSkipped = false
            status.fnUsage = .unknown
            await step("onboarding-3-fn-unknown")
            status.fnUsage = .doNothing
            await step("onboarding-4-try")
            await step("onboarding-4-try-done", tryText: t("明日の会議は4時にしてください。", "Let's meet at 4 PM tomorrow."))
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
            return 0
        }
        if only == "mail" {
            await renderMail()
            return 0
        }
        let sample = SnapshotSamples.history
        let samples = HistoryStore(preview: sample)
        let words = SnapshotSamples.dictionary()
        let stats = StatsStore(preview: SnapshotSamples.stats)
        let mainSize = NSSize(width: width, height: args.contains("--tall") ? 1500 : 760)

        /// メインの画面を、見本の履歴・辞書・統計で描く（本物の履歴は使わない）
        func renderMain(_ name: String, history: HistoryStore? = nil, stats other: StatsStore? = nil, palette: CommandPaletteModel? = nil, hoversChart: Bool = false) async {
            Navigation.shared.showOnboarding = false
            Navigation.shared.showPalette = palette != nil
            let view = MainView()
                .environmentObject(SettingsStore.shared)
                .environmentObject(history ?? samples)
                .environmentObject(words)
                .environmentObject(PersonalizationStore.shared)
                .environmentObject(other ?? stats)
                .environmentObject(Navigation.shared)
                .environmentObject(controller)
                .environment(\.palettePreview, palette)
                .environment(\.snapshotHoversChart, hoversChart)
            await render(view, name, size: mainSize, titled: true)
            Navigation.shared.showPalette = false
        }

        for item in SidebarItem.allCases where only == nil || only == item.rawValue {
            Navigation.shared.go(item)
            await renderMain(item.rawValue)
            switch item {
            case .home:
                await renderMain("home-new", history: HistoryStore(preview: []), stats: StatsStore(preview: UsageStats()))
                await renderMain("home-chart-hover", history: HistoryStore(preview: Array(sample.prefix(1))), hoversChart: true)
                // 履歴が空のときと、履歴を保存しない設定のとき
                let empty = VStack(alignment: .leading, spacing: 22) {
                    RecentSection(items: [], keepsHistory: true)
                    RecentSection(items: [], keepsHistory: false)
                }
                .environmentObject(Navigation.shared).padding(24).background(Palette.panel)
                await render(empty, "home-recent-empty", size: NSSize(width: 620, height: 260))
            case .history:
                let id = sample[1].id
                AudioPlayback.shared.setPreview(id, state: .ready(SnapshotSamples.waveform), time: 9.4, playing: true)
                await renderMain("history-playing")
                AudioPlayback.shared.setPreview(id, state: .failed(.missing), time: 0, playing: false)
                await renderMain("history-audio-missing")
                AudioPlayback.shared.close()
                await renderMain("history-empty", history: HistoryStore(preview: []))
                // 3,000 件の中ほどの履歴を、⌘K の窓から開いたところ
                let many = SnapshotSamples.manyItems(3000)
                Navigation.shared.go(.history, to: .history(many[1500].id))
                await renderMain("history-target", history: HistoryStore(preview: many))
            case .engines:
                await renderEngines()
            case .privacy:
                Navigation.shared.go(.privacy, to: .setting(t("すべてのデータを削除", "Delete all data")))
                await renderMain("privacy-target")
            case .style:
                Navigation.shared.go(.style, to: .setting(t("定型文", "Snippets")))
                await renderMain("style-target")
            default: break
            }
        }
        if only == nil || only == "palette" {
            Navigation.shared.go(.home)
            let fixed = CommandCatalog.fixedItems(SettingsScreenState(settings: SettingsStore.shared.settings, updaterAvailable: true), lastOutput: samples.lastOutput)
            let states = [("palette-empty", ""), ("palette-results", t("かいぎ", "meeting")), ("palette-settings", t("テーマ", "theme")), ("palette-none", "zzxxqq")]
            for (name, query) in states {
                let model = CommandPaletteModel()
                await model.setPreview(fixed: fixed, dictionary: words.entries, recent: [CommandAction.newWord.id, "setting:general:Theme"], history: sample, query: query)
                await renderMain(name, palette: model)
            }
        }
        if only == nil || only == "dictionary" {
            let edit = EditWordSheet(entry: words.entries[0]).environmentObject(words)
            await render(edit, "sheet-word", size: NSSize(width: 460, height: 330))
        }
        if only == nil || only == "onboarding" { await renderOnboarding() }
        if only != nil, only != SidebarItem.general.rawValue { return 0 }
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
        let feedback = FeedbackSheet(item: sample[0])
            .environmentObject(HistoryStore.shared)
            .environmentObject(DictionaryStore.shared)
            .environmentObject(PersonalizationStore.shared)
        await render(feedback, "sheet-feedback", size: NSSize(width: 540, height: 420))
        let report = PersonalizationReportView().environmentObject(PersonalizationStore.shared)
        await render(report, "sheet-report", size: NSSize(width: 540, height: 520))
        await renderMail()
        await renderVoiceBar()
        controller.answer = AnswerCardContent(question: "富士山の高さはどれくらい", answer: "富士山の標高は **3,776 m** です。日本で最も高い山で、山梨県と静岡県にまたがっています。")
        let card = FirstMouseHostingView(rootView: AnswerCardView(controller: controller))
        card.layoutSubtreeIfNeeded()
        await render(AnswerCardView(controller: controller).padding(30).background(SnapshotWallpaper()), "answer-card", size: NSSize(width: 520, height: max(200, card.fittingSize.height + 60)))
        print("snapshots written to \(dir.path)")
        return 0
    }
}

/// 画面に入れる見本。名前や中身はすべて架空
@MainActor
private enum SnapshotSamples {
    private struct Row {
        var minutes: Double
        var mode: Mode
        var raw: String
        var output: String
        var app: String
        var bundle: String
        var seconds: Double
    }

    static let history: [HistoryItem] = {
        let rows = [
            Row(minutes: 6, mode: .dictate, raw: t("えーと明日の会議は3時にいや4時に", "um let's meet at three no four"),
                output: t("明日の会議は4時にしてください。", "Let's move tomorrow's meeting to four."), app: "Slack", bundle: "com.tinyspeck.slackmacgap", seconds: 5),
            Row(minutes: 41, mode: .dictate, raw: t("資料ありがとうございます", "thanks for the slides"),
                output: t("資料をお送りいただきありがとうございます。内容を確認し、修正が必要な所には木曜までにコメントを入れておきます。会議では、費用の見積もりと進め方の 2 点を中心に相談させてください。",
                          "Thank you for sending the slides. I'll go through them and leave comments by Thursday. In the meeting, I'd like to focus on the cost estimate and how we proceed."),
                app: "Mail", bundle: "com.apple.mail", seconds: 24),
            Row(minutes: 95, mode: .translate, raw: t("来週の打ち合わせの候補を3つ送ります", "I will send three options"),
                output: "I'll send you three possible times for next week's meeting.", app: "Notes", bundle: "com.apple.Notes", seconds: 7),
            Row(minutes: 180, mode: .ask, raw: t("富士山の高さは", "How tall is Mount Fuji"),
                output: t("富士山の標高は 3,776 m です。", "Mount Fuji is 3,776 m tall."), app: "Safari", bundle: "com.apple.Safari", seconds: 3),
            Row(minutes: 1500, mode: .dictate, raw: t("テストが通ったのでマージします", "tests pass so merging"),
                output: t("テストが通ったので、マージします。", "Tests pass, so I'm merging this."), app: "Terminal", bundle: "com.apple.Terminal", seconds: 4),
            Row(minutes: 1620, mode: .dictate, raw: t("りんごとみかんを買う", "buy apples"),
                output: t("帰りに、りんごとみかんを買う。", "Buy apples and oranges on the way home."), app: "Notes", bundle: "com.apple.Notes", seconds: 4),
        ]
        return rows.enumerated().map { i, row in
            HistoryItem(date: Date().addingTimeInterval(-row.minutes * 60), mode: row.mode, rawTranscript: row.raw, output: row.output,
                        appName: row.app, appBundleID: row.bundle, duration: row.seconds, audioFile: i == 3 ? nil : "snapshot-sample-\(i).wav")
        }
    }()

    static func manyItems(_ count: Int) -> [HistoryItem] {
        (0..<count).map { i in
            HistoryItem(date: Date().addingTimeInterval(-Double(i) * 5400), mode: .dictate, rawTranscript: "sample \(i)",
                        output: t("見本の文 \(i)。", "Sample text \(i). ") + String(repeating: t("長さをそろえない文です。", "Lengths vary. "), count: i % 9), appName: "Notes")
        }
    }

    static func dictionary() -> DictionaryStore {
        let store = DictionaryStore(file: nil)
        store.register("佐藤 蒼", heard: [])
        store.register("議事録ボット", heard: ["議事録ぼっと"], source: .auto)
        store.register("PostgreSQL", heard: ["ポストグレス", "ポスグレ", "ポストグレスキューエル"])
        store.register("会議室 Aoba", heard: ["会議室あおば"])
        store.register("Claude Code", heard: ["クロードコード", "クラウドコード"])
        return store
    }

    static var stats: UsageStats {
        var stats = UsageStats(sessions: 214)
        for offset in 0..<74 {
            let day = Calendar.current.date(byAdding: .day, value: -offset, to: Date())!
            let words = offset % 7 == 5 ? 0 : 120 + (offset * 97) % 410
            stats.dailyWords[StatsStore.dayKey(day)] = words
            stats.totalWords += words
        }
        stats.totalSeconds = Double(stats.totalWords) / 142 * 60
        return stats
    }

    static var waveform: Waveform {
        let peaks = (0..<96).map { i -> Float in
            let x = Double(i)
            let level = abs(sin(x * 0.55)) * (0.55 + 0.45 * sin(x * 0.17))
            return Float(max(0.04, i % 23 > 19 ? level * 0.1 : level))
        }
        return Waveform(peaks: peaks, duration: 24)
    }
}
