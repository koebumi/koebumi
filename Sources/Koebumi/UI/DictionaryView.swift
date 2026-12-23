import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct DictionaryView: View {
    @EnvironmentObject var dictionary: DictionaryStore
    @EnvironmentObject var settingsStore: SettingsStore
    @EnvironmentObject var navigation: Navigation
    @Environment(\.pageTarget) private var target
    @State private var filter: DictionaryFilter = .all
    @State private var search = ""
    @State private var showAdd = false
    @State private var editing: DictionaryEntry?
    @State private var importMessage: String?
    @FocusState private var searchFocused: Bool

    private var entries: [DictionaryEntry] {
        dictionary.entries.filter { e in
            let byFilter: Bool = switch filter {
            case .all: true
            case .auto: e.source == .auto
            case .manual: e.source == .manual
            }
            return byFilter && (search.isEmpty || e.term.localizedCaseInsensitiveContains(search)
                || (e.replaced ?? "").localizedCaseInsensitiveContains(search))
        }
    }

    var body: some View {
        Page {
            PageHeader(title: t("辞書", "Dictionary"),
                       subtitle: t("人名・略語・専門用語を登録すると、認識と表記が正確になります。", "Add names, acronyms and jargon so they are recognized and spelled correctly.")) {
                HStack(spacing: 8) {
                    MenuButton(trailing: true, entries: {
                        [
                            .item(t("CSV を取り込む…", "Import CSV…"), symbol: "square.and.arrow.down") { importCSV() },
                            .item(t("CSV を書き出す…", "Export CSV…"), symbol: "square.and.arrow.up", enabled: !dictionary.entries.isEmpty) { exportCSV() },
                        ]
                    }) {
                        Image(systemName: "ellipsis").frame(width: 14)
                    }
                    .buttonStyle(.aside)
                    .help(t("その他", "More"))
                    Button {
                        showAdd = true
                    } label: {
                        Label(t("新しい単語", "New word"), systemImage: "plus")
                    }
                    .buttonStyle(.aside(.primary))
                }
            }

            SettingsGroup {
                ToggleRow(title: t("直した単語を自動で追加", "Add corrected words automatically"),
                          subtitle: t("入力してから 1 分以内に単語を直すと、その単語を辞書に追加します。", "When you fix a word within a minute of dictating, Koebumi adds it here."),
                          isOn: $settingsStore.settings.autoAddDictionary)
                SettingRow(title: t("読みを足すと、正しい表記で入力されます", "Add how a word is heard to get the right spelling"),
                           subtitle: t("音声認識は、知らない単語をカタカナや別の字で書くことがあります。その書かれ方を「読み」として足すと、認識結果に出てきたときに登録した単語へ置き換えます。例: クロードコード → Claude Code",
                                       "Speech recognition may write a word it doesn’t know in another way. Add that spelling under the word, and Koebumi replaces it when it appears. Example: cloud code → Claude Code"))
                if DictionarySkill.claudeCodeUsed {
                    ClaudeSkillRow()
                }
            }

            if let importMessage {
                Callout(symbol: "checkmark", text: importMessage) {
                    IconButton(symbol: "xmark", help: t("閉じる", "Dismiss")) { withMotion(.reveal) { self.importMessage = nil } }
                }
                .transition(.entrance())
            }

            HStack(spacing: 12) {
                SegmentedControl(selection: $filter, options: DictionaryFilter.allCases, title: { $0.title })
                Spacer()
                SearchField(placeholder: t("単語を検索", "Search words"), text: $search, focus: $searchFocused)
                    .frame(width: 240)
            }

            if entries.isEmpty {
                if dictionary.entries.isEmpty {
                    EmptyStateView(
                        symbol: "character.book.closed",
                        title: t("単語がありません", "No words yet"),
                        message: t("「新しい単語」から追加するか、入力後に単語を直すと自動で追加されます。", "Add words with “New word”, or correct a word after dictating to add it automatically.")
                    )
                } else {
                    EmptyStateView(symbol: "magnifyingglass", title: t("見つかりませんでした", "No results"),
                                   message: t("検索語や絞り込みを変えてみてください。", "Try a different search or filter."))
                }
            } else {
                let entries = entries
                VStack(alignment: .leading, spacing: 10) {
                    Text(t("\(entries.count) 語", entries.count == 1 ? "1 word" : "\(entries.count) words"))
                        .font(.ui(12).monospacedDigit())
                        .foregroundStyle(Palette.textTertiary)
                        .padding(.horizontal, 16)
                    LazyVStack(spacing: 0) {
                        ForEach(entries) { entry in
                            DictionaryRow(entry: entry, onEdit: { editing = entry })
                                .cardRow(entry.id, first: entry.id == entries.first?.id, last: entry.id == entries.last?.id)
                        }
                    }
                }
                .motion(.page, value: entries.map(\.id))
            }
        }
        .onChange(of: target, initial: true) { follow() }
        .sheet(isPresented: $showAdd) {
            AddWordSheet(onImport: { count in announceImport(count) })
        }
        .sheet(item: $editing) { entry in
            EditWordSheet(entry: entry)
        }
    }

    /// ⌘K の窓で選んだことをする
    private func follow() {
        guard let target else { return }
        switch target.place {
        case .newWord:
            showAdd = true
            navigation.finish(target)
        case .importWords:
            navigation.finish(target)
            // 画面が出てからパネルを開く
            DispatchQueue.main.async { importCSV() }
        case .word:
            filter = .all
            search = ""
        default: break
        }
    }

    private func announceImport(_ count: Int) {
        withMotion(.reveal) { importMessage = t("\(count) 語を取り込みました", "Imported \(count) words") }
    }

    private func importCSV() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.commaSeparatedText, .plainText]
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url, let text = try? String(contentsOf: url, encoding: .utf8) {
            announceImport(dictionary.importCSV(text))
        }
    }

    private func exportCSV() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.commaSeparatedText]
        panel.nameFieldStringValue = "koebumi-dictionary.csv"
        if panel.runModal() == .OK, let url = panel.url {
            try? dictionary.exportCSV().write(to: url, atomically: true, encoding: .utf8)
        }
    }
}

