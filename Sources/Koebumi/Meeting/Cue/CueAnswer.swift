import Foundation

/// モデルが書いた答えを、決めた形として読んだもの
struct CueAnswer: Equatable, Sendable {
    enum Kind: String, Sendable { case answer, notInMaterials, notQuestion }
    /// 根拠の行に、資料の番号の代わりに書かれていたもの
    enum Mark: Sendable { case conversation, general }

    static let notFound = "資料にありません"
    static let missingLabel = "資料にないこと"
    /// 1 回の呼び出しで済ませる方式で、質問ではないときに返す印
    static let skipMark = "[NONE]"

    var kind: Kind
    /// そのまま口に出せる答え
    var headline = ""
    var points: [String] = []
    /// 質問のうち、資料に答えがない部分
    var missing: String?
    /// 資料の番号。空でなければ、資料の答えとして見せてよい
    var sources: [Int] = []
    var mark: Mark?
    /// 根拠の行に書かれていた番号のうち、送った資料にないもの
    var unknownSources: [Int] = []
    /// 「資料にありません」「[NONE]」だけのとき、余計な文が付いていない
    var isExact = true

    /// 画面に出す文。「資料にないこと」の行は含めない
    var body: String { ([headline] + points).joined(separator: "\n") }
    /// 画面に出す文の全部
    var text: String { body + (missing.map { "\n\(Self.missingLabel): \($0)" } ?? "") }

    /// まだ何も出せないときは nil。isWriting は、続きが届く途中の文。isKnown は、送った資料にある番号か。
    ///
    /// 根拠の行を隠して sources か mark にするのは、次の 3 つがそろうときだけ。
    /// 1. 決めた形（`出典: 12, 34`・`出典: 会話`・`出典: 一般知識`）だけの行が、ちょうど 1 つある
    /// 2. 番号が全部、送った資料にある
    /// 3. ほかの行に、根拠や断りを思わせる語（doubts）がない
    ///
    /// そろわなければ、書かれた文を 1 つも消さずに、資料にない答えとして見せる。
    /// 測った返事 766 件では、762 件がそろい、残りの 4 件は根拠の行がなかった
    init?(_ text: String, isWriting: Bool = false, isKnown: (Int) -> Bool = { _ in true }) {
        // 印は、答えのどこにあっても「質問ではない」とみなす
        if text.contains(Self.skipMark) {
            kind = .notQuestion
            isExact = text.trimmingCharacters(in: .whitespacesAndNewlines) == Self.skipMark
            return
        }
        var lines = text.replacingOccurrences(of: "**", with: "").components(separatedBy: .newlines).map(Self.clean)
        if isWriting, let last = lines.popLast() { lines.append(Self.visible(last, isFirst: lines.allSatisfy(\.isEmpty))) }
        lines.removeAll(where: \.isEmpty)

        let grounds = lines.map(Self.grounds), found = grounds.compactMap { $0 }
        unknownSources = found.flatMap(\.numbers).filter { !isKnown($0) }
        let isClear = found.count == 1 && unknownSources.isEmpty && !zip(lines, grounds).contains { line, grounds in grounds == nil && Self.doubts.contains { line.contains($0) } }
        // 書いている途中は、決めた形の行をまだ見せない。見せてから隠すことがないようにするため
        if isClear || isWriting { lines = zip(lines, grounds).filter { $1 == nil }.map(\.0) }
        // 答えの前に書かれた根拠らしい行は、答えの後ろに回す
        let isAhead = lines.prefix(while: Self.isGroundsLike)
        if isAhead.count < lines.count { lines = Array(lines[isAhead.count...] + isAhead) } else if isWriting { return nil }

        guard let first = lines.first else { return nil }
        // 「資料にありませんが、一般には 3 日です」のように続きがあれば、答えとして全部見せる
        if first.trimmingCharacters(in: CharacterSet(charactersIn: "。 ")) == Self.notFound {
            kind = .notInMaterials
            headline = Self.notFound
            isExact = lines.count == 1
            return
        }
        kind = .answer
        if isClear { (sources, mark) = (found[0].numbers, found[0].mark) }
        for line in lines {
            if missing == nil, line.hasPrefix(Self.missingLabel) {
                missing = line.dropFirst(Self.missingLabel.count).trimmingCharacters(in: CharacterSet(charactersIn: ":： "))
            } else if headline.isEmpty, !Self.isGroundsLike(line) {
                headline = line
            } else {
                points.append(line)
            }
        }
        // 答えられない部分しか書いていなければ、それを見せる。同じ文を 2 回は出さない
        if headline.isEmpty { (headline, missing) = (missing.map { Self.missingLabel + ": " + $0 } ?? points.removeFirst(), nil) }
    }

