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
        SectionLabel(t("会議の質問への答え", "Answers during meetings"))
        SettingsGroup {
            ToggleRow(title: t("会議で出た質問に答える", "Answer questions asked in meetings"),
                      subtitle: t("録音中に最初の声が聞こえると、答えを早く出すために、下の資料の文字を先に OpenAI に送ります。その後は、相手が話し終わるたびに、その発言と直近の会話、資料の文字を送り、質問なら答えを画面に出します。音は送りません。対面の会議では、頼んだときだけ送ります。画面を共有していると、答えが相手に見えることがあります。OpenAI の API の料金は、普通は\(cost)です。1 回の会議で \(limit) に達すると、自動で答えるのを止めます。",
                                  "While recording, the text of the documents below is sent to OpenAI as soon as someone speaks, so answers come faster. After that, each time the other side finishes speaking, their words, the recent conversation and the document text are sent. If it was a question, the answer appears on screen. Audio is never sent. In person, text is sent only when you ask. If you share your screen, others may see the answers. OpenAI usually charges \(cost). Automatic answers stop once a meeting reaches \(limit)."),
                      isOn: $settingsStore.settings.meetingCueOn)
            ToggleRow(title: t("資料にないことは、一般的な知識で答える", "Use general knowledge when documents don’t have it"),
                      subtitle: t("言葉の意味や広く知られたことだけに答え、「資料にない答え」の印を付けます。答えの正しさは、まだ測っていません。",
                                  "Only for what words mean and widely known facts, marked as not from your documents. How often these answers are right hasn’t been measured yet."),
                      isOn: $settingsStore.settings.meetingCueGeneral)
            ToggleRow(title: t("ほかのアプリの上に、最新の答えを出す", "Show the latest answer over other apps"),
                      subtitle: t("録音中の小さな窓の下に出します。", "Appears below the small recording window."),
                      isOn: $settingsStore.settings.meetingCueGlance)
            RowContent {
                Text(t("答えに使う資料", "Documents for answers")).font(.ui(13.5, .medium)).foregroundStyle(Palette.text)
                CueMaterialsList(materials: materials, isGeneral: s.meetingCueGeneral)
                CueMaterialsAdding(materials: materials)
            }
        }
    }

    private var limit: String { "$\(Int(MeetingCues.spendLimit))" }
    private var cost: String { CueEstimate(tokens: materials.tokens, instructions: s.meetingCueGeneral ? .general : .materialsOnly).label }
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
                switch materials.states[item.id] {
                case .problem(let reason): Text(t("使いません: ", "Not used: ") + reason).font(.ui(12)).foregroundStyle(Palette.textSecondary).fixedSize(horizontal: false, vertical: true)
                case .ready(let tokens): Text(MaterialsSize.characters(tokens)).font(.ui(12)).foregroundStyle(Palette.textTertiary)
                case .reading, nil: Text(t("読んでいます…", "Reading…")).font(.ui(12)).foregroundStyle(Palette.textTertiary)
                }
            }
            Spacer(minLength: 0)
            IconButton(symbol: "xmark", help: t("外す", "Remove"), size: 24) { materials.remove(item.id) }
                .accessibilityLabel(t("\(title) を外す", "Remove \(title)"))
        }
    }

    static func choose(_ materials: CueMaterialStore) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = MaterialReader.extensions.compactMap { UTType(filenameExtension: $0) }
        panel.allowsMultipleSelection = true
        if panel.runModal() == .OK { materials.add(panel.urls) }
    }
}

/// 資料を足すボタン。一覧が長くても隠れないよう、スクロールの外に置く
private struct CueMaterialsAdding: View {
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