/// Claude Code にスキルを入れる行。入れると「このリポジトリの用語を Koebumi の辞書に入れて」と頼める（System/DictionarySkill.swift）
private struct ClaudeSkillRow: View {
    @State private var status = DictionarySkill.status(executable: DictionaryCommand.executablePath)
    @State private var failure: String?

    var body: some View {
        SettingRow(title: t("Claude Code から単語を追加", "Add words from Claude Code"), subtitle: subtitle) {
            switch status {
            case .installed:
                HStack(spacing: 8) {
                    Badge(text: t("入れてあります", "Installed"), tone: .neutral, symbol: "checkmark")
                    Button(t("外す", "Remove")) { perform { try DictionarySkill.uninstall() } }
                        .buttonStyle(.aside)
                }
            case .outdated:
                Button(t("スキルを更新", "Update skill")) { install() }
                    .buttonStyle(.aside(.primary))
            case .notInstalled:
                Button(t("スキルを入れる", "Install skill")) { install() }
                    .buttonStyle(.aside)
            case .foreign:
                EmptyView()
            }
        }
        .onAppear { status = DictionarySkill.status(executable: DictionaryCommand.executablePath) }
    }

    private var subtitle: String {
        if let failure { return t("スキルを書き出せませんでした: \(failure)", "Could not write the skill: \(failure)") }
        if status == .foreign {
            return t("~/.claude/skills に、Koebumi が入れたのではない同じ名前のスキル（\(DictionarySkill.name)）があります。",
                     "~/.claude/skills already has a skill named \(DictionarySkill.name) that Koebumi did not install.")
        }
        return t("スキルを入れると、Claude Code に「このリポジトリの用語を Koebumi の辞書に入れて」と頼めます。Claude Code は、用語と聞き取られ方の一覧を見せてから登録します。",
                 "With the skill installed, ask Claude Code to “add this repo’s terms to my Koebumi dictionary”. It shows you the terms and how they are heard before adding them.")
    }

    private func install() {
        perform { try DictionarySkill.install(executable: DictionaryCommand.executablePath) }
    }

    private func perform(_ action: () throws -> Void) {
        do {
            try action()
            failure = nil
        } catch {
            failure = error.localizedDescription
        }
        status = DictionarySkill.status(executable: DictionaryCommand.executablePath)
    }
}

