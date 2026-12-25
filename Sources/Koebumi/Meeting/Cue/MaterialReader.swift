import AppKit
import Foundation
import PDFKit

/// 資料のファイルから、文字だけを取り出す。
/// ファイルは信頼できないデータとして扱う。大きさ・展開後の量・ページ数・文字数に上限を付け、書かれているリンクや画像は読みに行かない
enum MaterialReader {
    static let extensions = ["md", "markdown", "txt", "csv", "html", "htm", "rtf", "docx", "pdf", "pptx"]

    /// ファイルの大きさの上限（バイト）
    static let maxBytes = 50_000_000
    /// docx と pptx から読む分の、展開した後の合計の上限（バイト）
    static let maxExpanded = 60_000_000
    /// PDF のページと、pptx のスライドの上限
    static let maxPages = 500
    /// 1 つの資料の文字数の上限。合計の上限（10 万トークン）を大きく超えるものを、最後まで処理しない
    static let maxCharacters = 400_000

    enum Problem: LocalizedError, Equatable, Codable, Sendable {
        case missing, notFile, unsupported(String), tooLarge, tooManyPages, tooLong, tooHeavy, timedOut, notStarted, notReadable, broken, locked, empty, emptyPDF

        var errorDescription: String? {
            let formats = "md, txt, csv, html, rtf, docx, pdf, pptx"
            switch self {
            case .missing: return t("見つかりません。消したか、名前や場所を変えた可能性があります", "Not found. It may have been deleted, renamed or moved")
            case .notFile: return t("ファイルではないので読めません", "This isn’t a file")
            case .unsupported(let ext):
                return ext.isEmpty ? t("種類が分からないので読めません（\(formats)）", "Unknown file type (\(formats))") : t(".\(ext) は読めません（\(formats)）", "Can’t read .\(ext) files (\(formats))")
            case .tooLarge: return t("大きすぎます（\(maxBytes / 1_000_000) MB まで）", "Too large (up to \(maxBytes / 1_000_000) MB)")
            case .tooManyPages: return t("ページが多すぎます（\(maxPages) ページまで）", "Too many pages (up to \(maxPages))")
            case .tooLong: return t("文字が多すぎます（資料は合計で\(MaterialsSize.characters(CueMaterials.limit))まで）", "Too much text (up to \(MaterialsSize.characters(CueMaterials.limit)) for all documents)")
            // iCloud やネットワークから届くのを待って終わらないこともあるので、中身のせいとは言わない
            case .timedOut: return t("\(Int(MaterialProcess.timeLimit)) 秒で読み終わりませんでした。iCloud やネットワークにある資料は、この Mac に写してから足してください",
                                     "Couldn’t finish reading it in \(Int(MaterialProcess.timeLimit)) seconds. If it’s in iCloud or on a network drive, copy it to this Mac first")
            case .notStarted: return t("読む準備ができませんでした。もう一度試してください", "Couldn’t start reading it. Try again")
            case .notReadable: return t("読む権限がありません", "You don’t have permission to read it")
            case .tooHeavy: return t("中身が複雑すぎて、読むのを途中でやめました", "Stopped reading it because its contents are too complex")
            case .broken: return t("壊れているか、中身の形式が違うので読めません", "Can’t read it. The file is damaged or in another format")
            case .locked: return t("パスワードがかかっているので読めません", "Can’t read it because it’s password-protected")
            case .empty: return t("文字がありません", "No text in it")
            case .emptyPDF: return t("文字がありません（画像だけの PDF は読めません）", "No text in it (image-only PDFs can’t be read)")
            }
        }

        /// ファイルが同じでも、次に読めば読めるかもしれない
        var isTemporary: Bool { [.timedOut, .notStarted, .notReadable, .tooHeavy].contains(self) }
    }

