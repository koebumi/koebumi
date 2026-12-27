import AppKit
import SwiftUI
import Testing
@testable import Koebumi

@Suite struct CommandSearchTests {
    private func item(_ id: String, _ title: String, kind: CommandItem.Kind = .setting, keywords: [String] = [], subtitle: String? = nil) -> CommandItem {
        CommandItem(id: id, kind: kind, title: title, subtitle: subtitle, symbol: "gear", keywords: keywords)
    }

    private func ids(_ query: String, _ items: [CommandItem], recent: [String] = []) -> [String] {
        CommandSearch.search(query, in: items.map { IndexedCommand($0) }, recent: recent).flatMap(\.items).map(\.id)
    }

    @Test func foldIgnoresWidthCaseAndKana() {
        #expect(SearchText.fold("ＡＰＩ キー") == "api きー")
        #expect(SearchText.fold("ﾏｲｸ") == "まいく")
        #expect(SearchText.fold("ガギグ") == "がぎぐ")
        #expect(SearchText.fold("か") != SearchText.fold("が"))
    }

    @Test func readingOfKanji() {
        #expect(SearchText.reading("履歴") == SearchText("りれき"))
        #expect(SearchText.reading("会議室 A") == SearchText("かいぎしつ A"))
        #expect(SearchText.reading("マイク") == nil)
        #expect(SearchText.reading("東京") == SearchText("とうきょう"))
        #expect(SearchText.reading("学校") == SearchText("がっこう"))
    }

    @Test func prefixComesBeforeContains() {
        let items = [item("b", "自動のテーマ"), item("a", "テーマの色"), item("c", "テーマ")]
        #expect(ids("てーま", items) == ["c", "a", "b"])
    }

    @Test func matchesByReadingAndByHomophone() {
        let items = [item("history", "履歴の保存期間"), item("name", "渡邉さん", kind: .dictionary), item("other", "マイク")]
        #expect(ids("りれき", items) == ["history"])
        #expect(ids("渡辺", items) == ["name"])
        #expect(ids("ほぞん", items) == ["history"])
    }

    @Test func allWordsMustMatch() {
        let items = [item("a", "音声バー"), item("b", "音声を保存する")]
        #expect(ids("音声 保存", items) == ["b"])
        #expect(ids("音声　ほぞん", items) == ["b"])
        #expect(ids("音声 翻訳", items).isEmpty)
    }

    @Test func keywordsAndDetails() {
        let items = [item("a", "テーマ", keywords: ["ダークモード", "dark mode"]), item("b", "文", kind: .history, subtitle: "Slack")]
        #expect(ids("DARK", items) == ["a"])
        #expect(ids("slack", items) == ["b"])
    }

    @Test func recentBreaksTiesButNotQuality() {
        let items = [item("a", "音声バー"), item("b", "音声認識"), item("c", "録音した音声")]
        #expect(ids("音声", items, recent: ["c", "b"]) == ["b", "a", "c"])
    }

    @Test func groupWithBestMatchComesFirst() {
        let items = [item("page", "辞書", kind: .page, keywords: ["単語"]), item("word", "単語帳", kind: .dictionary)]
        #expect(CommandSearch.search("単語", in: items.map { IndexedCommand($0) }).map(\.kind) == [.dictionary, .page])
    }

    @Test func limitsEachGroup() {
        let items = (0..<50).map { item("h\($0)", "会議 \($0)", kind: .history) }
        #expect(ids("会議", items).count == CommandSearch.limit(.history))
    }

    @Test func emptyQueryShowsRecentThenActionsAndPages() {
        let items = [item("a", "操作", kind: .action), item("p", "画面", kind: .page), item("s", "設定"), item("h", "文", kind: .history)]
        let groups = CommandSearch.search("  ", in: items.map { IndexedCommand($0) }, recent: ["s", "消えた項目", "p"])
        #expect(groups.map(\.kind) == [nil, .action])
        #expect(groups[0].items.map(\.id) == ["s", "p"])
    }

