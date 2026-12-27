import AppKit
import Foundation
import PDFKit
import Testing
@testable import Koebumi

/// 会話で出た質問への答え：資料の読み取りと一覧
@Suite struct MeetingCueMaterialTests {
    /// テストが終わったら消すフォルダ
    private final class Folder {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("cue-\(UUID().uuidString)").resolvingSymlinksInPath()
        init() throws { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
        deinit { try? FileManager.default.removeItem(at: url) }

        @discardableResult
        func write(_ name: String, _ data: Data) throws -> URL {
            let file = url.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: file)
            return file
        }
        @discardableResult
        func write(_ name: String, _ text: String) throws -> URL { try write(name, Data(text.utf8)) }
    }

    private func texts(_ url: URL) throws -> [String] { try MaterialReader.blocks(url).map { $0.text.trimmingCharacters(in: .newlines) } }
    private func problem(_ url: URL) -> MaterialReader.Problem? {
        do { _ = try MaterialReader.blocks(url); return nil } catch { return error as? MaterialReader.Problem }
    }

    // MARK: 文字の資料

    @Test func 資料を出典の単位に分ける() {
        let blocks = CueMaterials.split("# 料金\n\n月額は 1,200 円。\n税別です。\n\n- 年払い\n- 月払い\n\n| 名前 | 円 |\n| 標準 | 1200 |\n")
        #expect(blocks == ["# 料金\n月額は 1,200 円。\n税別です。\n", "- 年払い\n", "- 月払い\n", "| 名前 | 円 |\n", "| 標準 | 1200 |\n"])
        let long = CueMaterials.split(String(repeating: "この文はちょうど二十文字くらいあります。", count: 100))
        #expect(long.count > 2 && long.allSatisfy { $0.count <= 1300 && $0.trimmingCharacters(in: .newlines).hasSuffix("。") }, "空行のない長い文も、文の終わりで分ける")
    }

    @Test func 資料に通しの番号を付けて引き直せる() {
        let materials = CueMaterials(documents: [.init(title: "a.md", blocks: [.init(text: "# 料金\n月額は 1,200 円。\n"), .init(text: "- 年払い\n")]),
                                                 .init(title: "b.pdf", blocks: [.init(text: "返金はしません。", place: .page(2))])])
        #expect(materials.numberedText == "\n# 資料: a.md\n[1] # 料金\n月額は 1,200 円。\n[2] - 年払い\n\n# 資料: b.pdf\n[3] 返金はしません。\n")
        #expect(materials.citation(number: 3)?.source == "b.pdf　2 ページ" && materials.citation(number: 1)?.quote == "# 料金\n月額は 1,200 円。")
        #expect([0, -1, 4, 9999, Int.min + 1].allSatisfy { materials.citation(number: $0) == nil })
        #expect(CueMaterials().numberedText.isEmpty)
    }

    @Test func 文字コードの違う資料を読む() throws {
        let folder = try Folder(), text = "月額は 1,200 円です。"
        #expect(try texts(folder.write("utf8.txt", text)) == [text])
        #expect(try texts(folder.write("bom.md", Data([0xEF, 0xBB, 0xBF]) + Data(text.utf8))) == [text])
        #expect(try texts(folder.write("sjis.txt", text.data(using: .shiftJIS)!)) == [text])
        #expect(try texts(folder.write("utf16.txt", text.data(using: .utf16)!)) == [text])
    }

    @Test func 表の行を1行ずつ読む() throws {
        let folder = try Folder()
        #expect(try texts(folder.write("a.csv", "名前,円\n\"標準, 月払い\",\"1,200\"\n\n\"改行\nあり\",\"\"\"引用\"\"\"\n")) == ["| 名前 | 円 |", "| 標準, 月払い | 1,200 |", "| 改行 あり | \"引用\" |"])
        #expect(try texts(folder.write("tab.csv", "名前\t円\n標準\t1200")) == ["| 名前 | 円 |", "| 標準 | 1200 |"])
        #expect(try texts(folder.write("crlf.csv", "a,b\r\nc,d\r\n")) == ["| a | b |", "| c | d |"])
    }

