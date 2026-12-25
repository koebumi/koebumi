import Foundation

/// docx と pptx から、文字だけを取り出す
enum OfficeText {
    /// 本文の段落・箇条書き・表の行
    static func word(_ file: Data, maxExpanded: Int) throws -> [String] {
        var zip = try ZipArchive(file, maxExpanded: maxExpanded)
        guard let document = try zip.read("word/document.xml") else { throw ZipArchive.Failure.broken }
        return try OfficeXML.read(document).lines
    }

    /// スライドごとの文字。発表者ノートには、口で話す答えが書いてあることが多いので一緒に読む
    static func slides(_ file: Data, maxExpanded: Int, maxSlides: Int) throws -> [[String]] {
        var zip = try ZipArchive(file, maxExpanded: maxExpanded)
        guard let presentation = try zip.read("ppt/presentation.xml"), let relations = try zip.read("ppt/_rels/presentation.xml.rels") else { throw ZipArchive.Failure.broken }
        let targets = try OfficeXML.read(relations).relations
        // ファイル名の番号は、並べ替えた後の順と違うことがある
        let ids = try OfficeXML.read(presentation).slides
        guard ids.count <= maxSlides else { throw ZipArchive.Failure.tooLarge }
        var slides: [[String]] = []
        for id in ids {
            guard let target = targets[id]?.target, let path = resolve(target, from: "ppt"), let slide = try zip.read(path) else {
                slides.append([])
                continue
            }
            var lines = try OfficeXML.read(slide).lines
            let own = "ppt/slides/_rels/" + (path as NSString).lastPathComponent + ".rels"
            if let own = try zip.read(own), let notes = try OfficeXML.read(own).relations.values.first(where: { $0.type.hasSuffix("/notesSlide") }),
               let notesPath = resolve(notes.target, from: "ppt/slides"), let text = try zip.read(notesPath) {
                let spoken = try OfficeXML.read(text).lines
                if !spoken.isEmpty { lines.append("発表者ノート: " + spoken.joined(separator: "\n")) }
            }
            slides.append(lines)
        }
        return slides
    }

    /// 「../notesSlides/notesSlide1.xml」のような相対の場所を、zip の中の名前にする
    private static func resolve(_ target: String, from folder: String) -> String? {
        if target.hasPrefix("/") { return String(target.dropFirst()) }
        var parts = folder.split(separator: "/").map(String.init)
        for part in target.split(separator: "/") {
            if part == ".." {
                guard !parts.isEmpty else { return nil }
                parts.removeLast()
            } else if part != "." {
                parts.append(String(part))
            }
        }
        return parts.joined(separator: "/")
    }
}

/// WordprocessingML と PresentationML から、文字のあるところだけを拾う
private final class OfficeXML: NSObject, XMLParserDelegate {
    private(set) var lines: [String] = []
    private(set) var relations: [String: (type: String, target: String)] = [:]
    private(set) var slides: [String] = []

    private struct Paragraph {
        var text = "", isItem = false, isHeading = false
    }

    /// 段落の中に、枠の付いた文（別の段落）が入ることがあるので、積んでおく
    private var paragraphs: [Paragraph] = []
    /// 表の行。セルの中に表が入ることがある
    private var rows: [[String]] = []
    private var isText = false
    /// 読み飛ばしている要素の深さ（0 なら読む）
    private var skipping = 0

    static func read(_ data: Data) throws -> OfficeXML {
        guard isPlainUTF8(data) else { throw ZipArchive.Failure.broken }
        let reader = OfficeXML(), parser = XMLParser(data: data)
        parser.shouldResolveExternalEntities = false
        parser.delegate = reader
        let isParsed = parser.parse()
        guard !reader.isTooLong else { throw ZipArchive.Failure.tooLarge }
        guard isParsed, !reader.hasDTD else { throw ZipArchive.Failure.broken }
        return reader
    }

