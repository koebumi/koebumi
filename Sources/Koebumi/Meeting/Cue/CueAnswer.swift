import Foundation

/// モデルが書いた答えを、決めた形として読んだもの
struct CueAnswer: Equatable, Sendable {
    enum Kind: String, Sendable { case answer, notInMaterials, notQuestion }
    /// 根拠の行に、資料の番号のほかに書かれていたもの。
    /// unclear は、番号とファイル名のほかの文字が残るなど、確かには読めなかった行
    enum Mark: Int, Sendable { case conversation, unclear, general }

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
    /// 根拠の行が 2 つ以上あれば、いちばん注意の要るもの
    var mark: Mark?
    /// 「資料にありません」「[NONE]」だけのとき、余計な文が付いていない
    var isExact = true

    /// 画面に出す文。「資料にないこと」の行は含めない
    var body: String { ([headline] + points).joined(separator: "\n") }
    /// 画面に出す文の全部
    var text: String { body + (missing.map { "\n\(Self.missingLabel): \($0)" } ?? "") }

    /// text は書きかけでもよい。まだ何も出せないときは nil。
    /// titles は、根拠の行に書かれていても、資料の番号と同じに扱う名前（資料のファイル名）
    init?(_ text: String, titles: [String] = []) {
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
        let cleaned = raw.map(Self.clean)
        /// すぐ前の行まで根拠が続いていて、次の行にも続きが来るかもしれない。isOpen は「出典:」だけの行の後
        var isAfterGrounds = false, isOpen = false
        for (index, line) in cleaned.enumerated() where !line.isEmpty {
            let isWriting = index == raw.count - 1
            guard let grounds = Self.grounds(line, titles: titles, isWriting: isWriting) ?? (isAfterGrounds ? Self.continued(line, titles: titles, isOpen: isOpen) : nil) else {
                (isAfterGrounds, isOpen) = (false, false)
                lines.append(line)
                continue
            }
            for number in grounds.numbers where !found.contains(number) { found.append(number) }
            if let new = grounds.mark, new.rawValue > mark?.rawValue ?? -1 { mark = new }
            isOpen = grounds.isEmpty || (isOpen && grounds.rest.isEmpty)
            isAfterGrounds = grounds.rest.isEmpty
            // 補足の中の「根拠: 規約の第 3 条」は、答えの一部として見せる
            if grounds.isSentence || (!lines.isEmpty && grounds.rest == line) || raw[(index + 1)...].first(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty })?.range(of: #"^\s*[-*・•]"#, options: .regularExpression) != nil {
                if !grounds.rest.isEmpty { lines.append(grounds.rest) }
            }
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

    // MARK: 根拠の行

    /// 「出典」か「根拠」の行を読んだもの
    private struct Grounds {
        /// 同じ行に書かれていた答え
        var rest = ""
        var numbers: [Int] = []
        var mark: Mark?
        /// 「出典:」だけで、中身がない
        var isEmpty = false
        /// rest は、そのまま答えとして出してよい文か。「社内の資料」のような切れ端は、答えの続きが別の行にあれば出さない
        var isSentence = true
    }

    // 正規表現の \d は、漢数字の「一」にも一致する。番号は [0-9０-９] で探す

    /// 資料のほかで補ったことを表す語。測定で得た返事の根拠の行は、どれも番号だけだったので、厳しく見ても正しい答えは減らない
    private static let doubts = "一般|知識|推測", strongDoubts = "一般的な|一般(知識|常識)|知識|推測"

    private static func has(_ pattern: String, _ text: some StringProtocol) -> Bool { text.range(of: pattern, options: .regularExpression) != nil }
    private static func removing(_ pattern: String, _ text: String) -> String { text.replacingOccurrences(of: pattern, with: "", options: .regularExpression) }

    /// 根拠の行でなければ nil。確かに読めたときだけ mark を nil にして、資料の答えとして見せる。
    /// isWriting は書いている途中の行。「出」「根拠」だけでも、根拠の行の始まりとみなす
    private static func grounds(_ line: String, titles: [String], isWriting: Bool) -> Grounds? {
        let isDone = has(#"[。！？!?]$"#, line)
        if let label = line.range(of: #"^[^\p{L}\p{N}]*(出典|根拠)"#, options: .regularExpression) {
            let tail = line[label.upperBound...], isBasis = line[label].hasSuffix("根拠")
            let colon = tail.range(of: #"^[^:：0-9０-９]{0,8}[:：]"#, options: .regularExpression)
            if colon != nil || tail.first?.isLetter != true {
                let content = String(tail[(colon?.upperBound ?? tail.startIndex)...])
                var grounds = read(content, whole: String(tail), titles: titles)
                // 「根拠は規約: 第 3 条です。」のような文は、番号を拾わず、そのまま見せる
                if grounds.mark == .unclear, isBasis || tail.first?.isLetter == true {
                    // 書いている途中は、「根拠: 一般知識」になるかもしれないので、まだ見せない
                    (grounds.rest, grounds.numbers, grounds.isSentence) = (isWriting && !isDone ? "" : line, [], isDone)
                }
                return grounds
            }
            // 「出典は一般知識です。」。「出典は、画面の下に出ます。」は、答えの文
            if has(strongDoubts, without(titles, String(tail))) { return Grounds(mark: .general) }
            return nil
        }
        if isWriting, has(#"^[^\p{L}\p{N}]*[出根]$"#, line) { return Grounds() }
        // 答えの後ろに続けて書かれた「（出典: 3）」
        if let label = line.range(of: #"\s*[（(【\[]*\s*(出典|根拠)[^:：。0-9０-９]{0,12}[:：]"#, options: .regularExpression) {
            var grounds = read(String(line[label.upperBound...]), whole: String(line[label.lowerBound...]), titles: titles)
            let isKept = grounds.mark == .unclear && (isDone || !isWriting)
            (grounds.rest, grounds.isSentence) = (isKept ? line : String(line[..<label.lowerBound]), true)
            return grounds
        }
        if isWriting, let part = line.range(of: #"\s*([（(【\[]\s*([出根]|出典|根拠)?|(?<=[。.\s])([出根]|出典|根拠))\s*$"#, options: .regularExpression) {
            return Grounds(rest: String(line[..<part.lowerBound]))
        }
        return nil
    }

    /// 根拠の行の次の行。「出典:」の後の「- 3」「- 一般知識」と、「出典: 3」の後の「（一般知識で補足）」
    private static func continued(_ line: String, titles: [String], isOpen: Bool) -> Grounds? {
        let isDone = has(#"[。！？!?]$"#, line), text = without(titles, line)
        if isOpen ? (has(strongDoubts, text) || (has(doubts, text) && !isDone)) : (has(strongDoubts, text) && (!isDone || !has(#"^\p{L}"#, text))) { return Grounds(mark: .general) }
        guard isOpen else { return nil }
        let grounds = read(line, whole: line, titles: titles)
        return grounds.mark == .unclear ? nil : grounds
    }

    /// content は「出典:」の後。whole は、その前の「（一般知識を含む）」のような断りも含む
    private static func read(_ content: String, whole: String, titles: [String]) -> Grounds {
        let text = removing(#"[0-9]+:[0-9]+"#, without(titles, content).precomposedStringWithCompatibilityMapping)
        let conversation = #"(この会議の|直近の)?会話"#
        // 番号・区切り・ページのほかに残る文字
        let rest = removing(#"資料|番|頁|ページ|p(?![a-z])|と|\P{L}"#, text.lowercased())
        let numbers = numbers(text)
        if has(doubts, without(titles, whole)) {
            let answer = sentence(content)
            // 「出典: 3 一般プランは 1,200 円です。」の「一般」は、答えの文のもの
            if let answer, !has(strongDoubts, answer.rest), !has(doubts, whole.replacingOccurrences(of: answer.rest, with: "")) { return answer }
            return Grounds(numbers: numbers?.list ?? [], mark: .general)
        }
        guard !rest.isEmpty else {
            let isEmpty = !has(#"\p{L}|\p{N}"#, text)
            return Grounds(numbers: numbers?.list ?? [], mark: numbers?.isClear == false ? .unclear : nil, isEmpty: isEmpty)
        }
        if has("^\(conversation)$", removing(#"から|より"#, rest)) {
            return Grounds(numbers: numbers?.list ?? [], mark: numbers == nil ? .conversation : .unclear)
        }
        return sentence(content) ?? Grounds(rest: content.trimmingCharacters(in: .whitespaces), numbers: numbers?.list ?? [], mark: .unclear, isSentence: false)
    }

    /// 資料のファイル名を除く。モデルが断りを書いたのではないと、確かに分かるため
    private static func without(_ titles: [String], _ text: String) -> String {
        var text = text
        for title in titles.flatMap({ [$0, ($0 as NSString).lastPathComponent] }).sorted(by: { $0.count > $1.count }) where !title.isEmpty {
            text = text.replacingOccurrences(of: title, with: " ")
        }
        return text
    }

    /// 資料の番号と「1-3」のような範囲。ページの番号は含めない。番号がなければ nil。広すぎる範囲と逆順は、読めないものとする
    private static func numbers(_ text: String) -> (list: [Int], isClear: Bool)? {
        // 指示では 3 つまで。測った返事では 5 つまであった
        let widest = 5
        let text = removing(#"(?i)(\bp\.?|ページ)\s*[0-9]+(\s*[-~〜–—]\s*[0-9]+)?|[0-9]+(\s*[-~〜–—]\s*[0-9]+)?\s*(ページ|頁)"#, text) as NSString
        var list: [Int] = [], isClear = true, isFound = false
        let pattern = try! NSRegularExpression(pattern: #"([0-9]+)(?:[\])]*\s*[-~〜–—−]\s*[\[(]*([0-9]+))?"#)
        for match in pattern.matches(in: text as String, range: NSRange(location: 0, length: text.length)) {
            isFound = true
            guard let first = Int(text.substring(with: match.range(at: 1))) else { isClear = false; continue }
            guard match.range(at: 2).location != NSNotFound else { list.append(first); continue }
            guard let last = Int(text.substring(with: match.range(at: 2))), first <= last, last - first < widest else { isClear = false; continue }
            list += first...last
        }
        return isFound ? (list, isClear) : nil
    }

    /// 「出典: 12, 34 月額は 1,200 円です。」のように、番号の後に同じ行で続く答え。指示と違う形なので、資料の答えとは見せない。
    /// 答えの頭の数字（「出典: 1, 3 つあります」の 3）は、番号とみなさない
    private static func sentence(_ content: String) -> Grounds? {
        let one = #"[\[［（(]*[0-9０-９]+[\]］）)]*"#, between = #"(\s*[,、，・]\s*|(?<=[\]］])\s*)"#
        func list(_ item: String) -> Range<String.Index>? { content.range(of: "^\\s*\(item)(\(between)\(item))*", options: .regularExpression) }
        // 文の頭に来ない単位（円・つ など）が続けば、すぐ前の数字は答えのもの。文の頭にも来る字（月・日 など）は、番号が 2 つ以上あり、後ろに漢字が続かないときだけそうみなす
        let sure = #"\s*(円|つ|%|％|ドル|万|億|倍|か月|ヶ月|カ月|[KMGT]B)|[.．:：][0-9０-９]|\s*[〜~][0-9０-９]"#
        let likely = #"\s*(年|月|日|人|件|回|分|秒|時|個|名|台|本|社|種類|割|千|週|歳|点|行)(?![一-龠ぁ-ん]{2}|[一-龠])"#
        func follows(_ unit: String, _ end: String.Index) -> Bool { content.range(of: unit, options: [.regularExpression, .anchored], range: end..<content.endIndex) != nil }
        func parsed(_ text: Substring) -> (list: [Int], isClear: Bool) { numbers(text.precomposedStringWithCompatibilityMapping) ?? ([], true) }
        // 範囲として読むのは、後ろに単位が続かないときだけ（「3〜5 人です」は答え）
        let range = list("\(one)(\\s*[-–—−〜~～]\\s*\(one))?").flatMap { follows(sure, $0.upperBound) || follows(likely, $0.upperBound) ? nil : $0 }
        guard let found = range ?? list(one) else { return nil }
        var end = found.upperBound
        if follows(sure, end) || (parsed(content[found]).list.count > 1 && follows(likely, end)),
           let own = content.range(of: #"([0-9０-９]{1,3}([,，][0-9０-９]{3})+|[0-9０-９]+)$"#, options: .regularExpression, range: found.lowerBound..<end) {
            end = own.lowerBound
        }
        let rest = removing(#"^[\s、。，．・:：）)\]］】\-–—|/+;]+"#, String(content[end...]))
        // 「12（料金.md）」「12 ほか」は、答えではない
        guard has(#"^\p{L}|^\p{N}"#, rest), !has(#"^[（(]"#, content[end...].drop(while: \.isWhitespace)), has(#"[。！？!?]$"#, rest) || rest.count >= 8, !has(#"^\S+\.(md|markdown|txt|csv|html?|rtf|docx|pdf|pptx)\b"#, rest) else { return nil }
        return Grounds(rest: rest, numbers: parsed(content[..<end]).list, mark: .unclear, isSentence: has(#"[。！？!?]$"#, rest))
    }

    /// 答えの最初の 1 行が書き終わったか。出典の行は数えない
    static func hasFirstLine(_ text: String) -> Bool {
        guard let end = text.lastIndex(where: \.isNewline) else { return false }
        return CueAnswer(String(text[...end])) != nil
    }
}
