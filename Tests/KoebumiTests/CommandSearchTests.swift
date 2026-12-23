import AppKit
import XCTest
@testable import Koebumi

final class CommandSearchTests: XCTestCase {
    private func item(_ id: String, _ title: String, kind: CommandItem.Kind = .setting, keywords: [String] = [], subtitle: String? = nil) -> CommandItem {
        CommandItem(id: id, kind: kind, title: title, subtitle: subtitle, symbol: "gear", keywords: keywords)
    }

    private func ids(_ query: String, _ items: [CommandItem], recent: [String] = []) -> [String] {
        CommandSearch.search(query, in: items.map { IndexedCommand($0) }, recent: recent).flatMap(\.items).map(\.id)
    }

    func testFoldIgnoresWidthCaseAndKana() {
        XCTAssertEqual(SearchText.fold("ＡＰＩ キー"), "api きー")
        XCTAssertEqual(SearchText.fold("ﾏｲｸ"), "まいく")
        XCTAssertEqual(SearchText.fold("ガギグ"), "がぎぐ")
        XCTAssertNotEqual(SearchText.fold("か"), SearchText.fold("が"))
    }

    func testReadingOfKanji() {
        XCTAssertEqual(SearchText.reading("履歴"), SearchText("りれき"))
        XCTAssertEqual(SearchText.reading("会議室 A"), SearchText("かいぎしつ A"))
        XCTAssertNil(SearchText.reading("マイク"))
        XCTAssertEqual(SearchText.reading("東京"), SearchText("とうきょう"))
        XCTAssertEqual(SearchText.reading("学校"), SearchText("がっこう"))
    }

    func testPrefixComesBeforeContains() {
        let items = [item("b", "自動のテーマ"), item("a", "テーマの色"), item("c", "テーマ")]
        XCTAssertEqual(ids("てーま", items), ["c", "a", "b"])
    }

    func testMatchesByReadingAndByHomophone() {
        let items = [item("history", "履歴の保存期間"), item("name", "渡邉さん", kind: .dictionary), item("other", "マイク")]
        XCTAssertEqual(ids("りれき", items), ["history"])
        XCTAssertEqual(ids("渡辺", items), ["name"])
        XCTAssertEqual(ids("ほぞん", items), ["history"])
    }

    func testAllWordsMustMatch() {
        let items = [item("a", "音声バー"), item("b", "音声を保存する")]
        XCTAssertEqual(ids("音声 保存", items), ["b"])
        XCTAssertEqual(ids("音声　ほぞん", items), ["b"])
        XCTAssertTrue(ids("音声 翻訳", items).isEmpty)
    }

    func testKeywordsAndDetails() {
        let items = [item("a", "テーマ", keywords: ["ダークモード", "dark mode"]), item("b", "文", kind: .history, subtitle: "Slack")]
        XCTAssertEqual(ids("DARK", items), ["a"])
        XCTAssertEqual(ids("slack", items), ["b"])
    }

    func testRecentBreaksTiesButNotQuality() {
        let items = [item("a", "音声バー"), item("b", "音声認識"), item("c", "録音した音声")]
        XCTAssertEqual(ids("音声", items, recent: ["c", "b"]), ["b", "a", "c"])
    }

    func testGroupWithBestMatchComesFirst() {
        let items = [item("page", "辞書", kind: .page, keywords: ["単語"]), item("word", "単語帳", kind: .dictionary)]
        XCTAssertEqual(CommandSearch.search("単語", in: items.map { IndexedCommand($0) }).map(\.kind), [.dictionary, .page])
    }

    func testLimitsEachGroup() {
        let items = (0..<50).map { item("h\($0)", "会議 \($0)", kind: .history) }
        XCTAssertEqual(ids("会議", items).count, CommandSearch.limit(.history))
    }

    func testEmptyQueryShowsRecentThenActionsAndPages() {
        let items = [item("a", "操作", kind: .action), item("p", "画面", kind: .page), item("s", "設定"), item("h", "文", kind: .history)]
        let groups = CommandSearch.search("  ", in: items.map { IndexedCommand($0) }, recent: ["s", "消えた項目", "p"])
        XCTAssertEqual(groups.map(\.kind), [nil, .action])
        XCTAssertEqual(groups[0].items.map(\.id), ["s", "p"])
    }

    func testExcerptShowsTheMatchInLongText() {
        let long = String(repeating: "あ", count: 60) + "会議の件"
        XCTAssertEqual(CommandSearch.excerpt(long, around: "会議"), "…" + String(repeating: "あ", count: 10) + "会議の件")
        XCTAssertEqual(CommandSearch.excerpt("会議の件", around: "会議"), "会議の件")
        let english = "Thank you for sending the slides. I'll leave comments by Thursday. In the meeting, we decide."
        XCTAssertEqual(CommandSearch.excerpt(english, around: "meeting"), "…In the meeting, we decide.")
        XCTAssertEqual(CommandSearch.excerpt("I'll send you times for the meeting.", around: "meeting"), "I'll send you times for the meeting.")
        XCTAssertEqual(CommandSearch.excerpt(long, around: "なし"), long)
    }

