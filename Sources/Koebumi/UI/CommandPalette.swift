import AppKit
import SwiftUI

/// ⌘K の窓の状態
@MainActor
final class CommandPaletteModel: ObservableObject {
    private static let recentFile = "recent-commands.json"

    @Published var query = "" {
        didSet { if query != oldValue { search() } }
    }
    @Published private(set) var groups: [CommandGroup] = []
    @Published private(set) var selection = 0
    /// コピーしたことを見せている候補。見せ終わったら閉じる
    @Published private(set) var copiedID: String?
    /// groups がどの検索語の結果か
    @Published private(set) var searched = ""

    var onClose: () -> Void = {}
    /// 候補が並んだとき、偶然そこにあるポインタで選択が移らないようにする
    private var restingPointer = NSEvent.mouseLocation
    private var fixed: [CommandItem] = []
    private var recent: [String] = []
    private var searching: Task<Void, Never>?
    private var loading: Task<Void, Never>?
    /// 結果が出る前に Enter が押された
    private var submitWhenReady = false

    var items: [CommandItem] { groups.flatMap(\.items) }
    var selected: CommandItem? { items.indices.contains(selection) ? items[selection] : nil }

    func open(settings: AppSettings, dictionary: [DictionaryEntry], history: HistoryStore) {
        recent = Storage.load([String].self, from: Self.recentFile) ?? []
        load(fixed: CommandCatalog.fixedItems(settings: settings, dictionary: dictionary, lastOutput: history.lastOutput,
                                              updaterAvailable: Updater.shared.isAvailable),
             history: history.items)
    }

    private func load(fixed: [CommandItem], history: [HistoryItem]) {
        self.fixed = fixed
        restingPointer = NSEvent.mouseLocation
        groups = CommandSearch.suggestions(fixed, recent: recent)
        loading = Task { [weak self] in
            await CommandIndex.shared.load(fixed)
            await Task.detached(priority: .userInitiated) {
                await CommandIndex.shared.loadHistory(CommandCatalog.historyItems(history))
            }.value
            // 履歴の読みがそろったので、いまの検索語で探し直す
            if !Task.isCancelled { self?.search(keepingSelection: true) }
        }
    }

    func close() {
        searching?.cancel()
        loading?.cancel()
        onClose()
    }

    private func search(keepingSelection: Bool = false) {
        searching?.cancel()
        let query = query, recent = recent
        guard query.contains(where: { !$0.isWhitespace }) else {
            show(CommandSearch.suggestions(fixed, recent: recent), for: query, keepingSelection: keepingSelection)
            return
        }
        searching = Task { [weak self] in
            let result = await CommandIndex.shared.search(query, recent: recent)
            guard !Task.isCancelled else { return }
            self?.show(result, for: query, keepingSelection: keepingSelection)
        }
    }

    private func show(_ result: [CommandGroup], for query: String, keepingSelection: Bool) {
        let old = selected?.id
        groups = result
        searched = query
        selection = keepingSelection ? (items.firstIndex { $0.id == old } ?? 0) : 0
        restingPointer = NSEvent.mouseLocation
        if submitWhenReady {
            submitWhenReady = false
            submit()
        }
    }

    // MARK: - 操作

    func handle(_ key: PaletteKey) {
        switch key {
        case .up: move(-1)
        case .down: move(1)
        case .submit: submit()
        case .close: close()
        }
    }

    private func move(_ offset: Int) {
        selection = PaletteKey.move(selection, by: offset, count: items.count)
        restingPointer = NSEvent.mouseLocation
        if let selected { AccessibilityNotification.Announcement(selected.title).post() }
    }

    func hover(_ item: CommandItem) {
        guard NSEvent.mouseLocation != restingPointer, let i = items.firstIndex(where: { $0.id == item.id }) else { return }
        selection = i
    }

    func submit() {
        // 打ってすぐ Enter を押したときは、前の結果ではなく、いまの検索語の結果を選ぶ
        guard searched == query else {
            submitWhenReady = true
            return
        }
        if let selected { run(selected) }
    }

