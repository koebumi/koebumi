import Foundation

/// モデルが書いた答えを、決めた形として読んだもの
struct CueAnswer: Equatable, Sendable {
    enum Kind: String, Sendable { case answer, notInMaterials, notQuestion }
    /// 出典の行に、資料の番号の代わりに書かれた根拠
    enum Mark: Equatable, Sendable { case conversation, general }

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
    /// 「出典: 12, 34」の番号。この行は、どこに書かれていても画面に出さない
    var sources: [Int] = []
    /// 「出典: 会話」「出典: 一般知識」。番号と一緒に書かれていても残す
    var mark: Mark?
    /// 「資料にありません」「[NONE]」だけのとき、余計な文が付いていない
    var isExact = true

    /// 画面に出す文。「資料にないこと」の行は含めない
    var body: String { ([headline] + points).joined(separator: "\n") }
    /// 画面に出す文の全部
    var text: String { body + (missing.map { "\n\(Self.missingLabel): \($0)" } ?? "") }

    /// text は書きかけでもよい。まだ何も出せないときは nil
    init?(_ text: String) {
        // 印は、答えのどこにあっても「質問ではない」とみなす
        if text.contains(Self.skipMark) {
            kind = .notQuestion
            isExact = text.trimmingCharacters(in: .whitespacesAndNewlines) == Self.skipMark
            return
        }
        var raw = text.components(separatedBy: .newlines)
        // 書きかけの印は出さない（答えだと思わせない）
        if let last = raw.last, let length = (1..<Self.skipMark.count).last(where: { last.hasSuffix(Self.skipMark.prefix($0)) }) {
            raw[raw.count - 1] = String(last.dropLast(length))
        }
        var lines: [String] = [], found: [Int] = []
        var mark: Mark?
        for (index, line) in raw.map(Self.clean).enumerated() {
            let marked = Self.splitMark(line)
            // 少しでも一般的な知識が混ざっていれば、そちらを残す（確かめてもらうほうが安全）
            if let marked, mark != .general { mark = marked.mark }
            let (rest, numbers) = marked.map { ($0.rest, $0.numbers) } ?? Self.splitSources(line, isWriting: index == raw.count - 1)
            for number in numbers where !found.contains(number) { found.append(number) }
            if !rest.isEmpty { lines.append(rest) }
        }
        // 「資料にないこと」の書きかけを、補足の 1 つとして出さない
        if lines.count > 1, let last = lines.last, Self.missingLabel.hasPrefix(last) { lines.removeLast() }
        guard let first = lines.first else { return nil }
        if first.hasPrefix(Self.notFound) {
            kind = .notInMaterials
            headline = Self.notFound
            isExact = lines.count == 1 && first.trimmingCharacters(in: CharacterSet(charactersIn: "。")) == Self.notFound
            return
        }
        kind = .answer
        sources = found
        self.mark = mark
        for line in lines {
            if line.hasPrefix(Self.missingLabel) {
                missing = line.dropFirst(Self.missingLabel.count).trimmingCharacters(in: CharacterSet(charactersIn: ":： "))
            } else if headline.isEmpty {
                headline = line
            } else {
                points.append(line)
            }
        }
        // 答えられない部分しか書いていなければ、それを見せる
        if headline.isEmpty { headline = Self.missingLabel + ": " + (missing ?? "") }
    }

