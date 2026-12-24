import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct HistoryView: View {
    @EnvironmentObject var history: HistoryStore
    @EnvironmentObject var controller: DictationController
    @EnvironmentObject var settingsStore: SettingsStore
    @Environment(\.pageTarget) private var target
    @State private var filter: HistoryFilter = .all
    @State private var search = ""
    @State private var confirmDeleteAll = false
    @State private var feedbackItem: HistoryItem?
    /// 並べ終わるまでは nil
    @State private var entries: [HistoryListEntry]?
    @FocusState private var searchFocused: Bool

    private struct ListKey: Equatable {
        var filter: HistoryFilter
        var search: String
        var revision: Int
    }

    var body: some View {
        Page {
            PageHeader(title: t("履歴", "History"),
                       subtitle: t("履歴はこの Mac の中だけに保存されます。保存期間: ", "History stays on this Mac only. Keep history: ") + settingsStore.settings.historyRetention.title) {
                MenuButton(trailing: true, entries: {
                    [.item(t("すべて削除…", "Delete all…"), symbol: "trash", destructive: true, enabled: !history.items.isEmpty) { confirmDeleteAll = true }]
                }) {
                    Image(systemName: "ellipsis").frame(width: 14)
                }
                .buttonStyle(.aside)
                .help(t("その他", "More"))
            }

            HStack(spacing: 12) {
                SegmentedControl(selection: $filter, options: HistoryFilter.allCases, title: { $0.title })
                Spacer()
                SearchField(placeholder: t("履歴を検索", "Search history"), text: $search, focus: $searchFocused)
                    .frame(width: 240)
            }

            if history.items.isEmpty {
                if settingsStore.settings.historyRetention == .never {
                    EmptyStateView(symbol: "clock", title: t("履歴を保存しない設定です", "History is turned off"),
                                   message: t("プライバシーの「履歴の保存期間」を変えると、これから話した内容がここに残ります。", "Change “Keep history” in Privacy to keep what you say from now on."))
                } else {
                    EmptyStateView(
                        symbol: "clock",
                        title: t("まだ履歴がありません", "No history yet"),
                        message: t("Fn キーを押して話してみましょう。結果がここに残ります。", "Press Fn and start speaking. Your dictations will appear here.")
                    )
                }
            } else if let entries {
                if entries.isEmpty {
                    EmptyStateView(symbol: "magnifyingglass", title: t("見つかりませんでした", "No results"),
                                   message: t("検索語や絞り込みを変えてみてください。", "Try a different search or filter."))
                } else {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(entries) { entry in
                            switch entry {
                            case .day(let day, let count):
                                dayHeader(day, count: count, first: entry.id == entries.first?.id)
                            case .row(let item, let first, let last):
                                HistoryRow(item: item, retrying: controller.retrying.contains(item.id),
                                           onFeedback: { feedbackItem = item })
                                    .cardRow(item.id, first: first, last: last)
                            }
                        }
                    }
                }
            }
        }
        .task(id: ListKey(filter: filter, search: search, revision: history.revision)) { await arrange() }
        .onChange(of: target, initial: true) {
            // ⌘K の窓から来たときは、絞り込みに隠れていないようにする
            guard case .history = target?.place else { return }
            filter = .all
            search = ""
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { note in
            if (note.object as? NSWindow)?.toolbar?.identifier == AppDelegate.mainToolbar { AudioPlayback.shared.close() }
        }
        .onChange(of: history.revision) {
            if let id = AudioPlayback.shared.itemID, !history.items.contains(where: { $0.id == id }) { AudioPlayback.shared.close() }
        }
        .onDisappear { AudioPlayback.shared.close() }
        .confirmationDialog(t("すべての履歴を削除しますか？", "Delete all history?"), isPresented: $confirmDeleteAll) {
            Button(t("すべて削除", "Delete all"), role: .destructive) { history.deleteAll() }
        } message: {
            Text(t("保存した音声も削除されます。元に戻せません。", "Saved audio is deleted too. This cannot be undone."))
        }
        .confirmationDialog(
            t("前のやり取りを \(controller.retryConsent?.engine ?? "") に送りますか？", "Send the earlier conversation to \(controller.retryConsent?.engine ?? "")?"),
            isPresented: Binding(get: { controller.retryConsent != nil }, set: { if !$0 { controller.retryConsent = nil } }),
            presenting: controller.retryConsent
        ) { consent in
            Button(t("送って再処理", "Send and reprocess")) { controller.retry(consent.item, allowing: consent.destination) }
            Button(t("キャンセル", "Cancel"), role: .cancel) {}
        } message: { consent in
            Text(t("これは続けて質問したものなので、再処理すると、前の質問と回答、そのとき選択していた文も、今の AI（\(consent.engine)）に送ります。",
                   "This is a follow-up question. Reprocessing also sends the earlier questions and answers, and the text you had selected then, to the current AI (\(consent.engine))."))
        }
        .sheet(item: $feedbackItem) { item in
            FeedbackSheet(item: item)
        }
    }

    /// 数千件でも画面を止めないよう、メインスレッドの外で並べる
    private func arrange() async {
        let items = history.items, filter = filter, search = search
        let arranged = await Task.detached(priority: .userInitiated) { HistoryList.entries(items, filter: filter, query: search) }.value
        guard !Task.isCancelled else { return }
        if entries == nil {
            entries = arranged
        } else {
            withMotion(.page) { entries = arranged }
        }
    }

    private func dayHeader(_ day: Date, count: Int, first: Bool) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(dayText(day)).font(.ui(14, .medium)).foregroundStyle(Palette.textSecondary)
                .accessibilityAddTraits(.isHeader)
            Spacer()
            Text(t("\(count) 件", count == 1 ? "1 item" : "\(count) items"))
                .font(.ui(12).monospacedDigit())
                .foregroundStyle(Palette.textTertiary)
        }
        .padding(.horizontal, 16)
        .padding(.top, first ? 0 : 24)
        .padding(.bottom, 10)
    }

}

