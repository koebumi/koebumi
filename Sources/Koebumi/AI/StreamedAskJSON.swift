import Foundation

extension String {
    /// count 字以上あるか（長い文でも、先頭の count 字だけを数える）
    func reaches(_ count: Int) -> Bool { index(startIndex, offsetBy: count, limitedBy: endIndex) != nil }
}

/// JSON で返すエンジンの応答（{"action": …, "text": …, "url": …}）を読む。応答の JSON か、ただの文か、途中で切れた応答かは、ここだけで決める。
/// 届いている間に出す文と最後の結果が食い違うと、出した回答が消えたり、文の中の例を実行したりするため。
/// 届いた分だけを読み進めるので、長い応答でも最初から読み直さない
struct StreamedAskJSON {
    enum Reply: Equatable {
        /// 応答の JSON
        case json(action: String, text: String, url: String)
        /// ただの文。JSON の例が入っていても、全文が回答
        case plain(String)
        /// 途中で切れた応答と、回答として出せる分
        case cut(String?)
    }

    private enum Phase {
        /// 先頭の空白・<think>・開きの ``` を読んでいて、まだ形が決まらない
        case lead
        case plain, object
        /// 閉じた JSON の後ろに、何もないかを確かめている
        case tail
        /// 先頭の JSON を応答に決めた。後ろの文は捨てる
        case settled
        /// 先頭の JSON の書式が崩れた。action は分かっているので、途中で切れたとみなす
        case broken
    }

    private enum Step { case keyOrEnd, key, colon, value, string, bare, afterValue }
    private enum Progress { case more, closed, broken }

    /// JSON でない文は、これより長くなるまで回答とみなさない。「次の JSON です:」のような前置きを出さないため
    static let plainThreshold = 60

    /// 応答の JSON に使うキーと、action の値
    private static let keys = ["action", "text", "url"]
    private static let actions = ["answer", "replace", "insert", "open_url"]

    private var raw: [UInt8] = []
    /// 次に読む位置
    private var position = 0
    private var phase = Phase.lead
    private var plainStart = 0
    /// </think> か、開きの ``` の行の終わりと次の字を、探し終えた位置
    private var searched = 0
    /// 開きの ``` の行の終わり
    private var fenceEnd: Int?
    private var isThinking = false

    // 読んでいる JSON（またはその候補）
    private var objectStart = 0
    /// 文の後に出てきたか。例かもしれないので、最後に応答と決まるまで中身を出さない
    private var isEmbedded = false
    /// 開いている { と [
    private var containers: [UInt8] = []
    private var step = Step.keyOrEnd
    private var name = ""
    /// 出てきた、決めたキー。同じキーが 2 度あれば、出した文が変わらないよう、先のものを使う
    private var seen: Set<String> = []
    private var isRepeated = false
    private var hasUnknownKey = false
    private var action: String?
    /// 閉じた text の値
    private var text: [UInt8]?
    private var url = ""
    /// JSON の後ろの ` の数
    private var ticks = 0

    /// 読んでいる途中の文字列
    private var value: [UInt8] = []
    /// \ の後ろの、まだそろっていない部分（"\"、"\u30" など）
    private var escape: [UInt8] = []
    /// 2 つで 1 字になる \uXXXX の、前の半分
    private var highSurrogate: UInt32?

    init(_ text: String = "") { append(text) }

    // MARK: - 結果

    /// ここまでに届いた回答。回答だと分かっていなければ nil
    var answer: String? {
        switch phase {
        case .lead: return nil
        case .plain: return shownPlain(until: position)
        case .object, .tail, .settled, .broken:
            if isEmbedded { return shownPlain(until: objectStart) }
            guard action == "answer", !currentText.isEmpty else { return nil }
            return String(decoding: currentText, as: UTF8.self)
        }
    }