    @Test func excerptShowsTheMatchInLongText() {
        let long = String(repeating: "あ", count: 60) + "会議の件"
        // 欄に入る文字数で、幅の代わりにする
        func excerpt(_ text: String, _ query: String, width: Int) -> String {
            CommandSearch.excerpt(text, around: query) { $0.count <= width }
        }
        #expect(excerpt(long, "会議", width: 15) == "…" + String(repeating: "あ", count: 10) + "会議の件")
        #expect(excerpt(long, "会議", width: 25) == "…" + String(repeating: "あ", count: 20) + "会議の件", "余った幅は前の文に使う")
        #expect(excerpt("会議の件", "会議", width: 25) == "会議の件")
        let english = "Thank you for sending the slides. I'll leave comments by Thursday. In the meeting, we decide."
        #expect(excerpt(english, "meeting", width: 28) == "…In the meeting, we decide.")
        #expect(excerpt(english, "meeting", width: 200) == english)
        let short = "I'll send you three possible times for next week's meeting."
        #expect(excerpt(short, "meeting", width: short.count) == short, "合った所が見えるなら省かない")
        #expect(excerpt(english, "slides", width: 40) == english, "後ろだけが切れるなら、前は省かない")
        #expect(excerpt(long, "なし", width: 10) == long)
    }

    @Test func recentListKeepsNewestWithoutDuplicates() {
        #expect(RecentCommands.adding("b", to: ["a", "b", "c"]) == ["b", "a", "c"])
        #expect(RecentCommands.adding("x", to: (0..<20).map(String.init)).count == RecentCommands.limit)
    }

    @Test func keysAreLeftToTheInputMethodWhileComposing() {
        let enter = #selector(NSResponder.insertNewline(_:)), down = #selector(NSResponder.moveDown(_:))
        #expect(PaletteKey.action(for: enter, composing: false) == .submit)
        #expect(PaletteKey.action(for: down, composing: false) == .down)
        #expect(PaletteKey.action(for: #selector(NSResponder.cancelOperation(_:)), composing: false) == .close)
        for selector in [enter, down, #selector(NSResponder.moveUp(_:)), #selector(NSResponder.cancelOperation(_:))] {
            #expect(PaletteKey.action(for: selector, composing: true) == nil)
        }
        #expect(PaletteKey.action(for: #selector(NSResponder.moveLeft(_:)), composing: false) == nil)
        // Tab は日本語入力にも後ろの画面にも渡さない
        let tab = #selector(NSResponder.insertTab(_:)), backtab = #selector(NSResponder.insertBacktab(_:))
        #expect(PaletteKey.action(for: tab, composing: false) == .down)
        #expect(PaletteKey.action(for: backtab, composing: false) == .up)
        #expect(PaletteKey.action(for: tab, composing: true) == .ignore)
        #expect(PaletteKey.action(for: backtab, composing: true) == .ignore)
    }

    @Test func selectionWrapsAround() {
        #expect(PaletteKey.move(0, by: -1, count: 3) == 2)
        #expect(PaletteKey.move(2, by: 1, count: 3) == 0)
        #expect(PaletteKey.move(0, by: 1, count: 0) == 0)
    }

    /// 履歴が 5,000 件あっても、1 回の検索が短く終わる（最適化なしのビルドで測るので、上限はゆるめ）
    @Test func searchIsFastWithThousandsOfItems() {
        let text = "明日の会議は4時にしてください。資料は木曜までに確認して、コメントを入れておきます。"
        let commands = (0..<5000).map { IndexedCommand(item("h\($0)", "\($0) " + text, kind: .history, keywords: [text]), reading: false) }
        let start = Date()
        #expect(CommandSearch.search("存在しない語", in: commands).isEmpty)
        let elapsed = Date().timeIntervalSince(start)
        print("search 5000 items: \(Int(elapsed * 1000)) ms")
        #expect(elapsed < 0.25)
    }

    @Test func indexFindsHistoryByReadingAndForgetsDeleted() async {
        let index = CommandIndex()
        await index.load([item("h1", "明日の会議", kind: .history)], as: .history)
        #expect(await index.search("会議", recent: []).flatMap(\.items).map(\.id) == ["h1"], "読みを作る前でも表記で探せる")
        #expect(await index.search("かいぎ", recent: []).isEmpty)
        await index.addReadings(to: .history)
        #expect(await index.search("かいぎ", recent: []).flatMap(\.items).map(\.id) == ["h1"])
        // 同じ候補を入れ直したときは、作った読みを使い回す
        await index.load([item("h1", "明日の会議", kind: .history)], as: .history)
        #expect(await index.search("かいぎ", recent: []).count == 1)
        await index.load([], as: .history)
        #expect(await index.search("会議", recent: []).isEmpty)
    }
}

