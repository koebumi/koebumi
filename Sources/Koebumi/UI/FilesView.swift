import AppKit
import SwiftUI
import UniformTypeIdentifiers

extension EnvironmentValues {
    /// `--snapshot` で、決まった状態の書き起こしを描く
    @Entry var filesPreview: FilesPreview? = nil
}

struct FilesPreview {
    var store: FileTranscriptionStore
    var models: LocalModelStore
}

/// 音声・動画ファイルを書き起こす画面
struct FilesView: View {
    @Environment(\.filesPreview) private var preview

    var body: some View {
        FilesPage(store: preview?.store ?? .shared, models: preview?.models ?? .shared)
    }
}

private struct FilesPage: View {
    @ObservedObject var store: FileTranscriptionStore
    @ObservedObject var models: LocalModelStore
    @EnvironmentObject var settingsStore: SettingsStore
    @EnvironmentObject var navigation: Navigation
    @State private var isTargeted = false
    @State private var copied = false
    /// 結果を捨ててよいかを確かめている間の、次にすること
    @State private var pending: Pending?
    @State private var saveError: String?
    @State private var obstacle: FileTranscriptionStore.Obstacle?

    private enum Pending: Equatable {
        case open(URL), reset
    }

    private var settings: AppSettings { settingsStore.settings }