struct DictionaryRow: View {
    var entry: DictionaryEntry
    var onEdit: () -> Void
    @EnvironmentObject var dictionary: DictionaryStore
    @State private var hovering = false

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 7) {
                Text(entry.term)
                    .font(.ui(13.5, .medium))
                    .foregroundStyle(Palette.text)
                    .padding(.top, 3)
                HeardChips(items: entry.aliases, help: help) { heard in
                    dictionary.editHeard(entry, removing: heard)
                } onAdd: { text in
                    dictionary.editHeard(entry, adding: text)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 0) {
                IconButton(symbol: "pencil", help: t("編集", "Edit"), action: onEdit)
                IconButton(symbol: "trash", help: t("削除", "Delete")) { dictionary.delete(entry) }
            }
            .opacity(hovering ? 1 : 0)
            Badge(text: entry.source == .auto ? t("自動", "Auto") : t("手動", "Manual"),
                  tone: .neutral,
                  symbol: entry.source == .auto ? "sparkles" : nil)
                .padding(.top, 3.5)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 11)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .motion(.hover, value: hovering)
        .accessibilityElement(children: .contain)
        .accessibilityActions {
            Button(t("編集", "Edit"), action: onEdit)
            Button(t("削除", "Delete")) { dictionary.delete(entry) }
        }
    }

    /// 自動で学んだ読みは、同音語がありうるものでは置き換えない（DictionaryStore.aliases）
    private func help(_ heard: String) -> String {
        !entry.isByHand(heard) && DictionaryStore.needsContext(heard)
            ? t("「\(heard)」は普通の語としても使うことがあるので、AI が文脈を見て「\(entry.term)」に直します", "“\(heard)” can be an ordinary word, so AI changes it to “\(entry.term)” only when the context fits")
            : t("認識結果の「\(heard)」を「\(entry.term)」に置き換えます", "Replaces “\(heard)” in the transcript with “\(entry.term)”")
    }
}

/// 聞き取られ方（読み）の一覧。その場で足したり消したりする
struct HeardChips: View {
    var items: [String]
    var help: (String) -> String = { $0 }
    var onRemove: (String) -> Void
    var onAdd: (String) -> Void
    @State private var adding = false
    @State private var draft = ""
    /// Enter で足した直後。フォーカスがいったん外れても欄を閉じない
    @State private var committing = false
    @FocusState private var focused: Bool

    var body: some View {
        FlowLayout(spacing: 6) {
            ForEach(items, id: \.self) { heard in
                HeardChip(text: heard, help: help(heard)) { withMotion(.reveal) { onRemove(heard) } }
            }
            if adding {
                TextField("", text: $draft, prompt: Text(t("例: クロードコード", "e.g. cloud code")).foregroundStyle(Palette.textTertiary))
                    .textFieldStyle(.plain)
                    .focusEffectDisabled()
                    .font(.ui(12))
                    .focused($focused)
                    .padding(.horizontal, 8)
                    .frame(width: 150, height: 24)
                    .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Palette.control))
                    .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(Palette.inverse.opacity(0.6)))
                    .accessibilityLabel(t("読みを追加", "Add how it is heard"))
                    .onAppear { focused = true }
                    // Enter のたびに 1 つ足し、続けて書ける。空のまま Enter を押すと終わる
                    .onSubmit(commit)
                    .onExitCommand {
                        draft = ""
                        adding = false
                    }
                    // ほかの所を押しただけでは登録しない。書きかけは欄に残し、何も書いていなければ欄を閉じる
                    .onChange(of: focused) { if !focused, isBlank, !committing { adding = false } }
            } else {
                Button { adding = true } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "plus").font(.system(size: 9, weight: .semibold))
                        Text(t("読みを追加", "Add heard-as"))
                    }
                    .font(.ui(12))
                    .foregroundStyle(Palette.textTertiary)
                    .padding(.horizontal, items.isEmpty ? 0 : 4)
                    .frame(height: 24)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var isBlank: Bool { draft.allSatisfy(\.isWhitespace) }

    private func commit() {
        guard !isBlank else {
            draft = ""
            adding = false
            return
        }
        let text = draft
        committing = true
        draft = ""
        withMotion(.reveal) { onAdd(text) }
        // 続けて書けるように、Enter で外れたフォーカスを戻す
        DispatchQueue.main.async {
            focused = true
            committing = false
        }
    }
}

private struct HeardChip: View {
    var text: String
    var help: String
    var onRemove: () -> Void
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 2) {
            Text(text).font(.ui(12)).foregroundStyle(Palette.textSecondary).lineLimit(1)
                .help(help)
            Button(action: onRemove) {
                Image(systemName: "xmark")
                    .font(.system(size: 8, weight: .semibold))
                    .foregroundStyle(hovering ? Palette.text : Palette.textTertiary)
                    .frame(width: 18, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(t("この読みを外す", "Remove"))
            .accessibilityLabel(t("読み「\(text)」を外す", "Remove “\(text)”"))
        }
        .padding(.leading, 8)
        .padding(.trailing, 2)
        .frame(height: 24)
        .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Palette.hover))
        .onHover { hovering = $0 }
        .motion(.hover, value: hovering)
    }
}

struct AddWordSheet: View {
    var onImport: (Int) -> Void
    @EnvironmentObject var dictionary: DictionaryStore
    @Environment(\.dismiss) private var dismiss
    @State private var term = ""
    @State private var heard: [String] = []
    @State private var draft = ""