    /// Office の文書に DTD はない。実体の宣言で中身を膨らませるファイルを、読む前に断る。
    /// 別の文字コードで書いて検査をすり抜けられないよう、Office が書き出す UTF-8 だけを読む
    private static func isPlainUTF8(_ data: Data) -> Bool {
        guard !data.contains(0), let text = String(data: data, encoding: .utf8) else { return false }
        guard !text.contains("<!DOCTYPE"), !text.contains("<!ENTITY") else { return false }
        guard let declared = text.prefix(200).firstMatch(of: #/<\?xml[^>]*?encoding\s*=\s*["']([^"']*)["']/#) else { return true }
        return declared.1.lowercased() == "utf-8"
    }

    /// 検査をすり抜けた宣言があっても、膨らむ前に止める
    private var hasDTD = false
    private var length = 0
    private var isTooLong = false

    private func refuse(_ parser: XMLParser) {
        hasDTD = true
        parser.abortParsing()
    }

    func parser(_ parser: XMLParser, foundInternalEntityDeclarationWithName name: String, value: String?) { refuse(parser) }
    func parser(_ parser: XMLParser, foundExternalEntityDeclarationWithName name: String, publicID: String?, systemID: String?) { refuse(parser) }
    func parser(_ parser: XMLParser, foundElementDeclarationWithName elementName: String, model: String) { refuse(parser) }

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String]) {
        // mc:Fallback には、同じ文が古い形でもう一度入っている。a:fld の slidenum はスライドの番号
        if skipping > 0 || name == "mc:Fallback" || (name == "a:fld" && attributes["type"] == "slidenum") {
            skipping += 1
            return
        }
        switch name {
        case "w:p", "a:p": paragraphs.append(Paragraph())
        case "w:numPr", "a:buChar", "a:buAutoNum":
            if let last = paragraphs.indices.last { paragraphs[last].isItem = true }
        case "w:pStyle":
            // 日本語の Word では、見出しの名前が「1」「2」になる
            let style = attributes["w:val"]?.lowercased() ?? ""
            if let last = paragraphs.indices.last, style.hasPrefix("heading") || style == "title" || Int(style) != nil { paragraphs[last].isHeading = true }
        case "w:t", "a:t": isText = true
        case "w:tab": append("\t")
        case "w:br", "w:cr", "a:br": append("\n")
        case "w:tr", "a:tr": rows.append([])
        case "w:tc", "a:tc":
            if let row = rows.indices.last { rows[row].append("") }
        case "Relationship":
            if let id = attributes["Id"], let target = attributes["Target"], attributes["TargetMode"] != "External" { relations[id] = (attributes["Type"] ?? "", target) }
        case "p:sldId":
            if let id = attributes["r:id"] { slides.append(id) }
        default: break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        guard isText, skipping == 0 else { return }
        length += string.utf16.count
        guard length <= MaterialReader.maxCharacters else {
            isTooLong = true
            return parser.abortParsing()
        }
        append(string)
    }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        if skipping > 0 {
            skipping -= 1
            return
        }
        switch name {
        case "w:t", "a:t": isText = false
        case "w:p", "a:p":
            guard let paragraph = paragraphs.popLast() else { return }
            let text = paragraph.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return }
            if let row = rows.indices.last, let cell = rows[row].indices.last {
                rows[row][cell] += (rows[row][cell].isEmpty ? "" : " ") + text.replacingOccurrences(of: "\n", with: " ")
            } else {
                lines.append((paragraph.isHeading ? "# " : paragraph.isItem ? "- " : "") + text)
            }
        case "w:tr", "a:tr":
            guard let row = rows.popLast(), row.contains(where: { !$0.isEmpty }) else { return }
            let text = MaterialReader.row(row)
            // 表の中の表は、外側のセルの文にする
            if let outer = rows.indices.last, let cell = rows[outer].indices.last { rows[outer][cell] += " " + text } else { lines.append(text) }
        default: break
        }
    }

    private func append(_ text: String) {
        if let last = paragraphs.indices.last { paragraphs[last].text += text }
    }
}