@MainActor
@Suite(.serialized) struct CommandPaletteTests {
    init() { TestHome.use() }

    private func wait(_ condition: () -> Bool) async {
        for _ in 0..<500 where !condition() { try? await Task.sleep(for: .milliseconds(10)) }
    }

    private let fixed = [
        CommandItem(id: "page.a", kind: .page, title: "履歴", symbol: "clock"),
        CommandItem(id: "page.b", kind: .page, title: "辞書", symbol: "book"),
    ]

    private func model(dictionary: [DictionaryEntry] = []) -> (CommandPaletteModel, () -> [String]) {
        final class Log { var ids: [String] = [] }
        let log = Log(), model = CommandPaletteModel(index: CommandIndex())
        model.perform = { log.ids.append($0) }
        model.load(fixed: fixed, dictionary: dictionary, history: [])
        return (model, { log.ids })
    }

    @Test func enterRightAfterTypingRunsTheResultOfThatQuery() async {
        let (model, performed) = model()
        model.query = "辞書"
        model.submit()
        #expect(model.submitWhenReady)
        await wait { !performed().isEmpty }
        #expect(performed() == ["page.b"])
    }

    /// Enter の後に文字を足したら、新しい検索語の先頭を勝手に実行しない
    @Test func typingMoreCancelsTheReservedEnter() async {
        let (model, performed) = model()
        model.query = "辞"
        model.submit()
        model.query = "辞書"
        #expect(!model.submitWhenReady)
        await wait { !model.items.isEmpty && model.searched == "辞書" }
        try? await Task.sleep(for: .milliseconds(50))
        #expect(model.selected?.id == "page.b")
        #expect(performed().isEmpty)
    }

    /// 辞書が 3,000 語あっても、画面はすぐ探せて、辞書は後から足される
    @Test func pagesAreFoundBeforeALargeDictionaryIsReady() async {
        let words = (0..<3000).map { DictionaryEntry(term: "単語\($0)番", source: .manual, replaced: "読み\($0)番") }
        let start = Date()
        let (model, _) = model(dictionary: words)
        model.query = "履歴"
        await wait { model.selected?.id == "page.a" }
        let elapsed = Date().timeIntervalSince(start)
        print("first result with 3000 words: \(Int(elapsed * 1000)) ms")
        #expect(model.selected?.id == "page.a")
        #expect(elapsed < 0.5)
        model.query = "単語2999"
        await wait { model.selected?.title == "単語2999番" }
        #expect(model.selected?.title == "単語2999番")
    }

    /// 用意が終わるまでは「ない」と決めつけず、押された Enter も、見つかるまで取っておく
    @Test func enterWaitsWhileTheDictionaryIsPrepared() async {
        let words = (0..<3000).map { DictionaryEntry(term: "単語\($0)番", source: .manual) }
        let (model, performed) = model(dictionary: words)
        #expect(model.isPreparing)
        model.query = "単語2999"
        model.submit()
        await wait { !performed().isEmpty }
        #expect(performed().count == 1 && performed()[0].contains(words[2999].id.uuidString))
    }

    @Test func enterIsForgottenWhenNothingIsFound() async {
        let (model, performed) = model()
        model.query = "zzxxqq"
        model.submit()
        await wait { !model.isPreparing && !model.submitWhenReady }
        #expect(!model.isPreparing && !model.submitWhenReady && model.items.isEmpty && performed().isEmpty)
    }