    func run(_ item: CommandItem) {
        guard copiedID == nil else { return }
        if CommandCatalog.isRemembered(item) {
            recent = RecentCommands.adding(item.id, to: recent)
            Storage.save(recent, to: Self.recentFile)
        }
        if item.id == CommandAction.copyLast.id {
            _ = CommandCatalog.perform(item.id)
            withMotion(.reveal) { copiedID = item.id }
            AccessibilityNotification.Announcement(t("コピーしました", "Copied")).post()
            Task {
                try? await Task.sleep(for: .milliseconds(700))
                close()
            }
            return
        }
        // 先に閉じる。セットアップなどのシートを、窓の後ろに出さない
        close()
        _ = CommandCatalog.perform(item.id)
    }

    /// `--snapshot` 用
    func setPreview(fixed: [CommandItem], recent: [String], history: [HistoryItem], query: String) async {
        self.recent = recent
        self.fixed = fixed
        await CommandIndex.shared.load(fixed)
        await CommandIndex.shared.loadHistory(CommandCatalog.historyItems(history))
        self.query = query
        search()
        await searching?.value
    }
}

/// メインの画面の上に重ねる検索の窓。↑↓ で選び、Enter で開き、Esc で閉じる
struct CommandPalette: View {
    @ObservedObject var model: CommandPaletteModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack(alignment: .top) {
            Color.black.opacity(0.18)
                .contentShape(Rectangle())
                .onTapGesture { model.close() }
                .accessibilityHidden(true)
            panel
                .padding(.top, 84)
                .padding(.horizontal, 24)
                .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.98, anchor: .top)))
        }
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isModal)
    }

    private var panel: some View {
        let shape = RoundedRectangle(cornerRadius: Metrics.panelRadius, style: .continuous)
        return VStack(spacing: 0) {
            HStack(spacing: 11) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(Palette.textSecondary)
                PaletteField(text: $model.query, placeholder: t("画面・設定・操作・履歴・辞書を検索", "Search pages, settings, actions, history and words")) { model.handle($0) }
            }
            .padding(.horizontal, 18)
            .frame(height: 52)
            Rectangle().fill(Palette.divider).frame(height: 1)
            if model.groups.isEmpty {
                empty
            } else {
                results
            }
            Rectangle().fill(Palette.divider).frame(height: 1)
            footer
        }
        .frame(maxWidth: 600)
        .background(Palette.panel)
        .clipShape(shape)
        .overlay(shape.strokeBorder(Palette.panelBorder))
        .shadow(color: .black.opacity(0.22), radius: 30, y: 14)
    }

    private var results: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 1) {
                    ForEach(model.groups) { group in
                        Text(Self.title(group.kind))
                            .font(.ui(11.5, .medium))
                            .foregroundStyle(Palette.textTertiary)
                            .padding(.horizontal, 10)
                            .padding(.top, 10)
                            .padding(.bottom, 4)
                            .accessibilityAddTraits(.isHeader)
                        ForEach(group.items) { item in
                            PaletteRow(item: item, query: model.searched, selected: item.id == model.selected?.id, copied: model.copiedID == item.id)
                                .id(item.id)
                                .onHover { if $0 { model.hover(item) } }
                                .onTapGesture { model.run(item) }
                                .accessibilityAction { model.run(item) }
                        }
                    }
                }
                .padding(.horizontal, 8)
                .padding(.bottom, 8)
            }
            .frame(maxHeight: 372)
            .fixedSize(horizontal: false, vertical: true)
            .onChange(of: model.selection) {
                // 先頭に戻ったら、見出しも見えるように上端まで戻す
                if model.selection == 0, let first = model.groups.first { proxy.scrollTo(first.id, anchor: .top) }
                if let id = model.selected?.id { proxy.scrollTo(id) }
            }
        }
    }

    private var empty: some View {
        VStack(spacing: 6) {
            Text(t("「\(model.searched)」に合うものはありません", "Nothing matches “\(model.searched)”"))
                .font(.ui(13.5, .medium))
                .foregroundStyle(Palette.text)
                .lineLimit(2)
            Text(t("短い語や、ひらがなでも探せます。", "Try a shorter word."))
                .font(.ui(12.5))
                .foregroundStyle(Palette.textSecondary)
        }
        .multilineTextAlignment(.center)
        .padding(.horizontal, 24)
        .frame(maxWidth: .infinity, minHeight: 132)
    }

    private var footer: some View {
        HStack(spacing: 14) {
            hint(["↑", "↓"], t("選ぶ", "Select"))
            hint(["↵"], model.selected?.kind == .action ? t("実行", "Run") : t("開く", "Open"))
            hint(["esc"], t("閉じる", "Close"))
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .frame(height: 38)
        .accessibilityHidden(true)
    }

    private func hint(_ keys: [String], _ label: String) -> some View {
        HStack(spacing: 4) {
            ForEach(keys, id: \.self) { KeyCap(text: $0, compact: true) }
            Text(label).font(.ui(11.5)).foregroundStyle(Palette.textSecondary).padding(.leading, 2)
        }
    }

    private static func title(_ kind: CommandItem.Kind?) -> String {
        switch kind {
        case nil: return t("最近使ったもの", "Recent")
        case .action: return t("操作", "Actions")
        case .page: return t("画面", "Pages")
        case .setting: return t("設定", "Settings")
        case .dictionary: return t("辞書", "Dictionary")
        case .history: return t("履歴", "History")
        }
    }
}