    /// 行の頭の記号と、強調の印を除く
    private static func clean(_ line: String) -> String {
        line.replacingOccurrences(of: "**", with: "").trimmingCharacters(in: .whitespaces)
            .replacingOccurrences(of: #"^([-*・•]\s*)+"#, with: "", options: .regularExpression)
    }

    /// 「出典: 会話」「出典: 12, 一般知識」と、文の終わりの「（出典: 一般知識）」。それ以外は nil
    private static func splitMark(_ line: String) -> (rest: String, numbers: [Int], mark: Mark)? {
        let label = #"[（(【\[]?出典[】\]]?\s*[:：]\s*"#, numbers = #"[0-9０-９,、，・と\s\[\]［］]*"#, names = #"(この会議の会話|直近の会話|会話|一般的な知識|一般知識)"#
        // 「会話、一般知識」のように、2 つ並ぶこともある
        let marks = "\(names)(\\s*[,、，・と]\\s*\(names))*"
        guard line.contains("出典"),
              let range = line.range(of: "^\(label)\(numbers)\(marks)", options: .regularExpression)
                ?? line.range(of: "\\s*\(label)\(numbers)\(marks)[）)】\\]]?\\s*$", options: .regularExpression) else { return nil }
        let found = line[range].precomposedStringWithCompatibilityMapping.split { !$0.isASCII || !$0.isNumber }.compactMap { Int($0) }
        let mark: Mark = line[range].contains("一般") ? .general : .conversation
        let after = line[range.upperBound...].replacingOccurrences(of: #"^[\s、。，．・:：）)\]］】]+"#, with: "", options: .regularExpression)
        // 同じ行に答えが続くことがある。「から」「（12:20）」のような短い補足は、答えではない
        return (String(line[..<range.lowerBound]) + (after.count >= 8 ? after : ""), found, mark)
    }

    /// 出典の行（行の終わりに続けて書かれたものも含む）を除いて、番号を取り出す。
    /// isWriting は書いている途中の行。「出」「出典」だけでも、出典の行の始まりとみなす
    private static func splitSources(_ line: String, isWriting: Bool) -> (rest: String, numbers: [Int]) {
        if isWriting, line.range(of: #"^[（(【]?出?$"#, options: .regularExpression) != nil { return ("", []) }
        // 「出典: 12, 一般」まで届いた行。書きかけの根拠を、答えの続きとして出さない
        let partial = #"\s*[（(【\[]?出典[】\]]?\s*[:：][\s\d,、，・と\[\]［］]*((この会議の|直近の)?会話|一般知識|一般的な知識)?[\s,、，・と]*(こ(の(会(議の?)?)?)?|直(近の?)?|会|一(般(的(な知?)?|知)?)?)$"#
        if isWriting, let range = line.range(of: partial, options: .regularExpression) {
            return (String(line[..<range.lowerBound]), line[range].split { !$0.isASCII || !$0.isNumber }.compactMap { Int($0) })
        }
        if let found = leadingSources(line) { return found }
        let whole = #"^[（(【\[]?出典[】\]]?\s*([:：].*|[\s\d,、，.\[\]［］（）()]+)?$"#
        let trailing = #"\s*[（(【\[]?出典[】\]]?\s*[:：][\s\d,、，.\[\]［］（）()]*$"#
        let writing = #"\s*([（(【\[]?出典[】\]]?\s*|[（(【\[]出?|(?<=[。.\s])出)$"#
        guard let range = ([whole, trailing] + (isWriting ? [writing] : [])).lazy.compactMap({ line.range(of: $0, options: .regularExpression) }).first else { return (line, []) }
        // 全角の数字も読む
        let numbers = line[range].precomposedStringWithCompatibilityMapping.split { !$0.isASCII || !$0.isNumber }.compactMap { Int($0) }
        return (String(line[..<range.lowerBound]), numbers)
    }

    /// 「出典: 12, 34 月額は 1,200 円です。」のように、番号の後に答えが続く行。番号だけの行と、番号のない行は nil。
    /// 答えの頭の数字（「出典: 1, 3 つあります」の 3）は、番号とみなさない
    private static func leadingSources(_ line: String) -> (rest: String, numbers: [Int])? {
        let head = #"^[（(【\[]?出典[】\]]?\s*[:：]\s*"#, number = #"[\[［（(]*[0-9０-９]+[\]］）)]*"#
        guard let label = line.range(of: head, options: .regularExpression),
              let list = line.range(of: "\(number)(\\s*[,、，・]\\s*\(number)|(?<=[\\]］])\\s*\(number))*", options: [.regularExpression, .anchored], range: label.upperBound..<line.endIndex) else { return nil }
        func parse(_ text: Substring) -> [Int] {
            text.precomposedStringWithCompatibilityMapping.split { !$0.isASCII || !$0.isNumber }.compactMap { Int($0) }
        }
        var end = list.upperBound
        // 文の頭に来ない単位（円・つ など）が続けば、すぐ前の数字は答えのもの。文の頭にも来る字（月・日 など）は、番号が 2 つ以上あり、後ろに漢字が続かないときだけそうみなす
        let sure = #"\s*(円|つ|%|％|ドル|万|億|倍|か月|ヶ月|カ月|[KMGT]B)|[.．:：][0-9０-９]|\s*[〜~][0-9０-９]"#
        let likely = #"\s*(年|月|日|人|件|回|分|秒|時|個|名|台|本|社|種類|割|千|週|歳|点|行)(?![一-龠ぁ-ん]{2}|[一-龠])"#
        func follows(_ unit: String) -> Bool { line.range(of: unit, options: [.regularExpression, .anchored], range: end..<line.endIndex) != nil }
        if follows(sure) || (parse(line[list]).count > 1 && follows(likely)),
           let own = line.range(of: #"([0-9０-９]{1,3}([,，][0-9０-９]{3})+|[0-9０-９]+)$"#, options: .regularExpression, range: list.lowerBound..<end) {
            end = own.lowerBound
        }
        let rest = line[end...].replacingOccurrences(of: #"^[\s、。，．・:：）)\]］】\-–—|/]+"#, with: "", options: .regularExpression)
        // 「12 番」「12（料金.md）」「12 料金.md p.3」は、答えではない
        guard !rest.isEmpty, rest.range(of: #"^(番。?|[（(][^）)]*[）)]?|\S+\.(md|txt|pdf)\b.*)$"#, options: .regularExpression) == nil else { return nil }
        return (rest, parse(line[list.lowerBound..<end]))
    }

    /// 答えの最初の 1 行が書き終わったか。出典の行は数えない
    static func hasFirstLine(_ text: String) -> Bool {
        guard let end = text.lastIndex(where: \.isNewline) else { return false }
        return CueAnswer(String(text[...end])) != nil
    }
}