    /// 後からもっとよく合う候補が足されても、選んで見せている候補は変えない
    @Test func laterResultsDoNotReplaceTheShownSelection() async {
        let index = CommandIndex(), model = CommandPaletteModel(index: index)
        let words = [DictionaryEntry(term: "履歴", source: .manual)] + (0..<3000).map { DictionaryEntry(term: "単語\($0)番", source: .manual) }
        model.load(fixed: [CommandItem(id: "page.a", kind: .page, title: "変更履歴の画面", symbol: "clock")], dictionary: words, history: [])
        model.query = "履歴"
        await wait { model.selected != nil }
        let shown = model.selected?.id
        await wait { !model.isPreparing && model.items.count == 2 }
        #expect(model.items.count == 2)
        #expect(model.selected?.id == shown)
    }

    @Test func closingCancelsTheDelayedCloseAfterCopying() async {
        let (model, performed) = model()
        var closed = 0
        model.onClose = { closed += 1 }
        model.run(CommandItem(id: CommandAction.copyLast.id, kind: .action, title: "コピー", symbol: "doc"))
        #expect(performed() == [CommandAction.copyLast.id])
        #expect(closed == 0)
        model.close()
        try? await Task.sleep(for: .milliseconds(900))
        #expect(closed == 1)
    }
}

/// 設定・履歴・最近使ったものを、本物のフォルダに読み書きしない
enum TestHome {
    /// 置き場所は、テストでは最初から一時フォルダになっている（Storage.rootOverride）。そうなっていなければ、ここで止める
    static func use() { precondition(Storage.rootOverride != nil, "テストが利用者のデータを書き換えます") }
}

struct TestHomeTests {
    /// 差し替えを忘れたテストがあっても、利用者の履歴・統計・録音を書き換えない
    @Test func testsNeverUseTheRealFolder() {
        let real = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].path
        #expect(!Storage.root.path.hasPrefix(real) && !Storage.audioDir.path.hasPrefix(real))
        #expect(Storage.root.path.hasPrefix(FileManager.default.temporaryDirectory.path))
    }
}

@MainActor
@Suite(.serialized) struct CommandCatalogTests {
    private static let controller: DictationController = {
        TestHome.use()
        return DictationController()
    }()

    init() { TestHome.use() }

    /// 窓から移る先の見出しが、画面の側にも同じ文字であること。片方だけ直すと、行を見つけられず色が付かない
    @Test func everySettingExistsOnScreen() throws {
        let ui = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/Koebumi/UI")
        let source = try FileManager.default.contentsOfDirectory(at: ui, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "swift" && $0.lastPathComponent != "CommandCatalog.swift" }
            .map { try String(contentsOf: $0, encoding: .utf8) }.joined()
        for entry in SettingEntry.all(SettingsScreenState()) where entry.isLiteral && entry.ja != entry.en {
            #expect(source.contains("t(\"\(entry.ja)\", \"\(entry.en)\")"), "画面に見つからない: \(entry.ja) / \(entry.en)")
        }
    }

    /// 設定の画面を実際に組み立てて、出ている行（true）と小見出し（false）を集める
    private func anchors(_ page: SidebarItem, _ settings: AppSettings, models: LocalModelStore) -> [String: Bool] {
        final class Box { var found: [String: Bool] = [:] }
        let box = Box()
        let content: AnyView
        switch page {
        case .general: content = AnyView(GeneralSettingsPage())
        case .shortcuts: content = AnyView(ShortcutSettingsPage())
        case .audio: content = AnyView(AudioSettingsPage())
        case .language: content = AnyView(LanguageSettingsPage())
        case .engines: content = AnyView(EngineSettingsPage(models: models))
        case .meetingSettings: content = AnyView(MeetingSettingsPage())
        case .privacy: content = AnyView(PrivacySettingsPage())
        case .style: content = AnyView(StyleView())
        case .dictionary: content = AnyView(DictionaryView())
        case .home, .history, .meetings, .files: return [:]
        }
        let view = content
            .onPreferenceChange(SettingAnchorsKey.self) { value in MainActor.assumeIsolated { box.found = value } }
            .environmentObject(SettingsStore(preview: settings, readKey: { _ in "" }, writeKey: { _, _ in }))
            .environmentObject(DictionaryStore(file: nil))
            .environmentObject(HistoryStore(preview: []))
            .environmentObject(PersonalizationStore(fileName: nil))
            .environmentObject(Navigation.shared)
            .environmentObject(Self.controller)
            .environmentObject(SystemStatus(controller: Self.controller))
            .environment(\.meetingCues, MeetingCues(preview: [], settings: SettingsStore(preview: settings), materials: CueMaterialStore(preview: [])))
            .environment(\.isSnapshot, true)
            .frame(width: 860, height: 2400)
        let hosting = NSHostingView(rootView: view)
        hosting.frame = NSRect(x: 0, y: 0, width: 860, height: 2400)
        hosting.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        return box.found
    }

