import AppKit
import Combine
import SwiftUI

/// 録音を始める前の、質問に答える準備の具合。設定・資料・キーが変わるたびに、録音を始めたときと同じ決まり（MeetingCues.foresee）で決め直す。
/// キーチェーンを読むので、画面を描くたびではなく、変わったときだけ決める
@MainActor
final class CueOutlook: ObservableObject {
    @Published private(set) var preparation: MeetingCues.Preparation
    let cues: MeetingCues
    private var changes: AnyCancellable?

    init(_ cues: MeetingCues) {
        self.cues = cues
        preparation = cues.foresee()
        // 知らせは変わる直前に届くので、次の回で読む
        changes = cues.settings.objectWillChange.merge(with: cues.materials.objectWillChange).receive(on: DispatchQueue.main)
            .sink { [weak self] in MainActor.assumeIsolated { self?.update() } }
    }

    private func update() {
        let new = cues.foresee()
        if new != preparation { preparation = new }
    }

    var isOn: Bool { preparation != .none }

    /// 具合を短く書いた文。直し方は、準備の画面に書く
    var text: String {
        let materials = cues.materials
        switch preparation {
        case .none: return t("オフ", "Off")
        case .reading: return t("オン・資料を読んでいます…", "On · Reading your documents…")
        case .ready:
            let used = materials.usableCount, unread = materials.items.count - used
            let source = used > 0 ? t("資料 \(used) 件", "\(used) document\(used == 1 ? "" : "s")") : t("一般的な知識と会話から答えます", "Answers from general knowledge and the conversation")
            let rest = used > 0 ? t("（ほかの \(unread) 件は読めません）", " (can’t read \(unread) more)") : t("（資料 \(unread) 件は読めません）", " (can’t read \(unread) document\(unread == 1 ? "" : "s"))")
            return t("オン・", "On · ") + source + (unread > 0 ? rest : "")
        case .noMaterials:
            return materials.items.isEmpty ? t("資料がないので、まだ答えられません", "Can’t answer yet: no documents") : t("資料を読めないので、まだ答えられません", "Can’t answer yet: documents can’t be read")
        case .tooMany: return t("資料が多すぎるので、まだ答えられません", "Can’t answer yet: too many documents")
        case .noKey: return t("OpenAI の API キーがないので、まだ答えられません", "Can’t answer yet: no OpenAI API key")
        }
    }

    /// 押すと何をするか
    var action: String {
        switch preparation {
        case .reading, .ready: t("変える", "Change")
        case .none, .noMaterials, .tooMany, .noKey: t("準備する", "Set up")
        }
    }
}

/// 議事録の画面の、質問への答えの 1 行。押すと準備の画面を出す。環境の値 meetingCues を渡していなければ、何も出さない
struct MeetingPrepareRow: View {
    @Environment(\.meetingCues) private var cues

    var body: some View {
        if let cues { Row(outlook: CueOutlook(cues), materials: cues.materials) }
    }

    private struct Row: View {
        @StateObject private var outlook: CueOutlook
        @ObservedObject var materials: CueMaterialStore
        @State private var isPreparing = false
        /// アプリに戻ってきた回数。ほかのアプリで資料を直して戻ると、読み直す
        @State private var returns = 0

        init(outlook: @autoclosure @escaping () -> CueOutlook, materials: CueMaterialStore) {
            _outlook = StateObject(wrappedValue: outlook())
            self.materials = materials
        }

        private struct Reading: Equatable {
            var isOn: Bool
            var items: [UUID]
            var returns: Int
        }

