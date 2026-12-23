import Foundation

/// AI の回答の Markdown を、画面に出すまとまりに分けたもの
enum MarkdownBlock: Equatable {
    case heading(level: Int, String)
    case paragraph(String)
    case list([MarkdownListItem])
    case quote([MarkdownBlock])
    case code(language: String, String)
    case table(MarkdownTable)
    case rule
}

struct MarkdownListItem: Equatable {
    /// 番号付きなら番号、箇条書きなら nil
    var number: Int?
    var blocks: [MarkdownBlock]
}

struct MarkdownTable: Equatable {
    enum Alignment { case leading, center, trailing }
    var header: [String]
    var alignments: [Alignment]
    /// どの行も列の数を header にそろえてある
    var rows: [[String]]

    /// 折り返さずに置いたときの幅（natural）から、合計が total になる列の幅を決める。
    /// 余れば同じだけ広げ、足りなければ、短い列はそのままにして長い列だけを縮める
    static func columnWidths(natural: [CGFloat], total: CGFloat) -> [CGFloat] {
        guard !natural.isEmpty else { return [] }
        let sum = natural.reduce(0, +)
        if sum <= total { return natural.map { $0 + (total - sum) / CGFloat(natural.count) } }
        var widths = natural
        var left = total
        var long = Set(natural.indices)
        while !long.isEmpty {
            let share = left / CGFloat(long.count)
            let short = long.filter { natural[$0] <= share }
            if short.isEmpty {
                for i in long { widths[i] = share }
                break
            }
            left -= short.reduce(0) { $0 + natural[$1] }
            long.subtract(short)
        }
        return widths
    }
}

/// Markdown をまとまりに分ける。文字の装飾（太字・リンクなど）は MarkdownInline で扱う。
/// isStreaming は、回答が届いている途中のとき。末尾の書きかけの記号（# や | など）を、続きが届くまで出さない
struct MarkdownParser {
    private var isStreaming: Bool
    /// 引用や箇条書きの入れ子の深さの上限。モデルの出力なので、異常に深くても落ちないようにする
    private static let maxDepth = 8

    static func parse(_ text: String, isStreaming: Bool = false) -> [MarkdownBlock] {
        var lines = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n").components(separatedBy: "\n")
        for i in lines.indices { lines[i] = expandTabs(lines[i]) }
        return MarkdownParser(isStreaming: isStreaming).blocks(lines, depth: 0, atEnd: true)
    }

    /// atEnd は、この行のまとまりが文全体の末尾まで続いているか
    private func blocks(_ lines: [String], depth: Int, atEnd: Bool) -> [MarkdownBlock] {
        var result: [MarkdownBlock] = []
        var paragraph: [String] = []
        func flush() {
            if !paragraph.isEmpty { result.append(.paragraph(paragraph.joined(separator: "\n"))) }
            paragraph = []
        }

        var i = 0
        while i < lines.count {
            let line = lines[i]
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty {
                flush()
                i += 1
            } else if let fence = Self.fence(line) {
                flush()
                var code: [String] = []
                i += 1
                while i < lines.count, !fence.isClosed(by: lines[i]) {
                    code.append(Self.dropIndent(lines[i], upTo: fence.indent))
                    i += 1
                }
                // 閉じる印がなければ、最後までコードとして扱う
                if i < lines.count {
                    i += 1
                } else if isStreaming, atEnd, let last = code.last?.trimmingCharacters(in: .whitespaces), !last.isEmpty, last.allSatisfy({ $0 == fence.mark }) {
                    code.removeLast()  // 閉じる印の書きかけ
                }
                while code.last?.trimmingCharacters(in: .whitespaces).isEmpty == true { code.removeLast() }
                result.append(.code(language: fence.language, code.joined(separator: "\n")))
            } else if isStreaming, atEnd, i == lines.count - 1, Self.isUnfinishedMark(trimmed) {
                i += 1
            } else if let heading = Self.heading(trimmed) {
                flush()
                result.append(heading)
                i += 1
            } else if Self.isRule(trimmed) {
                flush()
                result.append(.rule)
                i += 1
            } else if trimmed.hasPrefix(">"), depth < Self.maxDepth {
                flush()
                var inner: [String] = []
                while i < lines.count, case let l = lines[i].trimmingCharacters(in: .whitespaces), l.hasPrefix(">") {
                    let body = l.dropFirst()
                    inner.append(String(body.first == " " ? body.dropFirst() : body))
                    i += 1
                }
                let quoted = blocks(inner, depth: depth + 1, atEnd: atEnd && i == lines.count)
                if !quoted.isEmpty { result.append(.quote(quoted)) }
            } else if let (table, next) = table(lines, from: i, atEnd: atEnd) {
                flush()
                result.append(.table(table))
                i = next
            } else if Self.listMarker(line) != nil, depth < Self.maxDepth {
                flush()
                let (items, next) = list(lines, from: i, depth: depth, atEnd: atEnd)
                result.append(.list(items))
                i = next
            } else {
                paragraph.append(trimmed)
                i += 1
            }
        }
        flush()
        return result
    }

