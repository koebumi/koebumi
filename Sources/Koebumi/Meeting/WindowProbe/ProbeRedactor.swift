import Foundation

/// 記録の中の文を、報告に出せる形に置き換える。報告はクラウドの AI に渡るので、名前・題名・URL・チャットなどの元の文を 1 つも出さない。
/// 出してよいのは、ここに書いてある語と、番号・長さ・文字の種類だけ。迷うものは置き換える
final class ProbeRedactor {
    /// 印に使われる決まった語。元の文ではなく、この一覧の字を出す
    static let words = [
        "unmuted", "muted", "unmute", "mute", "ミュートを解除", "ミュート解除", "ミュート中", "ミュート",
        "is speaking", "speaking", "is talking", "talking", "active speaker", "話しています", "話し中", "発言中", "発言しています", "アクティブな話者",
        "computer audio", "phone audio", "no audio connected", "コンピューター オーディオ", "コンピュータオーディオ", "オーディオ",
        "video on", "video off", "camera on", "camera off", "microphone on", "microphone off", "ビデオオン", "ビデオオフ", "ビデオ", "カメラ", "マイク",
        "hand raised", "raised hand", "挙手", "手を挙げています", "pinned", "ピン留め", "spotlight", "スポットライト", "(you)", "(me)", "(自分)", "(host)", "(ホスト)",
    ] + sharingWords + ["share screen", "present now", "画面を共有", "画面の共有"]

    /// 共有している間だけ出る語。「画面を共有」というボタンは、共有していなくても出ている
    static let sharingWords = [
        "is sharing", "are sharing", "sharing your screen", "screen sharing", "is presenting", "are presenting", "you are viewing", "stop sharing", "stop share",
        "stop presenting", "shared content", "画面を共有しています", "を共有しています", "共有しています", "画面共有中", "共有中", "共有を停止", "共有の停止", "共有を中止",
        "画面を表示しています", "プレゼンテーション中", "プレゼンしています", "プレゼンテーションを停止", "共有コンテンツ",
    ]

    /// 画面の部品に使われる、ありふれた語。識別子は、これだけで出来ているときだけ出す
    private static let common = Set("""
    action actions active activity add all alt app area arrow attendee audio auto avatar back background badge bar base body border bottom box btn button buttons \
    call calling camera cancel canvas caption captions card cell center chat close closed collapse column compact component container content context control controls \
    current custom dark data default desktop detail details device dialog disabled display divider dock down drawer dropdown edit element empty enabled end enter error \
    expand fallback false field fill filter flex float floating flyout focus focused focusable footer form frame full fullscreen gallery grid group hand handle hang hangup \
    header heading height hidden hide highlight hint home horizontal host hover icon icons id image img indicator info inner input inset item items join joined key label \
    large layer layout leave left light line link list live loading lobby local lower main mask max me media meeting member menu message messages mic microphone middle min \
    minimize mode modal more mute muted name nav navigation new next none normal notification occlusion off on open option options outer outline overlay page pane panel \
    participant participants people person phone picture pin pinned placeholder player popover popup position present presentation presenter presenting preview primary \
    profile prev progress raise raised reaction reactions region remote remove right ring root roster row screen scroll search secondary section select selected self send \
    settings share shared sharing show side sidebar size slide slot small speaker speaking spotlight stack stage start state static status sticky stop strip style subtitle \
    surface switch tab table tabs talking test text thumbnail tile tiles time timer title toast toggle tool toolbar tooltip top track transparent tree true type ui unmute \
    unmuted unpin up upper user value vertical video videos view viewport visible voice volume warning web wide width window wrapper zoom teams meet google microsoft \
    fui vdi ns ms ax dom div span btn svg css js is has no not to of in with for and or the by at my you your
    """.split(whereSeparator: \.isWhitespace).map(String.init))

    private static let lowercasedWords = words.sorted { $0.count > $1.count }.map { (word: $0, isLatin: $0.first?.isASCII == true) }

