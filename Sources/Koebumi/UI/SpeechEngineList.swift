import AppKit
import SwiftUI

/// 音声認識のエンジンを選ぶ一覧（設定 > AI エンジン）。速さ・正確さ・大きさを並べて、その場でダウンロードして選べる。
struct SpeechEngineList<Detail: View>: View {
    @EnvironmentObject var settingsStore: SettingsStore
    @ObservedObject var models: LocalModelStore
    /// 選んだ行のすぐ下に出す設定（API キーなど）
    @ViewBuilder var detail: (SpeechEngineChoice) -> Detail

    private var selected: SpeechEngineChoice { SpeechEngineChoice(settingsStore.settings) }

    private var sections: SpeechEngineSections {
        SpeechEngineSections(languages: settingsStore.settings.dictationLanguages, selected: selected, downloaded: models.present)
    }

    var body: some View {
        let sections = sections
        VStack(alignment: .leading, spacing: 16) {
            SectionLabel(t("音声認識のおすすめ", "Recommended speech recognition"),
                         subtitle: t("話す言語（\(languageNames)）に合わせて選んでいます。", "Chosen for the language you speak (\(languageNames))."))
            SettingsGroup { rowWithDetail(sections.recommended, prominent: true) }.environment(\.settingScope, .speech)
            SectionLabel(t("日本語専用", "Japanese only"),
                         subtitle: t("この Mac で動きます。ほかの言語は認識しません。", "Runs on this Mac. Does not recognize other languages."))
            SettingsGroup {
                ForEach(sections.japaneseOnly) { rowWithDetail($0) }
            }
            .environment(\.settingScope, .speech)
            SectionLabel(t("多言語", "Multilingual"),
                         subtitle: t("この Mac で動きます。キーは要らず、音声は Mac の外に出ません。", "Runs on this Mac. No key needed, and audio never leaves your Mac."))
            SettingsGroup {
                ForEach(sections.multilingual) { rowWithDetail($0) }
            }
            .environment(\.settingScope, .speech)
            SectionLabel(t("クラウド", "Cloud"),
                         subtitle: t("API キーが必要です。音声を選んだサービスに送ります。", "Needs an API key. Audio is sent to the service you choose."))
            SettingsGroup {
                ForEach(sections.cloud) { rowWithDetail($0) }
            }
            .environment(\.settingScope, .speech)
        }
        .onAppear { models.refresh() }
    }

    private var languageNames: String {
        // 地域は付けない（「日本語（日本）」ではなく「日本語」）
        let languages = OpenAICompatibleTranscriber.languageCodes(settingsStore.settings.dictationLanguages)
        let names = languages.prefix(3).map(Languages.name).joined(separator: t("、", ", "))
        return languages.count > 3 ? names + t(" など", " and more") : names
    }

    @ViewBuilder
    private func rowWithDetail(_ choice: SpeechEngineChoice, prominent: Bool = false) -> some View {
        row(choice, prominent: prominent).settingAnchor(SpeechEngineInfo.title(choice))
        if choice == selected { detail(choice) }
    }

    private func row(_ choice: SpeechEngineChoice, prominent: Bool) -> some View {
        SpeechEngineRow(info: SpeechEngineInfo(choice, removesFillers: settingsStore.settings.removeFillersInTranscript),
                        isSelected: choice == selected, state: state(choice), prominent: prominent,
                        isWaiting: model(choice).map { models.waiting == $0 } ?? false,
                        hasPartialFiles: model(choice).map(models.partial.contains) ?? false,
                        select: { models.select(choice, in: settingsStore) },
                        download: { if case .local(let m) = choice { models.download(m) } },
                        cancel: { if case .local(let m) = choice { models.cancelDownload(m) } },
                        delete: { if case .local(let m) = choice { models.delete(m, in: settingsStore) } },
                        reveal: { if case .local(let m) = choice, let dir = m.cacheDirectory { NSWorkspace.shared.activateFileViewerSelecting([dir]) } })
    }