    /// 段落・箇条書き・表の行に分けた中身。時間とメモリを使い切ることがあるので、アプリからは MaterialProcess を通して呼ぶ。
    /// このまま呼ぶのは、開発用のコマンドとテストだけ
    static func blocks(_ url: URL) throws -> [MaterialDocument.Block] {
        let url = url.resolvingSymlinksInPath()
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]) else { throw Problem.missing }
        // パイプや装置を開くと、読み終わらないことがある
        guard values.isRegularFile == true else { throw Problem.notFile }
        let ext = url.pathExtension.lowercased()
        guard extensions.contains(ext) else { throw Problem.unsupported(ext) }
        guard (values.fileSize ?? 0) <= maxBytes else { throw Problem.tooLarge }
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw (error as? CocoaError)?.code == .fileReadNoPermission ? Problem.notReadable : Problem.broken
        }
        let blocks = try blocks(data, ext)
        guard blocks.contains(where: { $0.text.contains { !$0.isWhitespace } }) else { throw ext == "pdf" ? Problem.emptyPDF : Problem.empty }
        guard blocks.reduce(0, { $0 + $1.text.utf16.count }) <= maxCharacters else { throw Problem.tooLong }
        return blocks
    }

    private static func blocks(_ data: Data, _ ext: String) throws -> [MaterialDocument.Block] {
        do {
            switch ext {
            case "pdf": return try pdf(data)
            case "docx": return try OfficeText.word(data, maxExpanded: maxExpanded).flatMap(plain)
            case "pptx":
                return try OfficeText.slides(data, maxExpanded: maxExpanded, maxSlides: maxPages).enumerated().flatMap { index, lines in
                    lines.flatMap(CueMaterials.split).map { MaterialDocument.Block(text: $0, place: .slide(index + 1)) }
                }
            case "rtf":
                guard data.starts(with: Data("{\\rtf".utf8)), let text = NSAttributedString(rtf: data, documentAttributes: nil)?.string else { throw Problem.broken }
                // 画像などがあったところの印は、文字ではない
                return plain(try bounded(text.replacingOccurrences(of: "\u{FFFC}", with: "")))
            case "csv": return csv(try bounded(try decode(data))).map { .init(text: $0 + "\n") }
            case "html", "htm": return plain(HTMLText.plain(try bounded(try decode(data), times: 8)))
            default: return plain(try bounded(try decode(data)))
            }
        } catch let failure as ZipArchive.Failure {
            switch failure {
            // パスワード付きの Office のファイルは、zip ではなく古い形（CFB）に包まれている
            case .broken: throw data.starts(with: [0xD0, 0xCF, 0x11, 0xE0]) ? Problem.locked : Problem.broken
            case .encrypted: throw Problem.locked
            case .tooLarge: throw Problem.tooLarge
            }
        }
    }

    private static func plain(_ text: String) -> [MaterialDocument.Block] { CueMaterials.split(text).map { .init(text: $0) } }

    /// 分ける処理は 1 文字ずつ見るので、長すぎる文はその前に断る。HTML は印の分だけ多めに許す
    private static func bounded(_ text: String, times: Int = 1) throws -> String {
        guard text.utf16.count <= maxCharacters * times else { throw Problem.tooLong }
        return text
    }

    /// BOM の付いた UTF-16、UTF-8、Shift JIS の順に試す
    static func decode(_ data: Data) throws -> String {
        if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]) {
            guard let text = String(data: data, encoding: .utf16) else { throw Problem.broken }
            return text
        }
        // 文字のファイルに NUL は出てこない。画像などの名前を変えたもの
        guard !data.prefix(65_536).contains(0) else { throw Problem.broken }
        let body = data.starts(with: SSEParser.mark) ? data.dropFirst(SSEParser.mark.count) : data
        guard let text = String(data: body, encoding: .utf8) ?? String(data: body, encoding: .shiftJIS) else { throw Problem.broken }
        return text
    }

    /// PDF は、手元で文字を取り出して渡す。ファイルのまま渡すと、ページごとの画像の分だけトークンが増える
    private static func pdf(_ data: Data) throws -> [MaterialDocument.Block] {
        guard let pdf = PDFDocument(data: data) else { throw Problem.broken }
        guard !pdf.isLocked else { throw Problem.locked }
        guard pdf.pageCount <= maxPages else { throw Problem.tooManyPages }
        var blocks: [MaterialDocument.Block] = [], length = 0
        for index in 0..<pdf.pageCount {
            let text = autoreleasepool { pdf.page(at: index)?.string ?? "" }
            length += text.utf16.count
            guard length <= maxCharacters else { throw Problem.tooLong }
            blocks += CueMaterials.split(text).map { .init(text: $0, place: .page(index + 1)) }
        }
        return blocks
    }

    /// 表の 1 行
    static func row(_ cells: [String]) -> String {
        "| " + cells.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.joined(separator: " | ") + " |"
    }

    /// 引用符の中の区切りと改行は、セルの文として読む。区切りは 1 行目に多いもの（カンマ・タブ・セミコロン）
    static func csv(_ text: String) -> [String] {
        let first = text.prefix { !$0.isNewline }
        let separators: [Character] = [",", "\t", ";"]
        let counts = separators.map { separator in first.filter { $0 == separator }.count }
        let separator = separators[counts.firstIndex(of: counts.max() ?? 0) ?? 0]
        var rows: [String] = [], cells: [String] = [], cell = "", isQuoted = false
        func endRow() {
            cells.append(cell)
            if cells.contains(where: { $0.contains { !$0.isWhitespace } }) { rows.append(row(cells)) }
            (cells, cell) = ([], "")
        }
        var index = text.startIndex
        while index < text.endIndex {
            let character = text[index]
            index = text.index(after: index)
            if isQuoted {
                if character != "\"" {
                    cell.append(character.isNewline ? " " : character)
                } else if index < text.endIndex, text[index] == "\"" {
                    cell.append("\"")
                    index = text.index(after: index)
                } else {
                    isQuoted = false
                }
            } else if character == "\"", cell.allSatisfy(\.isWhitespace) {
                (isQuoted, cell) = (true, "")
            } else if character == separator {
                cells.append(cell)
                cell = ""
            } else if character.isNewline {
                endRow()
            } else {
                cell.append(character)
            }
        }
        if !cell.isEmpty || !cells.isEmpty { endRow() }
        return rows
    }
}
