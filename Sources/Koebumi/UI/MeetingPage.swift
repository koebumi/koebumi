import AppKit
import SwiftUI
import UniformTypeIdentifiers

enum MeetingTab: String, CaseIterable, Identifiable {
    case minutes, transcript, notes
    var id: String { rawValue }

    var title: String {
        switch self {
        case .minutes: return t("議事録", "Minutes")
        case .transcript: return t("書き起こし", "Transcript")
        case .notes: return t("メモ", "Notes")
        }
    }
}

/// 1 つの会議。録音している間は録音中の画面、止めたら議事録・書き起こし・メモを切り替える画面になる
struct MeetingPage: View {
    var meeting: Meeting
    let store: MeetingStore
    @ObservedObject var controller: MeetingController
    @ObservedObject var minutes: MinutesCoordinator
    @StateObject private var document: MeetingDocument
    @State private var renaming = false

    init(meeting: Meeting, store: MeetingStore, controller: MeetingController, minutes: MinutesCoordinator) {
        self.meeting = meeting
        self.store = store
        self.controller = controller
        self.minutes = minutes
        _document = StateObject(wrappedValue: MeetingDocument(meeting.id, store: store))
    }

    private var status: MeetingStatus { MeetingStatus(meeting, recording: controller.meetingID, minutes: minutes.states[meeting.id]) }

    var body: some View {
        ZStack {
            if status == .recording {
                MeetingRecordingView(meeting: meeting, document: document, controller: controller, title: title)
                    .transition(.entrance())
            } else {
                FinishedMeetingView(meeting: meeting, status: status, store: store, controller: controller, coordinator: minutes,
                                    document: document, title: title, renaming: $renaming)
                    .transition(.entrance())
            }
        }
        .motion(.page, value: status == .recording)
        .onDisappear { document.notes.flush() }
        .onChange(of: status) { old, new in
            switch (old, new) {
            case (.transcribing, .idle), (.transcribing, .writing): MeetingAnnouncement.post(t("書き起こしが終わりました", "Transcription finished"))
            case (.writing, .idle) where document.minutes != nil: MeetingAnnouncement.post(t("議事録ができました", "The minutes are ready"))
            case (_, .stopped(let reason)), (_, .failed(let reason)): MeetingAnnouncement.post(new.title + "。" + reason)
            default: break
            }
        }
    }

    private var title: MeetingTitle {
        MeetingTitle(meeting: meeting, editing: $renaming) { name in
            // 名前を付けている間に、長さや状態が変わっていることがある
            guard var latest = store.meeting(meeting.id) else { return }
            latest.title = name
            store.save(latest)
        }
    }
}

/// 会議の名前。押すか、メニューから名前を変えられる
struct MeetingTitle: View {
    var meeting: Meeting
    @Binding var editing: Bool
    var rename: (String) -> Void
    @State private var name = ""
    @State private var hovering = false
    @FocusState private var focused: Bool

    var body: some View {
        ZStack(alignment: .leading) {
            if editing {
                HStack(spacing: 8) {
                    TextField("", text: $name, prompt: Text(meeting.displayTitle).foregroundStyle(Palette.textTertiary))
                        .focused($focused)
                        .onSubmit(commit)
                        .onExitCommand { editing = false }
                        .modifier(FieldChrome(focused: focused, height: 32))
                        .accessibilityLabel(t("会議の名前", "Meeting name"))
                    Button(t("保存", "Save"), action: commit).buttonStyle(.aside)
                    Button(t("キャンセル", "Cancel")) { editing = false }.buttonStyle(.aside(.ghost))
                }
                .onAppear {
                    name = meeting.title
                    focused = true
                }
            } else {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(meeting.displayTitle)
                        .font(.ui(24))
                        .tracking(-0.3)
                        .foregroundStyle(Palette.text)
                        .lineLimit(2)
                        .accessibilityAddTraits(.isHeader)
                    IconButton(symbol: "pencil", help: t("名前を変更", "Rename")) { editing = true }
                }
            }
        }
        .frame(maxWidth: .infinity, minHeight: 32, alignment: .leading)
    }

    private func commit() {
        rename(name.trimmingCharacters(in: .whitespacesAndNewlines))
        editing = false
    }
}

// MARK: - 終わった会議