    // MARK: - 箇条書き

    private struct ListMarker {
        var indent: Int
        var number: Int?
        /// 記号と空白を除いた、本文の始まり（字の数）
        var content: Int
    }

    private static func listMarker(_ line: String) -> ListMarker? {
        let indent = line.prefix { $0 == " " }.count
        let body = line.dropFirst(indent)
        guard let first = body.first else { return nil }
        var width: Int
        var number: Int?
        if "-*+•".contains(first) {
            width = 1
        } else {
            let digits = body.prefix { $0.isASCII && $0.isNumber }
            guard (1...9).contains(digits.count), let mark = body.dropFirst(digits.count).first, mark == "." || mark == ")" else { return nil }
            width = digits.count + 1
            number = Int(digits)
        }
        let rest = body.dropFirst(width)
        guard rest.isEmpty || rest.first == " " else { return nil }
        width += min(rest.prefix { $0 == " " }.count, 4)
        return ListMarker(indent: indent, number: number, content: indent + width)
    }

    /// 同じ深さの項目を集める。字下げの深さは厳密に求めず、記号より 2 字以上深い記号は入れ子とみなす（モデルは 2〜4 字でばらつく）
    private func list(_ lines: [String], from start: Int, depth: Int, atEnd: Bool) -> ([MarkdownListItem], Int) {
        let base = Self.listMarker(lines[start])!
        var items: [MarkdownListItem] = []
        var number = base.number
        var i = start
        while i < lines.count, let marker = Self.listMarker(lines[i]), marker.indent < base.indent + 2,
              (marker.number == nil) == (base.number == nil), !Self.isRule(lines[i].trimmingCharacters(in: .whitespaces)) {
            var inner = [String(lines[i].dropFirst(marker.content))]
            var fence = Self.fence(inner[0])
            i += 1
            while i < lines.count {
                let line = lines[i]
                let indent = line.prefix { $0 == " " }.count
                let blank = indent == line.count
                if let open = fence {
                    // コードの中では、空行も記号も項目の終わりとみなさない
                    if open.isClosed(by: line) { fence = nil }
                } else if blank {
                    // 空行の後は、字下げした行だけが同じ項目に続く
                    guard let next = lines[(i + 1)...].first(where: { !$0.allSatisfy { $0 == " " } }),
                          next.prefix(while: { $0 == " " }).count >= base.indent + 2 else { break }
                } else if indent < base.indent + 2, Self.startsBlock(line) || lines[i - 1].allSatisfy({ $0 == " " }) {
                    break
                } else {
                    fence = Self.fence(line)
                }
                inner.append(Self.dropIndent(line, upTo: marker.content))
                i += 1
            }
            items.append(MarkdownListItem(number: number, blocks: blocks(inner, depth: depth + 1, atEnd: atEnd && i == lines.count)))
            // すべて「1.」と書かれていても、番号を順に振る
            number = number.map { $0 < Int.max ? $0 + 1 : $0 }
            // 項目の間の空行は、次も同じ種類の項目なら飛ばす
            if let next = lines[i...].firstIndex(where: { !$0.allSatisfy { $0 == " " } }), next > i,
               let following = Self.listMarker(lines[next]), following.indent < base.indent + 2, (following.number == nil) == (base.number == nil) {
                i = next
            }
        }
        return (items, i)
    }

    /// 段落の続きではなく、新しいまとまりを始める行か
    private static func startsBlock(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        return listMarker(line) != nil || fence(line) != nil || heading(trimmed) != nil || isRule(trimmed) || trimmed.hasPrefix(">") || trimmed.hasPrefix("|")
    }