        var body: some View {
            LinkRow(action: outlook.action) { isPreparing = true } label: {
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    Text(t("質問への答え", "Answers")).font(.ui(13, .medium)).foregroundStyle(Palette.text).fixedSize()
                    if outlook.preparation.isBlocked {
                        CueMark(text: outlook.text)
                    } else {
                        Text(outlook.text).foregroundStyle(Palette.textSecondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .accessibilityLabel(t("質問への答え", "Answers"))
            .accessibilityValue(outlook.text)
            .accessibilityHint(t("会議で出た質問に答える準備の画面を開きます", "Opens the setup for answering questions asked in meetings"))
            // 資料は、この Mac の中で読むだけ。オフの間は読まない
            .task(id: Reading(isOn: outlook.isOn, items: materials.items.map(\.id), returns: returns)) {
                if outlook.isOn { await materials.refresh() }
            }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in returns += 1 }
            .sheet(isPresented: $isPreparing) { MeetingPrepareSheet(outlook: outlook) }
        }
    }
}

/// 録音を始める前に、質問に答える準備をする画面。設定の「会議」と同じ部品で、同じ値を変える
struct MeetingPrepareSheet: View {
    @ObservedObject var outlook: CueOutlook
    @Environment(\.dismiss) private var dismiss

    private var materials: CueMaterialStore { outlook.cues.materials }

    var body: some View {
        SheetLayout(title: t("質問への答え", "Answers"), width: 640) {
            if outlook.preparation.isBlocked { problem }
            // 資料が多くても、「資料を足す」から下は隠れない
            ScrollViewReader { scroll in
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        SettingsGroup { CueSwitchRow(materials: materials) }
                        VStack(alignment: .leading, spacing: 16) {
                            SectionLabel(t("答えに使う資料", "Documents for answers"))
                            SettingsGroup { RowContent { MaterialsList(outlook: outlook) } }
                        }
                        .id(Self.list)
                    }
                }
                .scrollBounceBehavior(.basedOnSize)
                // 外す資料を選べるよう、一覧から見せる
                .onChange(of: isOverflowing, initial: true) { if isOverflowing { scroll.scrollTo(Self.list, anchor: .top) } }
            }
            .frame(maxHeight: listHeight)
            CueMaterialsAdding(materials: materials).frame(maxWidth: .infinity, alignment: .leading)
            SettingsGroup { CueGeneralRow() }
        } buttons: {
            Spacer()
            Button(t("完了", "Done")) { dismiss() }.buttonStyle(.aside(.primary)).keyboardShortcut(.defaultAction)
        }
        .environmentObject(outlook.cues.settings)
        // 変えたものはその場で効くので、Esc も「完了」と同じ
        .background { Button("") { dismiss() }.keyboardShortcut(.cancelAction).opacity(0).accessibilityHidden(true) }
    }

    private static let list = "materials"

    private var isOverflowing: Bool { if case .tooMany = outlook.preparation { true } else { false } }

    /// 上に案内を書いた分だけ低くして、高さが 700pt の画面にも収める。英語は折り返しが多いので、英語で足りる高さにする
    private var listHeight: CGFloat {
        switch outlook.preparation {
        case .noKey, .tooMany: 250
        case .noMaterials: 300
        case .none, .reading, .ready: 340
        }
    }

    /// 答えられない理由と、直し方。使える資料がないときの直し方は、下の一覧に出る
    @ViewBuilder
    private var problem: some View {
        switch outlook.preparation {
        case .noKey(.shared):
            CueNotice(text: t("OpenAI の API キーがありません。ここに入れて保存すると、答えられるようになります。整形・音声認識の OpenAI と共通のキーです。",
                              "No OpenAI API key. Enter and save one here to get answers. It’s shared with OpenAI for cleanup and speech recognition.")) {
                APIKeyField(account: CueKey.shared).accessibilityElement(children: .contain).accessibilityLabel(t("OpenAI の API キー", "OpenAI API key"))
            }
        case .noKey(let place): CueNotice(text: CueKey.missing(place)) { CueKeyButton(place: place) { dismiss() } }
        case .tooMany(let reason): CueNotice(text: reason) {}
        default: CueNotice(text: outlook.text) {}
        }
    }

    private struct MaterialsList: View {
        @ObservedObject var outlook: CueOutlook
        @EnvironmentObject var settingsStore: SettingsStore

        var body: some View { CueMaterialsList(materials: outlook.cues.materials, isGeneral: settingsStore.settings.meetingCueGeneral) }
    }
}