    private func compare(_ pages: [SidebarItem], _ settings: AppSettings, models: [LocalSpeechModel: LocalModelStore.State] = [:], _ note: String) {
        let store = LocalModelStore(preview: models)
        var state = SettingsScreenState.current(settings)
        state.presentModels = store.present
        let entries = SettingEntry.shown(state)
        for page in pages {
            let screen = anchors(page, settings, models: store)
            #expect(!screen.isEmpty, "\(page) の行を集められない")
            let candidates = Set(entries.filter { $0.page == page }.map(\.anchor))
            #expect(Set(screen.filter(\.value).keys).subtracting(candidates).isEmpty, "\(note) \(page): 画面にあって候補にない")
            #expect(candidates.subtracting(screen.keys).isEmpty, "\(note) \(page): 候補にあって画面にない")
        }
    }

    private static let pages: [SidebarItem] = [.general, .shortcuts, .audio, .language, .engines, .meetingSettings, .privacy, .style, .dictionary]

    @Test func candidatesMatchTheRowsOnEveryPage() {
        compare(Self.pages, AppSettings(), "初期設定")
        var other = AppSettings()
        other.dictationLanguages = ["en-US"]
        other.translationTargets = ["en-US"]
        other.detectCodingAgents = false
        #expect(!other.writesJapanese)
        compare(Self.pages, other, "英語だけ")
    }

    @Test func candidatesMatchTheRowsForEveryCleanupEngine() {
        for provider in LLMProvider.allCases {
            for service in provider == .openAICompatible ? CompatService.allCases : [.openai] {
                var settings = AppSettings()
                settings.llmProvider = provider
                settings.compatService = service
                compare([.engines], settings, "\(provider) \(service)")
            }
        }
    }

    @Test func candidatesMatchTheRowsForEverySpeechEngine() {
        let choices: [SpeechEngineChoice] = [.apple] + LocalSpeechModel.allCases.map { .local($0) } + SpeechEngineChoice.cloud
        for choice in choices {
            var settings = AppSettings()
            choice.apply(to: &settings)
            var models: [LocalSpeechModel: LocalModelStore.State] = [:]
            if case .local(let model) = choice { models[model] = .ready }
            compare([.engines], settings, models: models, choice.id)
        }
    }

    @Test func candidatesMatchTheRowsForEveryMinutesEngine() {
        for provider in LLMProvider.allCases {
            var settings = AppSettings()
            settings.minutesProvider = provider
            settings.silencedMeetingApps = ["com.example.call": "Call"]
            compare([.meetingSettings], settings, "\(provider)")
        }
    }

    /// 「OpenAI の API キー」の行は、共通のキーをここで直せるときだけ、画面と候補の両方に出る
    @Test func openAIKeyRowIsShownOnlyWhereItCanBeFixed() {
        func has(_ note: String, _ change: (inout AppSettings) -> Void) -> Bool {
            var settings = AppSettings()
            change(&settings)
            compare([.meetingSettings], settings, note)
            let title = t("OpenAI の API キー", "OpenAI API key"), isOnScreen = anchors(.meetingSettings, settings, models: LocalModelStore(preview: [:]))[title] == true
            #expect(isOnScreen == SettingEntry.shown(.current(settings)).contains { $0.anchor == title }, "\(note)")
            return isOnScreen
        }
        let proxy = "https://proxy.example/v1"
        #expect(has("初期設定") { _ in })
        #expect(has("議事録は Claude Code") { $0.minutesProvider = .claudeCode })
        #expect(has("議事録は Groq") { ($0.minutesProvider, $0.minutesCompatService) = (.openAICompatible, .groq) })
        #expect(!has("議事録は OpenAI") { ($0.minutesProvider, $0.minutesCompatService) = (.openAICompatible, .openai) })
        #expect(!has("音声認識の OpenAI が別の接続先") { $0.sttBaseURLs = [STTProvider.openai.rawValue: proxy] })
        #expect(!has("整形の OpenAI も別の接続先") { $0.sttBaseURLs = [STTProvider.openai.rawValue: proxy]; $0.compatBaseURLs = [CompatService.openai.rawValue: proxy] })
        #expect(!has("今あるキーが別の接続先のもの") { $0.apiKeyOrigins = [CueKey.shared: AppSettings.origin(proxy)] })
    }