private struct FinishedMeetingView: View {
    var meeting: Meeting
    var status: MeetingStatus
    let store: MeetingStore
    let controller: MeetingController
    let coordinator: MinutesCoordinator
    @ObservedObject var document: MeetingDocument
    var title: MeetingTitle
    @Binding var renaming: Bool
    @EnvironmentObject var settingsStore: SettingsStore
    @EnvironmentObject var navigation: Navigation
    @Environment(\.meetingsPreview) private var preview
    @State private var chosenTab: MeetingTab?
    /// 「書き起こし」で見せる発言
    @State private var target: PageTarget?
    /// AI を選ぶ部品を出しているか。選んだ直後に消すと、キーやモデルを入れられないので、作り始めるまで出しておく
    @State private var choosingEngine = false
    @State private var confirmDelete = false
    @State private var confirmRewrite = false
    @State private var copied = false
    @State private var saveError: String?

    private var tab: MeetingTab { chosenTab ?? preview?.tab ?? .minutes }
    private var isReady: Bool { MinutesCoordinator.isReady(settingsStore.settings) }

    var body: some View {
        VStack(spacing: 0) {
            header
                .frame(maxWidth: Metrics.contentWidth, alignment: .leading)
                .padding(.horizontal, 44)
                .padding(.top, 22)
                .padding(.bottom, 8)
                .frame(maxWidth: .infinity)
            ZStack {
                switch tab {
                case .minutes: Page(top: 18) { minutes }.transition(.entrance())
                case .transcript: Page(top: 18) { transcript }.environment(\.pageTarget, target).transition(.entrance())
                case .notes: notes.transition(.entrance())
                }
            }
            .motion(.fade, value: tab)
        }
        .onAppear { if !isReady, document.minutes == nil { choosingEngine = true } }
        // 書き起こしが終わって、自動で作り始めたとき
        .onChange(of: status) { if status == .writing { choosingEngine = false } }
        .confirmationDialog(t("この会議を削除しますか？", "Delete this meeting?"), isPresented: $confirmDelete) {
            Button(t("削除", "Delete"), role: .destructive, action: delete)
        } message: {
            Text(t("録音・書き起こし・メモ・議事録を消します。元に戻せません。", "This deletes the recording, transcript, your notes and the minutes. It can’t be undone."))
        }
        .confirmationDialog(t("議事録を作り直しますか？", "Write the minutes again?"), isPresented: $confirmRewrite) {
            Button(t("作り直す", "Write again")) { write() }
        } message: {
            Text(t("今の議事録は、新しいものに置き換わります。会議の書き起こしとメモを、選んだ AI にもう一度送ります。",
                   "The current minutes are replaced. The transcript and your notes are sent to your chosen AI again."))
        }
        .alert(t("保存できませんでした", "Couldn’t save the file"), isPresented: Binding(get: { saveError != nil }, set: { if !$0 { saveError = nil } })) {
            Button("OK") {}
        } message: {
            Text(saveError ?? "")
        }
    }

    // MARK: 上の帯

    private var header: some View {
        VStack(alignment: .leading, spacing: 10) {
            MeetingBackButton()
            title
            HStack(spacing: 6) {
                Text(relativeDate(meeting.start))
                Text("·")
                Text(meetingLength(meeting.duration))
                Text("·")
                Text(meeting.kind.title)
            }
            .font(.ui(13))
            .foregroundStyle(Palette.textSecondary)
            HStack(spacing: 8) {
                SegmentedControl(selection: Binding(get: { tab }, set: { target = nil; chosenTab = $0 }), options: MeetingTab.allCases, title: \.title)
                Spacer(minLength: 4)
                MenuButton(trailing: true, entries: exportEntries) {
                    Label(copied ? t("コピーしました", "Copied") : t("書き出す", "Export"), systemImage: copied ? "checkmark" : "square.and.arrow.up")
                }
                .buttonStyle(.aside)
                MenuButton(trailing: true, entries: moreEntries) { Image(systemName: "ellipsis").frame(width: 14) }
                    .buttonStyle(.aside)
                    .help(t("その他", "More"))
                    .accessibilityLabel(t("その他", "More"))
            }
            .padding(.top, 6)
        }
        .task(id: copied) {
            guard copied else { return }
            try? await Task.sleep(for: .seconds(1.4))
            if !Task.isCancelled { copied = false }
        }
    }

