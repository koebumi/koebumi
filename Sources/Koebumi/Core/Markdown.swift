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
        let source = linkingBareURLs(isStreaming ? closing(text) : text)
        // 本文にない私用領域の文字を目印にする（markingBold）
        guard let mark = (0xE000...0xE0FF).lazy.compactMap(UnicodeScalar.init).first(where: { !source.unicodeScalars.contains($0) }).map(Character.init) else {
            return sanitized(parse(source))
        }
        var result = parse(markingBold(source, with: mark))
        while let range = result.range(of: String(mark)) { result.removeSubrange(range) }
        return sanitized(result)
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
        let marks = boldMarks(chars)
        var inserts: Set<Int> = []
        var m = 0
        while m + 1 < marks.count {
            let open = marks[m], close = marks[m + 1]
            // 開く側のすぐ後ろと、閉じる側のすぐ前には空白がない（2 ** 3 のような式を太字にしない）
            guard open + 2 < close, !chars[open + 2].isWhitespace, !chars[close - 1].isWhitespace else {
                m += 1
                continue
            }
            inserts.insert(open + 2)
            inserts.insert(close)
            m += 2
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
    private static func linkingBareURLs(_ text: String) -> String {
        guard text.range(of: "https?://|www\\.", options: [.regularExpression, .caseInsensitive]) != nil else { return text }
        let chars = Array(text)
        var result = ""
        var i = 0
        func copy(to end: Int) {
            result += String(chars[i..<end])
            i = end
        }
        while i < chars.count {
            switch chars[i] {
            case "\\":
                copy(to: min(chars.count, i + 2))
            case "`":
                let n = run(chars, at: i)
                copy(to: codeEnd(chars, from: i + n, count: n) ?? i + n)
            case "[":
                copy(to: linkEnd(chars, from: i) ?? i + 1)
            case "<":
                let end = chars[(i + 1)...].firstIndex { $0.isWhitespace || $0 == "<" || $0 == ">" }
                copy(to: end.map { chars[$0] == ">" ? $0 + 1 : i + 1 } ?? i + 1)
            case "h", "H", "w", "W":
                guard i == 0 || !isASCIIWord(chars[i - 1]), let prefix = urlPrefix(chars, at: i) else {
                    copy(to: i + 1)
                    continue
                }
                let hasScheme = chars[i + prefix - 1] == "/"
                if !hasScheme, i > 0, "/.:@-_".contains(chars[i - 1]) {
                    copy(to: i + 1)
                    continue
                }
                let end = bareURLEnd(chars, host: i + prefix)
                let url = String(chars[i..<end])
                if end > i + prefix, let parsed = URL(string: hasScheme ? url : "http://" + url), isAllowed(parsed) {
                    if hasScheme {
                        result += "<\(url)>"
                    } else {
                        let shown = url.map { $0.isASCII && !isASCIIWord($0) ? "\\\($0)" : String($0) }.joined()
                        result += "[\(shown)](<http://\(url)>)"
                    }
                    i = end
                } else {
                    // どこまでが URL か決められない。記号を文字参照にして、Markdown の読み取りにもリンクにさせない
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
    ///
    /// 空白・引用符・句読点・日本語のかっこ・対になっていない閉じかっこで切る。日本語の字は次のように決める:
    /// 1. パスの区切り（/ や = など）の直後から始まり、ひらがながなければ URL の一部（…/wiki/富士山）
    /// 2. 「_(曖昧さ回避)」のようにかっこで閉じているか、後ろが空白と「を」なら、ひらがながあっても URL の一部
    ///    （「…/となりのトトロ を参照」。文の続きなら「を」の前に空白は来ない）
    /// 3. 最初のひらがなが「を」「です」「でした」なら、その前まで（…/富士山を参照 → …/富士山）
    /// 4. それ以外は、題名（魔女の宅急便）と文の続き（富士山の説明）を見分けられない。違う項目を開かないよう、その日本語の前で切る
    /// 5. 半角の英数字の直後に続く日本語は、文の続きとみなしてその前で切る（…/aをご覧ください → …/a）
    private static func bareURLEnd(_ chars: [Character], host: Int) -> Int {
        var p = host
        var inPath = false
        var brackets: [Character] = []
        scan: while p < chars.count {
            let c = chars[p]
            if c.isWhitespace || "<>\"`".contains(c) { break }
            if c == "*" || c == "~", p + 1 < chars.count, chars[p + 1] == c { break }
            if c.isASCII {
                switch c {
                case "(": brackets.append(")")
                case "[": brackets.append("]")
                case ")", "]":
                    guard brackets.last == c else { break scan }
                    brackets.removeLast()
                case "/", "?", "#": inPath = true
                default: break
                }
                p += 1
                continue
            }
            var end = p
            while end < chars.count, !chars[end].isASCII, chars[end].isLetter || chars[end].isNumber || chars[end] == "・" { end += 1 }
            guard end > p else { break }
            let word = chars[p..<end]
            let next = end < chars.count ? chars[end] : nil
            let previous = chars[p - 1]
            // 日本語のドメイン（例え.jp）は、点で区切られているときだけ
            guard inPath else {
                guard p == host || previous == ".", next == "." else { break }
                p = end
                continue
            }
            // é やキリル文字などは、日本語の文の続きではない
            if word.allSatisfy({ $0.unicodeScalars.allSatisfy { $0.value < 0x2000 } }) {
                p = end
                continue
            }
            if isASCIIWord(previous) || previous == "*" || previous == "~" { break }
            let bracketed = previous == "(" && p >= 2 && chars[p - 2] == "_"
            if previous == "(", !bracketed { break }
            let spacedParticle = next?.isWhitespace == true && end + 1 < chars.count && chars[end + 1] == "を"
            guard let kana = word.firstIndex(where: isHiragana), !(bracketed && next == ")"), !spacedParticle else {
                p = end
                continue
            }
            let rest = String(chars[kana..<end])
            if ["を", "です", "でした"].contains(where: rest.hasPrefix) { p = kana }
            break
        }
        // 文の句読点や、中身のない開きかっこは含めない
        while p > host, "?!.,:;*_~'([".contains(chars[p - 1]) { p -= 1 }
        return p
    }

    private static func isASCIIWord(_ c: Character) -> Bool { c.isASCII && (c.isLetter || c.isNumber) }
    private static func isHiragana(_ c: Character) -> Bool { c.unicodeScalars.first.map { (0x3041...0x309F).contains($0.value) } ?? false }

    /// コードとリンク先の外にある ** の位置。*** は太字の斜体なので、Markdown の読み取りに任せる
    private static func boldMarks(_ chars: [Character]) -> [Int] {
        var marks: [Int] = []
        var i = 0
        while i < chars.count {
            switch chars[i] {
            case "\\":
                i += 2
            case "`":
                let n = run(chars, at: i)
                i = codeEnd(chars, from: i + n, count: n) ?? i + n
            case "[":
                // リンクの文字の中の ** で分けると、リンクが途中で切れる
                i = linkEnd(chars, from: i) ?? i + 1
            case "*":
                let n = run(chars, at: i)
                if n == 2 { marks.append(i) }
                i += n
            default:
                i += 1
            }
        }
        return marks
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

    private static func linkEnd(_ chars: [Character], from start: Int) -> Int? {
        guard let close = closingBracket(chars, from: start), close + 1 < chars.count, chars[close + 1] == "(",
              let end = closingBracket(chars, from: close + 1) else { return nil }
        return end + 1
    }

    /// start のかっこと対になる閉じかっこ（…/Foo_(bar) のように、中にもかっこがあることがある）
    private static func closingBracket(_ chars: [Character], from start: Int) -> Int? {
        let open = chars[start], close: Character = open == "[" ? "]" : ")"
        var depth = 0, i = start
        while i < chars.count {
            if chars[i] == "\\" {
                i += 2
                continue
            }
            if chars[i] == open { depth += 1 }
            if chars[i] == close {
                depth -= 1
                if depth == 0 { return i }
            }
            i += 1
        }
        return nil
    }

    /// 届いている途中の文の、閉じていない印を閉じる
    static func closing(_ text: String) -> String {
        var chars = Array(text)
        // 書きかけのリンク（[名前](https://…）は、リンク先が届ききるまで名前だけを出す
        if let open = chars.lastIndex(of: "["), linkEnd(chars, from: open) == nil,
           let close = chars[open...].firstIndex(of: "]"), close + 1 < chars.count, chars[close + 1] == "(" {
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
        let marks = boldMarks(chars)
        if marks.count % 2 == 1, let last = marks.last {
            if last + 2 == chars.count { return String(chars[..<last]) }
            if chars.last == "*" { return String(chars) + "*" }
            if !chars[last + 2].isWhitespace {
                while chars.last?.isWhitespace == true { chars.removeLast() }
                return String(chars) + "**"
            }
        }
        return String(chars)
    }
}
