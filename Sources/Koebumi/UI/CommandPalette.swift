import AppKit
import SwiftUI

/// ⌘K の窓の状態
@MainActor
final class CommandPaletteModel: ObservableObject {
    private static let recentFile = "recent-commands.json"

    @Published var query = "" {
        didSet {
            guard query != oldValue else { return }
            // Enter の後に文字を足したら、まだ選び直している
            submitWhenReady = false
            search()
        }
    }
    @Published private(set) var groups: [CommandGroup] = []
    @Published private(set) var selection = 0
    /// コピーしたことを見せている候補。見せ終わったら閉じる
    @Published private(set) var copiedID: String?
    /// groups がどの検索語の結果か
    @Published private(set) var searched = ""
    /// 履歴・辞書・読みを用意している。合うものがなくても、まだ見つかることがある
    @Published private(set) var isPreparing = false

    var onClose: () -> Void = {}
    /// 候補が並んだとき、偶然そこにあるポインタで選択が移らないようにする
    private var restingPointer = NSEvent.mouseLocation
    private var fixed: [CommandItem] = []
    private var recent: [String] = []
    private var searching: Task<Void, Never>?
    private var closing: Task<Void, Never>?
    private var isClosed = false
    /// 結果が出る前に Enter が押された
    private(set) var submitWhenReady = false
    private let index: CommandIndex
    /// 選んだ候補を実行する（テストで差し替える）
    var perform: (String) -> Void = { _ = CommandCatalog.perform($0) }

    init(index: CommandIndex = .shared) { self.index = index }

    var items: [CommandItem] { groups.flatMap(\.items) }
    var selected: CommandItem? { items.indices.contains(selection) ? items[selection] : nil }

    func open(state: SettingsScreenState, dictionary: [DictionaryEntry], history: HistoryStore) {
        recent = CommandCatalog.updated(Storage.load([String].self, from: Self.recentFile) ?? [])
        load(fixed: CommandCatalog.fixedItems(state, lastOutput: history.lastOutput), dictionary: dictionary, history: history.items)
    }

    /// 画面・設定・操作、辞書、履歴の順に、用意ができた分から探せるようにする。読みはその後で足す。
    /// 途中で閉じても、索引は次に開いたときのために最後まで作る
    func load(fixed: [CommandItem], dictionary: [DictionaryEntry], history: [HistoryItem]) {
        self.fixed = fixed
        restingPointer = NSEvent.mouseLocation
        groups = CommandSearch.suggestions(fixed, recent: recent)
        isPreparing = true
        let index = index
        Task.detached(priority: .userInitiated) { [weak self] in
            await index.load(fixed, as: .fixed)
            await self?.refresh()
            await index.load(CommandCatalog.dictionaryItems(dictionary), as: .dictionary)
            await self?.refresh()
            await index.load(CommandCatalog.historyItems(history), as: .history)
            await self?.refresh()
            for part in CommandIndex.Part.allCases {
                await index.addReadings(to: part)
                await self?.refresh(isLast: part == CommandIndex.Part.allCases.last)
            }
        }
    }

    /// 候補が増えたので、いまの検索語で探し直す
    private func refresh(isLast: Bool = false) {
        if isLast { isPreparing = false }
        if !isClosed, !searched.isEmpty || !query.isEmpty { search(keepingSelection: true) }
    }

    func close() {
        guard !isClosed else { return }
        isClosed = true
        searching?.cancel()
        closing?.cancel()
        onClose()
    }

    private func search(keepingSelection: Bool = false) {
        searching?.cancel()
        let query = query, recent = recent, index = index
        guard query.contains(where: { !$0.isWhitespace }) else {
            show(CommandSearch.suggestions(fixed, recent: recent), for: query, keepingSelection: keepingSelection)
            return
        }
        // 前の検索語の結果に付いていた選択は、新しい検索語には引き継がない
        let keeps = keepingSelection && searched == query
        searching = Task { [weak self] in
            let result = await index.search(query, recent: recent)
            guard !Task.isCancelled else { return }
            self?.show(result, for: query, keepingSelection: keeps)
        }
    }