    private func state(_ choice: SpeechEngineChoice) -> LocalModelStore.State? {
        model(choice).map(models.state)
    }

    private func model(_ choice: SpeechEngineChoice) -> LocalSpeechModel? {
        if case .local(let m) = choice { return m }
        return nil
    }
}

private struct SpeechEngineRow: View {
    let info: SpeechEngineInfo
    let isSelected: Bool
    let state: LocalModelStore.State?
    /// おすすめの行。文字とボタンを大きくする
    let prominent: Bool
    /// ダウンロードが終わったら、このエンジンに切り替える
    let isWaiting: Bool
    /// 途中まで取ってきたファイルが残っている
    let hasPartialFiles: Bool
    let select: () -> Void
    let download: () -> Void
    let cancel: () -> Void
    let delete: () -> Void
    let reveal: () -> Void
    @State private var hovering = false

    var body: some View {
        HStack(alignment: .center, spacing: 14) {
            RadioMark(isOn: isSelected)
            VStack(alignment: .leading, spacing: prominent ? 6 : 4) {
                Text(info.title)
                    .font(.ui(prominent ? 17 : 13.5, prominent ? .semibold : .medium))
                    .foregroundStyle(Palette.text)
                Text(info.summary)
                    .font(.ui(prominent ? 13 : 12.5))
                    .foregroundStyle(Palette.textSecondary)
                    .lineSpacing(2)
                    .fixedSize(horizontal: false, vertical: true)
                if case .failed(let message) = state {
                    HStack(alignment: .top, spacing: 6) {
                        SymbolBadge(symbol: "exclamationmark", size: 14)
                        Text(message)
                            .font(.ui(12))
                            .foregroundStyle(Palette.text)
                            .lineLimit(2)
                    }
                } else {
                    // 幅が足りないときは、途中で折り返さずに 2 段に分ける
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 10) { detailLine }
                        VStack(alignment: .leading, spacing: 4) { detailLine }
                    }
                    .font(.ui(11.5))
                }
                if isWaiting, isDownloadingOrReady {
                    Text(state == .ready ? t("録音が終わったら切り替えます", "Switches when you finish dictating")
                                         : t("ダウンロードが終わったら切り替えます", "Switches when the download finishes"))
                        .font(.ui(11.5, .medium))
                        .foregroundStyle(Palette.text)
                } else if isSelected, let state, state != .ready {
                    // 使っているモデルのファイルが消えたとき（MissingModelRecovery）
                    Text(isDownloading ? t("音声入力では、ダウンロードが終わるまで Apple の音声認識を使います", "Dictation uses Apple speech recognition until the download finishes")
                                       : t("ファイルがないので、音声入力では Apple の音声認識を使います", "The files are missing, so dictation uses Apple speech recognition"))
                        .font(.ui(11.5, .medium))
                        .foregroundStyle(Palette.text)
                }
                if canDeletePartialFiles, !(isWaiting && isDownloadingOrReady) {
                    Button(action: delete) {
                        Text(t("途中のファイルを削除", "Delete partial download"))
                            .font(.ui(11.5))
                            .underline()
                            .foregroundStyle(Palette.textSecondary)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(t("\(info.title) の途中のファイルを削除", "Delete the partial download of \(info.title)"))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if let speed = info.speed, let accuracy = info.accuracy {
                Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 5) {
                    GridRow {
                        Text(t("速さ", "Speed")).meterLabel()
                        RatingMeter(value: speed)
                    }
                    GridRow {
                        Text(t("正確さ", "Accuracy")).meterLabel()
                        RatingMeter(value: accuracy)
                    }
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(t("速さ \(speed)、正確さ \(accuracy)（5 段階）", "Speed \(speed), accuracy \(accuracy) out of 5"))
            }
            // ボタンのない行でもメーターの位置をそろえる
            HStack(spacing: 0) {
                Spacer(minLength: 0)
                trailing
            }
            .frame(width: 92)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, prominent ? 20 : 13)
        .background(isSelected || hovering ? Palette.hover : .clear)
        .contentShape(Rectangle())
        .onTapGesture(perform: select)
        .onHover { hovering = $0 }
        .motion(.hover, value: hovering)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(info.title)
        .accessibilityAction(named: t("使う", "Use"), select)
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
    }

    private var isDownloading: Bool {
        if case .downloading = state { return true }
        return false
    }

    @ViewBuilder private var detailLine: some View {
        Text((info.details + (info.languageNote.map { [$0] } ?? [])).joined(separator: "  ·  "))
            .foregroundStyle(Palette.textTertiary)
        // 選んでいる行は「使用中」と出るので、ダウンロード済みとは書かない
        if state == .ready, !isSelected {
            HStack(spacing: 4) {
                Image(systemName: "checkmark").font(.system(size: 9.5, weight: .bold)).foregroundStyle(Palette.textSecondary)
                Text(t("ダウンロード済み", "Downloaded")).foregroundStyle(Palette.textTertiary)
            }
        }
    }

    private var isDownloadingOrReady: Bool { isDownloading || state == .ready }

    private var canDeletePartialFiles: Bool { hasPartialFiles && !isDownloading }

    @ViewBuilder
    private var trailing: some View {
        switch state {
        case .none:
            if isSelected { Badge(text: t("使用中", "In use"), tone: .neutral, symbol: "checkmark") }
        case .notDownloaded:
            // 途中のファイルがあれば、続きから取ってくる
            Button(hasPartialFiles ? t("再開", "Resume") : t("ダウンロード", "Download"), action: prominent ? select : download)
                .buttonStyle(.aside(prominent ? .primary : .secondary, compact: true))
                .accessibilityLabel(hasPartialFiles ? t("\(info.title) のダウンロードを再開", "Resume downloading \(info.title)")
                                                    : t("\(info.title) をダウンロード", "Download \(info.title)"))
        case .failed:
            Button(t("再試行", "Retry"), action: prominent ? select : download)
                .buttonStyle(.aside(compact: true))
        case .downloading(let progress):
            VStack(alignment: .trailing, spacing: 5) {
                HStack(spacing: 2) {
                    Text(progress > 0 ? "\(Int(progress * 100))%" : t("準備中…", "Starting…"))
                        .font(.ui(11.5, .medium).monospacedDigit())
                        .foregroundStyle(Palette.textSecondary)
                    Spacer(minLength: 0)
                    IconButton(symbol: "xmark", help: t("ダウンロードを取り消す", "Cancel download"), size: 20, action: cancel)
                        .accessibilityLabel(t("\(info.title) のダウンロードを取り消す", "Cancel downloading \(info.title)"))
                }
                .frame(width: 80)
                ProgressBar(value: progress, tint: Palette.inverse)
                    .frame(width: 80)
            }
        case .ready:
            HStack(spacing: 6) {
                if isSelected {
                    Badge(text: t("使用中", "In use"), tone: .neutral, symbol: "checkmark")
                } else if prominent {
                    Button(t("使う", "Use"), action: select)
                        .buttonStyle(.aside(.primary, compact: true))
                        .accessibilityLabel(t("\(info.title) を使う", "Use \(info.title)"))
                }
                MenuButton(trailing: true, entries: {
                    [
                        .item(t("Finder で表示", "Show in Finder"), symbol: "folder", action: reveal),
                        .item(t("削除", "Delete"), symbol: "trash", destructive: true, action: delete),
                    ]
                }) {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Palette.textSecondary)
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(t("その他", "More"))
                .accessibilityLabel(t("\(info.title) のその他の操作", "More actions for \(info.title)"))
            }
        }
    }
}

/// 選択の丸
private struct RadioMark: View {
    var isOn: Bool