    struct Label: Equatable {
        /// 決まった語
        var words: [String]
        /// 残りの文の番号。P は名前かもしれない短い文、T はほかの文。残りがなければ nil
        var token: String?
        var shape = ""

        var isName: Bool { token?.hasPrefix("P") == true }
        var text: String { ((token.map { ["\($0)（\(shape)）"] } ?? []) + words.map { "「\($0)」" }).joined(separator: " + ") }
    }

    private var labels: [String: Label] = [:]
    private var tokens: [String: String] = [:]
    private var people = 0, others = 0, hiddenNames = 0
    private var names: [String: String] = [:]
    /// 記録の文に出てくる語。クラス名にこれが入っていたら、人の名前や題名から作られたものかもしれない
    private var seen: Set<String> = []

    /// 記録に出てくるすべての文を先に渡す
    init(texts: some Sequence<String>) {
        for text in Set(texts) { seen.formUnion(Self.parts(text)) }
        seen.subtract(Self.common)
    }

    /// 英数字の続きに分ける。aliceSmith は alice と smith と、つないだものになる
    private static func parts(_ text: String) -> Set<String> {
        var parts: Set<String> = []
        for run in text.split(whereSeparator: { !($0.isASCII && ($0.isLetter || $0.isNumber)) }) {
            parts.insert(run.lowercased())
            parts.formUnion(components(run))
        }
        return parts.filter { $0.count >= 2 }
    }

    /// 大文字の始まりと、数字の境で分ける
    private static func components(_ text: Substring) -> [String] {
        var parts: [String] = [], last: Character?
        for character in text {
            if let previous = last, (character.isUppercase && !previous.isUppercase) || character.isNumber != previous.isNumber || parts.isEmpty { parts.append("") }
            if parts.isEmpty { parts.append("") }
            parts[parts.count - 1].append(character)
            last = character
        }
        return parts.map { $0.lowercased() }.filter { !$0.isEmpty }
    }

    // MARK: - 文