struct HistoryRow: View {
    var item: HistoryItem
    var retrying: Bool
    var onFeedback: () -> Void
    @EnvironmentObject var history: HistoryStore
    @EnvironmentObject var controller: DictationController
    @ObservedObject private var playback = AudioPlayback.shared
    @State private var hovering = false
    @State private var showRaw = false
    @State private var showChanges = false
    @State private var copied = false

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            Text(clockTime(item.date))
                .font(.ui(12).monospacedDigit())
                .foregroundStyle(Palette.textTertiary)
                .frame(width: 38, alignment: .leading)
                .padding(.top, 1.5)

            VStack(alignment: .leading, spacing: 8) {
                if item.mode == .ask, !item.rawTranscript.isEmpty {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Image(systemName: "quote.opening").font(.system(size: 9, weight: .bold))
                        Text(item.rawTranscript).lineLimit(2)
                    }
                    .font(.ui(12.5))
                    .foregroundStyle(Palette.textSecondary)
                }
                if item.status == .failed && item.output.isEmpty {
                    Text(item.errorMessage ?? "")
                        .font(.ui(13))
                        .foregroundStyle(Palette.textSecondary)
                        .lineLimit(3)
                } else {
                    Text(item.output)
                        .font(.ui(13.5))
                        .foregroundStyle(Palette.text)
                        .lineSpacing(3)
                        .lineLimit(showRaw ? nil : 4)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if showChanges, let plain = item.plainOutput {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(t("AI の整形で変わったところ（取り消し線は消した語、色の付いた語は足した語）", "Changes by AI cleanup (struck out: removed, highlighted: added)"))
                            .font(.ui(11, .medium))
                            .foregroundStyle(Palette.textTertiary)
                        Text(Self.changes(from: plain, to: item.output))
                            .font(.ui(12.5))
                            .lineSpacing(2)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Palette.hover))
                }
                if showRaw && !item.rawTranscript.isEmpty && item.mode != .ask {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(t("認識結果（整形前）", "Raw transcript"))
                            .font(.ui(11, .medium))
                            .foregroundStyle(Palette.textTertiary)
                        Text(item.rawTranscript)
                            .font(.ui(12.5))
                            .foregroundStyle(Palette.textSecondary)
                            .lineSpacing(2)
                            .textSelection(.enabled)
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Palette.hover))
                }
                if playback.itemID == item.id {
                    AudioStrip(playback: playback).transition(.entrance())
                }
                meta
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            actions
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .motion(.hover, value: hovering)
        // ポインタを載せないと出ないボタンの代わり
        .accessibilityElement(children: .contain)
        .accessibilityActions {
            Button(t("コピー", "Copy")) { TextInserter.copyToClipboard(copyText) }
            Button(t("フィードバック", "Feedback"), action: onFeedback)
            Button(t("削除", "Delete")) { history.delete(item) }
        }
    }

    private var copyText: String { item.output.isEmpty ? item.rawTranscript : item.output }

    private var meta: some View {
        HStack(spacing: 6) {
            Image(systemName: item.mode.symbol)
                .font(.system(size: 9.5, weight: .semibold))
                .foregroundStyle(Palette.textSecondary)
            Text(item.mode.title)
            if !item.appName.isEmpty {
                Text("·")
                if let bundleID = item.appBundleID, AppIconCache.icon(bundleID) != nil {
                    AppIcon(bundleID: bundleID, size: 13)
                }
                Text(item.appName)
            }
            if let target = item.targetLanguage {
                Text("→ " + Languages.name(target))
            }
            if let cutoff = item.cutoff {
                Badge(text: cutoff.title, tone: .neutral, symbol: "scissors")
                    .help(item.errorMessage ?? cutoff.title)
            } else if item.status == .failed {
                Badge(text: t("失敗", "Failed"), tone: .neutral, symbol: "exclamationmark")
            }
            if item.feedback != nil {
                Image(systemName: "bubble.left.fill").font(.system(size: 9))
                    .help(t("フィードバック済み", "Feedback sent"))
            }
            if item.audioFile != nil, playback.itemID != item.id {
                Text("·")
                PlayButton(duration: item.duration) {
                    if let url = item.audioURL { withMotion(.reveal) { playback.open(item.id, url: url) } }
                }
                .disabled(controller.phase == .recording)
            }
        }
        .font(.ui(11.5))
        .foregroundStyle(Palette.textTertiary)
    }

    private var actions: some View {
        HStack(spacing: 0) {
            if retrying {
                ProgressView().controlSize(.small).padding(.horizontal, 5)
            }
            CopyButton(text: copyText, copied: $copied)
            IconButton(symbol: "bubble.left", help: t("フィードバック", "Feedback"), action: onFeedback)
            if item.audioFile != nil {
                IconButton(symbol: "arrow.clockwise", help: t("再処理", "Retry")) { controller.retry(item) }
                    .disabled(retrying)
            }
            MenuButton(trailing: true, entries: {
                var entries: [MenuEntry] = [
                    .item(showRaw ? t("認識結果を隠す", "Hide raw transcript") : t("認識結果を表示", "Show raw transcript"), symbol: "text.quote") {
                        withMotion(.reveal) { showRaw.toggle() }
                    },
                ]
                if item.plainOutput != nil {
                    entries.append(.item(showChanges ? t("AI の変更を隠す", "Hide AI changes") : t("AI の変更を表示", "Show AI changes"),
                                         symbol: "plus.forwardslash.minus") {
                        withMotion(.reveal) { showChanges.toggle() }
                    })
                }
                if item.audioFile != nil {
                    entries.append(.item(t("音声をダウンロード", "Download audio"), symbol: "arrow.down.circle") { downloadAudio() })
                }
                entries.append(.separator)
                entries.append(.item(t("削除", "Delete transcript"), symbol: "trash", destructive: true) { history.delete(item) })
                return entries
            }) {
                Image(systemName: "ellipsis")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Palette.textSecondary)
                    .frame(width: 26, height: 26)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(t("その他", "More"))
            .accessibilityLabel(t("その他", "More"))
        }
        .opacity(hovering || retrying || copied ? 1 : 0)
    }

    /// AI を通さずに整えた文から、AI で整えた文への変更。消した語は取り消し線、足した語は地の色を付ける
    static func changes(from plain: String, to output: String) -> AttributedString {
        var result = AttributedString()
        for segment in TextDiff.segments(from: plain, to: output) {
            var part = AttributedString(segment.text)
            switch segment.kind {
            case .same:
                part.foregroundColor = Palette.textSecondary
            case .removed:
                part.foregroundColor = Palette.textTertiary
                part.strikethroughStyle = .single
            case .added:
                part.foregroundColor = Palette.text
                part.backgroundColor = Palette.selection
            }
            result += part
        }
        return result
    }

    private func downloadAudio() {
        guard let url = item.audioURL else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.wav]
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd-HHmmss"
        panel.nameFieldStringValue = "Koebumi-\(f.string(from: item.date)).wav"
        if panel.runModal() == .OK, let dest = panel.url {
            try? FileManager.default.removeItem(at: dest)
            try? FileManager.default.copyItem(at: url, to: dest)
        }
    }
}

