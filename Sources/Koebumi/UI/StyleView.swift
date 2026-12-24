import AppKit
import SwiftUI

struct StyleView: View {
    @EnvironmentObject var settingsStore: SettingsStore
    @EnvironmentObject var personalization: PersonalizationStore
    @EnvironmentObject var controller: DictationController
    @State private var showReport = false
    @State private var confirmReset = false

    var body: some View {
        Page {
            PageHeader(title: t("スタイル", "Style"),
                       subtitle: t("アプリに合わせてトーンを変え、あなたの書き方を学習します。", "Adapt the tone to each app and learn how you write."))

            SettingsGroup {
                ToggleRow(title: t("パーソナライズ", "Personalization"),
                          subtitle: settingsStore.settings.personalizationEnabled
                              ? t("\(PersonalizationStore.batchSize) 回話すごとに、丁寧さ・詳しさ・言い回しの傾向を学習します。内容そのものは保存しません。",
                                  "Every \(PersonalizationStore.batchSize) dictations Koebumi learns your formality, detail and phrasing. Your content is never stored.")
                              : t("オフの間は文体を学習せず、標準のトーンで整形します。", "While off, Koebumi stops learning and uses standard phrasing."),
                          isOn: $settingsStore.settings.personalizationEnabled)
                if settingsStore.settings.personalizationEnabled {
                    RowContent {
                        HStack(spacing: 12) {
                            ProgressBar(value: personalization.progress)
                            Text("\(Int(personalization.progress * 100))%")
                                .font(.ui(12.5, .medium).monospacedDigit())
                                .foregroundStyle(Palette.textSecondary)
                                .frame(width: 38, alignment: .trailing)
                        }
                        HStack(spacing: 8) {
                            Button(t("レポートを見る", "View report")) { showReport = true }
                                .buttonStyle(.aside)
                            Button(t("今すぐ学習", "Learn now")) { controller.runStyleAnalysisNow() }
                                .buttonStyle(.aside)
                                .disabled(personalization.pendingCount == 0 || personalization.isAnalyzing)
                            if personalization.isAnalyzing { ProgressView().controlSize(.small) }
                            Spacer()
                            Button(t("学習をリセット…", "Reset learning…")) { confirmReset = true }
                                .buttonStyle(.aside(.ghost))
                        }
                        if let error = personalization.lastError {
                            HStack(alignment: .top, spacing: 6) {
                                SymbolBadge(symbol: "exclamationmark", size: 14)
                                Text(error).fixedSize(horizontal: false, vertical: true)
                            }
                            .font(.ui(12))
                            .foregroundStyle(Palette.text)
                        }
                    }
                }
            }

            SectionLabel(t("アプリごとのトーン", "Tone per app"),
                         subtitle: t("入力先のアプリの種類に合わせて言葉づかいを変えます。「自動」は学習した文体に合わせます。",
                                     "Koebumi adjusts wording to the kind of app you are typing in. “Auto” follows your learned style."))
            SettingsGroup {
                ForEach(AppCategory.allCases) { category in
                    HStack(spacing: 12) {
                        IconTile(symbol: category.symbol, tint: Palette.textSecondary, size: 28)
                        Text(category.title)
                            .font(.ui(13.5, .medium))
                            .foregroundStyle(Palette.text)
                        Spacer()
                        PopupPicker(selection: presetBinding(category), options: StylePreset.allCases, title: { $0.title }, minWidth: 150)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .settingAnchor(category.title)
                }
            }
            .environment(\.settingScope, .tone)

            ChatPunctuationSection()

            if settingsStore.settings.writesJapanese { MailSection() }

            SnippetSection()

            if settingsStore.settings.writesJapanese { JapaneseNotationSection() }

            AppAssignmentSection()
        }
        .sheet(isPresented: $showReport) { PersonalizationReportView() }
        .confirmationDialog(t("学習した文体をリセットしますか？", "Reset learned style?"), isPresented: $confirmReset) {
            Button(t("リセット", "Reset"), role: .destructive) { personalization.reset() }
        }
    }

    private func presetBinding(_ category: AppCategory) -> Binding<StylePreset> {
        Binding(
            get: { settingsStore.settings.style(for: category) },
            set: { settingsStore.settings.categoryStyles[category.rawValue] = $0 }
        )
    }
}

/// 日本語の表記ルール。下の例文で、いまの設定での仕上がりを確かめられる。
struct JapaneseNotationSection: View {
    @EnvironmentObject var settingsStore: SettingsStore
    private static let sample = "お手数ですが、iPhone の設定を確認して下さい。明日出来る事から進めてもいいですか。"

