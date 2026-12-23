import Foundation
import Testing
@testable import Koebumi

@Suite struct MarkdownTests {
    func parse(_ s: String, streaming: Bool = false) -> [MarkdownBlock] { MarkdownParser.parse(s, isStreaming: streaming) }

    @Test func splitsIntoBlocks() {
        #expect(parse("# 見出し #\n本文です。\n続き\n\n次の段落\n\n---\n#タグ") == [
            .heading(level: 1, "見出し"), .paragraph("本文です。\n続き"), .paragraph("次の段落"), .rule, .paragraph("#タグ"),
        ])
        #expect(parse("") == [] && parse("\n \n") == [])
        #expect(parse("a\r\n\r\nb") == [.paragraph("a"), .paragraph("b")])
    }

    @Test func listsNestAndKeepNumbers() {
        #expect(parse("3. 三\n4. 四\n   - 小\n   - さい\n\n5. 五") == [.list([
            .init(number: 3, blocks: [.paragraph("三")]),
            .init(number: 4, blocks: [.paragraph("四"), .list([
                .init(number: nil, blocks: [.paragraph("小")]), .init(number: nil, blocks: [.paragraph("さい")]),
            ])]),
            .init(number: 5, blocks: [.paragraph("五")]),
        ])])
        // すべて 1. と書かれていても、順に番号を振る
        #expect(parse("1. a\n1. b") == [.list([.init(number: 1, blocks: [.paragraph("a")]), .init(number: 2, blocks: [.paragraph("b")])])])
        // 字下げしていない段落は、箇条書きに含めない
        #expect(parse("- a\n\n後の文") == [.list([.init(number: nil, blocks: [.paragraph("a")])]), .paragraph("後の文")])
        // 箇条書きではない行
        #expect(parse("-5 度\n3.14 です") == [.paragraph("-5 度\n3.14 です")])
        #expect(parse("**太字**で始まる") == [.paragraph("**太字**で始まる")])
    }

    @Test func codeInsideAListStaysTogether() {
        #expect(parse("1. 実行する\n\n   ```sh\n   ls\n\n   - x\n   ```\n2. 次") == [.list([
            .init(number: 1, blocks: [.paragraph("実行する"), .code(language: "sh", "ls\n\n- x")]),
            .init(number: 2, blocks: [.paragraph("次")]),
        ])])
    }

    @Test func codeKeepsItsText() {
        #expect(parse("```swift\nlet a = 1\n\n# not heading\n    indented\n```\n後") == [
            .code(language: "swift", "let a = 1\n\n# not heading\n    indented"), .paragraph("後"),
        ])
        #expect(parse("````\n```\n````") == [.code(language: "", "```")])
        // 閉じていなくても、残りをコードとして扱う
        #expect(parse("```\na") == [.code(language: "", "a")])
    }

    @Test func quotesAndTables() {
        #expect(parse("> 引用\n> - 項目") == [.quote([.paragraph("引用"), .list([.init(number: nil, blocks: [.paragraph("項目")])])])])
        #expect(parse("| 名 | 値 |\n|:-:|--:|\n| a\\|b | `x|y` |\n| c |\n\n後") == [
            .table(.init(header: ["名", "値"], alignments: [.center, .trailing], rows: [["a|b", "`x|y`"], ["c", ""]])), .paragraph("後"),
        ])
        // 区切りの行がなければ表ではない
        #expect(parse("a | b\nc | d") == [.paragraph("a | b\nc | d")])
    }

    @Test func shortColumnsKeepTheirWidth() {
        #expect(MarkdownTable.columnWidths(natural: [50, 80, 600], total: 400) == [50, 80, 270])
        #expect(MarkdownTable.columnWidths(natural: [50, 80], total: 200) == [85, 115])
        #expect(MarkdownTable.columnWidths(natural: [500, 900], total: 200) == [100, 100])
        #expect(MarkdownTable.columnWidths(natural: [], total: 200) == [])
    }

    @Test func deepNestingDoesNotOverflow() {
        #expect(!parse(String(repeating: ">", count: 50000) + " a").isEmpty)
        #expect(!parse((0..<500).map { String(repeating: "  ", count: $0) + "- a" }.joined(separator: "\n")).isEmpty)
    }

    /// 1 字ずつ届いても、確定したまとまりが後から別の種類に変わらない
    @Test func streamingDoesNotFlicker() {
        let text = "## 見出し\n本文の**太字**です。\n\n- 一\n- 二\n\n| a | b |\n|---|---|\n| 1 | 2 |\n\n```swift\nlet a = 1\n```\n\n終わり"
        func kind(_ b: MarkdownBlock) -> String { String(describing: b).prefix { $0 != "(" }.description }
        let final = parse(text).map(kind)
        for end in 1...text.count {
            let kinds = parse(String(text.prefix(end)), streaming: true).map(kind)
            #expect(kinds == Array(final.prefix(kinds.count)), "\(end) 字目: \(kinds)")
        }
        #expect(parse(text, streaming: true) == parse(text))
        // コードの閉じる印の書きかけを、コードの中身として出さない
        #expect(parse("```\na\n``", streaming: true) == [.code(language: "", "a")])
    }

    // MARK: - 文字の装飾

    func plain(_ s: String, streaming: Bool = false) -> String { String(MarkdownInline.attributed(s, isStreaming: streaming).characters) }
    func bold(_ s: String, streaming: Bool = false) -> [String] {
        let a = MarkdownInline.attributed(s, isStreaming: streaming)
        return a.runs.filter { $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true }.map { String(a[$0.range].characters) }
    }

    @Test func boldWorksNextToJapaneseBrackets() {
        #expect(plain("これは**「強調」**です") == "これは「強調」です")
        #expect(bold("これは**「強調」**です") == ["「強調」"])
        #expect(bold("**a**と**b**") == ["a", "b"])
        // コードの中と式の ** は、そのまま出す
        #expect(plain("`a**b`と`c**d`") == "a**bとc**d" && bold("`a**b`と`c**d`").isEmpty)
        #expect(plain("2 ** 3 ** 4") == "2 ** 3 ** 4")
        #expect(plain("2**3") == "2**3")
    }

    @Test func onlyWebLinksCanBeOpened() {
        func links(_ s: String) -> [String] { MarkdownInline.attributed(s).runs.compactMap { $0.link?.absoluteString } }
        #expect(links("[a](https://example.com/x) [b](http://example.com)") == ["https://example.com/x", "http://example.com"])
        #expect(links("[a](javascript:alert(1)) [b](file:///etc/passwd) [c](koebumi://x) [d](/etc) [e](mailto:a@b.c)") == [])
        #expect(plain("[a](file:///etc/passwd)") == "a")
        #expect(links("**[太字](https://example.com)**") == ["https://example.com"])
        // そのまま書かれた URL に続く日本語は、リンクに含めない
        #expect(links("https://example.com/aをご覧ください") == ["https://example.com/a"])
        #expect(plain("https://example.com/aをご覧ください") == "https://example.com/aをご覧ください")
    }

    @Test func unfinishedMarksAreClosedWhileStreaming() {
        #expect(plain("これは**太", streaming: true) == "これは太" && bold("これは**太", streaming: true) == ["太"])
        #expect(plain("これは**", streaming: true) == "これは")
        #expect(plain("これは**太字*", streaming: true) == "これは太字")
        #expect(plain("使うのは`sor", streaming: true) == "使うのはsor")
        #expect(plain("[資料](https://exam", streaming: true) == "資料")
        // 届き終わった回答では、書かれたとおりに出す
        #expect(plain("これは**太") == "これは**太")
    }
}