    @Test func HTMLから文字だけを読みどこにもつながない() throws {
        let folder = try Folder()
        let html = """
        <html><head><title>x</title><style>p{color:red}</style></head><body><h1>料金</h1><p>月額は&nbsp;1,200&#x5186;<br>税別</p>
        <script>alert("消える")</script><!-- 消える --><img src="http://127.0.0.1:1/x.png"><ul><li>年払い</li><li>月払い &lt;人気&gt;</li></ul>
        <table><tr><th>名前</th><th>円</th></tr><tr><td>標準</td><td>1200</td></tr></table></body></html>
        """
        let all = try texts(folder.write("a.html", html)).joined(separator: "\n")
        for word in ["# 料金", "月額は 1,200円", "税別", "- 年払い", "- 月払い <人気>", "| 名前 | 円 |", "| 標準 | 1200 |"] { #expect(all.contains(word), "\(word): \(all)") }
        #expect(!all.contains("消える") && !all.contains("color") && !all.contains("x.png"))
        #expect(problem(try folder.write("empty.html", "<html><script>1</script></html>")) == .empty)
        // 閉じていない印でも終わる
        _ = try? texts(folder.write("broken.html", String(repeating: "<div <p", count: 20_000) + "&&&#x;&#99999999;"))
    }

    @Test func RTFを読む() throws {
        let folder = try Folder(), text = NSAttributedString(string: "月額は 1,200 円です。\n\n返金はしません。")
        let data = try #require(text.rtf(from: NSRange(location: 0, length: text.length), documentAttributes: [:]))
        #expect(try texts(folder.write("a.rtf", data)) == ["月額は 1,200 円です。", "返金はしません。"])
        #expect(problem(try folder.write("fake.rtf", "これは RTF ではない")) == .broken)
    }

    // MARK: PDF

    private func pdf(_ pages: [String]) -> Data {
        let data = NSMutableData(), bounds = CGRect(x: 0, y: 0, width: 400, height: 300)
        var box = bounds
        let context = CGContext(consumer: CGDataConsumer(data: data)!, mediaBox: &box, nil)!
        for page in pages {
            context.beginPDFPage(nil)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
            (page as NSString).draw(in: bounds.insetBy(dx: 20, dy: 20), withAttributes: [.font: NSFont.systemFont(ofSize: 14)])
            NSGraphicsContext.restoreGraphicsState()
            context.endPDFPage()
        }
        context.closePDF()
        return data as Data
    }

    @Test func PDFのページの番号を持つ() throws {
        let folder = try Folder()
        let blocks = try MaterialReader.blocks(folder.write("a.pdf", pdf(["Price is 1200 yen", "", "No refunds"])))
        #expect(blocks.map(\.place) == [.page(1), .page(3)] && blocks[1].text.contains("No refunds"))
        #expect(problem(try folder.write("image.pdf", pdf([""]))) == .emptyPDF)
        #expect(problem(try folder.write("broken.pdf", "%PDF-1.4 壊れている")) == .broken)
        let document = try #require(PDFDocument(data: pdf(["secret"])))
        let locked = folder.url.appendingPathComponent("locked.pdf")
        #expect(document.write(to: locked, withOptions: [.userPasswordOption: "x", .ownerPasswordOption: "y"]) && problem(locked) == .locked)
        #expect(problem(try folder.write("many.pdf", pdf([String](repeating: "x", count: MaterialReader.maxPages + 1)))) == .tooManyPages)
    }

    // MARK: docx と pptx

    /// 検査の数を入れていない、小さな zip。claimed を渡すと、展開後の大きさに嘘を書く
    private func zip(_ files: [(String, Data)], deflated: Bool = false, claimed: Int? = nil, flags: Int = 0) -> Data {
        func little(_ value: Int, _ size: Int) -> Data { Data((0..<size).map { UInt8(value >> (8 * $0) & 0xFF) }) }
        var body = Data(), directory = Data()
        for (name, content) in files {
            let packed = deflated ? try! (content as NSData).compressed(using: .zlib) as Data : content
            let head = little(20, 2) + little(flags, 2) + little(deflated ? 8 : 0, 2) + little(0, 4) + little(0, 4)
                + little(packed.count, 4) + little(claimed ?? content.count, 4) + little(name.utf8.count, 2) + little(0, 2)
            directory += little(0x0201_4b50, 4) + little(20, 2) + head + little(0, 2) + little(0, 2) + little(0, 2) + little(0, 4) + little(body.count, 4) + Data(name.utf8)
            body += little(0x0403_4b50, 4) + head + Data(name.utf8) + packed
        }
        return body + directory + little(0x0605_4b50, 4) + little(0, 4) + little(files.count, 2) + little(files.count, 2) + little(directory.count, 4) + little(body.count, 4) + little(0, 2)
    }

    private func word(_ body: String) -> [(String, Data)] {
        [("word/document.xml", Data("<?xml version=\"1.0\" encoding=\"UTF-8\"?><w:document xmlns:w=\"w\" xmlns:mc=\"mc\"><w:body>\(body)</w:body></w:document>".utf8))]
    }

    @Test(arguments: [false, true]) func docxの段落と箇条書きと表を読む(deflated: Bool) throws {
        let folder = try Folder()
        func p(_ text: String, _ style: String = "") -> String { "<w:p><w:pPr>\(style)</w:pPr><w:r><w:t>\(text)</w:t></w:r></w:p>" }
        let body = p("料金", "<w:pStyle w:val=\"Heading1\"/>") + p("月額は 1,200 円 &amp; 税別") + p("年払い", "<w:numPr/>")
            + "<w:tbl><w:tr><w:tc>\(p("名前"))</w:tc><w:tc>\(p("円"))\(p("税別"))</w:tc></w:tr></w:tbl>" + p("") + "<mc:Fallback>\(p("二重"))</mc:Fallback>"
        let lines = try texts(folder.write("a.docx", zip(word(body), deflated: deflated)))
        #expect(lines == ["# 料金", "月額は 1,200 円 & 税別", "- 年払い", "| 名前 | 円 税別 |"])
    }

    @Test func pptxをスライドの順に読みノートも読む() throws {
        let folder = try Folder(), xml = "<?xml version=\"1.0\"?>"
        func slide(_ text: String) -> Data { Data("\(xml)<p:sld xmlns:p=\"p\" xmlns:a=\"a\"><a:p><a:r><a:t>\(text)</a:t></a:r></a:p><a:p><a:fld type=\"slidenum\"><a:t>9</a:t></a:fld></a:p></p:sld>".utf8) }
        let files: [(String, Data)] = [
            ("ppt/presentation.xml", Data("\(xml)<p:presentation xmlns:p=\"p\" xmlns:r=\"r\"><p:sldIdLst><p:sldId id=\"1\" r:id=\"rId2\"/><p:sldId id=\"2\" r:id=\"rId1\"/><p:sldId id=\"3\" r:id=\"rId9\"/></p:sldIdLst></p:presentation>".utf8)),
            ("ppt/_rels/presentation.xml.rels", Data("\(xml)<Relationships><Relationship Id=\"rId1\" Type=\"x/slide\" Target=\"slides/slide1.xml\"/><Relationship Id=\"rId2\" Type=\"x/slide\" Target=\"/ppt/slides/slide2.xml\"/></Relationships>".utf8)),
            ("ppt/slides/slide1.xml", slide("後の話")), ("ppt/slides/slide2.xml", slide("先の話")),
            ("ppt/slides/_rels/slide1.xml.rels", Data("\(xml)<Relationships><Relationship Id=\"n\" Type=\"x/notesSlide\" Target=\"../notesSlides/n1.xml\"/></Relationships>".utf8)),
            ("ppt/notesSlides/n1.xml", slide("口で言うこと")),
        ]
        let blocks = try MaterialReader.blocks(folder.write("a.pptx", zip(files, deflated: true)))
        #expect(blocks.map { $0.text.trimmingCharacters(in: .newlines) } == ["先の話", "後の話", "発表者ノート: 口で言うこと"])
        #expect(blocks.map(\.place) == [.slide(1), .slide(2), .slide(2)], "ファイル名の番号ではなく、並びの番号")
    }

    @Test func 壊れたOfficeのファイルと膨らむファイルを断る() throws {
        let folder = try Folder()
        #expect(problem(try folder.write("text.docx", "zip ではない")) == .broken)
        #expect(problem(try folder.write("none.docx", zip([("x", Data("y".utf8))]))) == .broken)
        #expect(problem(try folder.write("notxml.docx", zip([("word/document.xml", Data("<w:p>".utf8))]))) == .broken)
        #expect(problem(try folder.write("empty.docx", zip(word("")))) == .empty)
        #expect(problem(try folder.write("old.docx", Data([0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1]) + Data(count: 600))) == .locked, "パスワード付きの Office")
        #expect(problem(try folder.write("locked.docx", zip(word("x"), flags: 1))) == .locked)
        // 途中で切れたファイル
        let whole = zip(word("<w:p><w:t>\(String(repeating: "あいう", count: 500))</w:t></w:p>"), deflated: true)
        for length in stride(from: 0, to: whole.count, by: max(1, whole.count / 40)) { #expect(problem(try folder.write("cut.docx", whole.prefix(length))) == .broken) }
        // 約 60 KB が 61 MB に膨らむ。書かれている大きさは信じない
        let bomb = zip([("word/document.xml", Data(count: MaterialReader.maxExpanded + 1_000_000))], deflated: true, claimed: 10)
        #expect(try bomb.count < 200_000 && problem(folder.write("bomb.docx", bomb)) == .tooLarge)
    }

    /// 実体の宣言で中身を膨らませるファイル。別の文字コードで書いても、検査をすり抜けさせない
    @Test func 実体の宣言のあるXMLは文字コードにかかわらず断る() throws {
        let folder = try Folder()
        func attack(_ encoding: String) -> String {
            "<?xml version=\"1.0\" encoding=\"\(encoding)\"?><!DOCTYPE d [<!ENTITY a \"膨らむ\"><!ENTITY b \"&a;&a;&a;&a;\">]><w:document xmlns:w=\"w\"><w:p><w:t>&b;</w:t></w:p></w:document>"
        }
        #expect(problem(try folder.write("8.docx", zip([("word/document.xml", Data(attack("UTF-8").utf8))]))) == .broken)
        for (name, encoding) in [("UTF-16", String.Encoding.utf16), ("UTF-16LE", .utf16LittleEndian), ("UTF-16BE", .utf16BigEndian), ("UTF-32", .utf32)] {
            #expect(problem(try folder.write("\(name).docx", zip([("word/document.xml", attack(name).data(using: encoding)!)]))) == .broken, "\(name)")
        }
        let seven = attack("UTF-7").replacingOccurrences(of: "<!", with: "+ADwAIQ-").replacingOccurrences(of: "膨らむ", with: "x")
        #expect(problem(try folder.write("7.docx", zip([("word/document.xml", Data(seven.utf8))]))) == .broken)
        let long = zip(word("<w:p><w:t>\(String(repeating: "あ", count: MaterialReader.maxCharacters + 1))</w:t></w:p>"), deflated: true)
        #expect(problem(try folder.write("long.docx", long)) == .tooLarge)
    }

    // MARK: 断るもの

    @Test func 読めない資料は理由を分ける() throws {
        let folder = try Folder()
        #expect(problem(folder.url.appendingPathComponent("none.md")) == .missing)
        #expect(try problem(folder.write("a.xlsx", "x")) == .unsupported("xlsx") && problem(folder.write("README", "x")) == .unsupported(""))
        #expect(try problem(folder.write("empty.md", "")) == .empty && problem(folder.write("blank.txt", " \n\n　\n")) == .empty)
        #expect(problem(try folder.write("image.txt", Data([0x89, 0x50, 0x4E, 0x47, 0, 0, 0, 13]))) == .broken)
        #expect(problem(try folder.write("long.txt", String(repeating: "a", count: MaterialReader.maxCharacters + 1))) == .tooLong)
        try FileManager.default.createDirectory(at: folder.url.appendingPathComponent("folder.md"), withIntermediateDirectories: true)
        #expect(problem(folder.url.appendingPathComponent("folder.md")) == .notFile)
        // 中身を書かずに、大きさだけを上限より大きくする
        let big = try folder.write("big.pdf", "x"), handle = try FileHandle(forWritingTo: big)
        try handle.truncate(atOffset: UInt64(MaterialReader.maxBytes + 1))
        try handle.close()
        #expect(problem(big) == .tooLarge)
    }

    // MARK: 一覧

    @MainActor private func loaded(_ store: CueMaterialStore) async throws -> CueMaterials { try await store.load().get() }

    @MainActor @Test func 次に開いたときも残り中身は写さない() async throws {
        let folder = try Folder(), list = folder.url.appendingPathComponent("list.json")
        let store = CueMaterialStore(file: list)
        await store.add([try folder.write("b.md", "秘密の中身"), try folder.write("a.md", "二つ目")]).value
        await store.add([folder.url.appendingPathComponent("a.md")]).value
        #expect(store.items.count == 2, "同じファイルは二度足さない")
        #expect(try await loaded(store).documents.map(\.title) == ["a.md", "b.md"], "名前の順にそろえて、キャッシュに当てる")
        #expect(try !String(contentsOf: list, encoding: .utf8).contains("秘密"))
        let again = CueMaterialStore(file: list)
        #expect(again.items.map(\.id) == store.items.map(\.id))
        again.remove(again.items[0].id)
        #expect(CueMaterialStore(file: list).items.count == 1)
    }

    @MainActor @Test func 読めない資料だけを外しほかの資料で答える() async throws {
        let folder = try Folder(), store = CueMaterialStore(file: nil)
        await store.add([try folder.write("good.md", "月額は 1,200 円。"), try folder.write("bad.docx", "x"), try folder.write("empty.txt", "")]).value
        let materials = try await loaded(store)
        #expect(materials.documents.map(\.title) == ["good.md"] && store.usableCount == 1 && store.tokens > 0)
        #expect(store.items.map { store.states[$0.id] }.dropFirst() == [.problem(MaterialReader.Problem.broken.localizedDescription), .problem(MaterialReader.Problem.empty.localizedDescription)])
    }

    @MainActor @Test func 同じ名前の資料はフォルダの名前で見分ける() async throws {
        let folder = try Folder(), store = CueMaterialStore(file: nil)
        await store.add([try folder.write("x/2026/料金.md", "a"), try folder.write("y/2026/料金.md", "b"), try folder.write("z.md", "c")]).value
        #expect(try await loaded(store).documents.map(\.title) == ["x/2026/料金.md", "y/2026/料金.md", "z.md"])
    }

    @MainActor @Test func 書き換えと移動と削除に付いていく() async throws {
        let folder = try Folder(), store = CueMaterialStore(file: nil), file = try folder.write("a.md", "古い")
        await store.add([file]).value
        #expect(try await loaded(store).documents.first?.blocks.first?.text == "古い\n")
        // 多くのアプリの保存は、別のファイルを同じ場所に置き換える
        try FileManager.default.removeItem(at: file)
        try folder.write("a.md", "新しい")
        #expect(try await loaded(store).documents.first?.blocks.first?.text == "新しい\n")
        let moved = folder.url.appendingPathComponent("名前を変えた.md")
        try FileManager.default.moveItem(at: file, to: moved)
        #expect(try await loaded(store).documents.map(\.title).count == 1 && store.items[0].path == moved.path)
        #expect(try await loaded(store).documents.map(\.title) == ["名前を変えた.md"])
        try FileManager.default.removeItem(at: moved)
        #expect(try await loaded(store).documents.isEmpty && store.states[store.items[0].id] == .problem(MaterialReader.Problem.missing.localizedDescription))
    }

    @MainActor @Test func 合計が多すぎれば送らずに外せばよい資料を示す() async throws {
        let folder = try Folder(), store = CueMaterialStore(file: nil)
        // 1 字 0.85 トークン。合わせて約 10.7 万トークン
        await store.add([try folder.write("big.txt", String(repeating: "あいうえおかきくけこ\n\n", count: 10_000)), try folder.write("mid.txt", String(repeating: "あいうえおかきくけこ\n\n", count: 1400)),
                   try folder.write("small.txt", "a")]).value
        _ = await store.load()
        guard case .failure(let overflow) = await store.load() else { return #expect(Bool(false), "断っていない") }
        #expect(overflow.removable == ["mid.txt"] || overflow.removable == ["big.txt"], "\(overflow)")
        #expect(overflow.localizedDescription.contains("何も送っていません") && store.overflow == overflow)
        #expect(CueMaterialsOverflow([("a", 50), ("b", 30), ("c", 40)], limit: 90)?.removable == ["b"], "1 つで足りる中で、いちばん小さいもの")
        #expect(CueMaterialsOverflow([("a", 50), ("b", 60), ("c", 40)], limit: 70)?.removable == ["b", "a"])
        #expect(CueMaterialsOverflow([("a", 50)], limit: 50) == nil)
    }

    @Test func 多すぎるときに書く資料の名前は3つまで() throws {
        func text(_ count: Int, name: (Int) -> String = { "資料\($0)" }) throws -> String {
            try #require(CueMaterialsOverflow((1...count).map { (name($0), 10) }, limit: 5)).localizedDescription
        }
        #expect(try text(3).contains(t("「資料1」「資料2」「資料3」を外すと", "Remove “資料1”, “資料2”, “資料3” to fit")))
        #expect(try text(8).contains(t("「資料1」「資料2」「資料3」ほか 5 件を外すと", "Remove “資料1”, “資料2”, “資料3” and 5 more to fit")))
        let long = try text(2) { "\($0)" + String(repeating: "長", count: 200) + "\($0).pdf" }
        #expect(long.count < 200 && long.contains("「1長") && long.contains("長2.pdf」"), "長い名前は、始めと終わりだけを書く")
    }

    @MainActor @Test func 件数の上限を超えた分は足さずに伝える() async throws {
        let folder = try Folder(), store = CueMaterialStore(file: nil)
        await store.add((0...CueMaterialStore.maxItems).map { folder.url.appendingPathComponent("\($0).md") }).value
        #expect(store.items.count == CueMaterialStore.maxItems && store.notice != nil)
    }
}