    var body: some View {
        let notation = settingsStore.settings.japaneseNotation
        SectionLabel(t("日本語の表記", "Japanese notation"),
                     subtitle: t("入力する直前に、AI を使わない決まった処理でそろえます。AI の言い回しには影響しません。",
                                 "Applied right before typing by fixed rules, not by the AI, so the AI's wording is unaffected."))
        SettingsGroup {
            SettingRow(title: t("句読点", "Punctuation")) {
                PopupPicker(selection: $settingsStore.settings.japaneseNotation.punctuation, options: JapanesePunctuation.allCases,
                            title: { $0.title }, minWidth: 150)
            }
            SettingRow(title: t("英単語の前後の空白", "Spaces around English words")) {
                PopupPicker(selection: $settingsStore.settings.japaneseNotation.latinSpacing, options: LatinSpacing.allCases,
                            title: { $0.title }, minWidth: 150)
            }
            ToggleRow(title: t("補助動詞・形式名詞をひらがなで書く", "Write auxiliary verbs and formal nouns in hiragana"),
                      subtitle: t("〜して下さい → 〜してください、出来る → できる、する事 → すること。「資料を下さい」のような本来の意味の語は変えません。",
                                  "して下さい → してください, 出来る → できる, する事 → すること. Content words stay in kanji."),
                      isOn: $settingsStore.settings.japaneseNotation.hiraganaForms)
            ToggleRow(title: t("疑問文の文末を「？」にする", "End questions with ？"),
                      subtitle: t("〜ですか。・〜ますか。・〜でしょうか。を「？」で終えます。「今何時」のように語尾で疑問とわからない文は、AI の整形に任せます。",
                                  "〜ですか。, 〜ますか。 and 〜でしょうか。 end with ？. Questions without such endings are left to AI cleanup."),
                      isOn: $settingsStore.settings.japaneseNotation.questionMark)
            ExampleRow(label: t("例", "Example"), text: JapaneseFormatter.apply(Self.sample, notation: notation))
        }
        .environment(\.settingScope, .notation)
    }
}

/// チャットでの句読点。話す言語にかかわらず使う。下の例文で、話す言語ごとの仕上がりを確かめられる。
struct ChatPunctuationSection: View {
    @EnvironmentObject var settingsStore: SettingsStore
    /// 話す言語か翻訳先にある言語の例文を出す（どれもなければ英語）
    private static let samples: [(language: String, text: String)] = [
        ("ja", "はい、了解です。資料は明日の朝に送ります。"),
        ("en", "Sure, sounds good. I'll send the file tomorrow morning."),
        ("zh", "好的，没问题。我明天早上发给你。"),
        ("ko", "네, 알겠습니다. 내일 아침에 보낼게요."),
    ]

    var body: some View {
        let s = settingsStore.settings
        SectionLabel(t("チャット", "Chat"),
                     subtitle: t("「チャット」に分類したアプリ（Slack・LINE など）に入力するときの書き方です。",
                                 "How Koebumi writes in apps in the Chat category (Slack, LINE…)."))
        SettingsGroup {
            SettingRow(title: t("句読点", "Punctuation"),
                       subtitle: t("どの言語にも適用します。翻訳した文では読点を残し、文末の句点だけを付けません。「？」「！」と、1,000・3.5・a.m. のような数字と略語の「,」「.」は残します。",
                                   "Applies to every language. Translations keep their commas and only drop the final period. ? and !, and the , and . in numbers and abbreviations like 1,000, 3.5 and a.m. stay.")) {
                PopupPicker(selection: $settingsStore.settings.chatPunctuation, options: ChatPunctuation.allCases,
                            title: { $0.title }, minWidth: 190)
            }
            if s.chatPunctuation != .keep {
                ForEach(examples(s), id: \.language) { sample in
                    // 入力するときと同じく、日本語の表記ルールの後に句読点を消す。翻訳先にしか使わない言語は、翻訳した文の決まりで見せる
                    let rule = Self.translatedOnly(sample.language, s) ? s.chatPunctuation.forTranslation : s.chatPunctuation
                    ExampleRow(label: Languages.name(sample.language),
                               text: rule.apply(JapaneseFormatter.apply(sample.text, notation: s.japaneseNotation)))
                }
            }
        }
        .environment(\.settingScope, .chat)
    }

