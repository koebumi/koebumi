import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// 会議の質問に答える機能の設定。環境の値 meetingCues を渡していなければ、何も出さない
struct MeetingCueSettings: View {
    @Environment(\.meetingCues) private var cues

    var body: some View {
        if let cues { MeetingCueSettingRows(materials: cues.materials) }
    }
}

private struct MeetingCueSettingRows: View {
    @ObservedObject var materials: CueMaterialStore
    @EnvironmentObject var settingsStore: SettingsStore

    private var s: AppSettings { settingsStore.settings }

    var body: some View {
        SectionLabel(t("会議中の質問への答え", "Answers during meetings"))
        SettingsGroup {
            CueSwitchRow(materials: materials)
            // 普段の音声入力や整形を OpenAI に変えなくても、ここだけで入れられる
            if CueKey.place(s) == .shared {
                KeyRow(title: t("OpenAI の API キー", "OpenAI API key"), account: CueKey.shared, required: s.meetingCueOn,
                       missing: t("キーが入っていません。整形・音声認識の OpenAI と共通です", "No key yet. Shared with OpenAI for cleanup and speech recognition"),
                       note: t("整形・音声認識の OpenAI と共通です", "Shared with OpenAI for cleanup and speech recognition"))
            }
            RowContent {
                Text(t("答えに使う資料", "Documents for answers")).font(.ui(13.5, .medium)).foregroundStyle(Palette.text)
                CueMaterialsList(materials: materials, isGeneral: s.meetingCueGeneral)
                CueMaterialsAdding(materials: materials)
            }
            CueGeneralRow()
            ToggleRow(title: t("つまみの横に、最新の答えを出す", "Show the latest answer beside the edge tab"),
                      subtitle: t("窓を閉じている間に答えが届くと、8〜20 秒だけ出します。", "When an answer arrives while the window is closed, it appears for 8 to 20 seconds."),
                      isOn: $settingsStore.settings.meetingCueGlance)
        }
    }
}

/// 質問に答える機能のオン・オフと、オンにすると何が起きるか。設定と、準備の画面に置く
struct CueSwitchRow: View {
    var materials: CueMaterialStore
    @EnvironmentObject var settingsStore: SettingsStore

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ToggleRow(title: t("会議で出た質問に答える", "Answer questions asked in meetings"),
                      subtitle: t("相手が質問すると、資料と会話から答えを探して画面に出します。", "When someone asks a question, finds the answer in your documents and the conversation."),
                      isOn: $settingsStore.settings.meetingCueOn)
            CueFacts(materials: materials, isGeneral: settingsStore.settings.meetingCueGeneral).padding(.horizontal, 16).padding(.top, 6).padding(.bottom, 14)
        }
    }
}

struct CueGeneralRow: View {
    @EnvironmentObject var settingsStore: SettingsStore

    var body: some View {
        ToggleRow(title: t("資料にないことは、一般的な知識で答える", "Use general knowledge when documents don’t have it"),
                  subtitle: t("「資料にない答え」の印を付けます。答えの正しさは、まだ測っていません。",
                              "Marked as not from your documents. How often these answers are right hasn’t been measured yet."),
                  isOn: $settingsStore.settings.meetingCueGeneral)
    }
}

/// 資料の一覧。足す・外す・読めない理由を見る
struct CueMaterialsList: View {
    @ObservedObject var materials: CueMaterialStore
    var isGeneral: Bool