private struct PaletteRow: View {
    var item: CommandItem
    var query: String
    var selected: Bool
    var copied: Bool

    var body: some View {
        HStack(spacing: 11) {
            Image(systemName: copied ? "checkmark" : item.symbol)
                .font(.system(size: 13, weight: copied ? .semibold : .regular))
                .foregroundStyle(selected ? Palette.text : Palette.textSecondary)
                .frame(width: 18)
            Text(copied ? t("コピーしました", "Copied") : CommandSearch.excerpt(item.title, around: query))
                .font(.ui(13.5))
                .foregroundStyle(Palette.text)
                .lineLimit(1)
                .layoutPriority(1)
            Spacer(minLength: 12)
            if let detail {
                Text(detail)
                    .font(.ui(12))
                    .foregroundStyle(Palette.textTertiary)
                    .lineLimit(1)
                    // 履歴はアプリ名と日時を必ず見せ、残りの幅を本文に使う
                    .frame(maxWidth: item.kind == .history ? nil : 200, alignment: .trailing)
                    .layoutPriority(item.kind == .history ? 2 : 0)
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 34)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(selected ? Palette.selection : .clear))
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
    }

    private var detail: String? {
        guard let date = item.date else { return item.subtitle }
        return [item.subtitle, relativeDate(date)].compactMap { $0 }.joined(separator: " · ")
    }
}

/// 窓の入力欄。日本語入力の変換中かどうかを確かめるため、AppKit の入力欄を使う
private struct PaletteField: NSViewRepresentable {
    @Binding var text: String
    var placeholder: String
    var onKey: (PaletteKey) -> Void

    final class Field: NSTextField {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            // 重ねて出した直後は、まだフォーカスを受け取れないことがある
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                window?.makeFirstResponder(self)
            }
        }
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: PaletteField
        init(_ parent: PaletteField) { self.parent = parent }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            parent.text = field.stringValue
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            guard let key = PaletteKey.action(for: selector, composing: textView.hasMarkedText()) else { return false }
            parent.onKey(key)
            return true
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> Field {
        let field = Field()
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: 16)
        field.textColor = NSColor(Palette.text)
        field.lineBreakMode = .byTruncatingTail
        field.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.delegate = context.coordinator
        field.setAccessibilityLabel(t("検索", "Search"))
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return field
    }

    func updateNSView(_ field: Field, context: Context) {
        context.coordinator.parent = self
        field.placeholderAttributedString = NSAttributedString(string: placeholder, attributes: [
            .foregroundColor: NSColor(Palette.textTertiary), .font: NSFont.systemFont(ofSize: 16),
        ])
        // 変換中の文字を書き戻すと、未確定の文字が消える
        let composing = (field.currentEditor() as? NSTextView)?.hasMarkedText() ?? false
        if !composing, field.stringValue != text { field.stringValue = text }
    }
}
