import Foundation

/// 短くて直す所のない文を、AI を待たずに入力してよいかを決める。迷うときは AI に渡す。
///
/// 条件は、利用者の録音を Haas ja v1.5 で認識し直し、決まった処理だけの文と Apple のオンデバイスモデルの文を比べて決めた（2026-12-24）。
/// 最初の測定では、語が変わった割合は 20 字以下で 74 件中 8 件、21〜30 字で 23 件中 15 件だったので、20 字までにした。
/// 学習した文体がないとして測り直すと、飛ばすのは 225 件中 69 件で、うち 5 件は AI なら語が変わっていた。条件を変えずに別の 220 件で確かめると、78 件中 8 件だった。
/// 変わる語の多くは助詞の足し引き。話した言葉をそのまま残すという整形の決まりから外れるので、防ぐ条件は置かない。
/// 学習した文体に丁寧さのほかのことが書いてあると、ここでは 1 件も飛ばさない（keepsText）
enum PolishSkip {
    static let maxLength = 20

    /// transcript は Polisher.prepare を通した文、cleaned はそれを BasicCleaner に通した文
    static func canSkip(_ request: PolishRequest, cleaned: String) -> Bool {
        let text = request.transcript
        guard request.mode == .dictate, request.category != .email, request.mailReply == nil, !request.allowsRewording else { return false }
        // 決まった処理でフィラーや繰り返しが取れた文には、ほかにも直す所があるとみなす
        guard text.count <= maxLength, cleaned == text else { return false }
        guard isPlainJapanese(text, languages: request.sourceLanguages) else { return false }
        // 句読点を付けない音声認識エンジンの文は、ここで AI に渡る
        guard let last = text.last, "。！？".contains(last) else { return false }
        guard text.range(of: needsPolish, options: .regularExpression) == nil, Prompts.correction(in: text) == nil else { return false }
        guard keepsText(text, style: request.personalStyle) else { return false }
        // 文脈を見て直す聞き取られ方と、前に利用者が直した語
        let heard = Array(request.aliasHints.keys) + request.corrections.map(\.original)
        guard !heard.contains(where: { !$0.isEmpty && text.localizedCaseInsensitiveContains($0) }) else { return false }
        if let s = request.surrounding, namesSomeoneNotOnScreen(text, screen: [s.screen, s.before, s.after, s.screenAfter].joined(separator: "\n")) {
            return false
        }
        let terms = request.vocabulary + (request.surroundingInPrompt ? request.surrounding?.terms ?? [] : [])
        return !NearbyTerm.isNear(text, terms: terms)
    }

    /// かな・漢字・数字と記号だけの日本語か。英字は大文字・小文字や綴りの直しが要ることがあるので AI に渡す。
    /// 漢字だけの文（「了解。」）は中国語と見分けられないので、話す言語の先頭が日本語のときだけ日本語とみなす
    private static func isPlainJapanese(_ text: String, languages: [String]) -> Bool {
        let classes = text.map { CharClass($0) }
        guard !classes.contains(where: { $0 == .latin || $0 == .newline }) else { return false }
        return classes.contains(.kana) || (classes.contains(.han) && languages.first?.hasPrefix("ja") == true)
    }

    // MARK: - 書き方

