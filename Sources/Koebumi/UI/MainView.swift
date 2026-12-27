import Combine
import SwiftUI

enum SidebarSection: String, CaseIterable, Identifiable {
    case workspace, settings
    var id: String { rawValue }

    var title: String {
        switch self {
        case .workspace: return t("ワークスペース", "Workspace")
        case .settings: return t("設定", "Settings")
        }
    }
}

enum SidebarItem: String, CaseIterable, Identifiable {
    case home, history, meetings, files, dictionary, style
    case general, shortcuts, audio, language, engines, meetingSettings, privacy
    var id: String { rawValue }

    /// メニューバーの「設定…」で開くページ
    static let settings: SidebarItem = .general

    var section: SidebarSection {
        switch self {
        case .home, .history, .meetings, .files, .dictionary, .style: return .workspace
        default: return .settings
        }
    }

    var title: String {
        switch self {
        case .home: return t("ホーム", "Home")
        case .history: return t("履歴", "History")
        case .meetings: return t("議事録", "Meetings")
        case .files: return t("ファイルの書き起こし", "Transcribe a file")
        case .dictionary: return t("辞書", "Dictionary")
        case .style: return t("スタイル", "Style")
        case .general: return t("一般", "General")
        case .shortcuts: return t("ショートカット", "Shortcuts")
        case .audio: return t("オーディオ", "Audio")
        case .language: return t("言語", "Languages")
        case .engines: return t("AI エンジン", "AI engines")
        // 「議事録」のページ（英語は Meetings）と見分けが付くように、英語では Settings を付ける
        case .meetingSettings: return t("会議", "Meeting settings")
        case .privacy: return t("プライバシー", "Privacy")
        }
    }

    var symbol: String {
        switch self {
        case .home: return "house"
        case .history: return "clock.arrow.circlepath"
        case .meetings: return "list.bullet.clipboard"
        case .files: return "waveform"
        case .dictionary: return "character.book.closed"
        case .style: return "wand.and.stars"
        case .general: return "gearshape"
        case .shortcuts: return "command"
        case .audio: return "mic"
        case .language: return "globe"
        case .engines: return "cube"
        case .meetingSettings: return "bubble.left"
        case .privacy: return "lock"
        }
    }

    /// ⌘K の窓で拾う語
    var keywords: [String] {
        switch self {
        case .home: return ["統計", "使い方", "stats", "usage"]
        case .history: return ["過去", "コピー", "再処理", "recent", "copy", "retry"]
        case .meetings: return ["会議", "ミーティング", "録音", "議事録", "打ち合わせ", "Zoom", "Meet", "Teams", "meeting", "minutes", "notes", "record"]
        case .files: return ["音声", "動画", "字幕", "録音", "会議", "文字起こし", "SRT", "mp3", "mp4", "audio", "video", "subtitles", "captions", "transcript"]
        case .dictionary: return ["単語", "用語", "CSV", "スキル", "Claude Code", "word", "vocabulary", "skill"]
        case .style: return ["トーン", "パーソナライズ", "文体", "アプリ", "tone", "personalization", "app"]
        case .general: return ["外観", "テーマ", "ダーク", "ライト", "透明", "表示言語", "ログイン", "Dock", "クリップボード", "音声バー", "appearance", "theme", "dark", "light", "login", "clipboard", "voice bar"]
        case .shortcuts: return ["キー", "Fn", "ホットキー", "貼り付け", "keyboard", "hotkey", "key", "paste"]
        case .audio: return ["マイク", "サウンド", "ミュート", "音量", "microphone", "sound", "mute"]
        case .language: return ["翻訳", "話す言語", "translation", "translate"]
        case .engines: return ["AI", "API", "キー", "Claude", "OpenAI", "Groq", "Gemini", "Ollama", "モデル", "音声認識", "model", "key", "speech",
                               "サブスク", "ChatGPT", "Codex", "Claude Code", "subscription"]
        case .meetingSettings: return ["ミーティング", "議事録", "検知", "質問", "資料", "録音", "Zoom", "Meet", "Teams", "meeting", "minutes", "answers", "documents"]
        case .privacy: return ["データ", "保存", "削除", "音声", "data", "retention", "delete"]
        }
    }
}

/// 画面を開いてから見せる場所や、することの指定（⌘K の窓から移るとき）
struct PageTarget: Hashable {
    enum Place: Hashable {
        /// 設定の行。見出しの文字で探す
        case setting(String)
        case history(UUID)
        case word(UUID)
        /// 会議の書き起こしの 1 発言。Utterance.id で探す
        case utterance(Int)
        case newWord, importWords, report
    }

