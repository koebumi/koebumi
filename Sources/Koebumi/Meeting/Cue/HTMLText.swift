import Foundation

/// HTML から文字だけを取り出す。NSAttributedString の HTML の読み込みは、書かれている画像などを取りに行くので使わない
enum HTMLText {
    /// 中の文字を読まない要素
    private static let hidden: Set<String> = ["script", "style", "head", "template", "noscript", "svg"]
    /// 前後で段落が分かれる要素
    private static let breaks: Set<String> = ["p", "div", "section", "article", "header", "footer", "main", "nav", "aside", "ul", "ol", "table", "blockquote", "pre",
                                              "figure", "dl", "dt", "dd", "form"]

    static func plain(_ html: String) -> String {
        var output = "", text = ""
        /// 表の行を読んでいる間の、セルの文
        var cells: [String]?
        var rest = Substring(html)
        func flush() {
            // HTML の改行と続く空白は、表示では 1 つの空白になる
            let line = decodeEntities(text).split(whereSeparator: \.isWhitespace).joined(separator: " ")
            text = ""
            guard !line.isEmpty else { return }
            guard var row = cells else { return output += line }
            if row.isEmpty { row.append("") }
            row[row.count - 1] += (row[row.count - 1].isEmpty ? "" : " ") + line
            cells = row
        }
        while let open = rest.firstIndex(of: "<") {
            text += rest[..<open]
            rest = rest[open...]
            if rest.hasPrefix("<!--") {
                rest = rest.range(of: "-->").map { rest[$0.upperBound...] } ?? ""
                continue
            }
            let after = rest.dropFirst()
            // 「a < b」のような、タグではない記号
            guard let head = after.first, (head.isASCII && head.isLetter) || "/!?".contains(head) else {
                text += "<"
                rest = after
                continue
            }
            guard let close = rest.firstIndex(of: ">") else {
                rest = ""
                break
            }
            let isEnd = head == "/"
            let name = after.dropFirst(isEnd ? 1 : 0).prefix { $0.isASCII && ($0.isLetter || $0.isNumber) }.lowercased()
            rest = rest[rest.index(after: close)...]
            if hidden.contains(name), !isEnd {
                let end = rest.range(of: "</" + name, options: .caseInsensitive)
                rest = end.flatMap { rest[$0.upperBound...].firstIndex(of: ">") }.map { rest[rest.index(after: $0)...] } ?? ""
                continue
            }
            let isInRow = cells != nil
            switch name {
            case "br":
                flush()
                if !isInRow { output += "\n" }
            case "li":
                flush()
                if !isInRow { output += isEnd ? "\n" : "\n- " }
            case "h1", "h2", "h3", "h4", "h5", "h6":
                flush()
                if !isInRow { output += isEnd ? "\n\n" : "\n\n# " }
            case "tr":
                flush()
                if let row = cells, row.contains(where: { !$0.isEmpty }) { output += "\n" + MaterialReader.row(row) + "\n" }
                cells = isEnd ? nil : []
            case "td", "th":
                flush()
                if !isEnd { cells?.append("") }
            default:
                guard breaks.contains(name) else { continue }
                flush()
                if !isInRow { output += "\n\n" }
            }
        }
        text += rest
        flush()
        return output
    }

    private static let names = ["amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "nbsp": " ", "yen": "¥", "copy": "©", "reg": "®", "trade": "™",
                                "hellip": "…", "mdash": "—", "ndash": "–", "middot": "·", "bull": "•", "times": "×", "ldquo": "“", "rdquo": "”", "lsquo": "‘",
                                "rsquo": "’", "rarr": "→", "larr": "←"]

    static func decodeEntities(_ text: String) -> String {
        guard text.contains("&") else { return text }
        var output = "", rest = Substring(text)
        while let start = rest.firstIndex(of: "&") {
            output += rest[..<start]
            rest = rest[start...]
            guard let end = rest.prefix(12).firstIndex(of: ";"), let value = decode(rest[rest.index(after: start)..<end]) else {
                output += "&"
                rest = rest.dropFirst()
                continue
            }
            output += value
            rest = rest[rest.index(after: end)...]
        }
        return output + rest
    }

    private static func decode(_ name: Substring) -> String? {
        guard name.hasPrefix("#") else { return names[String(name)] }
        let digits = name.dropFirst()
        let code = digits.first == "x" || digits.first == "X" ? UInt32(digits.dropFirst(), radix: 16) : UInt32(digits)
        return code.flatMap(Unicode.Scalar.init).map { String(Character($0)) }
    }
}