    private func exportEntries() -> [MenuEntry] {
        // 議事録があるときだけ、書き起こしを含めるかを選ぶ
        let choices: [(String, Bool)] = document.minutes == nil
            ? [(t("書き起こしとメモ", "Transcript and notes"), true)]
            : [(t("議事録とメモ", "Minutes and notes"), false), (t("議事録とメモと書き起こし", "Minutes, notes and transcript"), true)]
        return [.header(t("Markdown でコピー", "Copy as Markdown"))]
            + choices.map { title, transcript in .item(title, symbol: "doc.on.doc") { copy(includesTranscript: transcript) } }
            + [.separator, .header(t(".md で保存", "Save as .md"))]
            + choices.map { title, transcript in .item(title + "…", symbol: "square.and.arrow.down") { save(includesTranscript: transcript) } }
    }

    private func moreEntries() -> [MenuEntry] {
        [.item(t("名前を変更", "Rename"), symbol: "pencil") { renaming = true },
         .item(t("議事録を作り直す…", "Write the minutes again…"), symbol: "arrow.clockwise", enabled: document.minutes != nil && !status.isBusy) {
             chosenTab = .minutes
             if isReady { confirmRewrite = true } else { withMotion(.reveal) { choosingEngine = true } }
         },
         .separator,
         .item(t("削除…", "Delete…"), symbol: "trash", destructive: true) { confirmDelete = true }]
    }

    private func copy(includesTranscript: Bool) {
        TextInserter.copyToClipboard(MeetingMarkdown.text(meeting, document.exported(), includesTranscript: includesTranscript))
        MeetingAnnouncement.post(t("コピーしました", "Copied"))
        copied = true
    }