    var body: some View {
        ZStack {
            Circle().strokeBorder(isOn ? Palette.inverse : Palette.controlBorder, lineWidth: isOn ? 5 : 1.5)
        }
        .frame(width: 16, height: 16)
        .motion(.confirm, value: isOn)
    }
}

/// 5 段階の目盛り
private struct RatingMeter: View {
    var value: Int

    var body: some View {
        HStack(spacing: 3) {
            ForEach(1...5, id: \.self) { i in
                Capsule()
                    .fill(Palette.inverse.opacity(i <= value ? 1 : 0.12))
                    .frame(width: 9, height: 4)
            }
        }
    }
}

private extension Text {
    func meterLabel() -> some View {
        font(.ui(11)).foregroundStyle(Palette.textTertiary)
    }
}

/// 一覧の 1 行に出す内容
struct SpeechEngineInfo {
    var title: String
    var summary: String
    var details: [String]
    var speed: Int?
    var accuracy: Int?
    var detectsLanguage = false
    var japaneseOnly = false

    /// 日本語専用のモデルでは、選ぶ言語がないので出さない
    var languageNote: String? {
        if japaneseOnly { return nil }
        return detectsLanguage ? t("言語を自動判定", "Detects language") : t("言語は音声バーで選ぶ", "Language set on the voice bar")
    }

