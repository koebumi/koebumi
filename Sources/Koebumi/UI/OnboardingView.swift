import Combine
import SwiftUI

/// 1 つずつ進めるセットアップ。許可が取れたら自動で次に進み、途中で閉じても、次に開いたときは続きから始まる
struct OnboardingView: View {
    @EnvironmentObject var settingsStore: SettingsStore
    @EnvironmentObject var controller: DictationController
    @ObservedObject private var models: LocalModelStore
    @Environment(\.dismiss) private var dismiss
    /// `--snapshot` で見せる状態。渡したときは、この Mac の許可を確かめない
    private let preview: SetupStatus?
    @State private var status: SetupStatus
    @State private var shown: SetupStep
    @State private var tryText: String
    @State private var advancing: Task<Void, Never>?
    // 許可が変わっても通知は来ないので、定期的に確かめる
    private let timer = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    init(preview: SetupStatus? = nil, showing step: SetupStep? = nil, tryText: String = "", models: LocalModelStore? = nil) {
        self.preview = preview
        let models = models ?? .shared
        self.models = models
        let settings = SettingsStore.shared.settings
        let status = preview ?? Self.readStatus(settings, models: models, offersEngine: !settings.hasChosenSpeechEngine)
        _status = State(initialValue: status)
        _shown = State(initialValue: step ?? status.current)
        _tryText = State(initialValue: tryText)
    }