    /// 応答がここで終わったときの結果。isCut は、途中で切れたと分かっているか
    func finished(isCut: Bool = false) -> Reply {
        let whole = Self.trimmed(raw[plainStart...])
        let plain = isCut ? Reply.cut(whole.isEmpty ? nil : whole) : .plain(whole)
        let json = Reply.json(action: action.flatMap { Self.actions.contains($0) ? $0 : nil } ?? "answer", text: Self.trimmed(text ?? []), url: url)
        switch phase {
        case .lead:
            // 考えている部分や、``` だけの書きかけは、回答として出さない
            return isCut || isThinking ? .cut(nil) : plain
        case .plain:
            return plain
        case .settled:
            return json
        case .broken:
            return .cut(partialAnswer)
        case .tail:
            return (ticks == 0 || ticks == 3) && !(isEmbedded && isCut) ? json : plain
        case .object:
            if hasAction {
                guard text != nil, !isCut else { return .cut(partialAnswer) }
                return isEmbedded && !isUsable ? plain : json
            }
            // 最初のキーまで届いていなければ、まだ例とも応答とも言えない
            guard !seen.isEmpty else { return plain }
            if isEmbedded { return isCut ? .cut(Self.trimmed(raw[plainStart..<objectStart])) : plain }
            // action が届く前に切れていたら、置き換えに使う文かもしれないので出さない
            return !isCut && !hasUnknownKey && hasText ? json : .cut(nil)
        }
    }

    private var hasAction: Bool { action.map(Self.actions.contains) ?? false }
    private var hasText: Bool { !Self.trimmed(text ?? []).isEmpty }
    /// 実行できる中身があるか。「{"action": "answer"} を返します」のような文の終わりの例で、文を消さない
    private var isUsable: Bool { hasText || action == "open_url" && Prompts.webURL(url) != nil }
    private var isReadingText: Bool { step == .string && containers.count == 1 && name == "text" && !isRepeated }
    private var currentText: [UInt8] { isReadingText ? value : text ?? [] }

    private var partialAnswer: String? {
        let text = Self.trimmed(currentText)
        return action == "answer" && !text.isEmpty ? text : nil
    }

    private func shownPlain(until end: Int) -> String? {
        let text = String(decoding: raw[plainStart..<end], as: UTF8.self)
        return text.reaches(Self.plainThreshold) ? text : nil
    }