    static func title(_ choice: SpeechEngineChoice) -> String {
        switch choice {
        case .apple: return t("Apple の音声認識", "Apple speech recognition")
        case .local(let m): return m.title
        case .cloud(let p): return p == .custom ? t("カスタム（OpenAI 互換）", "Custom (OpenAI-compatible)") : p.title
        }
    }

    init(_ choice: SpeechEngineChoice, removesFillers: Bool) {
        title = Self.title(choice)
        switch choice {
        case .apple:
            summary = t("録音しながら文字にするので、話し終えてから約 0.5 秒で結果が出ます。言語は音声バーで選びます。",
                        "Transcribes while you record, so results appear about 0.5 s after you stop. Pick the language on the voice bar.")
            details = ["Apple", t("macOS に内蔵", "Built into macOS")]
            speed = 5
            accuracy = 3
        case .local(let m):
            summary = m.summary(removesFillers: removesFillers)
            details = [m.maker, m.sizeText,
                       m.languageCount == 1 ? t("日本語のみ", "Japanese only") : t("\(m.languageCount) 言語", "\(m.languageCount) languages")]
            speed = m.speed
            accuracy = m.accuracy
            detectsLanguage = m.detectsLanguage
            japaneseOnly = m.isJapaneseOnly
        case .cloud(let p):
            detectsLanguage = true
            switch p {
            case .openai:
                summary = t("OpenAI の gpt-transcribe で認識します。辞書に登録した語も聞き取りやすくします。", "Transcribes with OpenAI's gpt-transcribe and listens for the words in your dictionary.")
                details = ["OpenAI", t("API キーが必要", "API key required")]
            case .elevenLabs:
                summary = removesFillers
                    ? t("ElevenLabs の Scribe v3 で認識します。「えーと」や言い直しをなるべく除き、辞書に登録した語も聞き取りやすくします。",
                        "Transcribes with ElevenLabs Scribe v3. Leaves out most fillers and false starts, and listens for the words in your dictionary.")
                    : t("ElevenLabs の Scribe v3 で認識します。「えーと」や言い直しも残し、辞書に登録した語を聞き取りやすくします。",
                        "Transcribes with ElevenLabs Scribe v3. Keeps fillers and false starts, and listens for the words in your dictionary.")
                details = ["ElevenLabs", t("API キーが必要", "API key required")]
            case .groq:
                summary = t("Groq の上で Whisper Large v3 Turbo を動かします。", "Runs Whisper Large v3 Turbo on Groq.")
                details = ["Groq", t("API キーが必要", "API key required")]
            default:
                summary = t("OpenAI 互換の /audio/transcriptions に送ります。whisper.cpp などの自分のサーバーも使えます。",
                            "Sends audio to any OpenAI-compatible /audio/transcriptions endpoint, such as your own whisper.cpp server.")
                details = [t("URL を指定", "Your own URL")]
            }
        }
    }
}