/// 行の下に置く、音声を聞くボタン。長さを添えて、どれくらいの音声かが分かるようにする
private struct PlayButton: View {
    var duration: TimeInterval
    var action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: "play.fill").font(.system(size: 8.5))
                Text(duration > 0 ? AudioStrip.clock(max(1, duration)) : t("再生", "Play")).monospacedDigit()
            }
            .foregroundStyle(hovering ? Palette.text : Palette.textSecondary)
            .padding(.horizontal, 6)
            .frame(height: 20)
            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(hovering ? Palette.hover : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.leading, -6)
        .onHover { hovering = $0 }
        .motion(.hover, value: hovering)
        .help(t("音声を聞く", "Play audio"))
        .accessibilityLabel(t("音声を聞く", "Play audio"))
    }
}

/// 出力の直し方を教えてもらう。直した単語は辞書に、直し方はパーソナライズに反映する。
struct FeedbackSheet: View {
    var item: HistoryItem
    @EnvironmentObject var history: HistoryStore
    @EnvironmentObject var dictionary: DictionaryStore
    @EnvironmentObject var personalization: PersonalizationStore
    @Environment(\.dismiss) private var dismiss
    @State private var corrected = ""
    @State private var note = ""

    var body: some View {
        SheetLayout(title: t("フィードバック", "Feedback"),
                    subtitle: t("期待していた出力に直してください。直した単語は辞書に、直し方は今後の整形に反映されます。",
                                "Edit the output into what you expected. Corrected words go to your dictionary and the edit guides future output."),
                    width: 540) {
            VStack(alignment: .leading, spacing: 8) {
                FieldLabel(text: t("期待していた出力", "Expected output"))
                AsideTextEditor(text: $corrected, minHeight: 130)
            }
            VStack(alignment: .leading, spacing: 8) {
                FieldLabel(text: t("メモ（任意）", "Note (optional)"))
                AsideTextField(placeholder: t("例: 敬語にしてほしかった", "e.g. I wanted it more formal"), text: $note)
            }
        } buttons: {
            Spacer()
            Button(t("キャンセル", "Cancel")) { dismiss() }
                .keyboardShortcut(.cancelAction)
                .buttonStyle(.aside)
            Button(t("送信", "Submit")) { submit() }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.aside(.primary))
        }
        .onAppear { corrected = item.output }
    }

    private func submit() {
        var updated = item
        let trimmed = corrected.trimmingCharacters(in: .whitespacesAndNewlines)
        updated.feedback = note.isEmpty ? t("出力を修正", "Edited output") : note
        if !trimmed.isEmpty, trimmed != item.output {
            for learned in CorrectionDetector.learnedTerms(before: Array(item.output), after: Array(trimmed)) {
                dictionary.learn(learned.term, replaced: learned.replaced)
            }
            personalization.addCorrection(Correction(original: String(item.output.prefix(300)), preferred: String(trimmed.prefix(300))))
            updated.output = trimmed
        }
        if !note.isEmpty {
            personalization.addCorrection(Correction(original: "(\(item.category.rawValue) output)", preferred: "User note: \(note)"))
        }
        history.update(updated)
        dismiss()
    }
}