    /// offersEngine は、開いたときに決める。この画面で選んだ後も、選んだ段階を見返せるように残す
    private static func readStatus(_ settings: AppSettings, models: LocalModelStore, offersEngine: Bool) -> SetupStatus {
        SetupStatus(microphone: Permissions.microphoneGranted, microphoneDenied: Permissions.microphoneDenied,
                    accessibility: Permissions.accessibilityGranted,
                    fnUsage: Permissions.fnKeyUsage, fnConfirmed: settings.fnKeyConfirmed, fnSkipped: settings.fnKeySkipped,
                    usesFn: Mode.allCases.contains { settings.shortcuts(for: $0).contains { $0.mods.contains(.fn) } },
                    offersEngine: offersEngine, engineChosen: settings.hasChosenSpeechEngine, engineDownloading: models.waiting != nil)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            stepper
                .padding(.horizontal, 28)
                .padding(.vertical, 18)
            Rectangle().fill(Palette.divider).frame(height: 1)
            ZStack(alignment: .topLeading) {
                content(shown)
                    .id(shown)
                    .transition(.asymmetric(insertion: .entrance(x: 14), removal: .entrance()))
            }
            .padding(28)
            .frame(maxWidth: .infinity, minHeight: 296, maxHeight: 296, alignment: .topLeading)
            .clipped()
            footer
        }
        .frame(width: 600)
        .background(Palette.panel)
        .onReceive(timer) { _ in refresh() }
        .onAppear { completeIfReady() }
    }

    // MARK: - 進み方

    private func refresh() {
        guard preview == nil else { return }
        update(Self.readStatus(settingsStore.settings, models: models, offersEngine: status.offersEngine))
    }

    private func update(_ new: SetupStatus) {
        guard new != status else { return }
        let old = status
        if new.accessibility && !old.accessibility { controller.hotkeys.start() }
        withMotion(.confirm) { status = new }
        if let next = SetupStatus.next(from: shown, before: old, after: new) {
            // 飛ばしたときは、見せる「済んだ印」がないので、すぐに進む
            guard new.isDone(shown) else { return show(next) }
            AccessibilityNotification.Announcement(t("\(title(shown)): 完了", "\(title(shown)): done")).post()
            let from = shown
            advancing?.cancel()
            // 済んだことが見えてから進む
            advancing = Task {
                try? await Task.sleep(for: .milliseconds(900))
                if !Task.isCancelled, shown == from { show(next) }
            }
        } else if !new.canOpen(shown) {
            show(new.current)
        }
    }

    private func show(_ step: SetupStep) {
        advancing?.cancel()
        withMotion(.page) { shown = step }
        completeIfReady()
    }

    /// 最後の段階まで来たら、残る準備はない。「使い始める」を押さずに閉じても、次の起動で開き直さない
    private func completeIfReady() {
        guard preview == nil, shown == .tryOut, status.current == .tryOut else { return }
        settingsStore.settings.onboardingCompleted = true
    }

    private func finish() {
        settingsStore.settings.onboardingCompleted = true
        dismiss()
    }

    // MARK: - 上と下

    private var header: some View {
        ZStack(alignment: .bottomLeading) {
            AuroraBackground()
            HStack(alignment: .center, spacing: 14) {
                KoebumiMark(size: 34)
                VStack(alignment: .leading, spacing: 5) {
                    Text(t("Koebumi のセットアップ", "Set up Koebumi"))
                        .font(.ui(22))
                        .tracking(-0.3)
                        .foregroundStyle(Palette.text)
                    Text(t("どのアプリでも、話すだけで整った文章を入力できるようにします。", "Koebumi lets you dictate polished text into any app."))
                        .font(.ui(13))
                        .foregroundStyle(Palette.textSecondary)
                }
            }
            .padding(.horizontal, 28)
            .padding(.vertical, 24)
        }
        .frame(height: 104)
        .clipped()
        .overlay(alignment: .bottom) { Rectangle().fill(Palette.panelBorder).frame(height: 1) }
    }

    private var stepper: some View {
        HStack(spacing: 10) {
            ForEach(status.steps) { step in
                if step != .microphone {
                    Rectangle().fill(Palette.divider).frame(height: 1).frame(minWidth: 12)
                }
                Button { show(step) } label: {
                    HStack(spacing: 7) {
                        marker(step)
                        Text(shortTitle(step))
                            .font(.ui(12.5, step == shown ? .medium : .regular))
                            .foregroundStyle(step == shown ? Palette.text : Palette.textSecondary)
                            .fixedSize()
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!status.canOpen(step))
                .accessibilityLabel(shortTitle(step))
                .accessibilityValue(status.isDone(step) ? t("完了", "Done") : status.isSkipped(step) ? t("飛ばした", "Skipped") : t("まだ", "Not done"))
                .accessibilityAddTraits(step == shown ? .isSelected : [])
            }
        }
    }

    /// 番号の丸。済んだ所はチェック、見ている所は白黒を反転させる
    private func marker(_ step: SetupStep) -> some View {
        let done = status.isDone(step), current = step == shown
        return ZStack {
            Circle()
                .fill(current ? Palette.inverse : Palette.hover)
            if done {
                Image(systemName: "checkmark").font(.system(size: 9.5, weight: .bold)).transition(.entrance(scale: 0.4))
            } else {
                Text("\((status.steps.firstIndex(of: step) ?? 0) + 1)").font(.ui(11, .semibold).monospacedDigit())
            }
        }
        .foregroundStyle(current ? Palette.inverseText : Palette.textSecondary)
        .frame(width: 22, height: 22)
        .motion(.confirm, value: done)
    }

    private var footer: some View {
        HStack(spacing: 8) {
            if shown != .tryOut {
                Text(t("閉じても、続きから始められます", "You can close this and continue later"))
                    .font(.ui(12))
                    .foregroundStyle(Palette.textTertiary)
            }
            Spacer()
            if shown == .tryOut {
                Button(t("使い始める", "Start using Koebumi")) { finish() }
                    .buttonStyle(.aside(.primary))
            } else {
                Button(t("あとで", "Later")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .buttonStyle(.aside)
                if status.isPassed(shown), let next = status.step(after: shown) {
                    Button(t("次へ", "Next")) { show(next) }
                        .keyboardShortcut(.defaultAction)
                        .buttonStyle(.aside(.primary))
                }
            }
        }
        .padding(.horizontal, 28)
        .padding(.vertical, 16)
        .overlay(alignment: .top) { Rectangle().fill(Palette.divider).frame(height: 1) }
    }

    // MARK: - 各段階

    private func shortTitle(_ step: SetupStep) -> String {
        switch step {
        case .microphone: return t("マイク", "Microphone")
        case .accessibility: return t("アクセシビリティ", "Accessibility")
        case .fnKey: return t("Fn キー", "Fn key")
        case .engine: return t("音声認識", "Speech")
        case .tryOut: return t("試す", "Try it")
        }
    }

    private func title(_ step: SetupStep) -> String {
        switch step {
        case .microphone: return t("マイクを使えるようにする", "Allow the microphone")
        case .accessibility: return t("ほかのアプリに入力できるようにする", "Let Koebumi type in other apps")
        case .fnKey: return t("Fn（🌐）キーで話せるようにする", "Use the Fn (🌐) key to dictate")
        case .engine: return t("音声認識を選ぶ", "Choose speech recognition")
        case .tryOut: return t("試してみる", "Try it out")
        }
    }

    @ViewBuilder
    private func content(_ step: SetupStep) -> some View {
        switch step {
        case .microphone:
            page(step, t("話した声を録音するために使います。録音するのは、ショートカットを押して話している間だけです。",
                         "Used to record your voice, only while you are dictating with the shortcut.")) {
                if status.microphone {
                    doneLine(t("マイクを使えます", "The microphone is ready"))
                } else if status.microphoneDenied {
                    Text(t("いまは許可されていません。システム設定でオンにすると使えます。", "Access is off. Turn it on in System Settings."))
                        .font(.ui(12.5))
                        .foregroundStyle(Palette.textSecondary)
                    instructions([t("「設定を開く」を押す", "Click “Open Settings”"), t("一覧の Koebumi をオンにする", "Turn on Koebumi in the list")])
                    Button(t("設定を開く", "Open Settings")) { Permissions.openMicrophoneSettings() }
                        .buttonStyle(.aside(.primary))
                } else {
                    instructions([t("「許可する」を押す", "Click “Allow”"), t("出てきた確認で、もう一度許可する", "Allow it again in the prompt")])
                    Button(t("許可する", "Allow")) {
                        Task {
                            _ = await Permissions.requestMicrophone()
                            refresh()
                        }
                    }
                    .buttonStyle(.aside(.primary))
                }
            }
        case .accessibility:
            page(step, t("ショートカットを押したことを知り、カーソルの位置に文章を入れるために使います。",
                         "Used to notice your shortcut and to insert text at the cursor.")) {
                if status.accessibility {
                    doneLine(t("ほかのアプリに入力できます", "Koebumi can type in other apps"))
                } else {
                    instructions([t("「設定を開く」を押す", "Click “Open Settings”"), t("一覧の Koebumi をオンにする", "Turn on Koebumi in the list")])
                    HStack(spacing: 12) {
                        Button(t("設定を開く", "Open Settings")) {
                            Permissions.requestAccessibility()
                            Permissions.openAccessibilitySettings()
                        }
                        .buttonStyle(.aside(.primary))
                        waiting(t("オンにすると、自動で次に進みます", "Continues automatically once it is on"))
                    }
                }
            }
        case .fnKey:
            page(step, t("Fn キーは、はじめは絵文字の表示などに使われています。Koebumi だけが使うように変えます。",
                         "The Fn key may open emoji or switch input sources. Free it up so it only starts dictation.")) {
                fnKeyContent
            }
        case .engine:
            page(step, engineDetail) {
                engineContent
            }
        case .tryOut:
            tryOut
        }
    }

    @ViewBuilder
    private var fnKeyContent: some View {
        if !status.usesFn {
            doneLine(t("Fn キーを使わないショートカットなので、この設定は要りません", "Your shortcuts don’t use Fn, so there is nothing to change"))
        } else if status.isDone(.fnKey) {
            doneLine(t("Fn キーで話せます", "The Fn key is ready"))
        } else {
            instructions([t("「キーボード設定を開く」を押す", "Click “Open Keyboard settings”"),
                          t("「🌐キーを押して」を「何もしない」にする", "Set “Press 🌐 key to” to “Do Nothing”")])
            if status.isSkipped(.fnKey) {
                Text(t("この設定は飛ばしました。Fn を押すと、ほかの機能も一緒に動くことがあります。", "You skipped this. Pressing Fn may also trigger another feature."))
                    .font(.ui(12.5))
                    .foregroundStyle(Palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else if let current = status.fnUsage.title {
                Text(t("いまの設定:「\(current)」", "Current setting: “\(current)”"))
                    .font(.ui(12.5))
                    .foregroundStyle(Palette.textSecondary)
            }
            HStack(spacing: 8) {
                Button(t("キーボード設定を開く", "Open Keyboard settings")) { Permissions.openKeyboardSettings() }
                    .buttonStyle(.aside(.primary))
                // 値が読めれば自動で進む。読めないときは、できたことを自分で教えてもらう
                if status.fnUsage == .unknown {
                    Button(t("できた", "Done")) {
                        settingsStore.settings.fnKeyConfirmed = true
                        var new = status
                        new.fnConfirmed = true
                        update(new)
                    }
                    .buttonStyle(.aside)
                }
                if !status.isSkipped(.fnKey) {
                    Button(t("変えずに進む", "Skip for now")) {
                        settingsStore.settings.fnKeySkipped = true
                        var new = status
                        new.fnSkipped = true
                        update(new)
                    }
                    .buttonStyle(.aside(.ghost))
                }
            }
        }
    }

    // MARK: - 音声認識のエンジン

    private var languageNames: String {
        OpenAICompatibleTranscriber.languageCodes(settingsStore.settings.dictationLanguages).prefix(3).map(Languages.name).joined(separator: t("、", ", "))
    }

    private var recommended: LocalSpeechModel { .recommended(for: settingsStore.settings.dictationLanguages) }

    /// ダウンロードしているモデル。設定の画面で別のモデルを選んで待っていれば、それを見せる
    private var downloading: LocalSpeechModel? { models.waiting }

    private var engineDetail: String {
        if status.isDone(.engine) { return t("話した声を文字にするエンジンです。", "The engine that turns your speech into text.") }
        if let downloading, downloading != recommended {
            return t("設定の画面で選んだ \(downloading.title) をダウンロードしています。", "Downloading \(downloading.title), the engine you chose in Settings.")
        }
        return t("はじめは macOS に入っている Apple の音声認識を使います。話す言語（\(languageNames)）には、次のエンジンがおすすめです。",
                 "Koebumi starts with Apple speech recognition, built into macOS. For the language you speak (\(languageNames)), we recommend this one.")
    }

    @ViewBuilder
    private var engineContent: some View {
        if status.isDone(.engine) {
            doneLine(t("使うエンジン: ", "Engine: ") + settingsStore.settings.sttName)
            waiting(t("後から、設定 > AI エンジン で変えられます", "You can change it later in Settings > AI engines"))
        } else {
            let model = downloading ?? recommended
            let state = models.state(model)
            CardBox(padding: 14) {
                VStack(alignment: .leading, spacing: 5) {
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Text(model.title).font(.ui(14.5, .medium)).foregroundStyle(Palette.text)
                        Text(t("この Mac で動き、音声は外に出ません", "Runs on this Mac; audio stays here"))
                            .font(.ui(12))
                            .foregroundStyle(Palette.textTertiary)
                    }
                    Text(model.summary(removesFillers: settingsStore.settings.removeFillersInTranscript))
                        .font(.ui(12.5))
                        .foregroundStyle(Palette.textSecondary)
                        .lineSpacing(2)
                        .fixedSize(horizontal: false, vertical: true)
                    engineState(model, state)
                }
            }
            HStack(spacing: 8) {
                if case .downloading = state {
                    waiting(t("終わるまでは Apple の音声認識を使い、終わったら切り替えます。", "Apple speech recognition is used until it finishes, then Koebumi switches."))
                } else {
                    Button(downloadTitle(model, state)) { select(.local(model)) }
                        .buttonStyle(.aside(.primary))
                    Button(t("Apple の音声認識のまま始める", "Keep Apple speech recognition")) { select(.apple) }
                        .buttonStyle(.aside(.ghost))
                }
            }
        }
    }

    @ViewBuilder
    private func engineState(_ model: LocalSpeechModel, _ state: LocalModelStore.State) -> some View {
        switch state {
        case .downloading(let progress):
            HStack(spacing: 10) {
                ProgressBar(value: progress)
                Text(progress > 0 ? "\(Int(progress * 100))%" : t("準備中…", "Starting…"))
                    .font(.ui(12, .medium).monospacedDigit())
                    .foregroundStyle(Palette.textSecondary)
                IconButton(symbol: "xmark", help: t("ダウンロードを取り消す", "Cancel download"), size: 20) {
                    models.cancelDownload(model)
                    refresh()
                }
            }
            .padding(.top, 3)
            .accessibilityElement(children: .contain)
            .accessibilityLabel(t("\(model.title) のダウンロード", "Downloading \(model.title)"))
        case .failed(let message):
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                SymbolBadge(symbol: "exclamationmark", size: 14)
                Text(message).font(.ui(12.5)).foregroundStyle(Palette.text).lineLimit(2)
            }
        case .notDownloaded:
            let needed = ByteCountFormatter.string(fromByteCount: model.requiredFreeBytes, countStyle: .file)
            if let free = freeBytes, free < model.requiredFreeBytes {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    SymbolBadge(symbol: "exclamationmark", size: 14)
                    let available = ByteCountFormatter.string(fromByteCount: free, countStyle: .file)
                    Text(t("Mac の空きが足りません。\(needed) 必要で、いまの空きは \(available) です。", "Not enough free space. It needs \(needed), and \(available) is free."))
                        .font(.ui(12.5))
                        .foregroundStyle(Palette.text)
                }
            } else {
                Text(t("ダウンロード \(model.sizeText)  ·  必要な空き \(needed)", "\(model.sizeText) download  ·  \(needed) of free space needed"))
                    .font(.ui(12))
                    .foregroundStyle(Palette.textTertiary)
            }
        case .ready:
            Text(t("ダウンロード済み", "Downloaded")).font(.ui(12)).foregroundStyle(Palette.textTertiary)
        }
    }

    private func downloadTitle(_ model: LocalSpeechModel, _ state: LocalModelStore.State) -> String {
        switch state {
        case .ready: return t("使う", "Use it")
        case .failed: return t("再試行", "Retry")
        default: return models.partial.contains(model) ? t("ダウンロードを再開して使う", "Resume download and use it") : t("ダウンロードして使う", "Download and use it")
        }
    }

    private var freeBytes: Int64? {
        if preview != nil { return nil }
        return (try? URL.homeDirectory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?.volumeAvailableCapacityForImportantUsage
    }

    private func select(_ choice: SpeechEngineChoice) {
        withMotion(.reveal) { models.select(choice, in: settingsStore) }
        refresh()
    }

    /// 最後の段階に出す、音声認識の行。ダウンロードが続いていれば、進み具合も添える
    private var speechLine: String {
        let current = t("音声認識: ", "Speech: ") + settingsStore.settings.sttTitle
        guard let model = models.waiting else { return current }
        switch models.state(model) {
        case .downloading(let progress): return current + t("（\(model.title) をダウンロード中 \(Int(progress * 100))%）", " (downloading \(model.title), \(Int(progress * 100))%)")
        case .failed: return current + t("（\(model.title) をダウンロードできませんでした）", " (couldn’t download \(model.title))")
        default: return current
        }
    }

    private var tryOut: some View {
        let spoken = !tryText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return VStack(alignment: .leading, spacing: 0) {
            Text(title(.tryOut)).font(.ui(18, .medium)).foregroundStyle(Palette.text)
            HStack(spacing: 5) {
                Text(t("下の欄をクリックし、", "Click the field, press"))
                ForEach(settingsStore.settings.dictateShortcuts.prefix(1)) { ShortcutKeys(shortcut: $0, compact: true) }
                Text(t("を押して話します。もう一度押すと入力されます。", "and speak. Press again to insert the text."))
            }
            .font(.ui(13))
            .foregroundStyle(Palette.textSecondary)
            .padding(.top, 8)
            AsideTextEditor(text: $tryText, minHeight: 72, autofocus: true)
                .frame(height: 72)
                .padding(.top, 14)
            HStack(spacing: 7) {
                if spoken {
                    SymbolBadge(symbol: "checkmark", size: 16)
                    Text(t("入力できました。ほかのアプリでも同じように使えます。", "It works. Use it the same way in any app."))
                } else {
                    Text(t("例:「えーと、明日の会議は3時、いや4時にしてください」", "Example: “Um, let’s meet at three, no, four tomorrow”"))
                }
            }
            .font(.ui(12.5))
            .foregroundStyle(spoken ? Palette.text : Palette.textTertiary)
            .frame(height: 18)
            .padding(.top, 9)
            .motion(.confirm, value: spoken)
            SettingsGroup {
                SettingRow(title: t("AI エンジン", "AI engines"),
                           subtitle: speechLine + "\n"
                               + t("整形: ", "Cleanup: ") + settingsStore.settings.llmProvider.title) {
                    Button(t("変更", "Change")) {
                        Navigation.shared.go(.engines)
                        finish()
                    }
                    .buttonStyle(.aside)
                }
            }
            .padding(.top, 14)
        }
    }

    // MARK: - 部品

    private func page<Content: View>(_ step: SetupStep, _ detail: String, @ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(keyTitle: title(step)).font(.ui(18, .medium)).foregroundStyle(Palette.text)
            Text(detail)
                .font(.ui(13.5))
                .foregroundStyle(Palette.textSecondary)
                .lineSpacing(3)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 8)
            VStack(alignment: .leading, spacing: 18) { content() }
                .padding(.top, 22)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func instructions(_ steps: [String]) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            ForEach(Array(steps.enumerated()), id: \.offset) { i, text in
                HStack(alignment: .firstTextBaseline, spacing: 9) {
                    Text("\(i + 1).").monospacedDigit().foregroundStyle(Palette.textTertiary)
                    Text(keyTitle: text).foregroundStyle(Palette.text)
                }
                .font(.ui(13.5))
            }
        }
    }

    private func doneLine(_ text: String) -> some View {
        HStack(spacing: 9) {
            SymbolBadge(symbol: "checkmark", size: 20)
            Text(text).font(.ui(13.5)).foregroundStyle(Palette.text)
        }
        .transition(.entrance())
    }

    private func waiting(_ text: String) -> some View {
        Text(text).font(.ui(12.5)).foregroundStyle(Palette.textTertiary)
    }
}
