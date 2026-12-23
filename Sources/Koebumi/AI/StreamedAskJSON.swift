import Foundation

extension String {
    /// count 字以上あるか（長い文でも、先頭の count 字だけを数える）
    func reaches(_ count: Int) -> Bool { index(startIndex, offsetBy: count, limitedBy: endIndex) != nil }
}

/// JSON で返すエンジンの、届いている途中の応答（{"action": …, "text": …, "url": …}）から、回答の文を取り出す。
/// action が "answer" だと分かるまでは何も出さないので、書きかけの JSON や、置き換え・挿入に使う文は表に出ない。
/// 届いた分だけを読み進めるので、長い応答でも最初から読み直さない
struct StreamedAskJSON {
    private enum Shape { case undecided, plain, object }

    private enum Step: Equatable {
        case beforeKey, key, colon, beforeValue, string
        /// 使わない値（数・配列など）。depth は入れ子の深さ
        case skip(depth: Int, inString: Bool, escaped: Bool)
        case done
    }

    /// JSON でない文は、これより長くなるまで回答とみなさない。「次の JSON です:」のような前置きを出さないため
    static let plainThreshold = 60

    /// 応答の JSON に使うキー
    static let keys = ["action", "text", "url"]

    private var raw: [UInt8] = []
    /// 次に読む位置
    private var position = 0
    private var shape = Shape.undecided
    private var plainStart = 0
    /// </think> を探し終えた位置
    private var searched = 0
    /// action・text・url のどれかがあったか
    private var hasKnownKey = false
    /// 読んでいる JSON が文の途中から始まったときの、その位置。先頭から始まっていれば nil
    private var embeddedStart: Int?

    /// 文の中の、応答ではない { } の入れ子の深さ
    private var nesting = 0
    /// その { } の中の文字列を読んでいるか
    private var isQuoted = false, isEscaped = false

    private var step = Step.beforeKey
    private var name = ""
    /// 読んでいる途中の文字列
    private var value: [UInt8] = []
    /// \ の後ろの、まだそろっていない部分（"\"、"\u30" など）
    private var escape: [UInt8] = []
    /// 2 つで 1 字になる \uXXXX の、前の半分
    private var highSurrogate: UInt32?
    private(set) var action: String?
    private var text: [UInt8] = []

    init(_ text: String = "") { append(text) }

    /// ここまでに届いた回答。回答だと分かっていなければ nil
    var answer: String? {
        switch shape {
        case .undecided:
            return nil
        case .plain:
            return plainText(until: position)
        case .object:
            if let preamble { return preamble }
            guard action?.lowercased() == "answer", !currentText.isEmpty else { return nil }
            return String(decoding: currentText, as: UTF8.self)
        }
    }

    /// 応答がここで終わったときに、回答として読めた文。isWhole は、文が最後まで届いているか（閉じる } だけがないなど）。
    /// 閉じないまま action が届いていなければ、置き換えに使う文かもしれないので nil
    var unfinished: (text: String, isWhole: Bool)? {
        switch shape {
        case .undecided:
            return nil
        case .plain:
            return (String(decoding: raw[plainStart...], as: UTF8.self), false)
        case .object:
            if let preamble { return (preamble, false) }
            let isAnswer = if let action { action.isEmpty || action.lowercased() == "answer" } else { step == .done }
            guard isAnswer, !currentText.isEmpty else { return nil }
            return (String(decoding: currentText, as: UTF8.self), !isReadingText)
        }
    }

    var isObject: Bool { shape == .object }

    private func plainText(until end: Int) -> String? {
        let text = String(decoding: raw[plainStart..<end], as: UTF8.self)
        return text.reaches(Self.plainThreshold) ? text : nil
    }

    /// 文の途中の JSON の前の文。応答か、文の中の例かが action で決まるまでは、出していた文を引っ込めない
    private var preamble: String? {
        guard let embeddedStart, action == nil else { return nil }
        return plainText(until: embeddedStart)
    }

    private var isReadingText: Bool { step == .string && name == "text" }
    private var currentText: [UInt8] { isReadingText ? value : text }

    mutating func append(_ chunk: String) {
        raw.append(contentsOf: chunk.utf8)
        if shape == .undecided { decideShape() }
        while position < raw.count {
            if shape == .plain {
                readPlain()
                if shape == .plain { return }
            }
            guard shape == .object, step != .done else { return }
            let byte = raw[position]
            // {"りんご", "みかん"} のように、キーの次が : でなければ JSON ではない
            if step == .colon, !hasKnownKey, byte != UInt8(ascii: ":"), !Self.isSpace(byte) {
                shape = .plain
                position = plainStart
                continue
            }
            read(byte)
            position += 1
            // 動作を表すキーが 1 つもない JSON と、文の途中の、action のない JSON は、文の中の例とみなし、前後の文ごと回答として読む
            if step == .done, embeddedStart != nil ? action == nil : !hasKnownKey {
                shape = .plain
                hasKnownKey = false
                text = []
            }
        }
    }

    // MARK: - 応答の形