    /// AI で直す所がありそうな書き方
    private static let needsPolish = [
        // フィラー（「あの人」「うん」のように違うこともあるが、AI に渡しておく）
        "えー|えっ|ええ|えと|あー|うー|うん|んー|んと|あの|そのー|その、|こう、|なんか|まあ|まぁ|ほら|ねえ",
        // 1 字だけのひらがな（「ま、いいです」）と、読点の後や漢字の前の「あ」（「大阪、あ名古屋」）
        #"(?:^|[、，。！？])[ぁ-ゖ][、，]|[、，。！？]あ|^あ(?=[一-龥々ァ-ヺ0-9])"#,
        // 言い直し。音声認識は「いえ」を「家」と書くことがある
        "いや|いえ|[、，]家[、，0-9]|家[、，]?[0-9]|違う|ちがう|違い|ちがい|違く|ちがく|違った|ちゃう|間違|まちが|訂正|取り消|やっぱ|もとい",
        "じゃなく|ではなく|じゃない|じゃね|なし|無し|やめ|というか|ていうか|.ごめん|.す[みい]ません|.失礼",
        // 同じ単位の数が 2 つある（「3時4時です」）
        #"[0-9](時|分|日|月|年|円|人|名|個|件|回|つ|枚|本|番|%).*[0-9]\1"#,
        // 繰り返し（「明日、明日」「わ、わたし」）
        #"(.{2,})[、，。]?\2|(.)[、，]\3"#,
        // 列挙と改行の合図
        "つ目|まず|最初に|はじめに|次に|最後に|第[0-9一二三]|箇条書き|改行|段落|新しい行|次の行",
        // 音声認識がカタカナで書いた英語の名前かもしれない語。測った中で英字に直された語は 4 字と 7 字だった
        "[ァ-ヺー]{4,}",
        // 疑問文なのに句点で終わっている
        "(?:何|なに|なん[でかの]|誰|だれ|どこ|いつ|どう|なぜ|どれ|どの|どっち|どちら|どんな|いくら|いくつ).*。|[かの]。",
        // 文の切れ目に句読点がない（「了解です明日送ります」「はい明日送ります」）
        "(?:です|ます|でした|ました|ません|でしょう|ましょう|ください)(?!(?:か|ね|よ|よね|かね|よ?な|わ|の)?[、，。！？]|が|けど|けれど|ので|のに|し|から|と(?!り)|って|でし|なら)",
        #"(?:^|[。！？])(?:はい|いいえ)(?![、，。！？])|(?:^|[。！？])(?:了解|承知|なるほど|わかった|分かった|ありがとう|おはよう|お疲れ(?!様))(?=[一-龥々ァ-ヺ0-9])"#,
    ].joined(separator: "|")

    // MARK: - 学習した文体