    /// 会議の行は「会議」だけにある
    @Test func meetingRowsAreOnlyOnTheMeetingPage() {
        let store = LocalModelStore(preview: [:])
        let meeting = anchors(.meetingSettings, AppSettings(), models: store)
        let titles = [t("会議の始まりと終わりを知らせる", "Tell me when meetings start and end"), t("会議で出た質問に答える", "Answer questions asked in meetings"),
                      t("OpenAI の API キー", "OpenAI API key"), t("資料にないことは、一般的な知識で答える", "Use general knowledge when documents don’t have it"), t("つまみの横に、最新の答えを出す", "Show the latest answer beside the edge tab"),
                      t("議事録を書く AI", "AI for meeting minutes"), t("会議の録音を残す", "Keep meeting recordings")]
        for title in titles { #expect(meeting[title] == true, "\(title)") }
        for page in [SidebarItem.engines, .privacy] {
            let left = Set(anchors(page, AppSettings(), models: store).keys).intersection(meeting.keys)
            #expect(left.isEmpty, "\(page) に残っている: \(left)")
        }
        let all = SettingEntry.all(SettingsScreenState())
        for title in titles { #expect(all.filter { $0.anchor == title }.map(\.page) == [.meetingSettings], "\(title)") }
    }

    /// 前の版で「最近使ったもの」に残った会議の行は、移った先の行として読む
    @Test func recentRowsFollowTheMove() {
        let all = SettingEntry.all(SettingsScreenState())
        func id(_ ja: String, on page: SidebarItem? = nil) throws -> String {
            var entry = try #require(all.first { $0.ja == ja })
            if let page { entry.page = page }
            return entry.id
        }
        let engine = "page:engines"
        do {
            let old = [try id("会議の録音を残す", on: .privacy), engine, try id("会議で出た質問に答える", on: .engines), try id("会議の録音を残す")]
            #expect(CommandCatalog.updated(old) == [try id("会議の録音を残す"), engine, try id("会議で出た質問に答える")])
        } catch { Issue.record(error) }
        #expect(SidebarItem(rawValue: "engines") == .engines && SidebarItem(rawValue: "privacy") == .privacy && SidebarItem(rawValue: "meetings") == .meetings)
    }

    @Test func rowsThatNeedAReleaseBuildFollowTheUpdater() {
        func has(_ available: Bool) -> Bool {
            SettingEntry.shown(SettingsScreenState(updaterAvailable: available)).contains { $0.en == "Check for updates automatically" }
        }
        #expect(has(true))
        #expect(!has(false))
    }

    @Test func idsAreUnique() {
        var settings = AppSettings()
        for provider in LLMProvider.allCases {
            settings.llmProvider = provider
            let state = SettingsScreenState(settings: settings, updaterAvailable: true, usesClaudeCode: true)
            let items = CommandCatalog.fixedItems(state, lastOutput: "x")
            #expect(Set(items.map(\.id)).count == items.count)
        }
        let all = SettingEntry.all(SettingsScreenState())
        #expect(Set(all.map(\.id)).count == all.count)
    }

    @Test func unavailableActionsAreHidden() {
        var settings = AppSettings()
        settings.appearance = .dark
        let ids = CommandCatalog.fixedItems(SettingsScreenState(settings: settings), lastOutput: nil).map(\.id)
        #expect(!ids.contains(CommandAction.copyLast.id))
        #expect(!ids.contains(CommandAction.checkUpdates.id))
        #expect(!ids.contains(CommandAction.themeDark.id))
        #expect(ids.contains(CommandAction.themeLight.id))
    }
}