    var body: some View {
        SheetLayout(title: t("新しい単語", "New word"),
                    subtitle: t("人名・製品名・略語など、正しく書いてほしい語を登録します。", "Add names, products or acronyms you want spelled exactly."),
                    width: 460) {
            AsideTextField(placeholder: t("単語またはフレーズ", "Word or phrase"), text: $term, onSubmit: add)
            HeardAsField(items: $heard, draft: $draft, term: term, onSubmit: add)
            Text(t("CSV は 1 列目を単語、3 列目を聞き取られ方として読み込みます。", "CSV import reads the word from the first column and “heard as” from the third."))
                .font(.ui(12))
                .foregroundStyle(Palette.textTertiary)
        } buttons: {
            Button(t("CSV を取り込む…", "Import CSV…")) { importCSV() }
                .buttonStyle(.aside(.ghost))
            Spacer()
            Button(t("キャンセル", "Cancel")) { dismiss() }
                .keyboardShortcut(.cancelAction)
                .buttonStyle(.aside)
            Button(t("追加", "Add"), action: add)
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.aside(.primary))
                .disabled(term.trimmingCharacters(in: .whitespaces).isEmpty)
        }
    }

    private func add() {
        guard !term.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        dictionary.register(term, heard: DictionaryEntry.addingHeard(draft, to: heard, term: term))
        dismiss()
    }

    private func importCSV() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.commaSeparatedText, .plainText]
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url, let text = try? String(contentsOf: url, encoding: .utf8) {
            onImport(dictionary.importCSV(text))
            dismiss()
        }
    }
}

struct EditWordSheet: View {
    var entry: DictionaryEntry
    @EnvironmentObject var dictionary: DictionaryStore
    @Environment(\.dismiss) private var dismiss
    @State private var term = ""
    @State private var heard: [String] = []
    @State private var draft = ""
    /// この欄に入力した読み。自動で学んだ読みと同じものを足し直したことも、保存するときに伝える
    @State private var typed: [String] = []

    var body: some View {
        SheetLayout(title: t("単語を編集", "Edit word"), width: 460) {
            AsideTextField(placeholder: t("単語またはフレーズ", "Word or phrase"), text: $term, onSubmit: save)
            HeardAsField(items: $heard, draft: $draft, term: term, onAdd: { typed += DictionaryEntry.splitHeard($0) }, onSubmit: save)
        } buttons: {
            Spacer()
            Button(t("キャンセル", "Cancel")) { dismiss() }
                .keyboardShortcut(.cancelAction)
                .buttonStyle(.aside)
            Button(t("保存", "Save"), action: save)
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.aside(.primary))
        }
        .onAppear {
            term = entry.term
            heard = entry.aliases
        }
    }

    private func save() {
        dictionary.update(entry, term: term, heard: DictionaryEntry.addingHeard(draft, to: heard, term: term),
                          typed: typed + DictionaryEntry.splitHeard(draft))
        dismiss()
    }
}

/// 音声認識での聞き取られ方（読み）の入力欄（Apple の音声認識は英語の語をカタカナで書くため、その表記を登録する）
struct HeardAsField: View {
    @Binding var items: [String]
    /// まだ足していない、書きかけの読み。保存するときは、これも含める
    @Binding var draft: String
    var term: String
    /// 欄に入力した読みを足したとき
    var onAdd: (String) -> Void = { _ in }
    var onSubmit: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            FieldLabel(text: t("聞き取られ方（読み・任意）", "Heard as (optional)"))
            HStack(spacing: 8) {
                AsideTextField(placeholder: t("例: クロードコード", "e.g. cloud code"), text: $draft) { hasDraft ? add() : onSubmit() }
                Button(t("読みを足す", "Add"), action: add)
                    .buttonStyle(.aside)
                    .disabled(!hasDraft)
            }
            if !items.isEmpty {
                FlowLayout(spacing: 6) {
                    ForEach(items, id: \.self) { heard in
                        HeardChip(text: heard, help: heard) { withMotion(.reveal) { items.removeAll { $0 == heard } } }
                    }
                }
            }
            Text(t("認識結果にこの表記が出てきたら、上の単語に置き換えます。いくつでも足せます。",
                   "When the transcript contains this, Koebumi replaces it with the word above. You can add several."))
                .font(.ui(12))
                .foregroundStyle(Palette.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var hasDraft: Bool { !draft.trimmingCharacters(in: .whitespaces).isEmpty }

    private func add() {
        withMotion(.reveal) { items = DictionaryEntry.addingHeard(draft, to: items, term: term.trimmingCharacters(in: .whitespaces)) }
        onAdd(draft)
        draft = ""
    }
}