    // MARK: - 表

    private func table(_ lines: [String], from start: Int, atEnd: Bool) -> (MarkdownTable, Int)? {
        guard lines[start].contains("|") else { return nil }
        let header = Self.cells(lines[start])
        let alignments: [MarkdownTable.Alignment]
        if start + 1 < lines.count, let found = Self.alignments(lines[start + 1]), found.count == header.count {
            alignments = found
        } else if isStreaming, atEnd, lines[start].hasPrefix("|"),
                  start + 1 == lines.count || (start + 2 == lines.count && lines[start + 1].allSatisfy { "|:- ".contains($0) }) {
            // 見出しの行まで届いた。区切りの行が届くまでの間も表として出し、段落から表に変わって見えないようにする
            return (MarkdownTable(header: header, alignments: header.map { _ in .leading }, rows: []), lines.count)
        } else {
            return nil
        }
        var rows: [[String]] = []
        var i = start + 2
        while i < lines.count, lines[i].contains("|") {
            let row = Self.cells(lines[i])
            if !(isStreaming && atEnd && i == lines.count - 1 && row.allSatisfy(\.isEmpty)) {
                rows.append((0..<header.count).map { $0 < row.count ? row[$0] : "" })
            }
            i += 1
        }
        return (MarkdownTable(header: header, alignments: alignments, rows: rows), i)
    }

    /// 行を | で分ける。\| とコード（`a|b`）の中の | では分けない
    private static func cells(_ line: String) -> [String] {
        var cells: [String] = []
        var cell = ""
        var inCode = false, escaped = false
        for c in line.trimmingCharacters(in: .whitespaces) {
            if escaped {
                cell += c == "|" ? "|" : "\\\(c)"
                escaped = false
            } else if c == "\\" {
                escaped = true
            } else if c == "|", !inCode {
                cells.append(cell)
                cell = ""
            } else {
                if c == "`" { inCode.toggle() }
                cell.append(c)
            }
        }
        if escaped { cell += "\\" }
        // 両端の | の外側は列に数えない
        if cells.first?.trimmingCharacters(in: .whitespaces).isEmpty == true { cells.removeFirst() }
        if !cell.trimmingCharacters(in: .whitespaces).isEmpty || cells.isEmpty { cells.append(cell) }
        return cells.map { $0.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "<br ?/?>", with: "\n", options: .regularExpression) }
    }

    /// 見出しの下の区切り（|---|:--:|）なら、列ごとのそろえ方
    private static func alignments(_ line: String) -> [MarkdownTable.Alignment]? {
        guard line.contains("-"), line.allSatisfy({ "|:- ".contains($0) }) else { return nil }
        var result: [MarkdownTable.Alignment] = []
        for cell in cells(line) {
            guard cell.range(of: "^:?-+:?$", options: .regularExpression) != nil else { return nil }
            result.append(cell.hasSuffix(":") ? (cell.hasPrefix(":") ? .center : .trailing) : .leading)
        }
        return result
    }

    // MARK: - 行の種類

    private struct Fence {
        var mark: Character
        var count: Int
        var indent: Int
        var language: String

        func isClosed(by line: String) -> Bool {
            let t = line.trimmingCharacters(in: .whitespaces)
            return t.count >= count && t.allSatisfy { $0 == mark }
        }
    }

    private static func fence(_ line: String) -> Fence? {
        let indent = line.prefix { $0 == " " }.count
        let body = line.dropFirst(indent)
        guard let mark = body.first, mark == "`" || mark == "~" else { return nil }
        let count = body.prefix { $0 == mark }.count
        let info = body.dropFirst(count).trimmingCharacters(in: .whitespaces)
        guard count >= 3, !info.contains("`") else { return nil }
        return Fence(mark: mark, count: count, indent: indent, language: info.split(separator: " ").first.map(String.init) ?? "")
    }

    private static func heading(_ line: String) -> MarkdownBlock? {
        let level = line.prefix { $0 == "#" }.count
        guard (1...6).contains(level), line.dropFirst(level).first == " " else { return nil }
        let text = line.dropFirst(level).trimmingCharacters(in: .whitespaces)
            .replacingOccurrences(of: "( +|^)#+$", with: "", options: .regularExpression)
        return text.isEmpty ? nil : .heading(level: level, text)
    }

    private static func isRule(_ line: String) -> Bool {
        let marks = line.filter { $0 != " " }
        guard let first = marks.first, "-*_".contains(first) else { return false }
        return marks.count >= 3 && marks.allSatisfy { $0 == first }
    }

    /// 続きが届くまで何になるか分からない記号だけの行
    private static func isUnfinishedMark(_ line: String) -> Bool {
        line.range(of: #"^(#{1,6}|-{1,2}|\*{1,3}|_{1,3}|\+|`{1,2}|~{1,2}|\||>|\d{1,9}[.)]?)$"#, options: .regularExpression) != nil
    }

    private static func dropIndent(_ line: String, upTo count: Int) -> String {
        String(line.dropFirst(min(count, line.prefix { $0 == " " }.count)))
    }

    /// 行頭のタブを空白 4 つにする
    private static func expandTabs(_ line: String) -> String {
        let indent = line.prefix { $0 == " " || $0 == "\t" }
        guard indent.contains("\t") else { return line }
        return indent.replacingOccurrences(of: "\t", with: "    ") + line.dropFirst(indent.count)
    }
}