    var page: SidebarItem
    var place: Place
    /// 同じ場所をもう一度選んでも、もう一度見せる
    var token = UUID()

    /// 数の多い一覧の行か。見えている分だけを並べるので、進め方が変わる
    var isInLongList: Bool {
        switch place {
        case .history, .word, .utterance: return true
        default: return false
        }
    }

    /// 進めて色を付ける行
    var anchor: AnyHashable? {
        switch place {
        case .setting(let title): return AnyHashable(title)
        case .history(let id), .word(let id): return AnyHashable(id)
        case .utterance(let id): return AnyHashable(id)
        case .newWord, .importWords, .report: return nil
        }
    }
}

@MainActor
final class Navigation: ObservableObject {
    static let shared = Navigation()
    @Published var selection: SidebarItem = .home
    @Published var showOnboarding = false
    @Published var showPalette = false {
        didSet { if showPalette, !oldValue { paletteOpening += 1 } }
    }
    /// ⌘K の窓を開いた回数。前に開いた窓の後始末が、いまの窓を閉じないように見分ける
    private(set) var paletteOpening = 0
    @Published private(set) var target: PageTarget?
    /// 議事録の画面で開いている会議。nil なら一覧
    @Published private(set) var meeting: UUID?

    /// 会議を開く
    func open(meeting id: UUID) {
        go(.meetings)
        withMotion(.page) { meeting = id }
    }

    /// 画面を移る。議事録では、いつも一覧を出す。同じ画面を選んだときも、⌘K の窓は閉じる
    func go(_ item: SidebarItem, to place: PageTarget.Place? = nil) {
        withMotion(.page) {
            showPalette = false
            selection = item
            meeting = nil
            target = place.map { PageTarget(page: item, place: $0) }
        }
    }

    /// opening 回目に開いた ⌘K の窓を閉じる。もう開き直されていれば何もしない
    func closePalette(opening: Int) {
        guard opening == paletteOpening, showPalette else { return }
        withMotion(.reveal) { showPalette = false }
    }

    /// 見せ終わったら消す。後で同じ画面を開いたときに、また動かないように
    func finish(_ done: PageTarget) {
        if target == done { target = nil }
    }
}

/// 権限とショートカットの状態。どれも通知が来ないので定期的に確かめる。
@MainActor
final class SystemStatus: ObservableObject {
    @Published private(set) var microphone = Permissions.microphoneGranted
    @Published private(set) var accessibility = Permissions.accessibilityGranted
    @Published private(set) var hotkeysRunning = false
    private var timer: AnyCancellable?

    init(controller: DictationController) {
        hotkeysRunning = controller.hotkeys.isRunning
        timer = Timer.publish(every: 1.5, on: .main, in: .common).autoconnect().sink { [weak self, weak controller] _ in
            guard let self else { return }
            let mic = Permissions.microphoneGranted
            let ax = Permissions.accessibilityGranted
            let running = controller?.hotkeys.isRunning ?? false
            if mic != microphone { microphone = mic }
            if ax != accessibility { accessibility = ax }
            if running != hotkeysRunning { hotkeysRunning = running }
        }
    }

    var missingCount: Int { (microphone ? 0 : 1) + (accessibility ? 0 : 1) }
}

struct MainView: View {
    @EnvironmentObject var settingsStore: SettingsStore
    @EnvironmentObject var navigation: Navigation
    @EnvironmentObject var controller: DictationController

    var body: some View {
        MainLayout(controller: controller)
            .id(settingsStore.settings.uiLanguage)  // 表示言語を変えたら全体を描き直す
            .sheet(isPresented: $navigation.showOnboarding) {
                OnboardingView()
            }
    }
}

private struct MainLayout: View {
    @EnvironmentObject var settingsStore: SettingsStore
    @EnvironmentObject var navigation: Navigation
    @StateObject private var status: SystemStatus
    @State private var paletteFocus = PaletteFocus()

    init(controller: DictationController) {
        _status = StateObject(wrappedValue: SystemStatus(controller: controller))
    }