    /// 答えの最初の 1 行が書き終わったか。根拠の行は数えない
    static func hasFirstLine(_ text: String) -> Bool {
        guard let end = text.lastIndex(where: \.isNewline) else { return false }
        return CueAnswer(String(text[...end]), isWriting: true) != nil
    }

    // MARK: 行

    private static let labels = ["出典", "根拠"]
    /// 答えの文にあれば、番号の行があっても、資料だけの答えとは言い切れない語
    private static let doubts = ["出典", "根拠", "一般知識", "一般的な知識", "推測"]

    /// 行の頭の、箇条書きの記号を除く。「-5 度です」の符号は残す
    private static func clean(_ line: String) -> String {
        var line = Substring(line.trimmingCharacters(in: .whitespaces))
        while let mark = line.first, "-*・•".contains(mark), !(mark == "-" && line.dropFirst().first?.isNumber == true) {
            line = line.dropFirst().drop(while: \.isWhitespace)
        }
        return String(line)
    }

    /// 書いている途中の最後の行のうち、見せてよい分。印・根拠の行・「資料にないこと」・強調の記号になるかもしれない書きかけは、まだ見せない
    private static func visible(_ line: String, isFirst: Bool) -> String {
        let line = line.hasSuffix("*") ? String(line.dropLast()) : line
        guard !line.isEmpty, !labels.contains(where: { line.hasPrefix($0) || $0.hasPrefix(line) }), isFirst || !missingLabel.hasPrefix(line) else { return "" }
        let length = (1..<skipMark.count).last { line.hasSuffix(skipMark.prefix($0)) } ?? 0
        return String(line.dropLast(length))
    }

    /// 「出典: 3 ほか」のように、決めた形ではない根拠の行。文の終わりがあれば、答えの文とみなす
    private static func isGroundsLike(_ line: String) -> Bool {
        labels.contains { line.hasPrefix($0) } && line.contains { $0 == ":" || $0 == "：" } && !(line.last.map { "。！？!?".contains($0) } ?? false)
    }

    /// 決めた形の行を読む。少しでも違えば nil
    private static func grounds(_ line: String) -> (numbers: [Int], mark: Mark?)? {
        guard line.hasPrefix("出典") else { return nil }
        let rest = line.dropFirst(2).drop(while: \.isWhitespace)
        guard let colon = rest.first, colon == ":" || colon == "：" else { return nil }
        let content = rest.dropFirst().drop(while: \.isWhitespace)
        if content == "会話" { return ([], .conversation) }
        if content == "一般知識" { return ([], .general) }
        var numbers: [Int] = [], seen: Set<Int> = []
        for item in content.split(omittingEmptySubsequences: false, whereSeparator: { ",，、".contains($0) }) {
            let ends = item.split(omittingEmptySubsequences: false, whereSeparator: { "-–—−〜~～".contains($0) }).map { number($0) }
            // 範囲は 5 つまで。指示では 3 つまで、測った返事では 5 つまでだった。広すぎる範囲と逆順は、読めないものとする
            guard ends.count <= 2, let first = ends.first ?? nil, let last = ends.last ?? nil, first <= last, last - first < 5 else { return nil }
            for number in first...last where seen.insert(number).inserted { numbers.append(number) }
        }
        return (numbers, nil)
    }

    /// 半角か全角の数字だけなら、その数
    private static func number(_ text: some StringProtocol) -> Int? {
        let digits = text.trimmingCharacters(in: .whitespaces).unicodeScalars.map { (0xFF10...0xFF19).contains($0.value) ? $0.value - 0xFF10 + 0x30 : $0.value }
        guard !digits.isEmpty, digits.count <= 9, digits.allSatisfy((0x30...0x39).contains) else { return nil }
        return digits.reduce(0) { $0 * 10 + Int($1 - 0x30) }
    }
}