    private func examples(_ s: AppSettings) -> [(language: String, text: String)] {
        let written = Set((s.dictationLanguages + s.translationTargets).map(Languages.isoCode))
        let shown = Self.samples.filter { written.contains($0.language) }
        return shown.isEmpty ? Self.samples.filter { $0.language == "en" } : shown
    }

    private static func translatedOnly(_ language: String, _ s: AppSettings) -> Bool {
        !s.dictationLanguages.map(Languages.isoCode).contains(language) && s.translationTargets.map(Languages.isoCode).contains(language)
    }
}

/// メールでの書き方。返信先のメールに合わせて、書き出しの挨拶と相手の敬称を直す
struct MailSection: View {
    @EnvironmentObject var settingsStore: SettingsStore

    var body: some View {
        let s = settingsStore.settings
        SectionLabel(t("メール", "Email"),
                     subtitle: t("「メール」に分類したアプリ（Mail・Outlook・Gmail など）に入力するときの書き方です。",
                                 "How Koebumi writes in apps in the Email category (Mail, Outlook, Gmail…)."))
        SettingsGroup {
            ToggleRow(title: t("返信先に合わせて、挨拶と敬称を直す", "Match greetings and honorifics to the email you reply to"),
                      subtitle: s.contextAwareness == .off
                          ? t("画面の文脈を「使わない」にしているため、今は使えません（プライバシー画面で変えられます）。",
                              "Unavailable while screen context is off (change it in Privacy).")
                          : t("画面の受信メールから、相手の名前と、社外か社内かを読みます。社外の相手への「お疲れ様です」は「お世話になっております」に、社内の相手への「お世話になっております」は「お疲れ様です」に、相手の名前の「さん」は「様」に直します。直すのは話した言葉だけで、話していない挨拶は足しません。AI を使わずに、この Mac の中で直します。",
                              "Koebumi reads the sender's name and whether they are outside your company from the email on screen, then fixes the opening greeting and raises さん to 様 for that person. Only words you said are changed, on this Mac, without AI."),
                      isOn: $settingsStore.settings.mailReplyStyle)
        }
    }
}

/// 定型文（署名・挨拶など）。呼び出す言葉だけを話すと、登録した文を AI に通さずにそのまま入力する
struct SnippetSection: View {
    @EnvironmentObject var settingsStore: SettingsStore
    @State private var editing: Snippet?

    /// 追加するときのひな形。名前や連絡先は登録するときに書き換えてもらう
    private static var templates: [(title: String, snippet: Snippet)] {
        [
            (t("書き出し（宛名と挨拶）", "Opening (addressee and greeting)"),
             Snippet(trigger: t("書き出し", "opening"), text: "\(SnippetExpander.addresseeToken)\n\n\(SnippetExpander.greetingToken)\n" + t("〇〇の〇〇です。", "This is ___ from ___."))),
            (t("結び", "Closing"), Snippet(trigger: t("結び", "closing"), text: t("引き続きよろしくお願いいたします。", "Best regards,"))),
            (t("署名", "Signature"), Snippet(trigger: t("署名", "signature"), text: t("--\n名前\n会社名・部署\n電話番号・メールアドレス", "--\nName\nCompany\nPhone / Email"))),
        ]
    }