    var body: some View {
        HStack(spacing: 0) {
            Sidebar()
                .frame(width: Metrics.sidebarWidth)
            VStack(spacing: 0) {
                TopBar()
                    .frame(height: Metrics.titlebarHeight)
                ContentPanel()
            }
            .padding(.trailing, 8)
            .padding(.bottom, 8)
        }
        .accessibilityHidden(navigation.showPalette)
        .overlay {
            if navigation.showPalette {
                PaletteHost(opening: navigation.paletteOpening)
                    .id(navigation.paletteOpening)
                    .transition(.entrance())
            }
        }
        .background {
            Button("") { withMotion(.reveal) { navigation.showPalette.toggle() } }
                .keyboardShortcut("k", modifiers: .command)
                .opacity(0)
                .accessibilityHidden(true)
        }
        .onChange(of: navigation.showPalette) {
            if navigation.showPalette { paletteFocus.remember(in: NSApp.keyWindow) } else { paletteFocus.restore() }
        }
        .background(ShellBackground(material: settingsStore.settings.sidebarMaterial))
        .ignoresSafeArea()
        .environmentObject(status)
        .frame(minWidth: 900, minHeight: 600)
    }
}

/// 開くたびに、候補を新しく集めた窓を出す
private struct PaletteHost: View {
    var opening: Int
    @EnvironmentObject var settingsStore: SettingsStore
    @EnvironmentObject var history: HistoryStore
    @EnvironmentObject var dictionary: DictionaryStore
    @EnvironmentObject var navigation: Navigation
    @Environment(\.palettePreview) private var preview
    @StateObject private var model = CommandPaletteModel()

    var body: some View {
        CommandPalette(model: preview ?? model)
            .onAppear {
                guard preview == nil else { return }
                model.onClose = { [navigation] in navigation.closePalette(opening: opening) }
                model.open(state: .current(settingsStore.settings), dictionary: dictionary.entries, history: history)
            }
    }
}

extension EnvironmentValues {
    /// `--snapshot` で、検索語と候補を入れた窓を描く
    @Entry var palettePreview: CommandPaletteModel? = nil
}

// MARK: - サイドバー

/// 検索欄の見た目のボタン。押すと ⌘K の窓を開く
private struct PaletteOpener: View {
    var action: () -> Void
    @State private var hovering = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        Button(action: action) {
            HStack(spacing: 7) {
                Image(systemName: "magnifyingglass").font(.system(size: 12, weight: .medium))
                Text(t("検索", "Search"))
                Spacer(minLength: 4)
                HStack(spacing: 3) {
                    KeyCap(text: "⌘", compact: true)
                    KeyCap(text: "K", compact: true)
                }
            }
            .font(.ui(13))
            .foregroundStyle(Palette.textSecondary)
            .padding(.horizontal, 10)
            .frame(height: 32)
            .background(shape.fill(hovering ? Palette.controlHover : Palette.control))
            .overlay(shape.strokeBorder(Palette.controlBorder))
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .motion(.hover, value: hovering)
        .accessibilityLabel(t("検索", "Search"))
        .accessibilityHint(t("画面・設定・操作・履歴・辞書を探す窓を開きます", "Opens a window to search pages, settings, actions, history and words"))
    }
}

/// 「ファイルの書き起こし」の行の印。ほかの画面にいても、進み具合と、終わったことが分かるようにする
private struct FilesMark: View {
    @ObservedObject var store: FileTranscriptionStore

    var body: some View {
        ZStack {
            if store.phase == .running {
                ZStack {
                    Circle().stroke(Palette.inverse.opacity(0.18), lineWidth: 2)
                    Circle().trim(from: 0, to: max(0.04, store.progress))
                        .stroke(Palette.inverse, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                }
                .frame(width: 12, height: 12)
                .motion(.grow, value: store.progress)
                .help(label)
                .transition(.entrance())
            } else if store.isUnseen {
                Circle().fill(Palette.inverse).frame(width: 6, height: 6).help(label).transition(.entrance())
            }
        }
        .frame(width: 14, height: 14)
        .motion(.reveal, value: store.phase)
        .motion(.reveal, value: store.isUnseen)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .accessibilityHidden(label.isEmpty)
    }

    private var label: String {
        if store.phase == .running {
            let percent = Int(store.progress * 100)
            return t("書き起こしています、\(percent)%", "Transcribing, \(percent)%")
        }
        guard store.isUnseen else { return "" }
        return store.phase == .finished ? t("書き起こしが終わりました", "Transcription finished") : t("書き起こしが止まっています", "Transcription stopped")
    }
}

private struct Sidebar: View {
    @Environment(\.filesPreview) private var filesPreview
    @Environment(\.meetingsPreview) private var meetingsPreview
    @EnvironmentObject var navigation: Navigation
    @EnvironmentObject var settingsStore: SettingsStore
    @EnvironmentObject var status: SystemStatus
    @Namespace private var namespace

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Color.clear.frame(height: Metrics.titlebarHeight)  // 信号ボタンの列

