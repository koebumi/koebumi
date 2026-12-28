import SwiftUI

extension EnvironmentValues {
    /// `--snapshot` とテストで、決まった会議を描く
    @Entry var meetingsPreview: MeetingsPreview? = nil
}

struct MeetingsPreview {
    var store: MeetingStore
    var controller: MeetingController
    var minutes: MinutesCoordinator
    /// 終わった会議で、最初に見せる中身
    var tab: MeetingTab = .minutes
    /// 根拠を開いておく行（MinutesView の行の名前）
    var openedLine: String?
    /// 書き起こしで、読み返している間に増えた発言の数。検索に打った文。マウスを乗せた発言
    var unread: Int?
    var search: String?
    var hoveredUtterance: Int?
    /// AI を選ぶ部品を出しておくか
    var choosingEngine = false
}

/// 議事録の画面。会議を選んでいなければ一覧、選んでいればその会議を出す
struct MeetingsView: View {
    @Environment(\.meetingsPreview) private var preview

    var body: some View {
        MeetingsPage(store: preview?.store ?? .shared, controller: preview?.controller ?? .shared, minutes: preview?.minutes ?? .shared)
    }
}

private struct MeetingsPage: View {
    @ObservedObject var store: MeetingStore
    @ObservedObject var controller: MeetingController
    @ObservedObject var minutes: MinutesCoordinator
    @EnvironmentObject var navigation: Navigation

    var body: some View {
        VStack(spacing: 0) {
            // 止まったときに開いているのは、録音していた会議のことも一覧のこともあるので、どちらでも見える所に出す
            if let reason = controller.stopReason {
                Callout(symbol: "exclamationmark", text: reason) {
                    IconButton(symbol: "xmark", help: t("閉じる", "Close")) { controller.stopReason = nil }
                }
                .frame(maxWidth: Metrics.contentWidth)
                .padding(.horizontal, 44)
                .padding(.top, 20)
                .transition(.entrance())
            }
            ZStack {
                if let id = navigation.meeting, let meeting = store.meeting(id) {
                    MeetingPage(meeting: meeting, store: store, controller: controller, minutes: minutes)
                        .id(id)
                        .transition(.entrance(y: 6))
                } else {
                    MeetingList(store: store, controller: controller, minutes: minutes)
                        .transition(.entrance())
                }
            }
            .motion(.page, value: navigation.meeting)
        }
        .motion(.reveal, value: controller.stopReason)
        // 一覧から始めたら、その会議を開く。ほかの会議を読んでいる間は移らない
        .onChange(of: controller.meetingID) { _, id in
            // 取り消したり消したりした会議の番号が残っていても、見えているのは一覧
            if let id, navigation.meeting.flatMap(store.meeting) == nil { navigation.open(meeting: id) }
        }
        .onChange(of: controller.phase) { old, new in
            switch new {
            case .recording: MeetingAnnouncement.post(t("会議の録音を始めました", "Meeting recording started"))
            case .idle where old == .recording: MeetingAnnouncement.post(t("会議の録音を止めました", "Meeting recording stopped"))
            default: break
            }
        }
    }
}

enum MeetingAnnouncement {
    static func post(_ text: String) { AccessibilityNotification.Announcement(text).post() }
}

// MARK: - 一覧

private struct MeetingList: View {
    @ObservedObject var store: MeetingStore
    @ObservedObject var controller: MeetingController
    @ObservedObject var minutes: MinutesCoordinator
    @EnvironmentObject var navigation: Navigation
    @EnvironmentObject var settingsStore: SettingsStore
    @State private var search = ""
    @FocusState private var searchFocused: Bool