    private func save(includesTranscript: Bool) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "md") ?? .plainText]
        panel.nameFieldStringValue = MeetingMarkdown.fileName(meeting)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try MeetingMarkdown.text(meeting, document.exported(), includesTranscript: includesTranscript).write(to: url, atomically: true, encoding: .utf8)
        } catch {
            saveError = error.localizedDescription
        }
    }

    private func write() {
        document.notes.flush()
        withMotion(.reveal) { choosingEngine = false }
        coordinator.write(meeting.id, settings: settingsStore.settings)
    }

    private func delete() {
        coordinator.cancel(meeting.id)
        document.notes.discard()
        navigation.go(.meetings)
        store.delete(meeting.id)
    }

    // MARK: 議事録

    @ViewBuilder
    private var minutes: some View {
        problems
        if let minutes = document.minutes {
            if status == .writing { writing(t("議事録を作り直しています", "Writing the minutes again")) }
            if choosingEngine { engineChooser }
            MinutesView(minutes: minutes, document: document) { id in
                target = PageTarget(page: .meetings, place: .utterance(id))
                chosenTab = .transcript
            }
        } else if status == .writing {
            writing(t("議事録を作っています", "Writing the minutes"))
        } else {
            if status == .transcribing { transcribing }
            if choosingEngine {
                engineChooser
            } else if status == .idle {
                if document.rows.isEmpty && document.notes.text.isEmpty {
                    EmptyStateView(symbol: "waveform.slash", title: t("話し声が見つかりませんでした", "No speech found"),
                                   message: t("書き起こしもメモもないので、議事録は作れません。", "There is no transcript or note to write minutes from."))
                } else {
                    notWritten
                }
            }
        }
    }

    @ViewBuilder
    private var problems: some View {
        switch status {
        case .stopped(let reason):
            Callout(symbol: "exclamationmark", text: t("書き起こしが途中で止まっています。", "Transcription stopped partway. ") + reason
                + (meeting.hasAudio ? t("録音は残っています。", " The recording is kept.") : "")) {
                if meeting.hasAudio {
                    Button(t("続きを書き起こす", "Resume")) { controller.retryTranscription(meeting.id) }.buttonStyle(.aside(compact: true))
                }
            }
        case .failed(let reason):
            Callout(symbol: "exclamationmark", text: t("議事録を作れませんでした。", "Couldn’t write the minutes. ") + reason) {
                if isReady { Button(t("もう一度", "Try again"), action: write).buttonStyle(.aside(compact: true)) }
            }
        default: EmptyView()
        }
    }

    private var transcribing: some View {
        CardBox {
            HStack(spacing: 10) {
                ProgressView().controlSize(.small).accessibilityHidden(true)
                Text(t("残りを書き起こしています", "Transcribing the rest")).font(.ui(14, .medium)).foregroundStyle(Palette.text)
            }
            Text(isReady ? t("終わると、続けて議事録を作ります。ほかの画面に移っても続きます。", "The minutes are written next. You can leave this page.")
                         : t("ほかの画面に移っても続きます。", "You can leave this page."))
                .font(.ui(12.5))
                .foregroundStyle(Palette.textSecondary)
        }
    }

    private func writing(_ title: String) -> some View {
        CardBox {
            HStack(spacing: 10) {
                ProgressView().controlSize(.small).accessibilityHidden(true)
                Text(title).font(.ui(14, .medium)).foregroundStyle(Palette.text)
                Spacer(minLength: 4)
                Button(t("取り消す", "Cancel")) { coordinator.cancel(meeting.id) }.buttonStyle(.aside)
            }
            Text(t("ほかの画面に移っても続きます。", "You can leave this page.")).font(.ui(12.5)).foregroundStyle(Palette.textSecondary)
        }
    }

    private var notWritten: some View {
        CardBox {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(t("議事録はまだありません", "No minutes yet")).font(.ui(14, .medium)).foregroundStyle(Palette.text)
                    Text(t("押すと、会議の書き起こしとメモを、選んだ AI に送って作ります。", "This sends the transcript and your notes to your chosen AI."))
                        .font(.ui(12.5))
                        .foregroundStyle(Palette.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 4)
                Button(t("AI を変える", "Change AI")) { withMotion(.reveal) { choosingEngine = true } }.buttonStyle(.aside)
                Button(t("議事録を作る", "Write minutes"), action: write).buttonStyle(.aside(.primary))
            }
        }
    }

    /// 送り先を自分で選ぶまで、会議の文はどこにも送らない
    private var engineChooser: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 6) {
                Text(settingsStore.settings.minutesProvider == LLMProvider.none
                    ? t("議事録を作らない設定になっています", "Minutes are turned off")
                    : t("議事録を書く AI を選んでください", "Choose an AI to write the minutes"))
                    .font(.ui(15, .medium))
                    .foregroundStyle(Palette.text)
                    .accessibilityAddTraits(.isHeader)
                Text(t("議事録を作るときに、会議の書き起こし（ほかの参加者の発言も含みます）とメモを、選んだ AI に送ります。選ぶまでは、どこにも送りません。選んだ後は、会議が終わるたびに自動で送って作ります。",
                       "To write minutes, the transcript (including what others said) and your notes are sent to the AI you choose. Nothing is sent until you choose. After that, they are sent automatically when each meeting ends."))
                    .font(.ui(13))
                    .foregroundStyle(Palette.textSecondary)
                    .lineSpacing(3)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 16)
            MinutesEngineSettings()
            if status != .transcribing {
                HStack(spacing: 8) {
                    Button(document.minutes == nil ? t("議事録を作る", "Write minutes") : t("作り直す", "Write again"), action: write)
                        .buttonStyle(.aside(.primary))
                        .disabled(!isReady || status == .writing)
                    if document.minutes != nil || isReady {
                        Button(t("閉じる", "Close")) { withMotion(.reveal) { choosingEngine = false } }.buttonStyle(.aside(.ghost))
                    }
                }
                .padding(.horizontal, 16)
            }
        }
    }

    // MARK: 書き起こしとメモ

    @ViewBuilder
    private var transcript: some View {
        problems
        if status == .transcribing { transcribing }
        if document.rows.isEmpty {
            if status == .idle {
                EmptyStateView(symbol: "waveform.slash", title: t("話し声が見つかりませんでした", "No speech found"),
                               message: t("音が小さすぎるか、話し声が入っていない録音です。", "The recording is too quiet or has no speech."))
            }
        } else {
            TranscriptList(rows: document.rows)
        }
    }

    private var notes: some View {
        MeetingNotesEditor(draft: document.notes)
            .frame(maxWidth: Metrics.contentWidth, maxHeight: .infinity)
            .padding(.horizontal, 44)
            .padding(.top, 14)
            .padding(.bottom, 28)
            .frame(maxWidth: .infinity)
    }
}