    func label(_ text: String) -> Label {
        if let known = labels[text] { return known }
        var rest = text.precomposedStringWithCompatibilityMapping.lowercased(), words: [String] = []
        for (word, isLatin) in Self.lowercasedWords {
            // commuter の中の mute は数えない
            let pattern = NSRegularExpression.escapedPattern(for: word)
            let bounded = isLatin ? "(?<![a-z0-9])\(pattern)(?![a-z0-9])" : pattern
            guard rest.range(of: bounded, options: .regularExpression) != nil else { continue }
            words.append(word)
            // 残りの語がつながって、別の語に見えないようにする
            rest = rest.replacingOccurrences(of: bounded, with: "\u{1}", options: .regularExpression)
        }
        let edges = CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters).union(CharacterSet(charactersIn: "\u{1}"))
        rest = rest.trimmingCharacters(in: edges)
        if !words.isEmpty {
            for particle in ["さんが", "さんは", "さんの", "さん", "が", "は", "の"] where rest.hasSuffix(particle) && rest.count > particle.count {
                rest.removeLast(particle.count)
                break
            }
        }
        var label = Label(words: words)
        if !rest.isEmpty {
            label.shape = Self.shape(rest)
            if let token = tokens[rest] {
                label.token = token
            } else {
                if Self.isName(rest) {
                    people += 1
                    label.token = "P\(people)"
                } else {
                    others += 1
                    label.token = "T\(others)"
                }
                tokens[rest] = label.token
            }
        }
        labels[text] = label
        return label
    }

    /// 名前かもしれない短い文か。外れても、番号しか出ない
    private static func isName(_ text: String) -> Bool {
        guard (2...40).contains(text.count), !text.contains("\u{1}"), text.contains(where: \.isLetter) else { return false }
        guard text.allSatisfy({ $0.isLetter || $0.isNumber || " ・.'’-()_".contains($0) }), text.filter(\.isNumber).count <= 2 else { return false }
        let words = text.split(separator: " ")
        return words.count <= 4 && !words.allSatisfy { common.contains($0.trimmingCharacters(in: .punctuationCharacters)) }
    }

    /// 長さと文字の種類
    static func shape(_ text: String) -> String {
        var kinds: [String] = []
        func add(_ kind: String) { if !kinds.contains(kind) { kinds.append(kind) } }
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x3040...0x30FF: add("かな")
            case 0x3400...0x9FFF, 0xF900...0xFAFF: add("漢字")
            case 0x30...0x39: add("数字")
            case 0x41...0x5A, 0x61...0x7A: add("英字")
            default:
                if scalar.properties.isAlphabetic { add("ほかの文字") } else if !scalar.properties.isWhitespace { add("記号") }
            }
        }
        return (["\(text.count)字"] + kinds.sorted()).joined(separator: "・")
    }

    // MARK: - クラス名・識別子・役割

    // どちらも、人の名前のローマ字や ID が入ることがあるので、画面の部品の語だけで出来ているときだけ出す

    /// クラス名は、Meet の kssMZb のように、ビルドで作られた読めない並びも出す。それが話者の印になっているため
    func className(_ name: String) -> String { safe(name, allowsGenerated: true) }

    func identifier(_ name: String) -> String { safe(name, allowsGenerated: false) }

    private func safe(_ name: String, allowsGenerated: Bool) -> String {
        let key = (allowsGenerated ? "c" : "i") + name
        if let known = names[key] { return known }
        let result: String
        if isSafe(name, allowsGenerated: allowsGenerated) {
            result = name
        } else {
            hiddenNames += 1
            result = "伏せた名前\(hiddenNames)（\(Self.shape(name))）"
        }
        names[key] = result
        return result
    }

    private func isSafe(_ name: String, allowsGenerated: Bool) -> Bool {
        guard name.count <= 40, name.range(of: "^[A-Za-z0-9_-]+$", options: .regularExpression) != nil,
              name.range(of: "[0-9]{5}", options: .regularExpression) == nil, name.filter(\.isNumber).count < 7 else { return false }
        let lower = name.lowercased()
        if lower.contains("http") || lower.contains("www") { return false }
        let parts = name.split { $0 == "-" || $0 == "_" }.flatMap(Self.components)
        let isVocabulary = parts.allSatisfy { Self.common.contains($0) || Int($0).map { $0 < 1000 } == true }
        guard isVocabulary || (allowsGenerated && Self.isGenerated(name)) else { return false }
        // 2 桁の数は時刻などにも出てくるので、それだけでは伏せない
        if parts.contains(where: { seen.contains($0) && Int($0) == nil }) { return false }
        // 語の切れ目が分からない名前（tilealicesmith など）でも、記録の文にある 4 字以上の語が入っていれば出さない
        let characters = Array(lower)
        for start in characters.indices {
            var end = start + 4
            while end <= min(characters.count, start + 24) {
                if seen.contains(String(characters[start..<end])) { return false }
                end += 1
            }
        }
        return true
    }

    /// 名前としては読めない、短い 1 語か。途中に大文字が続き、どの部分も 1 字か、子音が 3 つ以上続く。
    /// 読めそうな並び（TanakaT、AnnLee など）は、ビルドで作られたものでも伏せる
    private static func isGenerated(_ name: String) -> Bool {
        name.range(of: "^(?=.{5,7}$)[A-Za-z0-9]*[a-z0-9][A-Z]{2}[A-Za-z0-9]*[a-z][A-Za-z0-9]*$", options: .regularExpression) != nil
            && components(name[...]).allSatisfy { $0.count == 1 || $0.range(of: "[^aeiouy0-9]{3}", options: .regularExpression) != nil }
    }

    /// 役割は macOS が決めた名前。それ以外の形なら出さない
    static func role(_ role: String) -> String { role.range(of: "^AX[A-Za-z]{1,30}$", options: .regularExpression) == nil ? "知らない役割" : role }
}