    var body: some View {
        Page {
            PageHeader(title: t("議事録", "Meetings"),
                       subtitle: t("会議を録音して文字にし、終わったら AI が要点・決まったこと・やることをまとめます。",
                                   "Record a meeting, turn it into text, and let AI sum up the key points, decisions and action items."))
            if let error = controller.startError {
                Callout(symbol: "exclamationmark", text: t("録音を始められませんでした。", "Couldn’t start recording. ") + error) {
                    IconButton(symbol: "xmark", help: t("閉じる", "Close")) { withMotion(.reveal) { controller.startError = nil } }
                }
            }
            if controller.phase == .recording { recordingBar }
            if store.meetings.isEmpty {
                empty
            } else {
                HStack(spacing: 8) {
                    if controller.phase != .recording { startButtons }
                    Spacer(minLength: 4)
                    SearchField(placeholder: t("名前で検索", "Search by name"), text: $search, focus: $searchFocused)
                        .frame(minWidth: 130, maxWidth: 240)
                }
                if controller.phase != .recording { beforeRecording }
                list
            }
        }
        .motion(.reveal, value: controller.phase)
        .motion(.reveal, value: controller.startError)
    }

    @ViewBuilder
    private var startButtons: some View {
        // 準備中は、押せないボタンを並べない。狭い窓では「取り消す」を足すと文字が入り切らない
        if controller.phase == .starting {
            preparing
        } else {
            ForEach(Meeting.Kind.allCases) { kind in
                Button { start(kind) } label: { Label(kind.startTitle, systemImage: kind.symbol) }
                    .buttonStyle(.aside(kind == .online ? .primary : .secondary))
                    .help(kind.explanation)
            }
        }
    }