    /// 学習した文体を渡しても、AI がこの文を変えないと言えるか。
    /// 文体の説明が、丁寧さと文の長さの話だけのときに限る。句読点・絵文字・語尾の癖など、ほかのことが 1 語でも書いてあれば変わりうるとみなす。
    /// 箇条書きや段落の話は 1 文だけなら、英語の用語の話はカタカナがなければ、当てはまる所がない。
    /// 丁寧にする文体では、くだけた文を丁寧にした出力を OutputGuard.keepsRegister が使わないので、くだけた文もそのまま入力してよい
    static func keepsText(_ text: String, style: String?) -> Bool {
        guard let style, !style.isEmpty else { return true }
        var rest = style.lowercased()
        var casual = false
        let isOneSentence = text.filter { "。！？".contains($0) }.count <= 1
        let hasKatakana = text.contains(where: CharClass.isKatakana)
        func remove(_ pattern: String) -> Bool {
            let next = rest.replacingOccurrences(of: pattern, with: " ", options: .regularExpression)
            defer { rest = next }
            return next != rest
        }
        if let m = rest.firstMatch(of: #/formality (\d+)/100/#), let formality = Int(m.1), formality < 50 { casual = true }
        _ = remove(#"(?:formality|verbosity) \d+/100"#)
        _ = remove(#"\b(?:no|without|avoids?|avoiding|never uses?|does not use|absence of|lacks) (?:(?:punctuation )?emojis?|exclamation (?:marks?|points?)|slang)(?: (?:or|and) (?:emojis?|exclamation (?:marks?|points?)|slang))*\b"#)
        _ = remove(#"\b(?:emojis?|slang) (?:is |are )?(?:absent|avoided|not used|never used)\b"#)
        _ = remove(#"\b(?:standard|normal|proper|correct|conventional|appropriate|regular) (?:japanese )?punctuation\b"#)
        if isOneSentence { _ = remove("箇条書き|リスト|段落|構造(?:化|的)?|構成|論理的?|整理|手順|改行") }
        if !hasKatakana { _ = remove("英語|英単語|専門用語|技術用語|用語|カタカナ語?|コード") }
        _ = remove("(?:絵文字|感嘆符|スラング)(?:は|を)?(?:使わない|使用しない|なし|用いない)")
        if remove("カジュアル|くだけた|砕けた|口語的?|会話調|会話的|だ・である調?|常体|タメ口") { casual = true }
        _ = remove("です・ます調?|ですます調?|です|ます|" + politeWords)
        for word in rest.split(whereSeparator: { !$0.isLetter }) {
            if casualEnglish.contains(String(word)) { casual = true; continue }
            if plainEnglish.contains(String(word)) { continue }
            if isOneSentence, structureEnglish.contains(String(word)) { continue }
            if !hasKatakana, termEnglish.contains(String(word)) { continue }
            // 「丁寧ではない」「敬語なし」は、丁寧にする文体ではない
            guard !word.contains("ない"), !word.contains("なし") else { return false }
            // 日本語の説明は、知っている語を除いて助詞などだけが残ればよい
            guard word.allSatisfy({ "はをがのにでともやへなだすするしてい".contains($0) }) else { return false }
        }
        return !casual || !isPolite(text)
    }

    private static func isPolite(_ text: String) -> Bool { !OutputGuard.keepsRegister(source: "", output: text) }

    private static let politeWords = [
        "丁寧語", "丁寧さ", "丁寧", "敬語", "謙譲語", "尊敬語", "礼儀正し[いく]", "フォーマル", "敬体", "ビジネス", "公的", "中立的?",
        "簡潔さ?", "簡明", "明確", "明瞭", "端的", "率直", "直接的", "短い", "短め", "短く", "短文", "長い", "長め", "シンプル", "詳細", "詳しい",
        "文体", "文章", "文", "表現", "口調", "言葉[づ遣]かい", "言葉遣い", "傾向", "中程度", "適度", "常に", "主に", "基本的", "全体的", "やや", "比較的",
        "使用", "使う", "使い", "用いる", "用い", "好む", "多い", "多く", "ある", "あり", "指示", "依頼", "質問", "説明", "技術的?", "内容",
    ].joined(separator: "|")

    private static let casualEnglish: Set<String> = ["casual", "informal", "colloquial", "conversational", "relaxed", "plain", "neutral", "mixed", "mix", "mixes"]

    private static let structureEnglish: Set<String> = [
        "list", "lists", "listing", "bullet", "bullets", "bulleted", "numbered", "steps", "step", "structure", "structures", "structured", "paragraph", "paragraphs",
        "organized", "organization", "logical", "logically", "sequential", "sections", "heading", "headings", "formatting", "format", "formatted", "layout",
        "transition", "transitions", "connectors", "connectives", "varied", "varying", "compound", "complex",
    ]
    private static let termEnglish: Set<String> = [
        "english", "loanword", "loanwords", "katakana", "jargon", "term", "terms", "terminology", "vocabulary", "word", "words", "code", "coding", "programming",
        "identifiers", "names", "product", "specialized", "domain", "software", "development",
    ]

    private static let plainEnglish: Set<String> = Set("""
        a an the and or but with of in to for by at as is are be on from that this it its their user users writer writes write writing uses use using used \
        prefers prefer preferred favors maintains maintain maintaining keeps keeping tends tend often usually generally mostly typically always sometimes consistently \
        very quite fairly somewhat slightly highly moderately moderate medium high low level levels balanced consistent \
        formal formality formally polite politely politeness courteous respectful professional professionally business desu masu keigo teineigo honorific honorifics japanese \
        short shorter brief briefly concise concisely conciseness succinct direct directly straightforward simple clear clearly clarity terse long longer length lengths detailed detail verbose verbosity \
        sentence sentences phrase phrases phrasing style styles tone language expression expressions text texts message messages communication communicative wording writer speaker overall generally primarily mainly mostly frequently commonly \
        instruction instructions instructional instructive request requests requesting command commands imperative question questions statements statement technical task tasks focused explanatory informative
        """.split(whereSeparator: \.isWhitespace).map(String.init))

    // MARK: - 人名

    private static let honorific = "さん|様|さま|くん|君|ちゃん|氏|先生|部長|課長|社長|専務|常務|係長|主任"
    /// 名前ではない、敬称の付いた言葉
    private static let notNames = "皆さん|みなさん|皆様|皆さま|みなさま|お客様|お客さま|お客さん|お疲れ様|お疲れさま|ご苦労様|たくさん|様子|仕様|同様|多様|模様"

    /// 敬称の付いた名前が、画面にその字では出ていないか（ヤノさん・矢のさん → 矢野さん）
    static func namesSomeoneNotOnScreen(_ text: String, screen: String) -> Bool {
        guard screen.contains(where: { CharClass($0).isCJK || $0.isLetter }) else { return false }
        let rest = text.replacingOccurrences(of: notNames, with: "、", options: .regularExpression)
        var start = rest.startIndex
        while let r = rest.range(of: honorific, options: .regularExpression, range: start..<rest.endIndex) {
            let name = rest[..<r.lowerBound].suffix(while: { !"、，。！？ ".contains($0) }).suffix(2)
            if name.isEmpty || !screen.contains(name) { return true }
            start = r.upperBound
        }
        return false
    }
}

private extension StringProtocol {
    /// 条件に合う文字が続く、末尾の部分
    func suffix(while condition: (Character) -> Bool) -> SubSequence {
        var i = endIndex
        while i > startIndex, condition(self[index(before: i)]) { i = index(before: i) }
        return self[i...]
    }
}

/// 辞書や画面の語に音が近い言葉が、別の字で書かれていないか（辞書に Git があるときの「ギット」、画面に矢野があるときの「ヤノ」）
enum NearbyTerm {
    private struct Heard {
        var surface: String
        var reading: String
        var sound: [Character]
        var vowels: [Character]
        var hasKatakana: Bool
    }

    static func isNear(_ text: String, terms: [String]) -> Bool {
        guard !terms.isEmpty else { return false }
        let heard = Self.heard(text)
        return terms.contains { term in
            // 「Claude Code」は「Claude」だけでも話す
            let words = term.split(separator: " ").map(String.init)
            return (words.count > 1 ? words + [term] : [term]).contains { word in
                let isLatin = word.allSatisfy { !CharClass($0).isCJK }
                return isLatin ? isNear(latin: word, heard) : isNear(japanese: word, heard)
            }
        }
    }

    /// 続いた 3 語までをつないだものを、すべて比べる（音声認識は知らない語をいくつかに分けて書く）
    private static func heard(_ text: String) -> [Heard] {
        let tokens = ScreenNameFixer.tokens(text)
        var result: [Heard] = []
        for i in tokens.indices {
            var surface = "", reading = ""
            for t in tokens[i...].prefix(3) {
                guard t.surface.contains(where: \.isLetter) else { break }
                surface += t.surface
                reading += t.reading.isEmpty ? t.surface : t.reading
                let romaji = plain(reading)
                result.append(Heard(surface: surface, reading: loose(romaji), sound: Phonetic.key(romaji: romaji),
                                    vowels: Phonetic.vowels(romaji: romaji), hasKatakana: surface.contains(where: CharClass.isKatakana)))
            }
        }
        return result
    }

    private static func isNear(latin term: String, _ heard: [Heard]) -> Bool {
        let letters = term.lowercased().filter { $0.isASCII && $0.isLetter }
        guard letters.count >= 2 else { return false }
        // 「Git」の g は、英語の決まり（ge・gi は j の音）のとおりには読まないことがあるので、ローマ字としても読む
        let sounds = [Phonetic.key(english: letters), Phonetic.key(romaji: letters)].filter { $0.count >= 2 }
        let vowels = Phonetic.vowels(english: letters)
        return heard.contains { h in
            sounds.contains { sound in
                // ひらがなや漢字はふつうの言葉がほとんどなので、子音が同じで、母音もその順に出てくるときだけ
                h.hasKatakana ? Phonetic.distance(h.sound, sound) <= 0.25 : h.sound == sound && contains(h.vowels, vowels)
            }
        }
    }

    private static func isNear(japanese term: String, _ heard: [Heard]) -> Bool {
        let reading = loose(plain(ScreenNameFixer.tokens(term).map { $0.reading.isEmpty ? $0.surface : $0.reading }.joined()))
        guard reading.count >= 3 else { return false }
        return heard.contains { h in
            guard h.surface != term else { return false }
            // 5 字（「yamada」なら 6 字）以上なら、1〜2 字の聞き違いも近いとみなす
            return h.reading == reading || (reading.count >= 5 && Phonetic.ratio(Array(h.reading), Array(reading)) <= 0.2)
        }
    }

    private static func contains(_ all: [Character], _ part: [Character]) -> Bool {
        var rest = part[...]
        for c in all where c == rest.first { rest.removeFirst() }
        return rest.isEmpty
    }

    private static func plain(_ reading: String) -> String {
        // 辞書にない語の「ッ」は「~tsu」と読まれる（ギット → gi~tsuto）
        reading.replacingOccurrences(of: "~tsu", with: "").folding(options: .diacriticInsensitive, locale: nil).lowercased().filter(\.isLetter)
    }

    /// 長音の書き方の違い（ou・oo・o）を除く
    private static func loose(_ romaji: String) -> String {
        romaji.replacingOccurrences(of: "ou", with: "o").replacingOccurrences(of: #"([aiueo])\1"#, with: "$1", options: .regularExpression)
    }
}