    var body: some View {
        let snippets = settingsStore.settings.snippets
        SectionLabel(title: t("定型文", "Snippets"),
                     subtitle: t("呼び出す言葉だけを 1 つの文として話すと、登録した文を AI に通さずにそのまま入力します。話す内容の最初と最後で使えます（例:「資料をお送りします。署名」）。",
                                 "Say a trigger as its own sentence at the start or end of what you dictate, and Koebumi types the saved text as is, without AI.")) {
            MenuButton(trailing: true, entries: {
                [.header(t("ひな形から追加", "Start from a template"))]
                    + Self.templates.map { template in .item(template.title) { editing = template.snippet } }
                    + [.separator, .item(t("空の定型文", "Blank snippet"), symbol: "plus") { editing = Snippet(trigger: "", text: "") }]
            }) {
                Label(t("定型文を追加", "Add snippet"), systemImage: "plus")
            }
            .buttonStyle(.aside(compact: true))
        }
        .sheet(item: $editing) { SnippetSheet(snippet: $0) }
        if snippets.isEmpty {
            EmptyStateView(symbol: "text.append", title: t("定型文はありません", "No snippets yet"),
                           message: t("「定型文を追加」から、署名や書き出しの挨拶を登録できます。", "Add a signature or an opening greeting with “Add snippet”."))
        } else {
            SettingsGroup {
                ForEach(snippets) { snippet in
                    SnippetRow(snippet: snippet, onEdit: { editing = snippet })
                }
            }
        }
    }
}

private struct SnippetRow: View {
    var snippet: Snippet
    var onEdit: () -> Void
    @EnvironmentObject var settingsStore: SettingsStore
    @State private var hovering = false

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text("「\(snippet.trigger)」")
                    .font(.ui(13.5, .medium))
                    .foregroundStyle(Palette.text)
                Text(snippet.text)
                    .font(.ui(12.5))
                    .foregroundStyle(Palette.textSecondary)
                    .lineLimit(3)
                    .lineSpacing(2)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 0) {
                IconButton(symbol: "pencil", help: t("編集", "Edit"), action: onEdit)
                IconButton(symbol: "trash", help: t("削除", "Delete")) {
                    settingsStore.settings.snippets.removeAll { $0.id == snippet.id }
                }
            }
            .opacity(hovering ? 1 : 0)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 11)
        .background(hovering ? Palette.hover.opacity(0.6) : .clear)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .motion(.hover, value: hovering)
    }
}

/// 定型文の追加と編集。ひな形から始めたときも、ここで名前や連絡先を書き換える
struct SnippetSheet: View {
    var snippet: Snippet
    @EnvironmentObject var settingsStore: SettingsStore
    @Environment(\.dismiss) private var dismiss
    @State private var trigger = ""
    @State private var text = ""