    func testRecentListKeepsNewestWithoutDuplicates() {
        XCTAssertEqual(RecentCommands.adding("b", to: ["a", "b", "c"]), ["b", "a", "c"])
        XCTAssertEqual(RecentCommands.adding("x", to: (0..<20).map(String.init)).count, RecentCommands.limit)
    }

    func testKeysAreLeftToTheInputMethodWhileComposing() {
        let enter = #selector(NSResponder.insertNewline(_:)), down = #selector(NSResponder.moveDown(_:))
        XCTAssertEqual(PaletteKey.action(for: enter, composing: false), .submit)
        XCTAssertEqual(PaletteKey.action(for: down, composing: false), .down)
        XCTAssertEqual(PaletteKey.action(for: #selector(NSResponder.cancelOperation(_:)), composing: false), .close)
        for selector in [enter, down, #selector(NSResponder.moveUp(_:)), #selector(NSResponder.cancelOperation(_:))] {
            XCTAssertNil(PaletteKey.action(for: selector, composing: true))
        }
        XCTAssertNil(PaletteKey.action(for: #selector(NSResponder.moveLeft(_:)), composing: false))
    }

    func testSelectionWrapsAround() {
        XCTAssertEqual(PaletteKey.move(0, by: -1, count: 3), 2)
        XCTAssertEqual(PaletteKey.move(2, by: 1, count: 3), 0)
        XCTAssertEqual(PaletteKey.move(0, by: 1, count: 0), 0)
    }

    /// 履歴が 5,000 件あっても、1 回の検索が短く終わる（最適化なしのビルドで測るので、上限はゆるめ）
    func testSearchIsFastWithThousandsOfItems() {
        let text = "明日の会議は4時にしてください。資料は木曜までに確認して、コメントを入れておきます。"
        let commands = (0..<5000).map { IndexedCommand(item("h\($0)", "\($0) " + text, kind: .history, keywords: [text]), reading: false) }
        let start = Date()
        XCTAssertTrue(CommandSearch.search("存在しない語", in: commands).isEmpty)
        let elapsed = Date().timeIntervalSince(start)
        print("search 5000 items: \(Int(elapsed * 1000)) ms")
        XCTAssertLessThan(elapsed, 0.25)
    }

    func testIndexFindsHistoryByReadingAndForgetsDeleted() async {
        let index = CommandIndex()
        await index.load([])
        await index.loadHistory([item("h1", "明日の会議", kind: .history)])
        let found = await index.search("かいぎ", recent: [])
        XCTAssertEqual(found.flatMap(\.items).map(\.id), ["h1"])
        await index.loadHistory([])
        let gone = await index.search("会議", recent: [])
        XCTAssertTrue(gone.isEmpty)
    }
}

final class CommandCatalogTests: XCTestCase {
    /// 窓から移る先の見出しが、画面の側にも同じ文字であること。片方だけ直すと、行を見つけられず色が付かない
    func testEverySettingExistsOnScreen() throws {
        let ui = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/Koebumi/UI")
        let source = try FileManager.default.contentsOfDirectory(at: ui, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "swift" && $0.lastPathComponent != "CommandCatalog.swift" }
            .map { try String(contentsOf: $0, encoding: .utf8) }.joined()
        for entry in SettingEntry.all {
            XCTAssertTrue(source.contains("t(\"\(entry.ja)\", \"\(entry.en)\")"), "画面に見つからない: \(entry.ja) / \(entry.en)")
        }
    }

    @MainActor
    func testIDsAreUnique() {
        let items = CommandCatalog.fixedItems(settings: AppSettings(), dictionary: [], lastOutput: "x", updaterAvailable: true)
        XCTAssertEqual(Set(items.map(\.id)).count, items.count)
    }

    @MainActor
    func testUnavailableActionsAreHidden() {
        var settings = AppSettings()
        settings.appearance = .dark
        let ids = CommandCatalog.fixedItems(settings: settings, dictionary: [], lastOutput: nil, updaterAvailable: false).map(\.id)
        XCTAssertFalse(ids.contains(CommandAction.copyLast.id))
        XCTAssertFalse(ids.contains(CommandAction.checkUpdates.id))
        XCTAssertFalse(ids.contains(CommandAction.themeDark.id))
        XCTAssertTrue(ids.contains(CommandAction.themeLight.id))
    }
}