    static func emptyNote(isGeneral: Bool) -> String {
        isGeneral ? t("資料がないので、この会議の会話と一般的な知識だけで答えます。", "With no documents, answers come only from this meeting and general knowledge.") : CueMaterialStore.needed
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if materials.items.isEmpty {
                note(Self.emptyNote(isGeneral: isGeneral))
            } else {
                let titles = materials.titles
                VStack(spacing: 8) {
                    ForEach(materials.items) { item in row(item, titles[item.id] ?? "") }
                }
                if let overflow = materials.overflow {
                    CueMark(text: overflow.localizedDescription)
                } else if materials.usableCount > 0 {
                    note(t("合計 \(MaterialsSize.characters(materials.tokens))。\(MaterialsSize.characters(CueMaterials.limit))まで使えます（英数字は 3 文字を 1 字と数えます）。",
                           "In total, \(MaterialsSize.characters(materials.tokens)) of \(MaterialsSize.characters(CueMaterials.limit)) allowed (each Japanese character counts as 3). ")
                        + t("録音を始めるときに読み直すので、書き換えても足し直す必要はありません。", "Files are read again when a recording starts, so edits are picked up."))
                } else if !materials.isReading {
                    note(t("使える資料がありません。", "No usable documents. ") + Self.emptyNote(isGeneral: isGeneral))
                }
            }
        }
        // 資料が増えるか減るたびに、読んでいないものを読む。一覧を閉じると、読むのをやめる
        .task(id: materials.items.map(\.id)) { await materials.loadIfNeeded() }
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.ui(12.5)).foregroundStyle(Palette.textSecondary).lineSpacing(2).fixedSize(horizontal: false, vertical: true)
    }

    private func row(_ item: CueMaterialStore.Item, _ title: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 9) {
            Image(systemName: "doc.text").font(.system(size: 12)).foregroundStyle(Palette.textSecondary).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.ui(13)).foregroundStyle(Palette.text).lineLimit(1).truncationMode(.middle).help(item.path)
                if case .problem(let reason) = materials.states[item.id] {
                    Text(t("使いません: ", "Not used: ") + reason).font(.ui(12)).foregroundStyle(Palette.textSecondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            switch materials.states[item.id] {
            case .problem: EmptyView()
            case .ready(let tokens): size(MaterialsSize.characters(tokens))
            case .reading, nil: size(t("読んでいます…", "Reading…"))
            }
            IconButton(symbol: "xmark", help: t("外す", "Remove"), size: 24) { materials.remove(item.id) }
                .accessibilityLabel(t("\(title) を外す", "Remove \(title)"))
        }
    }

    private func size(_ text: String) -> some View { Text(text).font(.ui(12)).monospacedDigit().foregroundStyle(Palette.textSecondary).fixedSize() }

    static func choose(_ materials: CueMaterialStore) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = MaterialReader.extensions.compactMap { UTType(filenameExtension: $0) }
        panel.allowsMultipleSelection = true
        if panel.runModal() == .OK { materials.add(panel.urls) }
    }
}

/// 資料を足すボタン。一覧が長くても隠れないよう、スクロールの外に置く
struct CueMaterialsAdding: View {
    @ObservedObject var materials: CueMaterialStore

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let notice = materials.notice { CueMark(text: notice) }
            HStack(alignment: .center, spacing: 10) {
                Button { CueMaterialsList.choose(materials) } label: { Label(t("資料を足す", "Add documents"), systemImage: "plus") }.buttonStyle(.aside(compact: true))
                Text(materials.isAdding ? t("ファイルを確かめています…", "Checking the files…") : "PDF, Word, PowerPoint, Markdown, CSV, HTML, RTF, TXT")
                    .font(.ui(11.5)).foregroundStyle(Palette.textTertiary).lineLimit(2).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

struct CueMaterialsSheet: View {
    @ObservedObject var materials: CueMaterialStore
    var isGeneral: Bool
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        SheetLayout(title: t("答えに使う資料", "Documents for answers"),
                    subtitle: t("質問に答えるとき、ここにある資料の文字だけを OpenAI に送ります。Koebumi が覚えるのは、ファイルの場所だけです。",
                                "The text of these documents is sent to OpenAI when answering. Koebumi remembers only where the files are."), width: 480) {
            ScrollView { CueMaterialsList(materials: materials, isGeneral: isGeneral).frame(maxWidth: .infinity, alignment: .leading) }.frame(maxHeight: 290)
            CueMaterialsAdding(materials: materials).frame(maxWidth: .infinity, alignment: .leading)
        } buttons: {
            Spacer()
            Button(t("完了", "Done")) { dismiss() }.buttonStyle(.aside(.primary)).keyboardShortcut(.defaultAction)
        }
    }
}
