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

    init(meeting: Meeting, store: MeetingStore, controller: MeetingController, minutes: MinutesCoordinator) {
        self.meeting = meeting
        self.store = store
        self.controller = controller
        self.minutes = minutes
        _document = StateObject(wrappedValue: MeetingDocument(meeting.id, store: store))
    }

    private var status: MeetingStatus { MeetingStatus(meeting, controller, minutes) }
    /// 議事録を作れなかった理由。書き起こしも止まっている会議では、状態はそちらを表すので、別に読む
    private var failure: String? {
        if case .failed(let reason) = minutes.states[meeting.id] { return reason }
        return nil
    }

    var body: some View {
        let title = MeetingTitle(meeting: meeting, draft: document.title)
        ZStack {
            if status == .recording {
                MeetingRecordingView(meeting: meeting, document: document, controller: controller, title: title)
                    .transition(.entrance())
            } else {
                FinishedMeetingView(meeting: meeting, status: status, failure: failure, isOutdated: document.isOutdated,
                                    isRetryingMissed: controller.retryingMissed.contains(meeting.id), missedProblem: controller.missedProblems[meeting.id],
                                    store: store, controller: controller, coordinator: minutes, document: document, title: title)
                    .transition(.entrance())
            }
        }
        .motion(.page, value: status == .recording)
        .onDisappear {
            document.notes.flush()
            document.title.leave()
        }
        .onChange(of: controller.retryingMissed.contains(meeting.id)) { _, isRetrying in
            guard !isRetrying else { return }
            MeetingAnnouncement.post(meeting.missed.isEmpty ? t("書き起こしが終わりました", "Transcription finished")
                                                            : t("書き起こせなかったところが残っています", "Some parts still couldn’t be transcribed")
                                                                + (controller.missedProblems[meeting.id].map { t("。", ". ") + $0 } ?? ""))
        }
        .onChange(of: status) { old, new in
            switch (old, new) {
            case (.transcribing, .idle), (.transcribing, .writing): MeetingAnnouncement.post(t("書き起こしが終わりました", "Transcription finished"))
            case (.writing, .stopped) where failure != nil: MeetingAnnouncement.post(MeetingStatus.failed("").title + "。" + (failure ?? ""))
            case (.writing, .idle) where document.minutes != nil, (.writing, .stopped) where document.minutes != nil: MeetingAnnouncement.post(t("議事録ができました", "The minutes are ready"))
            case (_, .stopped(let reason)), (_, .failed(let reason)): MeetingAnnouncement.post(new.title + "。" + reason)
            default: break
            }
        }
    }
}

/// 会議の名前。押すか、メニューから名前を変えられる
struct MeetingTitle: View {
    var meeting: Meeting
    @ObservedObject var draft: MeetingTitleDraft
    @FocusState private var focused: Bool

    var body: some View {
        ZStack(alignment: .leading) {
            if draft.text != nil {
                HStack(spacing: 8) {
                    TextField("", text: Binding { draft.text ?? "" } set: { if draft.text != nil { draft.text = $0 } }, prompt: Text(meeting.displayTitle).foregroundStyle(Palette.textTertiary))
                        .focused($focused)
                        .onSubmit(draft.commit)
                        .onExitCommand(perform: draft.discard)
                        .modifier(FieldChrome(focused: focused, height: 32))
                        .accessibilityLabel(t("会議の名前", "Meeting name"))
                    Button(t("保存", "Save"), action: draft.commit).buttonStyle(.aside)
                    Button(t("キャンセル", "Cancel"), action: draft.discard).buttonStyle(.aside(.ghost))
                }
                .onAppear { focused = true }
            } else {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(meeting.displayTitle)
                        .font(.ui(24))
                        .tracking(-0.3)
                        .foregroundStyle(Palette.text)
                        .lineLimit(2)
                        .accessibilityAddTraits(.isHeader)
                    IconButton(symbol: "pencil", help: t("名前を変更", "Rename")) { draft.text = meeting.title }
                }
            }
        }
        .frame(maxWidth: .infinity, minHeight: 32, alignment: .leading)
    }
}

