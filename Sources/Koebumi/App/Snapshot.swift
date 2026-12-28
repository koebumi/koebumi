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

        // `--share 0/3` なら、描く画面を 3 つに分けた 1 つ目だけを書き出す。同時に流して早く終える
        let share = args.firstIndex(of: "--share").flatMap { $0 + 1 < args.count ? args[$0 + 1].split(separator: "/").compactMap { Int($0) } : nil } ?? [0, 1]
        var drawn = 0
        func render<V: View>(_ view: V, _ name: String, size: NSSize, titled: Bool = false) async {
            drawn += 1
            guard drawn % share[1] == share[0] else { return }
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
                        settings: AppSettings? = nil, files: FilesPreview? = nil, meetings: MeetingsPreview? = nil,
                        cues: MeetingCues? = nil, cuePreview: CuePreview? = nil, size: NSSize? = nil) async {
            Navigation.shared.showOnboarding = false
            Navigation.shared.showPalette = palette != nil
            let view = MainView()
                .environmentObject(settings.map(SnapshotCues.store) ?? SettingsStore.shared)
                .environmentObject(history ?? samples)
                .environmentObject(words)
                .environmentObject(PersonalizationStore.shared)
                .environmentObject(other ?? stats)
                .environmentObject(Navigation.shared)
                .environmentObject(controller)
                .environment(\.palettePreview, palette)
                .environment(\.filesPreview, files ?? FilesPreview(store: FileTranscriptionStore(preview: .empty), models: LocalModelStore(preview: [:])))
                .environment(\.meetingsPreview, meetings ?? MeetingsPreview(store: MeetingStore(preview: []), controller: MeetingController(preview: .idle),
                                                                             minutes: MinutesCoordinator(preview: [:])))
                .environment(\.snapshotHoversChart, hoversChart)
                .environment(\.meetingCues, cues)
                .environment(\.cuePreview, cuePreview)
            await render(view, name, size: size ?? mainSize, titled: true)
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

        /// 議事録の各状態
        func renderMeetings() async {
            typealias Samples = SnapshotSamples.Meetings
            var ready = AppSettings(), cloud = AppSettings()
            ready.minutesProvider = .claude
            SpeechEngineChoice.cloud(.openai).apply(to: &cloud)
            cloud.minutesProvider = .claude
            let undecided = AppSettings()
            let content = Samples.content(minutes: true), plain = Samples.content(minutes: false)
            let started = Date().addingTimeInterval(-754)

            /// 会議を 1 つ開いた画面
            func open(_ name: String, _ meeting: Meeting, _ content: MeetingContent, settings: AppSettings? = nil, controller: MeetingController? = nil,
                      state: MinutesCoordinator.State? = nil, tab: MeetingTab = .minutes, line: String? = nil, unread: Int? = nil, search: String? = nil, hovered: Int? = nil, choosingEngine: Bool = false, size: NSSize? = nil) async {
                Navigation.shared.open(meeting: meeting.id)
                await renderMain(name, settings: settings ?? ready, meetings: MeetingsPreview(
                    store: MeetingStore(preview: [(meeting, content)]), controller: controller ?? MeetingController(preview: .idle),
                    minutes: MinutesCoordinator(preview: state.map { [meeting.id: $0] } ?? [:]), tab: tab, openedLine: line, unread: unread, search: search, hoveredUtterance: hovered, choosingEngine: choosingEngine), size: size)
            }
            func recorder(_ meeting: Meeting, since: Date = started, _ warnings: [MeetingController.Warning] = []) -> MeetingController {
                let controller = MeetingController(preview: .recording, meetingID: meeting.id, startedAt: since, warnings: warnings)
                controller.levels.me = 0.18
                controller.levels.others = 0.62
                return controller
            }

            Navigation.shared.go(.meetings)
            await renderMain("meetings-empty-cloud", settings: cloud)
            await renderMain("meetings-start-failed", meetings: MeetingsPreview(
                store: MeetingStore(preview: []), controller: MeetingController(preview: .idle, startError: t("マイクが許可されていません。", "The microphone isn’t allowed.")),
                minutes: MinutesCoordinator(preview: [:])))
            await renderMain("meetings-starting", meetings: MeetingsPreview(
                store: MeetingStore(preview: Samples.list), controller: MeetingController(preview: .starting, opening: [Samples.list[0].0.id]), minutes: MinutesCoordinator(preview: [:])))
            await renderMain("meetings-empty-starting", meetings: MeetingsPreview(
                store: MeetingStore(preview: []), controller: MeetingController(preview: .starting), minutes: MinutesCoordinator(preview: [:])))
            let list = MeetingStore(preview: Samples.list)
            let states: [UUID: MinutesCoordinator.State] = [Samples.list[2].0.id: .writing, Samples.list[3].0.id: .failed(Samples.failure)]
            await renderMain("meetings-list", settings: cloud, meetings: MeetingsPreview(store: list, controller: MeetingController(preview: .idle), minutes: MinutesCoordinator(preview: states)))
            await renderMain("meetings-list-recording", settings: ready, meetings: MeetingsPreview(
                store: list, controller: recorder(Samples.list[0].0), minutes: MinutesCoordinator(preview: states)))

            let live = Samples.meeting(stage: .recording)
            await open("meeting-recording", live, plain, controller: recorder(live))
            await open("meeting-recording-waiting", live, MeetingContent(), controller: recorder(live, since: Date().addingTimeInterval(-4)))
            await open("meeting-recording-warnings", live, plain, controller: recorder(live, [.noSystemAudio, .transcription(Samples.failure)]))
            await open("meeting-recording-disk", live, plain, controller: recorder(live, since: Date().addingTimeInterval(-4210), [.noMicrophone, .lowDisk]))
            await open("meeting-recording-reading-back", live, plain, controller: recorder(live), unread: 2)
            await open("meeting-recording-reading-back-none", live, plain, controller: recorder(live), unread: 0)
            var room = live
            room.kind = .inPerson
            await open("meeting-recording-room", room, Samples.inRoom(plain), controller: recorder(room))
            // 話している途中の文
            for (name, spans) in Samples.drafts(after: plain.utterances.last?.end ?? 0) {
                let controller = recorder(live)
                for (speaker, spans) in spans { controller.drafts.show(spans, for: speaker) }
                await open("meeting-recording-draft-\(name)", live, plain, controller: controller)
            }
            let first = recorder(live, since: Date().addingTimeInterval(-4))
            first.drafts.show([DraftSpan(id: 1, start: 1, end: 4, text: t("おはようございます。では、", "Good morning, so"))], for: .others)
            await open("meeting-recording-draft-first", live, MeetingContent(), controller: first)

            await open("meeting-transcribing", Samples.meeting(stage: .transcribing), plain)
            await open("meeting-transcribing-text", Samples.meeting(stage: .transcribing), plain, tab: .transcript)
            var stopped = Samples.meeting(stage: .transcribing)
            stopped.problem = Samples.failure
            await open("meeting-stopped", stopped, plain, settings: undecided)
            await open("meeting-stopped-ready", stopped, plain, state: .failed(Samples.failure))
            // 録音のファイルがなくなって、続きを書き起こせない会議
            stopped.stage = .finished
            stopped.hasAudio = false
            await open("meeting-stopped-empty", stopped, MeetingContent(), settings: undecided)
            let done = Samples.meeting(stage: .finished)
            await open("meeting-minutes", done, content)
            // 議事録を作った後に、メモを書き足した会議
            var changed = content, joined = content
            changed.minutes?.material = MeetingContent(utterances: content.utterances).material
            joined.minutes?.isJoinedOnly = true
            await open("meeting-outdated", done, changed)
            await open("meeting-joined-only", done, joined)
            // 担当か期限を、会議の文で確かめられなかった議事録
            var unconfirmed = content
            unconfirmed.minutes?.actions = Samples.unconfirmed
            await open("meeting-unconfirmed", done, unconfirmed)
            var holes = done
            holes.missed = [.init(speaker: .others, start: 52, end: 60), .init(speaker: .me, start: 1203, end: 1233), .init(speaker: .others, start: 1310, end: 1340), .init(speaker: .others, start: 2000, end: 2030)]
            await open("meeting-missed", holes, content)
            await open("meeting-missed-again", holes, content, controller: MeetingController(preview: .idle, missedProblems: [holes.id: t("Whisper large-v3 turbo をまだダウンロードしていません。ダウンロードするか、ほかのエンジンを選んでください。", "Whisper large-v3 turbo isn’t downloaded yet. Download it or choose another engine.")]))
            await open("meeting-missed-retrying", holes, changed, controller: MeetingController(preview: .idle, retryingMissed: [holes.id]))
            await open("meeting-preparing", live, MeetingContent(), controller: MeetingController(preview: .starting, opening: [live.id]))
            await open("meeting-missed-text", holes, content, tab: .transcript)
            await open("meeting-missed-all", holes, MeetingContent())
            await open("meeting-notes-empty", done, MeetingContent(utterances: content.utterances, minutes: content.minutes), tab: .notes)
            await open("meeting-sources", done, content, line: "actions-0")
            await open("meeting-transcript", done, content, tab: .transcript)
            await open("meeting-transcript-hover", done, content, tab: .transcript, hovered: content.utterances.dropFirst().first?.id)
            await open("meeting-transcript-search", done, content, tab: .transcript, search: t("パンフレット", "brochure"))
            // ウインドウのいちばん小さい大きさ
            await open("meeting-transcript-narrow", done, content, tab: .transcript, size: NSSize(width: 900, height: 600))
            await open("meeting-transcript-search-narrow", done, content, tab: .transcript, search: t("パンフレット", "brochure"), size: NSSize(width: 900, height: 600))
            await open("meeting-transcript-search-none", done, content, tab: .transcript, search: t("見つからない語", "nothing like this"))
            var inPerson = done
            inPerson.kind = .inPerson
            await open("meeting-transcript-room", inPerson, Samples.inRoom(content), tab: .transcript)
            await open("meeting-notes", done, content, tab: .notes)
            await open("meeting-writing", done, plain, state: .writing)
            await open("meeting-rewriting", done, content, state: .writing)
            await open("meeting-choose-ai", done, plain, settings: undecided)
            var off = AppSettings()
            off.minutesProvider = LLMProvider.none
            await open("meeting-minutes-off", done, plain, settings: off)
            var chosen = AppSettings()
            chosen.minutesProvider = .openAICompatible
            await open("meeting-choose-ai-openai", done, plain, settings: chosen, choosingEngine: true)
            await open("meeting-not-written", done, plain)
            await open("meeting-failed", done, plain, state: .failed(Samples.failure))
            await open("meeting-no-speech", done, MeetingContent(), settings: undecided)

            // 自分で止めていないのに、録音が止まったとき
            let cut = Samples.meeting(stage: .transcribing), reason = t("Mac がスリープしたので録音を止めました。ここまでの録音は残っています。", "Recording stopped because the Mac went to sleep. What was recorded so far is kept.")
            for (name, id) in [("meeting-cut-off", cut.id), ("meetings-cut-off", nil)] as [(String, UUID?)] {
                if let id { Navigation.shared.open(meeting: id) } else { Navigation.shared.go(.meetings) }
                let controller = MeetingController(preview: .idle)
                controller.stopReason = reason
                await renderMain(name, settings: ready, meetings: MeetingsPreview(
                    store: MeetingStore(preview: [(cut, plain)]), controller: controller, minutes: MinutesCoordinator(preview: [:])))
            }
            // ほかの画面にいる間の、サイドバーの印
            Navigation.shared.go(.home)
            await renderMain("meeting-recording-elsewhere", meetings: MeetingsPreview(
                store: MeetingStore(preview: [(live, plain)]), controller: recorder(live), minutes: MinutesCoordinator(preview: [:])))
            Navigation.shared.go(.meetingSettings, to: .setting(t("議事録を書く AI", "AI for meeting minutes")))
            await renderMain("meeting-engine-settings", settings: ready)
            await renderMain("meeting-engine-settings-undecided", settings: undecided)
            var compat = AppSettings()
            compat.minutesProvider = .openAICompatible
            await renderMain("meeting-engine-settings-openai", settings: compat)
            var server = compat
            server.minutesCompatService = .custom
            await renderMain("meeting-engine-settings-custom", settings: server)
            var codex = AppSettings()
            codex.minutesProvider = .codex
            await renderMain("meeting-engine-settings-codex", settings: codex)

            // 会議の検知。設定と、始まり・終わりの知らせ
            let detection = t("会議の始まりと終わりを知らせる", "Tell me when meetings start and end")
            var silenced = ready
            silenced.silencedMeetingApps = ["com.apple.FaceTime": "FaceTime", "com.example.unknown": ""]
            var undetected = silenced
            undetected.detectMeetings = false
            for (name, settings) in [("meeting-detection-settings", ready), ("meeting-detection-settings-silenced", silenced), ("meeting-detection-settings-off", undetected)] {
                Navigation.shared.go(.meetingSettings, to: .setting(detection))
                await renderMain(name, settings: settings)
            }
            await renderNotices()

            await renderEdge()
            Navigation.shared.go(.meetings)
        }

        /// 会議の始まりと終わりの知らせ
        func renderNotices() async {
            let zoom = MeetingApp(id: "us.zoom.xos", name: "Zoom")
            let notices: [(String, MeetingApp?, Bool)] = [
                ("meeting-notice-started", zoom, false),
                ("meeting-notice-started-long", MeetingApp(id: "com.example.long", name: "Example Conference for Enterprise (Beta)"), false),
                ("meeting-notice-started-unknown", MeetingApp(id: "com.example.unknown"), false),
                ("meeting-notice-started-hover", zoom, true),
                ("meeting-notice-ending", nil, false),
            ]
            let size = NSSize(width: 440, height: 120)
            for (name, app, hovers) in notices {
                // 終わりの知らせは、写すまでの 0.9 秒を足して、残り 43 秒で写す
                let notice = app.map { MeetingDetector.Notice.started($0) } ?? .ending(Date().addingTimeInterval(43.5))
                await render(MeetingNoticeView(notice: notice, settings: SettingsStore(preview: AppSettings()), previewsHover: hovers)
                    .frame(width: size.width, height: size.height).background(SnapshotWallpaper()), name, size: size)
            }
        }

        /// 録音を始める前の準備。議事録の画面の行と、準備の画面と、設定の「会議」
        func renderPrepare() async {
            typealias Samples = SnapshotCues
            let list = SnapshotSamples.Meetings.list, none = Samples.noMaterials
            func openAI(_ settings: inout AppSettings) { (settings.minutesProvider, settings.minutesCompatService) = (.openAICompatible, .openai) }
            let overflowing = Samples.many(tokens: CueMaterials.limit / 10)
            let states: [(String, MeetingCues)] = [
                ("off", Samples.beforeRecording(isOn: false)), ("ready", Samples.beforeRecording()), ("no-materials", Samples.beforeRecording(materials: none)), ("no-key", Samples.beforeRecording(key: nil)),
                ("general", Samples.beforeRecording(isGeneral: true, materials: none)), ("reading", Samples.beforeRecording(materials: Samples.unread)),
                ("unreadable", Samples.beforeRecording(materials: Samples.unreadable)), ("too-many", Samples.beforeRecording(materials: overflowing)),
            ]
            func screen(_ name: String, _ cues: MeetingCues, isEmpty: Bool, _ controller: MeetingController? = nil, settings: AppSettings? = nil, size: NSSize? = nil) async {
                let controller = controller ?? MeetingController(preview: .idle)
                await renderMain(name, settings: settings ?? cues.settings.settings, meetings: MeetingsPreview(store: MeetingStore(preview: isEmpty ? [] : list), controller: controller, minutes: MinutesCoordinator(preview: [:])), cues: cues, size: size)
            }
            Navigation.shared.go(.meetings)
            for (i, (name, cues)) in states.enumerated() {
                await screen("prepare-list-" + name, cues, isEmpty: false)
                if i < 4 { await screen("prepare-empty-" + name, cues, isEmpty: true) }
            }
            // ウインドウのいちばん小さい大きさ
            let narrow = NSSize(width: 900, height: 600)
            await screen("prepare-narrow-no-key", states[3].1, isEmpty: false, size: narrow)
            await screen("prepare-narrow-empty-no-key", states[3].1, isEmpty: true, size: narrow)
            await screen("prepare-narrow-ready", states[1].1, isEmpty: false, size: narrow)
            // 準備中は出したまま。録音中は出さない。議事録の AI の案内とは、縦に並ぶ
            await screen("prepare-starting", states[1].1, isEmpty: false, MeetingController(preview: .starting))
            await screen("prepare-recording", states[1].1, isEmpty: false, MeetingController(preview: .recording, meetingID: list[0].0.id, startedAt: Date().addingTimeInterval(-754)))
            await screen("prepare-list-undecided", states[0].1, isEmpty: false, settings: AppSettings())
            await screen("prepare-empty-undecided", states[0].1, isEmpty: true, settings: AppSettings())

            for (name, cues) in states + [("many", Samples.beforeRecording(materials: Samples.many())), ("no-minutes-key", Samples.beforeRecording(key: nil, change: openAI))] {
                let sheet = MeetingPrepareSheet(outlook: CueOutlook(cues))
                await render(sheet, "prepare-sheet-" + name, size: NSHostingView(rootView: sheet.environment(\.isSnapshot, true)).fittingSize)
            }

            let ready = states[1].1
            for (name, row) in [("top", nil), ("cues", t("会議で出た質問に答える", "Answer questions asked in meetings")), ("bottom", t("会議の録音を残す", "Keep meeting recordings"))] as [(String, String?)] {
                Navigation.shared.go(.meetingSettings, to: row.map { .setting($0) })
                await renderMain("prepare-settings-" + name, settings: ready.settings.settings, cues: ready)
            }
            // 「会議」へ移る行
            for page in [SidebarItem.engines, .privacy] {
                Navigation.shared.go(page)
                await renderMain("prepare-link-\(page.rawValue)", settings: ready.settings.settings, cues: ready, size: NSSize(width: width, height: page == .engines ? 2300 : 1100))
            }
            Navigation.shared.go(.meetings)
        }

        /// 録音中のつまみと窓、メニューバーの印
        func renderEdge() async {
            typealias Samples = SnapshotSamples.Meetings
            let plain = Samples.content(minutes: false), started = Date().addingTimeInterval(-754), live = Samples.meeting(stage: .recording)
            var room = live
            room.kind = .inPerson
            let reason = t("Mac がスリープしたので録音を止めました。ここまでの録音は残っています。", "Recording stopped because the Mac went to sleep. What was recorded so far is kept.")
            func recorder(_ meeting: Meeting, since: Date = started, _ warnings: [MeetingController.Warning] = []) -> MeetingController {
                let controller = MeetingController(preview: .recording, meetingID: meeting.id, startedAt: since, warnings: warnings)
                controller.levels.me = 0.18
                controller.levels.others = 0.62
                return controller
            }
            /// つまみの下に敷く地
            enum Ground { case wallpaper, white, black }
            /// 窓に載せているところ、欄を押したところ
            enum Pointer { case away, over, typing }
            typealias Cues = SnapshotCues
            func edge(_ name: String, _ shown: EdgeHover.Stage, _ controller: MeetingController, content: MeetingContent? = nil, side: EdgeSide = .right, reason: String? = nil,
                      cues: MeetingCues? = nil, question: String = "", then later: MeetingCue? = nil, isPinned: Bool = false, guides: Bool = false, touch: EdgeDock.State.Touch = .none,
                      ground: Ground = .wallpaper, unread: Int? = nil, pointer: Pointer = .away, hovers: Bool = false, speaks: Bool = false, opensNotice: Bool = false,
                      height: CGFloat = .infinity, isRoom: Bool = false) async {
                let model = MeetingWindowModel(), answers = MeetingWindowAnswers()
                model.start = controller.startedAt ?? started
                if let reason { model.stop(because: reason) }
                model.isGuiding = guides
                cues?.desk.question = question
                let link = cues.map { MeetingCueLink($0, to: answers) {} }
                link?.glance.window = shown
                if let later { link?.glance.receive([Cues.brochures, later]) }
                link?.update()
                let state = EdgeDock.State(side: side, shown: shown, isPinned: isPinned, isExpanded: shown == .open || touch != .none, touch: touch, room: height, isOverWindow: pointer != .away, isTyping: pointer == .typing)
                let store = MeetingStore(preview: [(isRoom ? room : live, content ?? Cues.talk(plain, cues?.cues ?? []))])
                let tab = EdgeTab(state: state) { MeetingTabContent(controller: controller, model: model, answers: answers) }, isCentered = guides || reason != nil
                let window = EdgeWindow { MeetingWindowView(controller: controller, model: model, answers: answers, store: { store }) }
                // 答えだけの窓は、会話の窓を開いたときと同じ所に、答えの字が来る
                let lift = shown == .peek && !guides && height == .infinity ? ChatFollow.below - ChatPeek.inset(isLow: false) - (answers.hasNext ? ChatPeek.next : 0) : 0
                let scene = HStack(alignment: isCentered ? .center : .bottom, spacing: EdgePlacement.gap) {
                    if side == .right, shown != .closed { window.padding(.bottom, lift) }
                    tab.padding(.bottom, isCentered || shown == .closed ? 0 : EdgePlacement.drop)
                    if side == .left, shown != .closed { window.padding(.bottom, lift) }
                }
                .environmentObject(state)
                .environment(\.hoversAnswer, hovers)
                .environment(\.chatSpeaks, speaks)
                .environment(\.opensChatNotice, opensNotice)
                .environment(\.meetingsPreview, unread.map { MeetingsPreview(store: store, controller: controller, minutes: MinutesCoordinator(preview: [:]), unread: $0) })
                let size = NSSize(width: shown == .closed ? 100 : 376, height: shown == .open && reason == nil || shown == .peek && !guides ? 374 : 150)
                await render(scene.padding(.vertical, 14).padding(.horizontal, EdgePlacement.edge).frame(width: size.width, height: size.height, alignment: side == .right ? .bottomTrailing : .bottomLeading)
                    .background {
                        switch ground {
                        case .wallpaper: SnapshotWallpaper()
                        case .white: Color.white
                        case .black: Color.black
                        }
                    }, "meeting-edge-\(name)", size: size)
                withExtendedLifetime(link) {}
            }
            func quiet(_ meeting: Meeting) -> MeetingController {
                let controller = recorder(meeting)
                (controller.levels.me, controller.levels.others) = (0.1, 0)
                return controller
            }
            let idle = Cues.cues(live), brochures = Cues.cues(live, [Cues.brochures])
            let drafting = recorder(live)
            for (speaker, spans) in Samples.drafts(after: 900)[1].1 { drafting.drafts.show(spans, for: speaker) }
            for (ground, suffix) in [(Ground.wallpaper, ""), (.white, "-on-white"), (.black, "-on-black")] {
                await edge("closed" + suffix, .closed, quiet(live), ground: ground)
                await edge("closed-voice" + suffix, .closed, recorder(live), ground: ground)
                await edge("closed-hover" + suffix, .closed, recorder(live), touch: .over, ground: ground)
                await edge("closed-warning" + suffix, .closed, recorder(live, [.noSystemAudio]), ground: ground)
            }
            await edge("closed-pressed", .closed, recorder(live), touch: .pressed)
            await edge("closed-left", .closed, recorder(live), side: .left)
            await edge("closed-notice", .closed, recorder(live), cues: Cues.cues(live, preparation: .noKey(.shared)))
            await edge("guide", .peek, quiet(live), guides: true)
            await edge("guide-left", .peek, quiet(live), side: .left, guides: true)
            await edge("stopped", .open, MeetingController(preview: .idle), reason: reason)

            // 会話
            let written = t("ブースの場所はどこでしたか", "Where is our booth?")
            await edge("open", .open, recorder(live), cues: idle)
            await edge("open-draft", .open, drafting, cues: idle)
            await edge("open-speaking", .open, recorder(live), cues: idle, speaks: true)
            await edge("open-left", .open, drafting, side: .left, cues: brochures)
            await edge("open-hover", .open, recorder(live), cues: idle, isPinned: true, pointer: .over)
            await edge("open-typing", .open, recorder(live), cues: idle, pointer: .typing)
            await edge("open-question", .open, recorder(live), cues: idle, question: written, pointer: .typing)
            await edge("open-back", .open, recorder(live), cues: idle, unread: 2)
            await edge("open-back-hover", .open, recorder(live), cues: idle, unread: 12, pointer: .over)
            await edge("open-back-question", .open, recorder(live), cues: idle, question: written, unread: 12, pointer: .typing)
            await edge("open-off", .open, recorder(live))
            await edge("open-off-hover", .open, recorder(live), pointer: .over)
            await edge("open-room", .open, recorder(room), content: Samples.inRoom(plain), cues: Cues.cues(room), isRoom: true)
            await edge("open-room-answer", .open, recorder(room), content: Samples.inRoom(plain), cues: Cues.cues(room, [Cues.brochures]), isRoom: true)
            await edge("open-waiting", .open, quiet(live), content: MeetingContent(), cues: idle)
            await edge("open-waiting-hover", .open, quiet(live), content: MeetingContent(), cues: idle, pointer: .over)
            await edge("open-waiting-room", .open, quiet(room), content: MeetingContent(), cues: Cues.cues(room), isRoom: true)
            await edge("open-waiting-off", .open, quiet(live), content: MeetingContent())

            // 会話の中の答え
            for (name, list) in [("answer", [Cues.brochures]), ("long", [Cues.long]), ("lacking", [Cues.lacking]), ("thinking", [Cues.booth, Cues.pending]), ("writing", [Cues.writing]), ("cut-off", [Cues.cutOff]), ("stopped", [Cues.stopped]),
                                 ("outside", [Cues.invoice]), ("outside-long", [Cues.taxes]), ("missing", [Cues.missing]), ("failed", [Cues.failed]), ("two", [Cues.booth, Cues.brochures]),
                                 ("asking", [Cues.brochures, Cues.asking]), ("asked", [Cues.askedAnswer]), ("asked-missing", [Cues.askedMissing]), ("asking-long", [Cues.askingLong]), ("word", [Cues.word])] {
                await edge("open-" + name, .open, recorder(live), cues: Cues.cues(live, list))
            }
            await edge("open-answer-hover", .open, recorder(live), cues: brochures, pointer: .over, hovers: true)
            await edge("open-long-hover", .open, recorder(live), cues: Cues.cues(live, [Cues.long]), pointer: .over, hovers: true)
            // 質問の後に会話が進んでから、答えが届いた
            for count in [1, 4, 9] { await edge("open-late-\(count)", .open, recorder(live), content: Cues.later(plain, [Cues.brochures], count), cues: Cues.cues(live, [Cues.brochures])) }
            await edge("open-late-long", .open, recorder(live), content: Cues.later(plain, [Cues.long], 6), cues: Cues.cues(live, [Cues.long]))
            await edge("open-late-hover", .open, recorder(live), content: Cues.later(plain, [Cues.brochures], 4), cues: Cues.cues(live, [Cues.brochures]), pointer: .over)
            await edge("open-back-answer", .open, recorder(live), cues: Cues.cues(live, [Cues.booth, Cues.brochures]), unread: 2)
            await edge("open-unchecked", .open, recorder(live), cues: Cues.cues(live, [Cues.uncheckedCue], failure: Cues.unchecked))
            await edge("open-reading", .open, recorder(live), cues: Cues.cues(live, preparation: .reading))
            await edge("open-catching-up", .open, recorder(live), cues: Cues.cues(live, isCatchingUp: true), pointer: .typing)

            // 知らせ
            await edge("open-warning", .open, recorder(live, [.noSystemAudio]), cues: idle)
            await edge("open-warning-whole", .open, recorder(live, [.noSystemAudio]), cues: idle, opensNotice: true)
            await edge("open-warning-answer", .open, recorder(live, [.noSystemAudio]), cues: Cues.cues(live, [Cues.long]))
            for (name, cues) in [("no-key", Cues.cues(live, preparation: .noKey(.shared))), ("no-materials", Cues.cues(live, materials: Cues.noMaterials, preparation: .noMaterials)),
                                 ("budget", Cues.cues(live, [Cues.booth], pause: Cues.budget)), ("deaf", Cues.cues(live, hearingProblem: Cues.deaf)), ("full", Cues.cues(live, Cues.asked))] {
                await edge("open-" + name, .open, recorder(live), cues: cues)
                await edge("open-\(name)-whole", .open, recorder(live, name == "budget" ? [.noMicrophone] : []), cues: cues, opensNotice: true)
            }
            // 低い画面。答えが長くても、警告が重なっても、確かめてほしい印は見える
            await edge("open-low", .open, drafting, cues: brochures, height: 210)
            await edge("open-low-hover", .open, drafting, cues: brochures, pointer: .over, height: 210)
            await edge("open-low-plain", .open, recorder(live), cues: Cues.cues(live, [Cues.long]), height: 210)
            await edge("open-low-plain-hover", .open, recorder(live), cues: Cues.cues(live, [Cues.long]), pointer: .over, height: 210)
            for (name, cue) in [("long", Cues.long), ("outside", Cues.taxes), ("writing", Cues.taxesWriting)] {
                let cues = Cues.cues(live, [cue], pause: Cues.budget)
                await edge("open-low-" + name, .open, recorder(live, [.noMicrophone]), cues: cues, height: 210)
                await edge("open-low-\(name)-hover", .open, recorder(live, [.noMicrophone]), cues: cues, pointer: .over, height: 210)
            }

            // 窓を閉じている間の答え
            for (name, cue) in [("answer", Cues.brochures), ("answer-long", Cues.long), ("answer-lacking", Cues.lacking), ("answer-outside", Cues.invoice), ("answer-outside-long", Cues.taxes), ("answer-writing", Cues.writing), ("answer-stopped", Cues.stopped),
                                ("answer-missing", Cues.missing), ("answer-conversation", Cues.booth)] {
                await edge(name, .peek, recorder(live), cues: Cues.cues(live, [cue]))
            }
            await edge("answer-left", .peek, recorder(live), side: .left, cues: brochures)
            await edge("answer-hover", .peek, recorder(live), cues: brochures, hovers: true)
            await edge("answer-low", .peek, recorder(live, [.noSystemAudio]), cues: Cues.cues(live, [Cues.taxes]), height: 150)
            // 読んでいる間に、次の答えが届いた
            await edge("answer-next", .peek, recorder(live), cues: Cues.cues(live, [Cues.brochures]), then: Cues.invoice)
            let icons = HStack(spacing: 24) {
                ForEach([false, true], id: \.self) { records in
                    Image(nsImage: KoebumiMark.menuBarImage(mouth: .closed, recordsMeeting: records))
                    Image(nsImage: KoebumiMark.menuBarImage(mouth: .wideOpen, recordsMeeting: records))
                }
            }
            await render(icons.foregroundStyle(Palette.text).frame(width: 240, height: 40).background(Palette.panel), "meeting-menubar", size: NSSize(width: 240, height: 40))
            Navigation.shared.go(.meetings)
        }

        /// 会議で出た質問への答え
        func renderCues() async {
            typealias Samples = SnapshotCues
            let live = SnapshotSamples.Meetings.meeting(stage: .recording), content = SnapshotSamples.Meetings.content(minutes: false)
            var room = live
            room.kind = .inPerson
            let controller = MeetingController(preview: .recording, meetingID: live.id, startedAt: Date().addingTimeInterval(-754))
            let answers = CuePreview(tab: .answers)
            let states: [(String, Meeting, MeetingCues, CuePreview)] = [
                ("cue-first", live, Samples.cues(live, isOn: false), answers),
                ("cue-first-notes", live, Samples.cues(live, isOn: false), CuePreview()),
                ("cue-waiting", live, Samples.cues(live), answers),
                ("cue-answers", live, Samples.cues(live, Samples.answers), answers),
                ("cue-quote", live, Samples.cues(live, [Samples.booth, Samples.brochures]), CuePreview(tab: .answers, opensQuote: true)),
                ("cue-thinking", live, Samples.cues(live, [Samples.brochures, Samples.writing, Samples.thinking]), answers),
                ("cue-failed", live, Samples.cues(live, [Samples.missing, Samples.cutOff, Samples.failed]), answers),
                ("cue-unchecked", live, Samples.cues(live, [Samples.booth], failure: Samples.unchecked), answers),
                ("cue-no-key", live, Samples.cues(live, preparation: .noKey(.shared)), answers),
                ("cue-paused", live, Samples.cues(live, [Samples.booth], pause: Samples.unpaid), answers),
                ("cue-budget", live, Samples.cues(live, [Samples.booth], pause: Samples.budget), answers),
                ("cue-no-materials", live, Samples.cues(live, materials: Samples.noMaterials, preparation: .noMaterials), answers),
                ("cue-unreadable", live, Samples.cues(live, [Samples.booth], materials: Samples.unreadable, preparation: .noMaterials), answers),
                ("cue-general-only", live, Samples.cues(live, isGeneral: true, materials: Samples.noMaterials), answers),
                ("cue-asked", live, Samples.cues(live, Samples.asked), answers),
                ("cue-catching-up", live, Samples.cues(live, [Samples.booth], isCatchingUp: true), answers),
                ("cue-deaf", live, Samples.cues(live, [Samples.booth], hearingProblem: Samples.deaf), answers),
                ("cue-room", room, Samples.cues(room), answers),
                ("cue-off", live, Samples.cues(live, Samples.answers, isOn: false), answers),
                ("cue-notes", live, Samples.cues(live, Samples.answers), CuePreview(tab: .notes)),
                ("cue-notes-stopped", live, Samples.cues(live, [Samples.booth], pause: Samples.budget), CuePreview(tab: .notes)),
                ("cue-first-measuring", live, Samples.cues(live, isOn: false, materials: Samples.unread), answers),
            ]
            for (name, meeting, cues, preview) in states {
                Navigation.shared.open(meeting: meeting.id)
                await renderMain(name, meetings: MeetingsPreview(store: MeetingStore(preview: [(meeting, content)]), controller: controller, minutes: MinutesCoordinator(preview: [:])),
                                 cues: cues, cuePreview: preview)
            }
            // 列の、いちばん狭い幅と広い幅
            for width in [210.0, 380] {
                for (name, list, isOn, pause, preview) in [("first", [], false, nil, answers), ("waiting", [], true, nil, answers), ("answers", Samples.answers, true, nil, answers),
                                                           ("budget", Samples.answers, true, Samples.budget, answers), ("notes", Samples.answers, true, nil, CuePreview(tab: .notes))]
                    as [(String, [MeetingCue], Bool, MeetingCues.Pause?, CuePreview)] {
                    let column = MeetingSideColumn(meeting: live.id) { Color.clear }
                        .environment(\.meetingCues, Samples.cues(live, list, isOn: isOn, pause: pause)).environment(\.cuePreview, preview).environmentObject(Navigation.shared)
                    await render(column.frame(width: width).padding(.vertical, 16).padding(.trailing, 20).background(Palette.panel), "cue-\(Int(width))-\(name)", size: NSSize(width: width + 20, height: 620))
                }
            }
            // 終わった会議
            var ended = live
            ended.stage = .finished
            Navigation.shared.open(meeting: ended.id)
            await renderMain("cue-ended", meetings: MeetingsPreview(store: MeetingStore(preview: [(ended, SnapshotSamples.Meetings.content(minutes: true))]), controller: MeetingController(preview: .idle), minutes: MinutesCoordinator(preview: [:])),
                             cues: Samples.cues(live, Samples.answers, isActive: false))
            let top = t("会議で出た質問に答える", "Answer questions asked in meetings"), bottom = t("つまみの横に、最新の答えを出す", "Show the latest answer beside the edge tab")
            for (name, materials, row) in [("cue-settings", Samples.materials(), top), ("cue-settings-more", Samples.materials(), bottom), ("cue-settings-empty", Samples.noMaterials, top)] {
                Navigation.shared.go(.meetingSettings, to: .setting(row))
                await renderMain(name, settings: Samples.settings(isOn: true), cues: Samples.cues(live, materials: materials))
            }
            await render(CueMaterialsSheet(materials: Samples.materials(), isGeneral: false).background(Palette.panel), "cue-materials", size: NSSize(width: 480, height: 420))
            await render(MeetingCueReviewSheet(cues: Samples.cues(live, Samples.answers, isActive: false)).background(Palette.panel), "cue-review", size: NSSize(width: 520, height: 600))
            Navigation.shared.go(.home)
        }
        if only == "prepare" {
            await renderPrepare()
            return 0
        }
        if only == "notice" {
            await renderNotices()
            return 0
        }
        if only == "cues" {
            await renderCues()
            return 0
        }
        // 端のつまみと窓だけと、その動きの途中の形
        if only == "edge" || only == "motion" {
            if only == "edge" { await renderEdge() } else { await EdgeMotionSnapshot.run { await render($0, $1, size: $2) } }
            return 0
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
            case .meetings:
                await renderMeetings()
                await renderPrepare()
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
enum SnapshotSamples {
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

    /// 会議の見本。会社も人も話も架空
    @MainActor enum Meetings {
        static let failure = t("サービスにつながりませんでした。インターネットの接続を確かめてください。", "Could not connect to the service. Check your internet connection.")

        static func meeting(stage: Meeting.Stage) -> Meeting {
            Meeting(title: stage == .recording ? "" : t("展示会の準備と受付の分担", "Exhibition prep and reception shifts"),
                    start: Date().addingTimeInterval(stage == .recording ? -754 : -86400), duration: stage == .recording ? 0 : 2530, kind: .online, stage: stage)
        }

        static let list: [(Meeting, MeetingContent)] = {
            func row(_ ja: String, _ en: String, hours: Double, minutes: Double, _ kind: Meeting.Kind = .online, _ stage: Meeting.Stage = .finished, problem: String? = nil) -> (Meeting, MeetingContent) {
                (Meeting(title: t(ja, en), start: Date().addingTimeInterval(-hours * 3600), duration: minutes * 60, kind: kind, stage: stage, problem: problem), MeetingContent())
            }
            return [
                row("", "", hours: 0.21, minutes: 0, .online, .recording),
                row("採用面接のふりかえり", "Interview debrief", hours: 3, minutes: 25, .inPerson, .transcribing),
                row("展示会の準備と受付の分担", "Exhibition prep and reception shifts", hours: 26, minutes: 42),
                row("サポート体制の見直し", "Reviewing how we staff support", hours: 50, minutes: 65),
                row("新しいパンフレットの構成と、写真を撮る日の候補についての相談（2 回目）", "Second discussion on the new brochure layout and possible dates for the photo shoot", hours: 75, minutes: 31, problem: failure),
                row("週の初めの確認", "Monday check-in", hours: 120, minutes: 12, .inPerson),
                row("", "", hours: 9500, minutes: 120),
            ]
        }()

        private static let talk: [(Utterance.Speaker, TimeInterval, String, String)] = [
            (.others, 3, "それでは始めます。今日は、来月の展示会の準備と、当日の受付の分担を決めたいです。", "Let's get started. Today I'd like to settle the prep for next month's exhibition and who covers reception."),
            (.me, 14, "お願いします。資料は先ほど共有しました。", "Sounds good. I've just shared the slides."),
            (.others, 21, "ありがとうございます。まずブースの場所ですが、入り口から近い A の 12 に決まりました。", "Thanks. First, our booth is confirmed: A-12, close to the entrance."),
            (.others, 34, "去年より人が多く来ると思うので、パンフレットは 500 部に増やしたいです。", "I expect more visitors than last year, so I'd like to print 500 brochures."),
            (.me, 47, "500 部で進めましょう。印刷には 5 日かかるので、原稿は来週の金曜までに欲しいです。", "Let's go with 500. Printing takes five days, so I need the draft by next Friday."),
            (.others, 61, "では、佐藤が原稿をまとめます。", "Then Sato will put the draft together."),
            (.me, 68, "受付は、午前と午後で 2 人ずつにしませんか。", "For reception, how about two people each for the morning and the afternoon?"),
            (.others, 79, "いいと思います。午前は佐藤と田村、午後はまだ決められないので、持ち帰らせてください。", "Good idea. Sato and Tamura can take the morning. I can't decide the afternoon yet, so let me get back to you."),
            (.me, 95, "わかりました。デモ機は 2 台でよいですか。", "Understood. Are two demo units enough?"),
            (.others, 103, "2 台で足ります。ただ、電源の数を会場に確かめる必要があります。", "Two is enough, but we need to ask the venue how many outlets we get."),
            (.me, 114, "会場には私から連絡します。", "I'll contact the venue."),
        ]

        static func content(minutes: Bool) -> MeetingContent {
            var content = MeetingContent(utterances: talk.enumerated().map { i, row in
                Utterance(id: i, speaker: row.0, start: row.1, end: row.1 + 8, text: t(row.2, row.3))
            }, notes: t("- 去年はパンフレットが昼で足りなくなった\n- 電源のことを会場に聞く", "- Last year we ran out of brochures by noon\n- Ask the venue about outlets"))
            if minutes {
                content.minutes = Minutes(
                    title: t("展示会の準備と受付の分担", "Exhibition prep and reception shifts"),
                    summary: [.init(text: t("展示会のブースは A の 12 に決まり、パンフレットを去年より多い 500 部にする。", "The booth is A-12, and we will print 500 brochures, more than last year."), sources: [2, 3, 4]),
                              .init(text: t("去年はパンフレットが昼で足りなくなった。", "Last year the brochures ran out by noon."), fromNotes: true),
                              // 根拠を示せなかった行
                              .init(text: t("会場の下見は、展示会の前の週に行く。", "Someone visits the venue the week before."))],
                    decisions: [.init(text: t("パンフレットは 500 部印刷する。", "Print 500 brochures."), sources: [3, 4]),
                                .init(text: t("受付は午前と午後で 2 人ずつにし、午前は佐藤と田村が担当する。", "Two people cover reception in each half of the day. Sato and Tamura take the morning."), sources: [6, 7])],
                    actions: [.init(task: t("パンフレットの原稿をまとめる", "Put the brochure draft together"), owner: t("佐藤", "Sato"), due: t("来週の金曜", "next Friday"), sources: [4, 5]),
                              .init(task: t("電源の数を会場に確かめる", "Ask the venue about the number of outlets"), owner: t("自分", "Me"), sources: [9, 10])],
                    openQuestions: [.init(text: t("午後の受付を誰が担当するか。", "Who covers reception in the afternoon."), sources: [7])],
                    topics: [.init(heading: t("ブースとパンフレット", "Booth and brochures"),
                                   points: [.init(text: t("ブースは入り口に近く、去年より多くの人が来る見込み。", "The booth is near the entrance, so more visitors are expected than last year."), sources: [2, 3]),
                                            .init(text: t("印刷に 5 日かかる。", "Printing takes five days."), sources: [4])]),
                             .init(heading: t("デモ機", "Demo units"),
                                   points: [.init(text: t("デモ機は 2 台で足りる。電源の数はまだ分からない。", "Two demo units are enough. The number of outlets isn't known yet."), sources: [8, 9])])],
                    engine: "Claude Opus", date: Date().addingTimeInterval(-83000))
            }
            return content
        }

        static var unconfirmed: [Minutes.Action] {
            [.init(task: t("パンフレットの原稿をまとめる", "Put the brochure draft together"), owner: t("佐藤", "Sato"), due: t("来週の木曜", "next Thursday"), sources: [4, 5], isDueUnconfirmed: true),
             .init(task: t("電源の数を会場に確かめる", "Ask the venue about the number of outlets"), owner: t("自分、会場の担当者", "Me, the venue's contact"), sources: [9, 10], isOwnerUnconfirmed: true),
             .init(task: t("午後の受付の担当を決めて連絡する", "Decide who covers reception in the afternoon"), owner: t("田村、佐藤、展示会の運営を手伝う営業部の担当者", "Tamura, Sato and someone from Sales who helps to run the exhibition"),
                   due: t("展示会の 2 週間前の定例まで", "the regular meeting two weeks before the exhibition"), sources: [7], isOwnerUnconfirmed: true, isDueUnconfirmed: true)]
        }

        /// 録音中の、話している途中の文。相手だけ、自分と相手の両方、長く話し続けた文
        static func drafts(after end: TimeInterval) -> [(String, [Utterance.Speaker: [DraftSpan]])] {
            let others = DraftSpan(id: 1, start: end + 2, end: end + 6, text: t("そうしたら、来週の月曜までに一度まとめて、", "Then I’ll put it together by next Monday and"))
            let me = DraftSpan(id: 2, start: end + 5, end: end + 7, text: t("はい、それでお願いし", "Yes, that works for"))
            let long = DraftSpan(id: 3, start: end + 2, end: end + 21, text: t(
                "先に全体の流れをお話しすると、まず今月中に試作を終えて、社内の何人かに使ってもらいます。そこで出た意見をもとに、来月の前半で直すところを決めて、後半に直します。そのうえで、直したものをもう一度同じ人たちに見てもらって、問題がなければ公開の準備に",
                "Let me start with the overall plan. We finish the prototype this month and ask a few people here to try it. Based on what they say, we decide what to fix in the first half of next month and fix it in the second half. Then the same people look at it again, and if it holds up we get ready to"))
            return [("others", [.others: [others]]), ("both", [.others: [others], .me: [me]]), ("long", [.others: [long]])]
        }

        /// 対面の会議では、誰の声かを分けられない
        static func inRoom(_ content: MeetingContent) -> MeetingContent {
            var content = content
            content.utterances = content.utterances.map { var u = $0; u.speaker = .room; return u }
            return content
        }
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