            PaletteOpener { withMotion(.reveal) { navigation.showPalette = true } }
                .padding(.horizontal, 12)
                .padding(.top, 4)

            ScrollView {
                VStack(alignment: .leading, spacing: 1) {
                    ForEach(SidebarSection.allCases) { section in
                        Text(section.title)
                            .font(.ui(12, .medium))
                            .foregroundStyle(Palette.textTertiary)
                            .padding(.horizontal, 10)
                            .padding(.top, 18)
                            .padding(.bottom, 6)
                        ForEach(SidebarItem.allCases.filter { $0.section == section }) { item in
                            SidebarRow(title: item.title, symbol: item.symbol,
                                       selected: navigation.selection == item, namespace: namespace) {
                                navigation.go(item)
                            } trailing: {
                                if item == .meetings {
                                    MeetingsMark(store: meetingsPreview?.store ?? .shared, controller: meetingsPreview?.controller ?? .shared,
                                                 minutes: meetingsPreview?.minutes ?? .shared)
                                }
                                if item == .files { FilesMark(store: filesPreview?.store ?? .shared) }
                            }
                        }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 12)
                .motion(.page, value: navigation.selection)
            }
            .scrollIndicators(.never)
            .mask(EdgeFade(top: 6, bottom: 18))

            footer
        }
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 10) {
            SidebarRow(title: t("セットアップ", "Setup"), symbol: "checklist", selected: false, namespace: namespace) {
                navigation.showOnboarding = true
            } trailing: {
                if status.missingCount > 0 {
                    Badge(text: "\(status.missingCount)", tone: .neutral, symbol: "exclamationmark")
                } else {
                    SymbolBadge(symbol: "checkmark", size: 14)
                }
            }
            HStack(spacing: 7) {
                // 幅が足りないので、バージョンは表示せずツールチップに出す
                HStack(spacing: 7) {
                    KoebumiMark(size: 14, color: Palette.textSecondary)
                    Text("Koebumi")
                        .font(.ui(12.5, .medium))
                        .foregroundStyle(Palette.textSecondary)
                        .lineLimit(1)
                        .fixedSize()
                }
                .help("Koebumi " + (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""))
                Spacer(minLength: 8)
                SegmentedControl(selection: $settingsStore.settings.appearance,
                                 options: [.light, .dark, .system],
                                 title: { $0.title },
                                 symbol: { $0.symbol },
                                 iconOnly: true)
            }
            .padding(.horizontal, 10)
        }
        .padding(.horizontal, 12)
        .padding(.top, 10)
        .padding(.bottom, 14)
        .overlay(alignment: .top) {
            Rectangle().fill(Palette.divider).frame(height: 1).padding(.horizontal, 22)
        }
    }
}

extension Appearance {
    var shortTitle: String {
        switch self {
        case .system: return t("システム", "System")
        default: return title
        }
    }

    var symbol: String {
        switch self {
        case .system: return "display"
        case .light: return "sun.max"
        case .dark: return "moon"
        }
    }
}

private struct SidebarRow<Trailing: View>: View {
    var title: String
    var symbol: String
    var selected: Bool
    var namespace: Namespace.ID
    var action: () -> Void
    @ViewBuilder var trailing: Trailing
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: symbol)
                    .font(.system(size: 13.5, weight: selected ? .medium : .regular))
                    .frame(width: 18)
                Text(title)
                    .font(.ui(13.5, selected ? .medium : .regular))
                    .lineLimit(1)
                Spacer(minLength: 4)
                trailing
            }
            .foregroundStyle(selected ? Palette.text : Palette.sidebarText)
            .padding(.horizontal, 10)
            .frame(height: 32)
            .background {
                if selected {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Palette.selection)
                        .matchedGeometryEffect(id: "selection", in: namespace)
                } else if hovering {
                    RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Palette.hover)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

extension SidebarRow where Trailing == EmptyView {
    init(title: String, symbol: String, selected: Bool, namespace: Namespace.ID, action: @escaping () -> Void) {
        self.init(title: title, symbol: symbol, selected: selected, namespace: namespace, action: action) { EmptyView() }
    }
}

