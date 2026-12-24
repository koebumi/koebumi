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
                ("voicebar-retry-failed", .message(DictationController.retryFailedMessage(TranscriptionError.empty), isError: true), .dictate),
                ("voicebar-missing-model", .message(MissingModelRecovery.notice(LocalSpeechModel.whisperTurbo.title, download: .downloading(0)), isError: true), .dictate),
                ("voicebar-missing-model-failed", .message(MissingModelRecovery.failureNotice(LocalSpeechModel.whisperTurbo.title), isError: true), .dictate),
                ("voicebar-missing-model-both", .message(MissingModelRecovery.notice(LocalSpeechModel.whisperTurbo.title, download: .failed("")), isError: true), .dictate),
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

        /// ペンを出した所、線を描いた所、許可がないとき。本物の画面は撮らず、見本の画面に重ねて描く
        func renderPen() async {
            let size = NSSize(width: 900, height: 560)
            let pen = controller.pen
            func ring(_ center: CGPoint, _ rx: CGFloat, _ ry: CGFloat) -> [CGPoint] {
                (0...40).map { i in
                    let a = CGFloat(i) / 40 * 2.08 * .pi - 1.4, wobble = 1 + 0.03 * sin(a * 3)
                    return CGPoint(x: center.x + rx * wobble * cos(a), y: center.y + ry * wobble * sin(a))
                }
            }
            let lines = [ring(CGPoint(x: 610, y: 238), 120, 48),
                         (0...20).map { CGPoint(x: 150 + CGFloat($0) * 9, y: 400 + 4 * sin(CGFloat($0) / 2)) }]
            let strokes = lines.enumerated().map { PenStroke(id: $0, display: 0, screen: size, points: $1) }
            let states: [(String, Bool, [PenStroke], PenSession.Note?, Bool)] = [
                ("pen-out", true, [], nil, true),
                ("pen-drawn", true, strokes, nil, false),
                ("pen-full", true, strokes, .full, false),
                ("pen-kept", false, strokes, nil, true),
                ("pen-not-allowed", false, [], .notAllowed, false),
            ]
            for (name, isOut, strokes, note, hover) in states {
                controller.setPreviewState(.recording, mode: .dictate, notice: name == "pen-kept" ? .elapsed(23) : .none)
                pen.setPreview(isOut: isOut, strokes: strokes, note: note)
                let view = ZStack(alignment: .bottom) {
                    PenSampleScreen()
                    if isOut {
                        PenCanvasPreview(strokes: strokes.map(\.points))
                        PenHintView(pen: pen).frame(maxHeight: .infinity, alignment: .top).padding(.top, 14)
                    }
                    VoiceBarView(controller: controller, settings: SettingsStore.shared).environment(\.previewsBarControls, hover).padding(.bottom, 12)
                }.frame(width: size.width, height: size.height)
                await render(view, name, size: size)
            }
            // 貼り付ける画像。見本の画面を撮ったことにして、本物と同じ処理で線を入れる
            let screen = NSHostingView(rootView: PenSampleScreen().frame(width: size.width, height: size.height))
            screen.frame = NSRect(origin: .zero, size: size)
            screen.appearance = NSAppearance(named: args.contains("--dark") ? .darkAqua : .aqua)
            if let rep = screen.bitmapImageRepForCachingDisplay(in: screen.bounds) {
                screen.cacheDisplay(in: screen.bounds, to: rep)
                for (i, shot) in PenLayout.shots(strokes).enumerated() {
                    let scale = CGFloat(rep.pixelsWide) / size.width
                    let crop = shot.crop.applying(CGAffineTransform(scaleX: scale, y: scale))
                    if let image = rep.cgImage?.cropping(to: crop) {
                        try? ScreenCapture.compose(image, shot: shot)?.write(to: dir.appendingPathComponent("pen-image-\(i + 1).png"))
                    }
                }
            }
            pen.setPreview()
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
                // 前の回答が途中で終わっている
                ("answer-card-follow-up-partial", AnswerCardContent(question: "続きを教えて", answer: "配列そのものを並べ替えるなら `sort()` を使います。",
                                                                    previous: [AskTurn(question: "Swift で配列を並べ替えるには", answer: "元の配列を変えずに並べ替えるなら `sorted()`、配列そのものを並べ替えるなら", isPartial: true)])),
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

        /// セットアップの各段階。この Mac の許可は確かめず、決まった状態を見せる
        func renderOnboarding() async {
            var status = SetupStatus()
            func step(_ name: String, showing: SetupStep? = nil, tryText: String = "", models: LocalModelStore? = nil) async {
                let view = OnboardingView(preview: status, showing: showing, tryText: tryText, models: models ?? LocalModelStore(preview: [:]))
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
            // 音声認識を選ぶ段階。もう選んである人には出ない
            status.offersEngine = true
            await step("onboarding-4-engine")
            await step("onboarding-4-engine-partial", models: LocalModelStore(preview: [:], partial: [.haas15, .qwen3Small]))
            let model = LocalSpeechModel.recommended(for: SettingsStore.shared.settings.dictationLanguages)
            await step("onboarding-4-engine-failed", models: LocalModelStore(preview: [model: .failed(t("通信できませんでした", "Could not connect"))]))
            let downloading = LocalModelStore(preview: [model: .downloading(0.42)], waiting: model)
            status.engineDownloading = true
            await step("onboarding-4-engine-downloading", showing: .engine, models: downloading)
            await step("onboarding-5-try-downloading", models: downloading)
            // 設定の画面で、おすすめとは別のモデルを選んで待っているとき
            let other: LocalSpeechModel = model == .kanaria ? .haas15 : .kanaria
            await step("onboarding-4-engine-downloading-other", showing: .engine, models: LocalModelStore(preview: [other: .downloading(0.42)], waiting: other))
            status.engineDownloading = false
            status.engineChosen = true
            await step("onboarding-4-engine-done", showing: .engine)
            status.offersEngine = false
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
                // 使っているモデルのファイルが消えて、取り直しているところと、取り直せなかったところ
                ("engines-missing", ["ja-JP"], .local(.haas15), [.haas15: .downloading(0.42)]),
                ("engines-missing-failed", ["ja-JP"], .local(.haas15), [.haas15: .failed(t("通信できませんでした", "Could not connect"))]),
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
                let store = LocalModelStore(preview: models, partial: name == "engines-partial" ? [.haas15, .kanaria, .moss] : name == "engines-missing-failed" ? [.haas15] : [],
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
        if only == "pen" {
            await renderPen()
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
        func renderMain(_ name: String, history: HistoryStore? = nil, stats other: StatsStore? = nil, palette: CommandPaletteModel? = nil, hoversChart: Bool = false,
                        settings: AppSettings? = nil, files: FilesPreview? = nil) async {
            Navigation.shared.showOnboarding = false
            Navigation.shared.showPalette = palette != nil
            let view = MainView()
                .environmentObject(settings.map(SettingsStore.init(preview:)) ?? SettingsStore.shared)
                .environmentObject(history ?? samples)
                .environmentObject(words)
                .environmentObject(PersonalizationStore.shared)
                .environmentObject(other ?? stats)
                .environmentObject(Navigation.shared)
                .environmentObject(controller)
                .environment(\.palettePreview, palette)
                .environment(\.filesPreview, files ?? FilesPreview(store: FileTranscriptionStore(preview: .empty), models: LocalModelStore(preview: [:])))
                .environment(\.snapshotHoversChart, hoversChart)
            await render(view, name, size: mainSize, titled: true)
            Navigation.shared.showPalette = false
        }

        /// ファイルの書き起こしの各状態
        func renderFiles() async {
            let source = FileTranscriptionStore.Source(url: URL(fileURLWithPath: t("/tmp/定例会議 12月10日.mp4", "/tmp/Weekly meeting Dec 10.mp4")), duration: 2530)
            var long = source
            long.url = URL(fileURLWithPath: "/tmp/" + String(repeating: t("2026年度_第3四半期_全社定例会議_", "2026_Q3_company_all_hands_"), count: 5) + t("録画_最終版(2).mp4", "recording_final(2).mp4"))
            let timed = SnapshotSamples.transcript(timed: true), estimated = SnapshotSamples.transcript(timed: false)
            var haas = AppSettings(), cloud = AppSettings(), bilingual = AppSettings()
            haas.dictationLanguages = ["ja-JP"]
            SpeechEngineChoice.local(.haas15).apply(to: &haas)
            SpeechEngineChoice.cloud(.openai).apply(to: &cloud)
            bilingual.dictationLanguages = ["ja-JP", "en-US"]
            let ready = LocalModelStore(preview: [.haas15: .ready]), none = LocalModelStore(preview: [:])
            typealias Store = FileTranscriptionStore
            let states: [(String, AppSettings, Store, LocalModelStore)] = [
                ("files-unreadable", haas, Store(preview: .empty, problem: "memo.txt: " + (AudioFileError.unsupported("txt").errorDescription ?? "")), ready),
                ("files-ready", bilingual, Store(preview: .ready, source: source), ready),
                ("files-ready-cloud", cloud, Store(preview: .ready, source: source), none),
                ("files-ready-no-key", cloud, Store(preview: .ready, source: source, hasKey: false), none),
                ("files-ready-no-model", haas, Store(preview: .ready, source: source), none),
                ("files-running", haas, Store(preview: .running, source: source, sections: estimated, position: 62, engines: [haas.sttName]), ready),
                ("files-yielding", haas, Store(preview: .running, source: source, sections: estimated, position: 62, isYielding: true, engines: [haas.sttName]), ready),
                ("files-waiting-service", cloud, Store(preview: .running, source: source, sections: estimated, position: 62, isPausedByService: true, engines: [cloud.sttName]), none),
                ("files-changed", haas, Store(preview: .stopped, source: source, sections: estimated, position: 62, problem: AudioFileError.changed.errorDescription,
                                              needsRestart: true, engines: [haas.sttName]), ready),
                ("files-read-failed", haas, Store(preview: .stopped, source: source, sections: estimated, position: 62, problem: AudioFileError.readFailed(75).errorDescription,
                                                  engines: [haas.sttName]), ready),
                // 長い名前のファイルと、途中で変えたエンジン
                ("files-long-name", haas, Store(preview: .running, source: long, sections: estimated, position: 1200, engines: [haas.sttName, bilingual.sttName]), ready),
                ("files-long-name-ready", haas, Store(preview: .ready, source: long), ready),
                ("files-long-name-finished", haas, Store(preview: .finished, source: long, sections: estimated, position: 2530, engines: [haas.sttName, bilingual.sttName]), ready),
                ("files-canceled", haas, Store(preview: .stopped, source: source, sections: estimated, position: 62, engines: [haas.sttName]), ready),
                ("files-failed-cloud", cloud, Store(preview: .stopped, source: source, sections: estimated, position: 62,
                                                    problem: t("通信できませんでした。インターネットの接続を確かめてください。", "Could not connect. Check your internet connection."), engines: [cloud.sttName]), none),
                ("files-finished", bilingual, Store(preview: .finished, source: source, sections: timed, position: 2530, engines: [bilingual.sttName]), ready),
                ("files-finished-estimated", haas, Store(preview: .finished, source: source, sections: estimated, position: 2530, engines: [haas.sttName]), ready),
                ("files-no-speech", haas, Store(preview: .finished, source: source, position: 2530, engines: [haas.sttName]), ready),
            ]
            for (name, settings, store, models) in states {
                await renderMain(name, settings: settings, files: FilesPreview(store: store, models: models))
            }
            // ほかの画面にいるときの、サイドバーの印
            Navigation.shared.go(.home)
            for (name, store) in [("sidebar-files-running", Store(preview: .running, source: source, position: 1500)),
                                  ("sidebar-files-finished", Store(preview: .finished, source: source, sections: timed, position: 2530, isUnseen: true))] {
                await renderMain(name, files: FilesPreview(store: store, models: ready))
            }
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
            case .files:
                await renderFiles()
            case .engines:
                await renderEngines()
            case .privacy:
                Navigation.shared.go(.privacy, to: .setting(t("すべてのデータを削除", "Delete all data")))
                await renderMain("privacy-target")
            case .style:
                Navigation.shared.go(.style, to: .setting(t("定型文", "Snippets")))
                await renderMain("style-target")
                Navigation.shared.go(.style, to: .setting(t("Claude Code・Codex・T3 Code を見分ける", "Detect Claude Code, Codex and T3 Code")))
                await renderMain("style-agents")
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
        await renderVoiceBarMotion()
        await renderPen()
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

/// ペンの見た目を確かめるための、見本のアプリの画面
private struct PenSampleScreen: View {
    var body: some View {
        ZStack {
            SnapshotWallpaper()
            VStack(alignment: .leading, spacing: 18) {
                Text(t("今月の予定", "This month")).font(.ui(22, .semibold)).foregroundStyle(Palette.text)
                HStack(spacing: 60) {
                    ForEach(0..<3, id: \.self) { i in
                        RoundedRectangle(cornerRadius: 12).fill(Palette.card).frame(height: 110)
                            .overlay(Text(t("カード \(i + 1)", "Card \(i + 1)")).font(.ui(14)).foregroundStyle(Palette.textSecondary))
                    }
                }
                Text(t("金曜までに、見積もりと進め方を確かめます。", "We will confirm the estimate and plan by Friday.")).font(.ui(15)).foregroundStyle(Palette.text)
                    .padding(.top, 60)
                Spacer()
            }
            .padding(30)
            .background(RoundedRectangle(cornerRadius: 12).fill(Palette.panel))
            .padding(EdgeInsets(top: 80, leading: 60, bottom: 90, trailing: 60))
        }
    }
}

/// 本物の層と同じ部品で、線を描く
private struct PenCanvasPreview: NSViewRepresentable {
    var strokes: [[CGPoint]]
    func makeNSView(context: Context) -> PenCanvas { PenCanvas(display: 0) }
    func updateNSView(_ view: PenCanvas, context: Context) { view.strokes = strokes }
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
        // 途中で終わった回答
        let partial = [
            HistoryItem(date: Date().addingTimeInterval(-200 * 60), mode: .ask, rawTranscript: t("北岳への登り方は", "How do I climb Mount Kita"),
                        output: t("広河原まではバスで行き、そこから", "Take the bus to Hirogawara, and from there"), errorMessage: t("途中で止めました", "Stopped before it finished"),
                        appName: "Safari", appBundleID: "com.apple.Safari", askAction: "answer", cutoff: .stopped),
            HistoryItem(date: Date().addingTimeInterval(-210 * 60), mode: .ask, status: .failed, rawTranscript: t("2 番目に高い山は", "What is the second tallest"),
                        output: t("北岳（3,193 m）です。山梨県の", "Mount Kita (3,193 m) in"), errorMessage: LLMError.interrupted.localizedDescription,
                        appName: "Safari", appBundleID: "com.apple.Safari", askAction: "answer", cutoff: .cut),
        ]
        return rows.enumerated().map { i, row in
            HistoryItem(date: Date().addingTimeInterval(-row.minutes * 60), mode: row.mode, rawTranscript: row.raw, output: row.output,
                        appName: row.app, appBundleID: row.bundle, duration: row.seconds, audioFile: i == 3 ? nil : "snapshot-sample-\(i).wav")
        } + partial
    }()

    /// ファイルの書き起こしの見本。timed なら、語の時刻が付くエンジンの結果
    static func transcript(timed: Bool) -> [TranscribedSection] {
        let rows: [(TimeInterval, TimeInterval, String)] = [
            (2.1, 20.4, t("それでは、定例会議を始めます。今日は、来月の展示会の準備と、サポートの体制の 2 つを話します。資料は先ほど共有しました。",
                          "Let's start the weekly meeting. Today we'll cover two things: preparing for next month's exhibition, and how we staff support. I've just shared the slides.")),
            (23.2, 41.0, t("まず展示会ですが、ブースの場所が決まりました。入り口から近いので、去年より多くの人に来てもらえると思います。",
                           "First, the exhibition. Our booth location is confirmed. It's close to the entrance, so I expect more visitors than last year.")),
            (43.5, 61.0, t("パンフレットは、佐藤さんが今週中に原稿をまとめます。印刷には 5 日かかるので、金曜までに確認をお願いします。",
                           "Sato will finish the brochure draft this week. Printing takes five days, so please review it by Friday.")),
        ]
        return rows.map { TranscribedSection(start: $0, end: $1, text: $2, words: timed ? [TimedText(text: $2, start: $0, end: $1)] : []) }
    }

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