    private var isNew: Bool { !settingsStore.settings.snippets.contains { $0.id == snippet.id } }
    private var canSave: Bool {
        !trigger.trimmingCharacters(in: .whitespaces).isEmpty && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
    /// ほかの定型文と同じ呼び出す言葉（読みが同じものも含む）
    private var duplicate: Snippet? {
        settingsStore.settings.snippets.first { $0.id != snippet.id && SnippetExpander.matches(trigger, $0.trigger) }
    }

    var body: some View {
        SheetLayout(title: isNew ? t("定型文を追加", "New snippet") : t("定型文を編集", "Edit snippet"),
                    subtitle: t("呼び出す言葉は、ほかの文と区切って話します。表記が違っても読みが同じなら呼び出せます（署名・しょめい）。",
                                "Say the trigger as its own sentence. Words that sound the same also work."),
                    width: 520) {
            VStack(alignment: .leading, spacing: 8) {
                FieldLabel(text: t("呼び出す言葉", "Trigger"))
                AsideTextField(placeholder: t("例: 署名", "e.g. signature"), text: $trigger)
                if let duplicate {
                    Text(t("「\(duplicate.trigger)」と同じ言葉です。先に登録した定型文が使われます。", "Same as “\(duplicate.trigger)”. The earlier snippet is used."))
                        .font(.ui(12))
                        .foregroundStyle(Palette.textSecondary)
                }
            }
            VStack(alignment: .leading, spacing: 8) {
                FieldLabel(text: t("入力する文", "Text to type"))
                AsideTextEditor(text: $text, minHeight: 140)
                Text(t("メールでは \(SnippetExpander.addresseeToken) を返信先の宛名（東海林様）に、\(SnippetExpander.greetingToken) を「お世話になっております。」（社内の相手には「お疲れ様です。」）に置き換えます。宛名がわからないときは、\(SnippetExpander.addresseeToken) だけの行を書きません。",
                       "In email, \(SnippetExpander.addresseeToken) becomes the recipient (東海林様) and \(SnippetExpander.greetingToken) the Japanese opening greeting for them."))
                    .font(.ui(12))
                    .foregroundStyle(Palette.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } buttons: {
            Spacer()
            Button(t("キャンセル", "Cancel")) { dismiss() }
                .keyboardShortcut(.cancelAction)
                .buttonStyle(.aside)
            Button(isNew ? t("追加", "Add") : t("保存", "Save"), action: save)
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.aside(.primary))
                .disabled(!canSave)
        }
        .onAppear {
            trigger = snippet.trigger
            text = snippet.text
        }
    }

    private func save() {
        guard canSave else { return }
        var updated = snippet
        updated.trigger = trigger.trimmingCharacters(in: .whitespaces)
        updated.text = text.trimmingCharacters(in: .newlines)
        if let i = settingsStore.settings.snippets.firstIndex(where: { $0.id == snippet.id }) {
            settingsStore.settings.snippets[i] = updated
        } else {
            settingsStore.settings.snippets.append(updated)
        }
        dismiss()
    }
}

/// 設定での仕上がりを見せる例文の行
private struct ExampleRow: View {
    let label: String
    let text: String

    var body: some View {
        RowContent {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                // 見出しの長さが違っても、文の書き出しをそろえる
                Text(label)
                    .font(.ui(12, .medium))
                    .foregroundStyle(Palette.textTertiary)
                    .frame(minWidth: 64, alignment: .leading)
                Text(text)
                    .font(.ui(13))
                    .foregroundStyle(Palette.text)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// アプリをどの種類として扱うかの上書き
struct AppAssignmentSection: View {
    @EnvironmentObject var settingsStore: SettingsStore

    private var runningApps: [NSRunningApplication] {
        NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular && $0.bundleIdentifier != Bundle.main.bundleIdentifier }
            .sorted { ($0.localizedName ?? "") < ($1.localizedName ?? "") }
    }

    var body: some View {
        SectionLabel(title: t("アプリの種類", "App categories"),
                     subtitle: t("自動判定が合わないアプリは、ここで種類を指定できます。", "If an app is detected wrongly, set its category here.")) {
            MenuButton(trailing: true, entries: {
                let apps = runningApps.filter { app in
                    guard let id = app.bundleIdentifier else { return false }
                    return settingsStore.settings.appCategoryOverrides[id] == nil
                }
                if apps.isEmpty { return [.item(t("追加できるアプリはありません", "No apps to add"), enabled: false) {}] }
                return [.header(t("起動中のアプリ", "Running apps"))] + apps.map { app in
                    .item(app.localizedName ?? app.bundleIdentifier ?? "?") {
                        if let id = app.bundleIdentifier {
                            settingsStore.settings.appCategoryOverrides[id] = AppContext.classify(bundleID: id, windowTitle: nil)
                        }
                    }
                }
            }) {
                Label(t("アプリを追加", "Add app"), systemImage: "plus")
            }
            .buttonStyle(.aside(compact: true))
        }
        SettingsGroup {
            ToggleRow(title: t("Claude Code・Codex・T3 Code を見分ける", "Detect Claude Code, Codex and T3 Code"),
                      subtitle: t("端末の画面に Claude Code や Codex が出ているときと、T3 Code に話すときは、「AI チャット」として整形し、ファイル名やコマンドは話したとおりに書きます。下で種類を指定したアプリでは見分けません。",
                                  "When a terminal shows Claude Code or Codex, or you dictate into T3 Code, Koebumi treats it as AI chat and keeps file names and commands as spoken. Apps assigned below keep their category."),
                      isOn: $settingsStore.settings.detectCodingAgents)
            if settingsStore.settings.detectCodingAgents {
                ToggleRow(title: t("「送信」・スラッシュコマンド・許可の確認", "“Send”, slash commands and permission prompts"),
                          subtitle: t("文の最後に「送信」と言うと、入力してから Enter を押します。「スラッシュ コンパクト」と話すと /compact と入力します。端末の Claude Code が許可を求めていたら、「はい」「いいえ」「2番」と話して答えます。",
                                      "Say “submit” at the end to press Return after typing. Say “slash compact” to type /compact. When Claude Code asks for permission in a terminal, answer with “yes”, “no” or “option 2”."),
                          isOn: $settingsStore.settings.agentVoiceCommands)
            }
        }
        let overrides = settingsStore.settings.appCategoryOverrides.sorted { $0.key < $1.key }
        if overrides.isEmpty {
            EmptyStateView(symbol: "square.grid.2x2", title: t("指定したアプリはありません", "No apps assigned"),
                           message: t("「アプリを追加」から起動中のアプリを選べます。", "Pick a running app with “Add app”."))
        } else {
            SettingsGroup {
                ForEach(overrides, id: \.key) { bundleID, _ in
                    HStack(spacing: 12) {
                        AppIcon(bundleID: bundleID)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(appName(bundleID)).font(.ui(13.5, .medium)).foregroundStyle(Palette.text)
                            Text(bundleID).font(.ui(11.5)).foregroundStyle(Palette.textTertiary).lineLimit(1)
                        }
                        Spacer()
                        PopupPicker(selection: Binding(
                            get: { settingsStore.settings.appCategoryOverrides[bundleID] ?? .other },
                            set: { settingsStore.settings.appCategoryOverrides[bundleID] = $0 }
                        ), options: AppCategory.allCases, title: { $0.title }, symbol: { $0.symbol }, minWidth: 150)
                        IconButton(symbol: "minus.circle", help: t("削除", "Remove")) {
                            settingsStore.settings.appCategoryOverrides.removeValue(forKey: bundleID)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                }
            }
        }
    }

    private func appName(_ bundleID: String) -> String {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { return bundleID }
        return FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
    }
}

struct PersonalizationReportView: View {
    @EnvironmentObject var personalization: PersonalizationStore
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        SheetLayout(title: t("パーソナライズのレポート", "Personalization report"),
                    subtitle: t("学習済みサンプル: \(personalization.profile.samplesAnalyzed)　学習待ち: \(personalization.pendingCount)",
                                "Samples learned: \(personalization.profile.samplesAnalyzed)   Waiting: \(personalization.pendingCount)"),
                    width: 540) {
            HStack(spacing: 12) {
                ProgressBar(value: personalization.progress)
                Text("\(Int(personalization.progress * 100))%")
                    .font(.ui(12.5, .medium).monospacedDigit())
                    .foregroundStyle(Palette.textSecondary)
            }
            if personalization.profile.general.isEmpty && personalization.profile.categories.isEmpty {
                EmptyStateView(symbol: "person.crop.circle.badge.questionmark", title: t("まだ学習していません", "Nothing learned yet"),
                               message: t("\(PersonalizationStore.batchSize) 回ほど話すと最初の学習が行われます。",
                                          "The first update happens after about \(PersonalizationStore.batchSize) dictations."))
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        if !personalization.profile.general.isEmpty {
                            CardBox(padding: 16) {
                                Text(t("全体の傾向", "Overall")).font(.ui(13.5, .medium)).foregroundStyle(Palette.text)
                                Text(personalization.profile.general)
                                    .font(.ui(13))
                                    .foregroundStyle(Palette.textSecondary)
                                    .lineSpacing(2.5)
                            }
                        }
                        ForEach(AppCategory.allCases) { category in
                            if let p = personalization.profile.categories[category.rawValue] {
                                CardBox(padding: 16) {
                                    Label(category.title, systemImage: category.symbol)
                                        .font(.ui(13.5, .medium))
                                        .foregroundStyle(Palette.text)
                                    scale(t("カジュアル", "Casual"), t("フォーマル", "Formal"), p.formality)
                                    scale(t("簡潔", "Concise"), t("詳細", "Detailed"), p.verbosity)
                                    if !p.notes.isEmpty {
                                        Text(p.notes).font(.ui(12.5)).foregroundStyle(Palette.textSecondary).lineSpacing(2)
                                    }
                                }
                            }
                        }
                    }
                }
                .frame(maxHeight: 380)
            }
            if let date = personalization.profile.updatedAt {
                Text(t("最終更新: ", "Last updated: ") + relativeDate(date))
                    .font(.ui(12))
                    .foregroundStyle(Palette.textTertiary)
            }
        } buttons: {
            Spacer()
            Button(t("閉じる", "Close")) { dismiss() }
                .keyboardShortcut(.cancelAction)
                .buttonStyle(.aside(.primary))
        }
    }

    private func scale(_ left: String, _ right: String, _ value: Int) -> some View {
        HStack(spacing: 10) {
            Text(left).frame(width: 64, alignment: .leading)
            ScaleTrack(value: Double(value) / 100)
            Text(right).frame(width: 64, alignment: .trailing)
        }
        .font(.ui(11.5))
        .foregroundStyle(Palette.textSecondary)
    }
}

/// 両端のあいだのどこにいるかを点で示す
private struct ScaleTrack: View {
    var value: Double

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(Palette.meter).frame(height: 4)
                Circle()
                    .fill(Palette.inverse)
                    .frame(width: 10, height: 10)
                    .overlay(Circle().strokeBorder(Palette.card, lineWidth: 2))
                    .offset(x: (geo.size.width - 10) * min(max(value, 0), 1))
            }
            .frame(maxHeight: .infinity)
        }
        .frame(height: 12)
    }
}