    private static func trimmed(_ bytes: some Collection<UInt8>) -> String {
        String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - 応答の形

    mutating func append(_ chunk: String) {
        raw.append(contentsOf: chunk.utf8)
        while position < raw.count {
            let byte = raw[position]
            switch phase {
            case .lead:
                guard readLead() else { return }
            case .plain:
                if byte == UInt8(ascii: "{") { beginObject(at: position, isEmbedded: true) } else { position += 1 }
            case .object:
                position += 1
                switch read(byte) {
                case .more: break
                case .broken: if !isEmbedded, hasAction { phase = .broken } else { treatAsExample() }
                case .closed: closeObject()
                }
            case .tail:
                position += 1
                if byte == UInt8(ascii: "`"), ticks < 3 {
                    ticks += 1
                } else if !Self.isSpace(byte) || ticks == 1 || ticks == 2 {
                    treatAsExample()
                }
            case .settled, .broken:
                return
            }
        }
    }

    private static let thinkOpen = Array("<think>".utf8), thinkClose = Array("</think>".utf8), fence = Array("```".utf8)

    /// 先頭の、JSON か文が始まるまでを読む。続きが届くまで決められなければ false
    private mutating func readLead() -> Bool {
        let start = skipSpaces(from: position)
        position = start
        plainStart = start
        let rest = raw[start...]
        guard let first = rest.first else { return false }
        if first == UInt8(ascii: "{") {
            beginObject(at: start, isEmbedded: false)
            return true
        }
        if rest.starts(with: Self.thinkOpen) {
            // ローカルの推論モデルの考えている部分は飛ばす
            guard let end = find(Self.thinkClose, from: max(start, searched)) else {
                // タグが断片の境目で分かれていても見つかるよう、タグの長さより 1 字少なく戻る
                searched = max(start, raw.count - Self.thinkClose.count + 1)
                isThinking = true
                return false
            }
            position = end + Self.thinkClose.count
            plainStart = position
            isThinking = false
            return true
        }
        if Self.thinkOpen.starts(with: rest) || rest.count < Self.fence.count && Self.fence.starts(with: rest) { return false }
        if rest.starts(with: Self.fence) {
            if fenceEnd == nil {
                // 同じ行にまた ` か { があれば、コードブロックの開きではない
                fenceEnd = raw[max(start + Self.fence.count, searched)...].firstIndex { $0 == 0x0A || $0 == UInt8(ascii: "`") || $0 == UInt8(ascii: "{") }
                searched = fenceEnd ?? raw.count
            }
            guard let fenceEnd else { return false }
            if raw[fenceEnd] == 0x0A {
                searched = skipSpaces(from: max(fenceEnd + 1, searched))
                guard searched < raw.count else { return false }
                if raw[searched] == UInt8(ascii: "{") {
                    beginObject(at: searched, isEmbedded: false)
                    return true
                }
            }
        }
        phase = .plain
        return true
    }

    private mutating func beginObject(at index: Int, isEmbedded: Bool) {
        self.isEmbedded = isEmbedded
        objectStart = index
        position = index + 1
        phase = .object
        containers = [UInt8(ascii: "{")]
        step = .keyOrEnd
        seen = []
        hasUnknownKey = false
        action = nil
        text = nil
        url = ""
        ticks = 0
    }

    private mutating func closeObject() {
        if !isEmbedded, hasAction {
            phase = .settled
        } else if isEmbedded ? hasAction && isUsable : !hasUnknownKey && hasText {
            phase = .tail
        } else {
            treatAsExample()
        }
    }

    /// 文の中の例だった。中に応答の JSON があるかもしれないので、{ の次から探し直す
    private mutating func treatAsExample() {
        phase = .plain
        position = objectStart + 1
    }

    private func skipSpaces(from index: Int) -> Int {
        var i = index
        while i < raw.count, Self.isSpace(raw[i]) { i += 1 }
        return i
    }

    private static func isSpace(_ byte: UInt8) -> Bool { byte == 0x20 || byte == 0x0A || byte == 0x0D || byte == 0x09 }

    private func find(_ pattern: [UInt8], from index: Int) -> Int? {
        guard raw.count - index >= pattern.count else { return nil }
        return (index...(raw.count - pattern.count)).first { raw[$0...].starts(with: pattern) }
    }

    // MARK: - JSON

    private mutating func read(_ byte: UInt8) -> Progress {
        switch step {
        case .key:
            let isClosed = readString(byte)
            // 文の中の { は、決めたキーで始まらないと分かったらすぐ文に戻す（続きを出すのを待たせない）
            if isEmbedded, !escape.isEmpty || !Self.keys.contains(where: { isClosed ? $0.utf8.elementsEqual(value) : $0.utf8.starts(with: value) }) { return .broken }
            guard isClosed else { return .more }
            step = .colon
            guard containers.count == 1 else { return .more }
            name = String(decoding: value, as: UTF8.self)
            if Self.keys.contains(name) { isRepeated = !seen.insert(name).inserted } else { hasUnknownKey = true }
            return .more
        case .string:
            guard readString(byte) else { return .more }
            if containers.count == 1, !isRepeated {
                switch name {
                case "action": action = String(decoding: value, as: UTF8.self).lowercased()
                case "text": text = value
                case "url": url = String(decoding: value, as: UTF8.self)
                default: break
                }
            }
            step = .afterValue
            return .more
        case .bare:
            if byte != UInt8(ascii: ","), byte != UInt8(ascii: "}"), byte != UInt8(ascii: "]"), !Self.isSpace(byte) {
                value.append(byte)
                return .more
            }
            guard Self.isLiteral(value) else { return .broken }
            step = .afterValue
            return read(byte)
        case .keyOrEnd, .colon, .value, .afterValue:
            return Self.isSpace(byte) ? .more : readMark(byte)
        }
    }

    /// 区切りの記号か、値の始まりを読む。最後の , は、小さいモデルが付けることがあるので許す
    private mutating func readMark(_ byte: UInt8) -> Progress {
        let isObject = containers.last == UInt8(ascii: "{")
        switch (step, byte) {
        case (.keyOrEnd, UInt8(ascii: "\"")):
            begin(.key)
        case (.colon, UInt8(ascii: ":")):
            step = .value
        case (.afterValue, UInt8(ascii: ",")):
            step = isObject ? .keyOrEnd : .value
        case (.keyOrEnd, UInt8(ascii: "}")),
             (.afterValue, UInt8(ascii: "}")) where isObject,
             (.value, UInt8(ascii: "]")) where !isObject, (.afterValue, UInt8(ascii: "]")) where !isObject:
            containers.removeLast()
            step = .afterValue
            if containers.isEmpty { return .closed }
        case (.value, UInt8(ascii: "\"")):
            begin(.string)
        case (.value, UInt8(ascii: "{")), (.value, UInt8(ascii: "[")):
            // 応答の JSON の値は入れ子にならない
            if isEmbedded { return .broken }
            containers.append(byte)
            step = byte == UInt8(ascii: "{") ? .keyOrEnd : .value
        case (.value, UInt8(ascii: "-")), (.value, UInt8(ascii: "0")...UInt8(ascii: "9")), (.value, UInt8(ascii: "a")...UInt8(ascii: "z")):
            begin(.bare)
            value = [byte]
        default:
            return .broken
        }
        return .more
    }

    private static func isLiteral(_ bytes: [UInt8]) -> Bool {
        let text = String(decoding: bytes, as: UTF8.self)
        return ["true", "false", "null"].contains(text) || text.allSatisfy { "0123456789+-.eE".contains($0) } && Double(text) != nil
    }

    private mutating func begin(_ next: Step) {
        value = []
        escape = []
        highSurrogate = nil
        step = next
    }

    /// 文字列の中の 1 バイトを読む。閉じる " なら true。
    /// エスケープは、そろうまで value に入れない（途中で切れていても、半端な字を出さない）
    private mutating func readString(_ byte: UInt8) -> Bool {
        if escape.isEmpty {
            if byte == UInt8(ascii: "\\") {
                escape = [byte]
                return false
            }
            dropLoneSurrogate()
            if byte == UInt8(ascii: "\"") { return true }
            value.append(byte)
            return false
        }
        if escape.count >= 2, !Character(Unicode.Scalar(byte)).isHexDigit {
            // \u の後ろが 4 けたそろわない。読めない字にして、この字は普通に読む
            escape = []
            dropLoneSurrogate()
            append(0xFFFD)
            return readString(byte)
        }
        escape.append(byte)
        if escape[1] != UInt8(ascii: "u") {
            dropLoneSurrogate()
            switch byte {
            case UInt8(ascii: "n"): value.append(0x0A)
            case UInt8(ascii: "t"): value.append(0x09)
            case UInt8(ascii: "r"): value.append(0x0D)
            case UInt8(ascii: "b"): value.append(0x08)
            case UInt8(ascii: "f"): value.append(0x0C)
            default: value.append(byte)  // \" \\ \/
            }
            escape = []
        } else if escape.count == 6 {
            let code = UInt32(String(decoding: escape[2...], as: UTF8.self), radix: 16) ?? 0xFFFD
            escape = []
            if let high = highSurrogate, (0xDC00...0xDFFF).contains(code) {
                highSurrogate = nil
                append(0x10000 + (high - 0xD800) << 10 + (code - 0xDC00))
                return false
            }
            dropLoneSurrogate()
            if (0xD800...0xDBFF).contains(code) { highSurrogate = code } else { append(code) }
        }
        return false
    }

    /// 後ろの半分が来なかった字は、読めない字（�）にする
    private mutating func dropLoneSurrogate() {
        guard highSurrogate != nil else { return }
        highSurrogate = nil
        append(0xFFFD)
    }

    private mutating func append(_ code: UInt32) {
        value.append(contentsOf: String(Unicode.Scalar(code) ?? "\u{FFFD}").utf8)
    }
}