    /// マイクの許可を待つ間など、準備は長引くことがある。その間もやめられるようにする
    private var preparing: some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small).accessibilityHidden(true)
            Text(t("録音の準備をしています…", "Preparing to record…")).font(.ui(13)).foregroundStyle(Palette.textSecondary)
            Button(t("取り消す", "Cancel")) { controller.stop() }
                .buttonStyle(.aside)
                .help(t("録音を始めずにやめます", "Stops before recording starts"))
        }
        .fixedSize()
    }

    private func start(_ kind: Meeting.Kind) {
        controller.startError = nil
        controller.start(kind)
    }

    /// 録音している間に一覧へ戻ったとき
    private var recordingBar: some View {
        CardBox(padding: 14) {
            HStack(spacing: 10) {
                StatusDot(color: Palette.inverse, pulsing: true)
                Text(t("会議を録音しています", "Recording a meeting")).font(.ui(13.5, .medium)).foregroundStyle(Palette.text)
                if let start = controller.startedAt {
                    ElapsedTime(start: start).font(.ui(13)).foregroundStyle(Palette.textSecondary)
                }
                Spacer(minLength: 4)
                Button(t("止める", "Stop")) { controller.stop() }.buttonStyle(.aside)
                if let id = controller.meetingID {
                    Button(t("開く", "Open")) { navigation.open(meeting: id) }.buttonStyle(.aside(.primary))
                }
            }
        }
    }

    private var empty: some View {
        VStack(spacing: 22) {
            VStack(spacing: 22) {
                VStack(spacing: 12) {
                    IconTile(symbol: SidebarItem.meetings.symbol, tint: Palette.textSecondary, size: 44)
                    Text(t("まだ会議がありません", "No meetings yet")).font(.ui(15, .medium)).foregroundStyle(Palette.text)
                    Text(t("話している間に、いつ何を話したかが文字になります。オンライン会議では、自分と相手のどちらが話したかも分かります。会議の相手に、録音用のボットは見えません。",
                           "What was said and when turns into text as you talk. In online meetings, you can also tell your side from theirs. No bot joins the meeting."))
                        .font(.ui(13))
                        .foregroundStyle(Palette.textSecondary)
                        .multilineTextAlignment(.center)
                        .lineSpacing(2)
                        .frame(maxWidth: 380)
                }
                if controller.phase != .recording {
                    HStack(alignment: .top, spacing: 14) {
                        ForEach(Meeting.Kind.allCases) { kind in
                            VStack(spacing: 8) {
                                Button { start(kind) } label: { Label(kind.startTitle, systemImage: kind.symbol) }
                                    .buttonStyle(.aside(kind == .online ? .primary : .secondary))
                                    .disabled(controller.phase == .starting)
                                Text(kind.explanation)
                                    .font(.ui(12))
                                    .foregroundStyle(Palette.textSecondary)
                                    .multilineTextAlignment(.center)
                                    .lineSpacing(2)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .frame(width: 210)
                        }
                    }
                }
                if controller.phase == .starting {
                    preparing
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 44)
            .background(
                RoundedRectangle(cornerRadius: Metrics.cardRadius, style: .continuous)
                    .strokeBorder(Palette.divider, style: StrokeStyle(lineWidth: 1, dash: [4, 4]))
            )
            beforeRecording
        }
    }

    /// 記録を始めるボタンの下に置く、始める前に見るもの。準備中も出したままにして、画面を動かさない
    private var beforeRecording: some View {
        VStack(spacing: 14) {
            if controller.phase != .recording { MeetingPrepareRow() }
            MeetingNotices(settings: settingsStore.settings)
        }
    }

    @ViewBuilder
    private var list: some View {
        let shown = Self.filter(store.meetings, search)
        if shown.isEmpty {
            EmptyStateView(symbol: "magnifyingglass", title: t("見つかりませんでした", "No results"),
                           message: t("会議の名前で探します。別の語を試してください。", "Search looks at meeting names. Try another word."))
        } else {
            LazyVStack(spacing: 0) {
                ForEach(shown) { meeting in
                    MeetingRow(meeting: meeting, status: MeetingStatus(meeting, controller, minutes),
                               startedAt: controller.startedAt) { navigation.open(meeting: meeting.id) }
                        .cardRow(meeting.id, first: meeting.id == shown.first?.id, last: meeting.id == shown.last?.id)
                }
            }
        }
    }

    private static func filter(_ meetings: [Meeting], _ query: String) -> [Meeting] {
        let words = query.split(whereSeparator: \.isWhitespace).map { SearchText(String($0)) }
        guard !words.isEmpty else { return meetings }
        return meetings.filter { meeting in
            let title = SearchText(meeting.displayTitle)
            return words.allSatisfy(title.contains)
        }
    }
}

private struct MeetingRow: View {
    var meeting: Meeting
    var status: MeetingStatus
    var startedAt: Date?
    var open: () -> Void

    var body: some View {
        Button(action: open) {
            HStack(spacing: 14) {
                Image(systemName: meeting.kind.symbol)
                    .font(.system(size: 13))
                    .foregroundStyle(Palette.textSecondary)
                    .frame(width: 22)
                    .accessibilityLabel(meeting.kind.title)
                VStack(alignment: .leading, spacing: 3) {
                    Text(meeting.displayTitle)
                        .font(.ui(13.5, .medium))
                        .foregroundStyle(Palette.text)
                        .lineLimit(1)
                    HStack(spacing: 6) {
                        Text(relativeDate(meeting.start))
                        if status != .preparing {
                            Text("·")
                            if status == .recording, let startedAt {
                                ElapsedTime(start: startedAt)
                            } else {
                                Text(meetingLength(meeting.duration))
                            }
                        }
                    }
                    .font(.ui(12.5))
                    .foregroundStyle(Palette.textSecondary)
                    .lineLimit(1)
                    if let reason {
                        Text(reason).font(.ui(12.5)).foregroundStyle(Palette.textSecondary).lineLimit(2)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                MeetingStatusBadge(status: status)
                Image(systemName: "chevron.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Palette.textTertiary)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var reason: String? {
        switch status {
        case .stopped(let reason), .failed(let reason): return reason
        default: return nil
        }
    }
}

struct MeetingStatusBadge: View {
    var status: MeetingStatus

    var body: some View {
        switch status {
        case .idle: EmptyView()
        case .recording:
            HStack(spacing: 7) {
                StatusDot(color: Palette.inverse, pulsing: true)
                Text(status.title)
            }
            .font(.ui(12, .medium))
            .foregroundStyle(Palette.text)
        case .preparing, .transcribing, .writing:
            HStack(spacing: 6) {
                ProgressView().controlSize(.mini).accessibilityHidden(true)
                Text(status.title)
            }
            .font(.ui(12, .medium))
            .foregroundStyle(Palette.textSecondary)
        case .stopped: Badge(text: t("書き起こしが停止", "Stopped"), tone: .neutral, symbol: "exclamationmark")
        case .failed: Badge(text: t("議事録に失敗", "Minutes failed"), tone: .neutral, symbol: "exclamationmark")
        }
    }
}

// MARK: - 部品

/// 音声の送り先と、参加者の同意について
struct MeetingNotices: View {
    var settings: AppSettings

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            if let destination = FileTranscriptionStore.destination(settings) {
                line("arrow.up", t("文字にするために、音声を \(destination) に送ります。サービスの料金がかかることがあります。",
                                   "Audio is sent to \(destination) to be transcribed. The service may charge you."))
            } else {
                line("lock", t("音声は、この Mac の中で文字にします。外には送りません。", "Audio is transcribed on this Mac and never leaves it."))
            }
            line("hand.raised", t("録音を始める前に、参加者に伝えて同意を取ってください。", "Tell everyone and get their consent before you start recording."))
        }
        .padding(.horizontal, 16)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func line(_ symbol: String, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: symbol).font(.system(size: 11)).frame(width: 14).accessibilityHidden(true)
            Text(text).fixedSize(horizontal: false, vertical: true)
        }
        .font(.ui(12.5))
        .foregroundStyle(Palette.textSecondary)
        .accessibilityElement(children: .combine)
    }
}

/// 録音の経過時間。1 秒ごとに、ここだけを描き直す
struct ElapsedTime: View {
    var start: Date

    var body: some View {
        TimelineView(.periodic(from: start, by: 1)) { context in
            Text(playbackTime(context.date.timeIntervalSince(start))).monospacedDigit()
        }
    }
}

/// 録音の経過時間を、VoiceOver でも読めるようにする。名前を付けると中の文字が読まれなくなるので、時間は値として渡す
struct ElapsedAccessibility: ViewModifier {
    var label: String
    var start: Date
    /// 直してほしいこと
    var warning: String?

    func body(content: Content) -> some View {
        TimelineView(.periodic(from: start, by: 1)) { context in
            content
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(label)
                .accessibilityValue([playbackTime(context.date.timeIntervalSince(start)), warning].compactMap { $0 }.joined(separator: t("。", ". ")))
                .accessibilityAddTraits(.updatesFrequently)
        }
    }
}

extension Meeting.Kind {
    var title: String {
        switch self {
        case .online: return t("オンライン会議", "Online meeting")
        case .inPerson: return t("対面の会議", "In-person meeting")
        }
    }

    var startTitle: String {
        switch self {
        case .online: return t("オンライン会議を記録", "Record online meeting")
        case .inPerson: return t("対面の会議を記録", "Record in person")
        }
    }

    var explanation: String {
        switch self {
        case .online: return t("自分のマイクと、この Mac で鳴る音（相手の声）を分けて録ります", "Records your microphone and this Mac’s sound (the other side) separately")
        case .inPerson: return t("同じ部屋の声を、マイクだけで録ります", "Records everyone in the room with the microphone only")
        }
    }

    var symbol: String {
        switch self {
        case .online: return "video"
        case .inPerson: return "person.2"
        }
    }
}

/// 「議事録」の行の印。ほかの画面にいても、録音中か、書き起こしや議事録作りが続いているかが分かるようにする
struct MeetingsMark: View {
    @ObservedObject var store: MeetingStore
    @ObservedObject var controller: MeetingController
    @ObservedObject var minutes: MinutesCoordinator

    var body: some View {
        let status = status
        ZStack {
            switch status {
            case .recording: StatusDot(color: Palette.inverse, pulsing: true).transition(.entrance())
            case .preparing, .transcribing, .writing: ProgressView().controlSize(.mini).transition(.entrance())
            default: EmptyView()
            }
        }
        .frame(width: 14, height: 14)
        .help(status.title)
        .motion(.reveal, value: status)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(status.title)
        .accessibilityHidden(status == .idle)
    }

    private var status: MeetingStatus {
        if controller.phase == .recording { return .recording }
        return store.meetings.lazy.map { MeetingStatus($0, controller, minutes) }.first(where: \.isBusy) ?? .idle
    }
}