    var body: some View {
        Page {
            PageHeader(title: t("ファイルの書き起こし", "Transcribe a file"),
                       subtitle: t("音声や動画のファイルを文字にします。テキストか字幕（SRT）で保存できます。",
                                   "Turn an audio or video file into text. Save it as text or subtitles (SRT)."))
            VStack(alignment: .leading, spacing: 22) {
                switch store.phase {
                case .empty, .checking: picker
                case .ready: setup
                case .running: running
                case .stopped: stopped
                case .finished: finished
                }
                if !store.paragraphs.isEmpty { transcript }
            }
            .motion(.reveal, value: store.phase)
        }
        .overlay {
            if isTargeted, store.phase != .running {
                RoundedRectangle(cornerRadius: Metrics.panelRadius, style: .continuous)
                    .strokeBorder(Palette.inverse, lineWidth: 2)
                    .allowsHitTesting(false)
                    .transition(.entrance())
            }
        }
        .motion(.hover, value: isTargeted)
        .dropDestination(for: URL.self) { urls, _ in
            guard store.phase != .running, let url = urls.first(where: \.isFileURL) else { return false }
            request(.open(url))
            return true
        } isTargeted: { isTargeted = $0 }
        .onAppear {
            models.refresh()
            updateObstacle()
            store.markSeen()
        }
        .onChange(of: store.isUnseen) { store.markSeen() }
        .onChange(of: settings) { updateObstacle() }
        .onChange(of: models.states) { updateObstacle() }
        .onChange(of: store.language) { updateObstacle() }
        .onChange(of: store.phase) { announce() }
        .onChange(of: store.needsRestart) { if store.needsRestart { announce() } }
        // API キーを入れて戻ってきたとき
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in updateObstacle() }
        .confirmationDialog(t("保存していない書き起こしを捨てますか？", "Discard the unsaved transcript?"),
                            isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }), presenting: pending) { next in
            Button(t("捨てる", "Discard"), role: .destructive) { perform(next) }
            Button(t("キャンセル", "Cancel"), role: .cancel) {}
        } message: { _ in
            Text(t("捨てた書き起こしは元に戻せません。", "You can’t get it back."))
        }
        .alert(t("保存できませんでした", "Couldn’t save the file"), isPresented: Binding(get: { saveError != nil }, set: { if !$0 { saveError = nil } })) {
            Button("OK") {}
        } message: {
            Text(saveError ?? "")
        }
    }

    // MARK: - ファイルを選ぶ

    @ViewBuilder
    private var picker: some View {
        if let problem = store.problem {
            Callout(symbol: "exclamationmark", text: problem) { EmptyView() }
        }
        let checking = store.phase == .checking
        VStack(spacing: 18) {
            VStack(spacing: 12) {
                IconTile(symbol: SidebarItem.files.symbol, tint: Palette.textSecondary, size: 44)
                Text(checking ? t("ファイルを確かめています…", "Checking the file…") : t("ここにファイルを置く", "Drop a file here"))
                    .font(.ui(15, .medium))
                    .foregroundStyle(Palette.text)
                Text(t("mp3・m4a・wav・mp4・mov など。一度に 1 つずつ書き起こします。", "mp3, m4a, wav, mp4, mov and more. One file at a time."))
                    .font(.ui(13))
                    .foregroundStyle(Palette.textSecondary)
                    .multilineTextAlignment(.center)
            }
            Button(t("ファイルを選ぶ…", "Choose a file…"), action: choose)
                .buttonStyle(.aside(.primary))
                .disabled(checking)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 52)
        .background(
            RoundedRectangle(cornerRadius: Metrics.cardRadius, style: .continuous)
                .strokeBorder(Palette.divider, style: StrokeStyle(lineWidth: 1, dash: [4, 4]))
        )
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.audio, .movie, .audiovisualContent]
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url { request(.open(url)) }
    }

    /// 保存していない結果があれば、確かめてから行う
    private func request(_ next: Pending) {
        if store.hasUnkeptResult { pending = next } else { perform(next) }
    }

    private func perform(_ next: Pending) {
        pending = nil
        copied = false
        switch next {
        case .open(let url): store.open(url)
        case .reset: store.reset()
        }
    }

    // MARK: - 始める前

    @ViewBuilder
    private var setup: some View {
        SettingsGroup {
            if let source = store.source {
                SettingRow(title: source.name, subtitle: t("長さ ", "Length ") + playbackTime(source.duration), symbol: "doc") {
                    Button(t("別のファイル", "Change file"), action: choose).buttonStyle(.aside)
                }
            }
            engineRow
            languageRow
        }
        notices
        HStack(spacing: 8) {
            startButton(t("書き起こす", "Transcribe"))
            Button(t("やめる", "Cancel")) { request(.reset) }.buttonStyle(.aside(.ghost))
        }
    }

    private var engineRow: some View {
        SettingRow(title: t("音声認識", "Speech recognition"), subtitle: settings.sttName
            + (FileTranscriptionStore.destination(settings) == nil ? t("。音声は Mac の外に出ません", ". Audio never leaves your Mac") : ""), symbol: SidebarItem.engines.symbol) {
            Button(t("変更", "Change")) { navigation.go(.engines) }
                .buttonStyle(.aside)
                .accessibilityLabel(t("音声認識のエンジンを変更", "Change the speech engine"))
        }
    }

    private var languageRow: some View {
        let languages = FileTranscriptionStore.languages(settings)
        let selected = store.language(settings)
        return SettingRow(title: t("話している言語", "Spoken language"),
                          subtitle: languages.isEmpty ? t("自動で判定します", "Detected automatically") : languages.count == 1 ? Languages.name(selected) : nil,
                          symbol: SidebarItem.language.symbol) {
            if languages.count > 1 {
                PopupPicker(selection: Binding(get: { selected }, set: { store.language = $0 }), options: languages, title: Languages.name)
                    .accessibilityLabel(t("話している言語", "Spoken language"))
                    .accessibilityValue(Languages.name(selected))
            }
        }
    }

    /// 始める前に知らせること。続きから始めるときにも、同じものを出す
    @ViewBuilder
    private var notices: some View {
        if let obstacle {
            Callout(symbol: "exclamationmark", text: obstacle.message) {
                Button(t("AI エンジンを開く", "Open AI engines")) { navigation.go(.engines) }.buttonStyle(.aside(compact: true))
            }
        } else if let destination = FileTranscriptionStore.destination(settings), let source = store.source {
            let length = playbackTime(source.duration - store.position)
            Callout(symbol: "arrow.up", text: store.phase == .stopped
                ? t("「続きから」を押すと、残りの音声（\(length)）を \(destination) に送ります。サービスの料金がかかることがあります。",
                    "Pressing “Resume” sends the remaining audio (\(length)) to \(destination). The service may charge you.")
                : t("「書き起こす」を押すと、このファイルの音声（\(length)）を \(destination) に送ります。押すまでは送りません。サービスの料金がかかることがあります。",
                    "Pressing “Transcribe” sends this file’s audio (\(length)) to \(destination). Nothing is sent until then. The service may charge you.")) { EmptyView() }
        }
    }

    private func startButton(_ title: String) -> some View {
        Button(title) {
            updateObstacle()
            if obstacle == nil { store.start(settingsStore) }
        }
        .buttonStyle(.aside(.primary))
        .disabled(obstacle != nil)
    }

    private func updateObstacle() { obstacle = store.obstacle(settings, models: models) }

    // MARK: - 途中と、終わった後

    @ViewBuilder
    private var running: some View {
        CardBox {
            HStack(alignment: .center, spacing: 12) {
                fileTitle(t("書き起こしています", "Transcribing") + "  ·  " + store.engineName)
                Button(t("取り消す", "Cancel")) { store.cancel() }
                    .keyboardShortcut(.cancelAction)
                    .buttonStyle(.aside)
            }
            progress
            if store.isYielding {
                Text(t("音声入力を優先して待っています。終わると続けます。", "Waiting for your dictation to finish, then continuing."))
                    .font(.ui(12.5))
                    .foregroundStyle(Palette.text)
                    .transition(.entrance())
            } else if store.isPausedByService {
                Text(t("サービスの回数制限か混雑で待っています。空くと続けます。", "Waiting because the service is limiting requests or busy. Continues when it allows."))
                    .font(.ui(12.5))
                    .foregroundStyle(Palette.text)
                    .transition(.entrance())
            }
        }
        .motion(.reveal, value: store.isYielding)
        .motion(.reveal, value: store.isPausedByService)
        Footnote(text: t("途中で Koebumi を終了すると、ここまでの書き起こしは消えます。", "If you quit Koebumi now, the transcript so far is lost."))
    }

    private var progress: some View {
        let done = playbackTime(store.position), total = playbackTime(store.source?.duration ?? 0)
        return VStack(alignment: .leading, spacing: 7) {
            ProgressBar(value: store.progress)
            Text("\(done) / \(total)")
                .font(.ui(12).monospacedDigit())
                .foregroundStyle(Palette.textSecondary)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(t("書き起こしの進み具合", "Transcription progress"))
        .accessibilityValue(t("\(total) のうち \(done)", "\(done) of \(total)"))
    }

    @ViewBuilder
    private var stopped: some View {
        Callout(symbol: "exclamationmark", text: store.problem ?? t("途中で止めました。", "Stopped.")) { EmptyView() }
        CardBox {
            fileTitle(store.sections.isEmpty ? t("書き起こせた文はまだありません", "Nothing transcribed yet")
                                             : t("ここまでの書き起こしは残っています", "The transcript so far is kept"))
            progress
        }
        if !store.needsRestart {
            SettingsGroup {
                engineRow
                languageRow
            }
            notices
        }
        HStack(spacing: 8) {
            if store.needsRestart {
                Button(t("最初から", "Start over")) {
                    if let url = store.source?.url { request(.open(url)) }
                }
                .buttonStyle(.aside(.primary))
            } else {
                startButton(t("続きから", "Resume"))
            }
            if !store.sections.isEmpty { saveButtons }
            Spacer(minLength: 0)
            otherFile
        }
        if !store.sections.isEmpty { resultNotes }
    }

    @ViewBuilder
    private var finished: some View {
        if let problem = store.problem {
            Callout(symbol: "exclamationmark", text: problem) { EmptyView() }
        }
        CardBox {
            HStack(spacing: 12) {
                fileTitle(playbackTime(store.source?.duration ?? 0) + "  ·  " + store.engineName)
                otherFile
            }
            if !store.sections.isEmpty { HStack(spacing: 8) { saveButtons } }
        }
        if store.sections.isEmpty {
            EmptyStateView(symbol: "waveform.slash", title: t("話し声が見つかりませんでした", "No speech found"),
                           message: t("音が小さすぎるか、話し声が入っていないファイルです。", "The audio is too quiet or has no speech."))
        } else {
            resultNotes
        }
    }

    private func fileTitle(_ detail: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(store.source?.name ?? "")
                .font(.ui(14.5, .medium))
                .foregroundStyle(Palette.text)
                .lineLimit(1)
                .truncationMode(.middle)
            Text(detail).font(.ui(12.5)).foregroundStyle(Palette.textSecondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var otherFile: some View {
        Button(t("別のファイル", "Another file")) { request(.reset) }.buttonStyle(.aside(.ghost))
    }

    @ViewBuilder
    private var saveButtons: some View {
        Button(t("テキストを保存…", "Save text…")) { save("txt", store.text + "\n") }
            .buttonStyle(.aside(store.phase == .finished ? .primary : .secondary))
        Button(t("字幕を保存…", "Save subtitles…")) { save("srt", store.srt) }
            .buttonStyle(.aside)
        CopyButton(text: store.text, showsLabel: true, copied: $copied)
            .onChange(of: copied) { if copied { store.markKept() } }
    }

    private var resultNotes: some View {
        VStack(alignment: .leading, spacing: 14) {
            Footnote(text: t("書き起こしは、Koebumi を終了すると消えます。残すには保存してください。履歴には入りません。",
                             "The transcript is gone when you quit Koebumi, so save it to keep it. It isn’t added to your history."))
            if store.hasEstimatedTimes {
                Footnote(text: t("このエンジンは時刻を返さないので、字幕の時刻は声の切れ目と文の長さから求めた目安です。多くは 1 秒以内のずれですが、間を空けずに話すところでは 1〜2 秒、BGM が流れるところでは数秒ずれることがあります。",
                                 "This engine doesn’t return timings, so subtitle times are estimated from pauses and text length. Most are within a second, but they can be off by a second or two where speech has no pauses, and by several seconds over music."))
            }
        }
        .padding(.top, 4)
    }

    private func save(_ ext: String, _ contents: String) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType(filenameExtension: ext) ?? .plainText]
        panel.nameFieldStringValue = (store.source?.url.deletingPathExtension().lastPathComponent ?? "Koebumi") + "." + ext
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try contents.write(to: url, atomically: true, encoding: .utf8)
            store.markKept()
        } catch {
            saveError = error.localizedDescription
        }
    }

    // MARK: - 書き起こした文

    private var transcript: some View {
        LazyVStack(alignment: .leading, spacing: 16) {
            ForEach(store.paragraphs) { paragraph in
                HStack(alignment: .firstTextBaseline, spacing: 14) {
                    Text(playbackTime(paragraph.start))
                        .font(.ui(12).monospacedDigit())
                        .foregroundStyle(Palette.textTertiary)
                        .frame(width: 52, alignment: .trailing)
                    Text(paragraph.text)
                        .font(.ui(14))
                        .foregroundStyle(Palette.text)
                        .lineSpacing(5)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .accessibilityElement(children: .combine)
            }
        }
        .padding(.trailing, 16)
        .padding(.top, 4)
    }

    private func announce() {
        let message: String
        switch store.phase {
        case .finished: message = t("書き起こしが終わりました", "Transcription finished")
        case .stopped: message = store.problem ?? t("書き起こしを止めました", "Transcription stopped")
        default: return
        }
        AccessibilityNotification.Announcement(message).post()
    }
}