// MARK: - タイトルバー

private struct TopBar: View {
    @EnvironmentObject var navigation: Navigation
    @EnvironmentObject var settingsStore: SettingsStore
    @EnvironmentObject var controller: DictationController
    @EnvironmentObject var status: SystemStatus

    var body: some View {
        HStack(spacing: 9) {
            KoebumiMark(size: 16)
            Text("Koebumi")
                .font(.ui(13.5, .semibold))
                .foregroundStyle(Palette.text)
            Rectangle()
                .fill(Palette.textTertiary.opacity(0.5))
                .frame(width: 1, height: 14)
                .padding(.horizontal, 3)
            Text(navigation.selection.section.title)
                .foregroundStyle(Palette.textSecondary)
            Image(systemName: "chevron.right")
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(Palette.textTertiary)
            Text(navigation.selection.title)
                .foregroundStyle(Palette.textSecondary)
                .contentTransition(.opacity)
                .id(navigation.selection)
            Spacer(minLength: 12)
            statusPill
        }
        .font(.ui(13.5))
        .padding(.leading, 12)
        .padding(.trailing, 2)
        .padding(.top, 1)
        .contentShape(Rectangle())
        .gesture(WindowDragGesture())
    }

    @ViewBuilder
    private var statusPill: some View {
        if status.missingCount > 0 {
            Button { navigation.showOnboarding = true } label: {
                pill(symbol: "exclamationmark") {
                    Text(t("セットアップが必要です", "Finish setup"))
                }
            }
            .buttonStyle(.plain)
        } else if controller.phase == .recording {
            pill(color: Palette.inverse, pulsing: true) {
                Text(t("録音中", "Listening"))
            }
        } else {
            pill(color: Palette.textTertiary, pulsing: false) {
                Text(t("準備完了", "Ready"))
                if let shortcut = settingsStore.settings.dictateShortcuts.first {
                    ShortcutKeys(shortcut: shortcut, compact: true)
                }
            }
        }
    }

    /// symbol を渡すと、点の代わりに白黒の丸に記号を置く
    private func pill<Content: View>(color: Color = .clear, pulsing: Bool = false, symbol: String? = nil, @ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 7) {
            if let symbol {
                SymbolBadge(symbol: symbol, size: 14)
            } else {
                StatusDot(color: color, pulsing: pulsing)
            }
            content()
        }
        .font(.ui(12, .medium))
        .foregroundStyle(Palette.textSecondary)
        .padding(.leading, 10)
        .padding(.trailing, 5)
        .frame(height: 28)
        .background(Capsule().fill(Palette.hover))
    }
}

struct StatusDot: View {
    var color: Color
    var pulsing: Bool
    @State private var pulse = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Circle()
            .fill(color)
            .frame(width: 6, height: 6)
            .background(
                Circle()
                    .fill(color.opacity(0.35))
                    .scaleEffect(pulse ? 2.6 : 1)
                    .opacity(pulse ? 0 : 1)
            )
            .onAppear {
                guard pulsing, !reduceMotion else { return }
                withAnimation(.easeOut(duration: 1.2).repeatForever(autoreverses: false)) { pulse = true }
            }
    }
}

// MARK: - 本文

private struct ContentPanel: View {
    @EnvironmentObject var navigation: Navigation

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Metrics.panelRadius, style: .continuous)
        ZStack {
            page
                .id(navigation.selection)
                .environment(\.pageTarget, navigation.target?.page == navigation.selection ? navigation.target : nil)
                .transition(.asymmetric(insertion: .entrance(y: 6), removal: .entrance()))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Palette.panel)
        .clipShape(shape)
        .overlay(shape.strokeBorder(Palette.panelBorder))
        .shadow(color: .black.opacity(0.05), radius: 1.5, y: 1)
    }

    @ViewBuilder
    private var page: some View {
        switch navigation.selection {
        case .home: HomeView()
        case .history: HistoryView()
        case .meetings: MeetingsView()
        case .files: FilesView()
        case .dictionary: DictionaryView()
        case .style: StyleView()
        case .general: GeneralSettingsPage()
        case .shortcuts: ShortcutSettingsPage()
        case .audio: AudioSettingsPage()
        case .language: LanguageSettingsPage()
        case .engines: EngineSettingsPage()
        case .meetingSettings: MeetingSettingsPage()
        case .privacy: PrivacySettingsPage()
        }
    }
}