    private static let thinkOpen = Array("<think>".utf8), thinkClose = Array("</think>".utf8), fence = Array("```".utf8)

    private mutating func decideShape() {
        while true {
            let start = skipSpaces(from: position)
            let rest = raw[start...]
            guard let first = rest.first else { return }
            plainStart = start
            if first == UInt8(ascii: "{") {
                position = start + 1
                shape = .object
                return
            }
            if first == UInt8(ascii: "<"), Self.thinkOpen.starts(with: rest) || rest.starts(with: Self.thinkOpen) {
                // ローカルの推論モデルの考えている部分は飛ばす
                guard let end = find(Self.thinkClose, from: max(start, searched)) else {
                    // タグが断片の境目で分かれていても見つかるよう、タグの長さより 1 字少なく戻る
                    searched = max(start, raw.count - Self.thinkClose.count + 1)
                    return
                }
                position = end + Self.thinkClose.count
                continue
            }
            if first == UInt8(ascii: "`"), Self.fence.starts(with: rest) { return }
            if rest.starts(with: Self.fence) {
                guard let newline = rest.firstIndex(of: 0x0A) else { return }
                let inside = skipSpaces(from: newline + 1)
                guard inside < raw.count else { return }
                if raw[inside] == UInt8(ascii: "{") {
                    position = inside + 1
                    shape = .object
                    return
                }
            }
            position = start
            shape = .plain
            return
        }
    }

    /// 文の途中から JSON が始まったら、前置きを捨てて JSON として読む。
    /// ほかの { } の中にあるものは例の一部なので、応答とみなさない。ただし、前置きの { が閉じていないこともあるので、行の先頭の { は確かめる
    private mutating func readPlain() {
        while position < raw.count {
            let byte = raw[position]
            if byte == UInt8(ascii: "{"), nesting == 0 || raw[position - 1] == 0x0A {
                switch startsObject(at: position) {
                case nil:
                    return  // 続きが届くまで決められない
                case true?:
                    embeddedStart = position
                    position += 1
                    shape = .object
                    step = .beforeKey
                    (nesting, isQuoted, isEscaped) = (0, false, false)
                    return
                case false?:
                    break
                }
            }
            if nesting > 0 || byte == UInt8(ascii: "{") { readNested(byte) }
            position += 1
        }
    }

    private mutating func readNested(_ byte: UInt8) {
        if byte == 0x0A {
            // JSON の文字列は行をまたがない。閉じていない " があっても、次の行からは読み直す
            (isQuoted, isEscaped) = (false, false)
        } else if isEscaped {
            isEscaped = false
        } else if isQuoted {
            isEscaped = byte == UInt8(ascii: "\\")
            isQuoted = byte != UInt8(ascii: "\"")
        } else {
            switch byte {
            case UInt8(ascii: "\""): isQuoted = true
            case UInt8(ascii: "{"): nesting += 1
            case UInt8(ascii: "}"): nesting -= 1
            default: break
            }
        }
    }

    /// `{` の次が、決めたキーのどれかか
    private func startsObject(at index: Int) -> Bool? {
        let start = skipSpaces(from: index + 1)
        let rest = raw[start...]
        for key in Self.keys.map({ Array("\"\($0)\"".utf8) }) {
            if rest.starts(with: key) { return true }
            if key.starts(with: rest) { return nil }
        }
        return false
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

    private mutating func read(_ byte: UInt8) {
        switch step {
        case .beforeKey:
            if byte == UInt8(ascii: "\"") { begin(.key) }
            if byte == UInt8(ascii: "}") { step = .done }
        case .key:
            if readString(byte) {
                name = String(decoding: value, as: UTF8.self)
                if Self.keys.contains(name) { hasKnownKey = true }
                step = .colon
            }
        case .colon:
            if byte == UInt8(ascii: ":") { step = .beforeValue }
        case .beforeValue:
            if Self.isSpace(byte) { return }
            if byte == UInt8(ascii: "\"") {
                begin(.string)
            } else {
                step = .skip(depth: 0, inString: false, escaped: false)
                read(byte)
            }
        case .string:
            guard readString(byte) else { return }
            if name == "action" { action = String(decoding: value, as: UTF8.self) }
            if name == "text" { text = value }
            step = .beforeKey
        case .skip(let depth, let inString, let escaped):
            if inString {
                step = .skip(depth: depth, inString: escaped || byte != UInt8(ascii: "\""), escaped: !escaped && byte == UInt8(ascii: "\\"))
                return
            }
            switch byte {
            case UInt8(ascii: "\""): step = .skip(depth: depth, inString: true, escaped: false)
            case UInt8(ascii: "{"), UInt8(ascii: "["): step = .skip(depth: depth + 1, inString: false, escaped: false)
            case UInt8(ascii: "}") where depth == 0: step = .done
            case UInt8(ascii: "}"), UInt8(ascii: "]"): step = .skip(depth: max(0, depth - 1), inString: false, escaped: false)
            case UInt8(ascii: ",") where depth == 0: step = .beforeKey
            default: break
            }
        case .done:
            break
        }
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