/// 1 つのまとまりの中の、文字の装飾（太字・斜体・コード・リンク）
enum MarkdownInline {
    /// isStreaming なら、末尾の閉じていない ** と ` を閉じたものとして読む（続きが届くまで記号が見えないように）
    static func attributed(_ text: String, isStreaming: Bool = false) -> AttributedString {
        let text = isStreaming ? closing(text) : text
        // 本文にない私用領域の文字を目印にする（markingBold）
        guard let mark = (0xE000...0xE0FF).lazy.compactMap(UnicodeScalar.init).first(where: { !text.unicodeScalars.contains($0) }).map(Character.init) else {
            return sanitized(parse(text))
        }
        let source = linkingBareURLs(text, with: mark)
        return sanitized(removing(mark, from: parse(markingBold(source, with: mark))))
    }

    /// 目印を除く。見つけるたびに消すと先頭から探し直すことになり、太字の数の 2 乗で時間が増えるので、1 回の走査で作り直す
    private static func removing(_ mark: Character, from text: AttributedString) -> AttributedString {
        let scalar = mark.unicodeScalars.first!
        guard text.unicodeScalars.contains(scalar) else { return text }
        var result = AttributedString()
        for run in text.runs {
            // 目印の後ろに結合文字が続くと 1 つの字になるので、字ではなくスカラーの単位で除く
            var kept = String.UnicodeScalarView()
            kept.append(contentsOf: text.unicodeScalars[run.range].lazy.filter { $0 != scalar })
            if !kept.isEmpty { result.append(AttributedString(String(kept), attributes: run.attributes)) }
        }
        return result
    }