    private func show(_ result: [CommandGroup], for query: String, keepingSelection: Bool) {
        let old = keepingSelection ? selected?.id : nil
        groups = result
        searched = query
        // 後からもっとよく合う候補が足されても、選んである候補は変えない。見て Enter を押した候補と、違うものを開かないように
        selection = old.flatMap { id in items.firstIndex { $0.id == id } } ?? 0
        restingPointer = NSEvent.mouseLocation
        if submitWhenReady, !(items.isEmpty && isPreparing) {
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
        case .ignore: break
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
        // 打ってすぐ Enter を押したときは、前の結果ではなく、いまの検索語の結果を選ぶ。まだ見つかっていなければ、見つかるのを待つ
        guard searched == query, !(items.isEmpty && isPreparing) else {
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
            perform(item.id)
            withMotion(.reveal) { copiedID = item.id }
            AccessibilityNotification.Announcement(t("コピーしました", "Copied")).post()
            closing = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(700))
                if !Task.isCancelled { self?.close() }
            }
            return
        }
        // 先に閉じる。セットアップなどのシートを、窓の後ろに出さない
        close()
        perform(item.id)
    }

    /// `--snapshot` 用
    func setPreview(fixed: [CommandItem], dictionary: [DictionaryEntry], recent: [String], history: [HistoryItem], query: String) async {
        self.recent = recent
        self.fixed = fixed
        await index.load(fixed, as: .fixed)
        await index.load(CommandCatalog.dictionaryItems(dictionary), as: .dictionary)
        await index.load(CommandCatalog.historyItems(history), as: .history)
        for part in CommandIndex.Part.allCases { await index.addReadings(to: part) }
        self.query = query
        search()
        await searching?.value
    }
}

/// メインの画面の上に重ねる検索の窓。↑↓ で選び、Enter で開き、Esc で閉じる
struct CommandPalette: View {
    @ObservedObject var model: CommandPaletteModel

    var body: some View {
        ZStack(alignment: .top) {
            Color.black.opacity(0.18)
                .contentShape(Rectangle())
                .onTapGesture { model.close() }
                .accessibilityHidden(true)
            panel
                .padding(.top, 84)
                .padding(.horizontal, 24)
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
            if model.groups.isEmpty, model.isPreparing {
                Text(t("探しています…", "Searching…"))
                    .font(.ui(13.5))
                    .foregroundStyle(Palette.textSecondary)
                    .frame(maxWidth: .infinity, minHeight: 132)
            } else if model.groups.isEmpty {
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
    /// 履歴の文を出せる幅
    @State private var titleWidth: CGFloat = 320

    var body: some View {
        HStack(spacing: 11) {
            Image(systemName: copied ? "checkmark" : item.symbol)
                .font(.system(size: 13, weight: copied ? .semibold : .regular))
                .foregroundStyle(selected ? Palette.text : Palette.textSecondary)
                .frame(width: 18)
            Text(copied ? t("コピーしました", "Copied") : title)
                .font(.ui(13.5))
                .foregroundStyle(Palette.text)
                .lineLimit(1)
                .frame(maxWidth: item.kind == .history ? .infinity : nil, alignment: .leading)
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { if item.kind == .history { titleWidth = $0 } }
                .layoutPriority(1)
            // 履歴の文は幅いっぱいに広げるので、間の空きは要らない
            if item.kind != .history { Spacer(minLength: 12) }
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

    private var title: String {
        guard item.kind == .history else { return item.title }
        let font = NSFont.systemFont(ofSize: 13.5)
        return CommandSearch.excerpt(item.title, around: query) {
            ($0 as NSString).size(withAttributes: [.font: font]).width <= titleWidth - 1
        }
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

    /// 後ろの画面が何かの拍子に入力を受け取っても、窓が開いている間は入力欄へ戻す
    @MainActor static func keepFocus(_ field: Field) {
        DispatchQueue.main.async { [weak field] in
            guard let field, Navigation.shared.showPalette, let window = field.window, field.currentEditor() == nil else { return }
            window.makeFirstResponder(field)
        }
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: PaletteField
        init(_ parent: PaletteField) { self.parent = parent }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            parent.text = field.stringValue
        }

        func controlTextDidEndEditing(_ notification: Notification) {
            if let field = notification.object as? Field { PaletteField.keepFocus(field) }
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

/// 窓を開く前にフォーカスがあった所を覚えておき、閉じたら戻す
@MainActor
final class PaletteFocus {
    private weak var window: NSWindow?
    private weak var view: NSResponder?
    private var selection: NSRange?

    func remember(in window: NSWindow?) {
        self.window = window
        view = window?.firstResponder
        selection = nil
        // 入力欄を編集しているときの firstResponder は、入力欄どうしで使い回す編集用のビューなので、その持ち主を覚える
        if let editor = window?.firstResponder as? NSTextView, editor.isFieldEditor {
            selection = editor.selectedRange()
            view = editor.delegate as? NSView
        }
    }

    func restore() {
        defer { view = nil }
        guard let window, let view else { return }
        // 画面を移って、なくなっていることがある
        if let view = view as? NSView, view.window !== window { return }
        window.makeFirstResponder(view)
        if let selection, let editor = (view as? NSTextField)?.currentEditor(), NSMaxRange(selection) <= editor.string.utf16.count {
            editor.selectedRange = selection
        }
    }
}