// MARK: - 終わった会議

private struct FinishedMeetingView: View {
    var meeting: Meeting
    var status: MeetingStatus
    var failure: String?
    /// 後から変わったメモや書き起こしが、議事録に入っていない
    var isOutdated: Bool
    /// 書き起こせなかったところを、やり直している途中
    var isRetryingMissed: Bool
    /// やり直しても、書き起こせなかった理由
    var missedProblem: String?
    let store: MeetingStore
    let controller: MeetingController
    let coordinator: MinutesCoordinator
    @ObservedObject var document: MeetingDocument
    var title: MeetingTitle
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
    @StateObject private var search = TranscriptSearch()

    private var tab: MeetingTab { chosenTab ?? preview?.tab ?? .minutes }
    /// 議事録の元になる文があるか
    private var hasContent: Bool { !document.rows.isEmpty || !document.notes.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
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
                case .transcript: Page(top: 6, fade: 18) { transcript }.environment(\.pageTarget, target).transition(.entrance())
                case .notes: notes.transition(.entrance())
                }
            }
            .motion(.fade, value: tab)
        }
        .onAppear { if !isReady && document.minutes == nil || preview?.choosingEngine == true { choosingEngine = true } }
        .onAppear { if let words = preview?.search { search.query = words } }
        .onChange(of: document.rows, initial: true) { search.update(document.rows) }
        .onChange(of: tab) { search.leave() }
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
                if status != .preparing {
                    Text("·")
                    Text(meetingLength(meeting.duration))
                }
                Text("·")
                Text(meeting.kind.title)
                Spacer(minLength: 8)
                MeetingCueReview(meeting: meeting.id)
            }
            .font(.ui(13))
            .foregroundStyle(Palette.textSecondary)
            .lineLimit(1)
            HStack(spacing: 8) {
                SegmentedControl(selection: Binding(get: { tab }, set: { target = nil; chosenTab = $0 }), options: MeetingTab.allCases, title: \.title)
                    // 狭い窓で縮めるのは、検索の欄だけ
                    .fixedSize()
                Spacer(minLength: 4)
                if tab == .transcript, !document.rows.isEmpty { TranscriptSearchField(search: search).layoutPriority(1) }
                MenuButton(trailing: true, entries: exportEntries) {
                    Label(copied ? t("コピーしました", "Copied") : t("書き出す", "Export"), systemImage: copied ? "checkmark" : "square.and.arrow.up")
                }
                .buttonStyle(.aside)
                .fixedSize()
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
        [.item(t("名前を変更", "Rename"), symbol: "pencil") { document.title.text = meeting.title },
         .item(t("議事録を作り直す…", "Write the minutes again…"), symbol: "arrow.clockwise", enabled: document.minutes != nil && !status.isBusy, action: rewrite),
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

    private func rewrite() {
        chosenTab = .minutes
        if isReady { confirmRewrite = true } else { chooseEngine() }
    }

    private func chooseEngine() { withMotion(.reveal) { choosingEngine = true } }

    private func write() {
        document.notes.flush()
        withMotion(.reveal) { choosingEngine = false }
        coordinator.write(meeting.id, settings: settingsStore.settings)
    }

    private func delete() {
        coordinator.cancel(meeting.id)
        document.notes.discard()
        document.title.discard()
        navigation.go(.meetings)
        store.delete(meeting.id)
    }

    // MARK: 議事録

    @ViewBuilder
    private var minutes: some View {
        problems
        if status == .preparing { preparing }
        if let minutes = document.minutes {
            if status == .writing { writing(t("議事録を作り直しています", "Writing the minutes again")) }
            if isOutdated, !status.isBusy {
                Callout(symbol: "exclamationmark", text: t("この議事録は、後から変わったメモや書き起こしを反映していません。",
                                                           "These minutes don’t include later changes to your notes or the transcript.")) {
                    Button(t("作り直す…", "Write again…"), action: rewrite).buttonStyle(.aside(compact: true))
                }
            }
            if minutes.isJoinedOnly, status != .writing {
                Callout(symbol: "exclamationmark", text: t("会議が長く、部分ごとに書いた議事録を 1 つにまとめられなかったので、つないだだけの議事録です。途中で変わった決定の、前のほうが残っていることがあります。大事なところは根拠の発言を確かめるか、別の AI で作り直してください。",
                                                           "This long meeting was written in parts that couldn’t be merged, so these minutes are just joined together. A decision that changed later may still appear in its earlier form. Check what was actually said for anything important, or write them again with another AI.")) {
                    if !choosingEngine { Button(t("AI を変える", "Change AI"), action: chooseEngine).buttonStyle(.aside(compact: true)).fixedSize() }
                }
            }
            if choosingEngine { engineChooser }
            MinutesView(minutes: minutes, document: document) { id in
                target = PageTarget(page: .meetings, place: .utterance(id))
                chosenTab = .transcript
            }
        } else if status == .writing {
            writing(t("議事録を作っています", "Writing the minutes"))
        } else {
            if status == .transcribing { transcribing }
            switch status.offer(hasContent: hasContent, choosingEngine: choosingEngine) {
            case .nothing: EmptyView()
            case .chooseEngine: engineChooser
            // 作れなかった理由の横に、同じボタンがある
            case .write: if failure == nil { notWritten }
            case .noSpeech:
                // 書き起こせなかったところがあるなら、話し声がなかったとは言えない
                if meeting.missed.isEmpty {
                    EmptyStateView(symbol: "waveform.slash", title: t("話し声が見つかりませんでした", "No speech found"),
                                   message: t("書き起こしもメモもないので、議事録は作れません。", "There is no transcript or note to write minutes from."))
                }
            }
        }
    }

    @ViewBuilder
    private var problems: some View {
        if case .stopped(let reason) = status {
            Callout(symbol: "exclamationmark", text: t("書き起こしが途中で止まっています。", "Transcription stopped partway. ") + reason
                + (meeting.hasAudio ? t("録音は残っています。", " The recording is kept.") : "")) {
                // 終わった会議に理由が残るのは、録音の片方がないとき。続きはもう書き起こせない
                if meeting.hasAudio, meeting.stage != .finished {
                    Button(t("続きを書き起こす", "Resume")) { controller.retryTranscription(meeting.id) }.buttonStyle(.aside(compact: true))
                }
            }
        }
        if !meeting.missed.isEmpty, status != .transcribing, status != .preparing { missed }
        if let failure, !status.isBusy {
            Callout(symbol: "exclamationmark", text: t("議事録を作れませんでした。", "Couldn’t write the minutes. ") + failure) {
                HStack(spacing: 6) {
                    if !choosingEngine || tab != .minutes {
                        Button(t("AI を変える", "Change AI")) {
                            chosenTab = .minutes
                            chooseEngine()
                        }
                        .buttonStyle(.aside(compact: true))
                    }
                    if isReady, hasContent { Button(t("もう一度", "Try again"), action: write).buttonStyle(.aside(compact: true)) }
                }
                .fixedSize()
            }
        }
    }

    /// 書き起こせずに飛ばしたところ。いつの話が抜けているかを、議事録を読む前に分かるようにする
    private var missed: some View {
        let shown = meeting.missed.sorted { $0.start < $1.start }.prefix(3).map(\.label).joined(separator: t("、", ", "))
        let rest = meeting.missed.count - 3, count = meeting.missed.count
        return Callout(symbol: "exclamationmark", text: t("書き起こせなかったところが \(count) か所あります: ", count == 1 ? "1 part couldn’t be transcribed: " : "\(count) parts couldn’t be transcribed: ")
            + shown + (rest > 0 ? t("、ほか \(rest) か所。", ", and \(rest) more.") : t("。", "."))
            + (document.minutes == nil || tab != .minutes ? "" : t("議事録には入っていません。", " They are not in the minutes."))
            + (isRetryingMissed ? "" : missedProblem.map { t("もう一度試しましたが、書き起こせませんでした。", " Tried again, but couldn’t transcribe. ") + $0 } ?? "")) {
            if isRetryingMissed {
                HStack(spacing: 7) {
                    ProgressView().controlSize(.small).accessibilityHidden(true)
                    Text(t("書き起こし直しています", "Transcribing again")).font(.ui(12.5)).foregroundStyle(Palette.textSecondary)
                }
                .fixedSize()
            } else if meeting.hasAudio, meeting.stage == .finished, status != .writing {
                // 書き起こしが途中の会議では、続きを先に済ませる
                Button(t("もう一度書き起こす", "Transcribe again")) { controller.retryTranscription(meeting.id) }.buttonStyle(.aside(compact: true))
            }
        }
    }

    private var preparing: some View {
        CardBox {
            HStack(spacing: 10) {
                ProgressView().controlSize(.small).accessibilityHidden(true)
                Text(t("録音の準備をしています…", "Preparing to record…")).font(.ui(14, .medium)).foregroundStyle(Palette.text)
                Spacer(minLength: 4)
                Button(t("取り消す", "Cancel")) { controller.stop() }.buttonStyle(.aside)
            }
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
                    Text(status.isStopped ? t("押すと、ここまでの書き起こしとメモを、選んだ AI に送って作ります。", "This sends the transcript so far and your notes to your chosen AI.")
                                          : t("押すと、会議の書き起こしとメモを、選んだ AI に送って作ります。", "This sends the transcript and your notes to your chosen AI."))
                        .font(.ui(12.5))
                        .foregroundStyle(Palette.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 4)
                Button(t("AI を変える", "Change AI")) { chooseEngine() }.buttonStyle(.aside)
                Button(writeTitle, action: write).buttonStyle(.aside(.primary))
            }
        }
    }

    private var writeTitle: String {
        status.isStopped ? t("ここまでの分で議事録を作る", "Write minutes from this much") : t("議事録を作る", "Write minutes")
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
                Text(t("議事録を作るときに、会議の書き起こし（ほかの参加者の発言も含みます）・メモ・辞書の語を、選んだ AI に送ります。選ぶまでは、どこにも送りません。選んだ後は、会議が終わるたびに自動で送って作ります。",
                       "To write minutes, the transcript (including what others said), your notes and dictionary words are sent to the AI you choose. Nothing is sent until you choose. After that, they are sent automatically when each meeting ends."))
                    .font(.ui(13))
                    .foregroundStyle(Palette.textSecondary)
                    .lineSpacing(3)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 16)
            // 「選んでください」は、すぐ上の見出しに出ている
            MinutesEngineSettings(asksToChoose: false)
            if status != .transcribing {
                HStack(spacing: 8) {
                    Button(document.minutes == nil ? writeTitle : t("作り直す", "Write again"), action: write)
                        .buttonStyle(.aside(.primary))
                        .disabled(!isReady || !hasContent || status == .writing)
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
        if status == .preparing { preparing }
        if status == .transcribing { transcribing }
        if document.rows.isEmpty, meeting.missed.isEmpty {
            if status == .idle {
                EmptyStateView(symbol: "waveform.slash", title: t("話し声が見つかりませんでした", "No speech found"),
                               message: t("音が小さすぎるか、話し声が入っていない録音です。", "The recording is too quiet or has no speech."))
            }
        } else {
            TranscriptList(rows: document.rows, missed: meeting.missed, marks: search.found.marks, reveal: search.reveal)
        }
    }

    private var notes: some View {
        MeetingNotesEditor(draft: document.notes, hasMinutes: document.minutes != nil)
            .frame(maxWidth: Metrics.contentWidth, maxHeight: .infinity)
            .padding(.horizontal, 44)
            .padding(.top, 14)
            .padding(.bottom, 28)
            .frame(maxWidth: .infinity)
    }
}