    private static func parse(_ text: String) -> AttributedString {
        (try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace,
                                                             failurePolicy: .returnPartiallyParsedIfPossible))) ?? AttributedString(text)
    }

    /// 開いてよいリンクか。AI の出力なので、Web のページだけにする（file: やアプリを開く URL は開かない）
    static func isAllowed(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return false }
        return url.host()?.isEmpty == false
    }

    private static func sanitized(_ text: AttributedString) -> AttributedString {
        var text = text
        for run in text.runs {
            // 画像は読み込まず、代わりの文だけを出す
            text[run.range].imageURL = nil
            guard let url = run.link else { continue }
            if !isAllowed(url) { text[run.range].link = nil }
        }
        return text
    }

    /// 対になる ** の内側に、字とみなされる目印を入れる。Markdown の決まりでは「**「強調」**です」のように、かっこと字に挟まれた ** を
    /// 太字の終わりとみなさず、日本語の文では記号がそのまま見えてしまうため。
    /// 文を ** で切り分けて読むと、外側の * や ~~ の対が切れて見えてしまうので、1 つの文のまま読ませる
    private static func markingBold(_ text: String, with mark: Character) -> String {
        let chars = Array(text)
        var inserts: Set<Int> = []
        for marks in boldMarks(chars) {
            var m = 0
            while m + 1 < marks.count {
                let open = marks[m].start + marks[m].count, close = marks[m + 1].start
                // 開く側のすぐ後ろと、閉じる側のすぐ前には空白がない（2 ** 3 のような式を太字にしない）
                guard open < close, !chars[open].isWhitespace, !chars[close - 1].isWhitespace else {
                    m += 1
                    continue
                }
                inserts.insert(open)
                inserts.insert(close)
                m += 2
            }
        }
        guard !inserts.isEmpty else { return text }
        var result = ""
        for (i, c) in chars.enumerated() {
            if inserts.contains(i) { result.append(mark) }
            result.append(c)
        }
        return result
    }

    // MARK: そのまま書かれた URL

    /// そのまま書かれた URL を <https://…> に直し、リンクにする範囲をここで決める。Markdown の読み取りに任せると、
    /// 空白までのすべて（続く日本語の文も）がリンクになる。[文字](URL) と <URL> は書いた範囲が決まっているので、手を付けない
    private static func linkingBareURLs(_ text: String, with mark: Character) -> String {
        guard text.range(of: "https?://|www\\.", options: [.regularExpression, .caseInsensitive]) != nil else { return text }
        let chars = Array(text)
        let brackets = closingBrackets(chars)
        var result = ""
        var i = 0
        func copy(to end: Int) {
            result += String(chars[i..<end])
            i = end
        }
        while i < chars.count {
            switch chars[i] {
            case "\\":
                // 後ろの URL を <…> に直すと、字だった「\」が印になるので、字として書いておく
                if !isEscape(chars, at: i), i + 1 < chars.count, "hHwW".contains(chars[i + 1]) { result.append("\\") }
                copy(to: isEscape(chars, at: i) ? i + 2 : i + 1)
            case "`":
                let n = run(chars, at: i)
                copy(to: codeEnd(chars, from: i + n, count: n) ?? i + n)
            case "[":
                // リンクとして成り立たない [ ]( ) は、記号も中の URL も文の一部
                copy(to: linkEnd(chars, from: i, brackets) ?? i + 1)
            case "<":
                let end = chars[(i + 1)...].firstIndex { $0.isWhitespace || $0 == "<" || $0 == ">" }
                copy(to: end.map { chars[$0] == ">" ? $0 + 1 : i + 1 } ?? i + 1)
            case "h", "H", "w", "W":
                guard let prefix = urlPrefix(chars, at: i) else {
                    copy(to: i + 1)
                    continue
                }
                let hasScheme = chars[i + prefix - 1] == "/"
                // 語の途中（ahttps:// や、メールアドレスの @www. など）は URL の始まりではない
                let startsHere = i == 0 || !(hasScheme ? isASCIIWord(chars[i - 1]) && !chars[i - 1].isNumber
                    : isASCIIWord(chars[i - 1]) || "/.:@-".contains(chars[i - 1]))
                let end = bareURLEnd(chars, host: i + prefix)
                // 「\_」のような書き方の「\」は、URL に含めない
                var url = "", p = i
                while p < end {
                    if isEscape(chars, at: p) { p += 1 }
                    url.append(chars[p])
                    p += 1
                }
                if startsHere, end > i + prefix, let parsed = URL(string: hasScheme ? url : "http://" + url), isAllowed(parsed) {
                    if hasScheme {
                        result += "<\(url)>"
                    } else {
                        // &amp; のような文字参照は、書かれたとおりに読ませる
                        let shown = url.map { $0.isASCII && !isASCIIWord($0) && $0 != "&" && $0 != ";" ? "\\\($0)" : String($0) }.joined()
                        result += "[\(shown)](<http://\(url.replacingOccurrences(of: "\\", with: "%5C"))>)"
                    }
                    // *https://…* の終わりの印の前が、> や ) のせいで終わりとみなされなくなるのを防ぐ
                    if end < chars.count, "*_~".contains(chars[end]) { result.append(mark) }
                    i = end
                } else {
                    // URL の始まりではないか、どこまでが URL か決められない。記号を文字参照にして、Markdown の読み取りにもリンクにさせない
                    result += hasScheme ? String(chars[i..<(i + prefix - 3)]) + "&#58;//" : String(chars[i..<(i + prefix - 1)]) + "&#46;"
                    i += prefix
                }
            default:
                copy(to: i + 1)
            }
        }
        return result
    }

    /// https:// か http:// か www. で始まっていれば、その長さ
    private static func urlPrefix(_ chars: [Character], at i: Int) -> Int? {
        let head = String(chars[i..<min(chars.count, i + 8)]).lowercased()
        return ["https://", "http://", "www."].first { head.hasPrefix($0) }?.count
    }

    /// そのまま書かれた URL の終わり。host は https:// の後ろの位置。
    /// 題名と文の続きを見分けられないときは、違うページを開くより、確実な所まで戻す。
    ///
    /// まず候補の範囲を決める。空白・引用符・句読点・日本語のかっこ・対になっていない閉じかっこ・** ・~~ ・次の URL の手前まで。
    /// ただし、…/web/2020/https://example.com のように / か = の直後にある URL は、外の URL の一部。
    /// 候補の最初の日本語（_(…) の中は除く）を見て、次のように決める:
    /// a. ドメインに続く日本語の前で切る（https://example.com参照）
    /// b. / ? & = # _ - などの区切りの直後から始まり、ひらがながなければ、候補の全体が URL（…/wiki/第2次世界大戦）
    /// c. 区切りの直後から始まり、ひらがながあれば、題名（君をのせて）か文の続き（富士山を参照）か決められないので、
    ///    直前の / まで戻す。? や # の後ろなら、その前まで。_ や - では止めない（…/Foo_東京の を …/Foo にすると別のページになる）
    /// d. 半角の英数字などの直後のひらがなは文の続きなので、その前で切る（…/aをご覧ください → …/a）
    /// e. 半角の英数字などの直後の漢字・カタカナは決められないので、c と同じ所まで戻す（…/wiki/JR東日本 → …/wiki/）
    /// f. _(…) と閉じていれば、中にひらがながあっても URL の一部で、直後に日本語が続けばそこで終わる（…/桜_(2020年の曲)を参照）。
    ///    ほかの ( は、閉じていないか、中に日本語があれば、その前で切る（…/report(PDF形式) → …/report）
    ///
    /// ☆ や → などの記号が日本語の直後にあるか、「！」「？」「〜」の後ろにも日本語が続くときも、題名（ラブ★コン）か決められないので戻す
    private static func bareURLEnd(_ chars: [Character], host: Int) -> Int {
        var p = host
        var slash: Int?, query: Int?, fragment: Int?
        var open: [(at: Int, close: Character, isTitle: Bool, hasJapanese: Bool)] = []
        /// かっこの外にある最初の日本語と、決められないときに戻る所
        var first: (at: Int, safe: Int)?
        var hasHiragana = false, isCut = false
        func isJapanese(at i: Int) -> Bool { i < chars.count && isJapaneseLetter(chars[i]) }

        scan: while p < chars.count {
            let escaped = isEscape(chars, at: p)
            let at = p
            if escaped { p += 1 }
            let c = chars[p]
            let inPath = slash != nil || query != nil || fragment != nil
            let previous = chars[at - 1]
            if c.isWhitespace || "<>\"`".contains(c) {
                p = at
                break
            }
            if !escaped, "*~'".contains(c), p + 1 < chars.count {
                if c != "'", chars[p + 1] == c { break }
                // 囲みの終わり（*https://…/a*です）
                if previous != "/", isJapanese(at: p + 1) { break }
            }
            if c == "h" || c == "H", let scheme = urlPrefix(chars, at: p) {
                guard inPath, open.isEmpty, first == nil, previous == "/" || previous == "=" else { break }
                p += scheme
                continue
            }
            if c.isASCII {
                switch c {
                case "(", "[":
                    open.append((at, c == "(" ? ")" : "]", c == "(" && previous == "_", false))
                case ")", "]":
                    guard let last = open.last, last.close == c else {
                        p = at
                        break scan
                    }
                    if last.hasJapanese, !open.contains(where: \.isTitle) {
                        p = open[0].at
                        isCut = true
                        break scan
                    }
                    open.removeLast()
                    if last.hasJapanese, !open.isEmpty { open[open.count - 1].hasJapanese = true }
                    if last.isTitle, open.isEmpty, isJapanese(at: p + 1) {
                        p += 1
                        break scan
                    }
                case "/": if query == nil, fragment == nil { slash = p + 1 }
                case "?": if query == nil, fragment == nil { query = p }
                case "#": if fragment == nil { fragment = p }
                default: break
                }
                p += 1
                continue
            }
            guard c.isLetter || c.isNumber || c == "・" else {
                if c.isSymbol || ("！？〜".contains(c) && isJapanese(at: p + 1)), isJapanese(at: p - 1), open.isEmpty, let first { return first.safe }
                break
            }
            // é やキリル文字などは、日本語の文の続きではない
            guard isJapaneseLetter(c) || c == "・" else {
                p += 1
                continue
            }
            guard inPath else {
                // 日本語のドメイン（例え.jp）は、点で区切られているときだけ
                var end = p
                while isJapanese(at: end) || (end < chars.count && chars[end] == "・") { end += 1 }
                guard p == host || previous == ".", end < chars.count, chars[end] == "." else { break }
                p = end
                continue
            }
            if open.isEmpty {
                if first == nil { first = (p, fragment ?? query ?? slash ?? p) }
                if isHiragana(c) { hasHiragana = true }
            } else {
                open[open.count - 1].hasJapanese = true
            }
            p += 1
        }
        if !isCut, let unclosed = open.first { p = unclosed.at }
        p = trimmingEnd(chars, p, host: host)

        guard let first, first.at < p else { return p }
        if "/?&=#_-:+@~".contains(chars[first.at - 1]) { return hasHiragana ? first.safe : p }
        return isHiragana(chars[first.at]) ? trimmingEnd(chars, first.at, host: host) : first.safe
    }

    /// 文の句読点や、中身のない開きかっこは、URL の終わりに含めない
    private static func trimmingEnd(_ chars: [Character], _ end: Int, host: Int) -> Int {
        var p = end
        while p > host, "?!.,:;*_~'([・".contains(chars[p - 1]) {
            p -= 1
            if p > host, isEscape(chars, at: p - 1) { p -= 1 }
        }
        return p
    }

    /// 次の記号を、Markdown の印ではなく字として書くための「\」か
    private static func isEscape(_ chars: [Character], at i: Int) -> Bool {
        chars[i] == "\\" && i + 1 < chars.count && chars[i + 1].isASCII && (chars[i + 1].isPunctuation || chars[i + 1].isSymbol)
    }

    /// 漢字・かな・全角の英数字など（é やキリル文字などは含まない）
    private static func isJapaneseLetter(_ c: Character) -> Bool {
        (c.isLetter || c.isNumber) && c.unicodeScalars.first!.value >= 0x2000
    }
    private static func isASCIIWord(_ c: Character) -> Bool { c.isASCII && (c.isLetter || c.isNumber) }
    private static func isHiragana(_ c: Character) -> Bool { c.unicodeScalars.first.map { (0x3041...0x309F).contains($0.value) } ?? false }

    /// コードとリンク先の外にある ** と *** の位置。対はまたがないので、外の文（最初の要素）と、リンクの文字ごとに分ける
    private static func boldMarks(_ chars: [Character]) -> [[(start: Int, count: Int)]] {
        let brackets = closingBrackets(chars)
        var groups: [[(start: Int, count: Int)]] = [[]]
        /// 今いるリンク（外から内の順）。close は ] の位置、end は ) の後ろ
        var inside: [(group: Int, close: Int, end: Int)] = []
        var i = 0
        while i < chars.count {
            if let link = inside.last, i >= link.close {
                inside.removeLast()
                i = max(i, link.end)
                continue
            }
            switch chars[i] {
            case "\\":
                i += 2
            case "`":
                let n = run(chars, at: i)
                i = codeEnd(chars, from: i + n, count: n) ?? i + n
            case "[":
                if let end = linkEnd(chars, from: i, brackets), let close = brackets[i] {
                    inside.append((groups.count, close, end))
                    groups.append([])
                }
                i += 1
            case "*":
                let n = run(chars, at: i)
                if n == 2 || n == 3 { groups[inside.last?.group ?? 0].append((i, n)) }
                i += n
            default:
                i += 1
            }
        }
        return groups
    }

    private static func run(_ chars: [Character], at start: Int) -> Int {
        var end = start
        while end < chars.count, chars[end] == chars[start] { end += 1 }
        return end - start
    }

    private static func codeEnd(_ chars: [Character], from start: Int, count: Int) -> Int? {
        var i = start
        while i < chars.count {
            guard chars[i] == "`" else {
                i += 1
                continue
            }
            let n = run(chars, at: i)
            i += n
            if n == count { return i }
        }
        return nil
    }

    /// start の [ から [文字](URL) か [文字](URL "題名") が始まっていれば、その終わり。
    /// [注](詳しくは https://…) のように、URL に空白があるものはリンクではない
    private static func linkEnd(_ chars: [Character], from start: Int, _ brackets: [Int?]) -> Int? {
        guard let close = brackets[start], close + 1 < chars.count, chars[close + 1] == "(", let last = brackets[close + 1] ?? nil else { return nil }
        var i = close + 2
        func isSpace(_ c: Character) -> Bool { c.isASCII && c.isWhitespace }
        func skipSpaces() { while i < chars.count, isSpace(chars[i]) { i += 1 } }
        skipSpaces()
        if i < last, chars[i] == "<" {
            i += 1
            while i < chars.count, chars[i] != ">" {
                if chars[i] == "<" || chars[i].isNewline { return nil }
                i += chars[i] == "\\" ? 2 : 1
            }
            i += 1
        } else {
            var depth = 0
            while i < chars.count, !isSpace(chars[i]) {
                if chars[i] == "(" { depth += 1 }
                if chars[i] == ")" {
                    if depth == 0 { return i + 1 }
                    depth -= 1
                }
                // Markdown の読み取りと同じ上限。[a]([a]([a](… を何度も終わりまで読まない
                if depth > 32 { return nil }
                i += isEscape(chars, at: i) ? 2 : 1
            }
        }
        let gap = i
        skipSpaces()
        if i > gap, i < chars.count, let quote = ["\"": "\"", "'": "'", "(": ")"][chars[i]] as Character? {
            i += 1
            while i < chars.count, chars[i] != quote { i += chars[i] == "\\" ? 2 : 1 }
            i += 1
            skipSpaces()
        }
        return i < chars.count && chars[i] == ")" ? i + 1 : nil
    }

    /// [ と ( の位置ごとの、対になる閉じかっこの位置（…/Foo_(bar) のように、中にもかっこがあることがある）。
    /// 1 つずつ探すと、閉じていないかっこの数だけ終わりまで読み直すので、先に 1 回の走査で調べておく
    private static func closingBrackets(_ chars: [Character]) -> [Int?] {
        var result = [Int?](repeating: nil, count: chars.count)
        var squares: [Int] = [], rounds: [Int] = []
        var i = 0
        while i < chars.count {
            switch chars[i] {
            case "\\": i += 1
            case "[": squares.append(i)
            case "(": rounds.append(i)
            case "]": if let open = squares.popLast() { result[open] = i }
            case ")": if let open = rounds.popLast() { result[open] = i }
            default: break
            }
            i += 1
        }
        return result
    }

    /// 届いている途中の文の、閉じていない印を閉じる
    static func closing(_ text: String) -> String {
        var chars = Array(text)
        // 書きかけのリンク（[名前](https://…）は、リンク先が届ききるまで名前だけを出す
        let brackets = closingBrackets(chars)
        if let open = chars.lastIndex(of: "["), let close = brackets[open],
           close + 1 < chars.count, chars[close + 1] == "(", brackets[close + 1] == nil {
            chars = Array(chars[..<open]) + Array(chars[(open + 1)..<close])
        }
        var i = 0
        while i < chars.count {
            if chars[i] == "`" {
                let n = run(chars, at: i)
                guard let end = codeEnd(chars, from: i + n, count: n) else {
                    if i + n == chars.count { return String(chars[..<i]) }
                    return String(chars) + String(repeating: "`", count: n)
                }
                i = end
            } else {
                i += chars[i] == "\\" ? 2 : 1
            }
        }
        let marks = boldMarks(chars)[0]
        // *** を閉じる印が、2 つ目まで届いた
        if marks.count % 2 == 0, let last = marks.last, last.count == 2, last.start + 2 == chars.count, marks[marks.count - 2].count == 3 {
            return String(chars) + "*"
        }
        if marks.count % 2 == 1, let last = marks.last {
            let end = last.start + last.count
            if end == chars.count { return String(chars[..<last.start]) }
            if !chars[end].isWhitespace {
                while chars.last?.isWhitespace == true { chars.removeLast() }
                // 閉じる印が途中まで届いていれば、残りだけを足す
                let arrived = chars.reversed().prefix { $0 == "*" }.count
                return String(chars) + String(repeating: "*", count: max(0, last.count - arrived))
            }
        }
        return String(chars)
    }
}
