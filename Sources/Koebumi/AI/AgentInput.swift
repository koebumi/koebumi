import Foundation

/// エージェント（端末の Claude Code・Codex と T3 Code）に話した内容のうち、スラッシュコマンドを扱う。
/// AI を使わない決まった処理で、整形の前に行う。
enum AgentInput {
    /// 「スラッシュ コンパクト」のように、スラッシュコマンドだけを話したら「/compact」を返す。
    /// 知らないコマンドや、続けて別のことも話したときは nil（いつもどおり整形する）。
    /// common は、commands のうち、ほかの候補が増えても同じ言い方で呼べるようにするもの（T3 Code のどのスレッドでも使えるコマンド）。
    /// プラグインのスキル（yomiyasu:yomiyasu）は、「:」の後ろの名前だけでも呼べる。同じ名前がほかにあれば「:」のないほうを選び、
    /// 「:」の付いたもの同士で重なれば、プラグイン名も付けて話したときだけ選ぶ
    static func slashCommand(_ raw: String, commands: [String], common: [String] = []) -> String? {
        guard let spoken = spokenName(raw) else { return nil }
        let common = common.filter(commands.contains)
        let plain = commands.filter { !$0.contains(":") }
        guard plain.count < commands.count else { return match(spoken, commands: commands, common: common) }
        let shortName = { (command: String) in command.split(separator: ":").last.map(String.init) ?? command }
        let taken = Set(plain.flatMap(names).map(latinKey))
        // 大文字や記号だけが違う名前（draw と Draw）も、声では区別できないので重なったとみなす
        let unique = Dictionary(grouping: Set(commands).subtracting(plain)) { latinKey(shortName($0)) }.values.filter { $0.count == 1 }.map { $0[0] }
        let short = Dictionary(uniqueKeysWithValues: unique.map { (shortName($0), $0) })
            .filter { name, _ in !names(name).contains { taken.contains(latinKey($0)) } }
        let romaji = romaji(spoken)
        if let exact = short.first(where: { latinKey($0.key) == romaji }) { return "/" + exact.value }
        if let found = match(spoken, commands: commands, common: common) {
            let command = String(found.dropFirst()), name = shortName(command)
            // 短い名前が重なっているものは、プラグイン名も付けて話したときだけ
            guard command.contains(":"), short[name] == nil, let romaji else { return found }
            let distance = { (name: String) in Phonetic.ratio(Array(romaji), Array(latinKey(name))) }
            if distance(command) < distance(name) { return found }
        }
        return match(spoken, commands: plain, common: common)
            ?? match(spoken, commands: short.keys.sorted(), common: []).flatMap { short[String($0.dropFirst())] }.map { "/" + $0 }
    }

    /// 「スラッシュ」の後に話した名前。「スラッシュ」で始まっていなければ nil
    private static func spokenName(_ raw: String) -> String? {
        let text = raw.trimmingCharacters(in: .whitespaces)
        // 音声認識が「スラッシュ」を縮めて書くことがある（スラス・スラシュ）
        guard let prefix = text.range(of: #"^(?:スラッシュ(?:コマンド)?|スラッシ|スラシュ|スラス|slash(?:\s+command)?|/|／)[\s、，,]*"#,
                                      options: [.regularExpression, .caseInsensitive]) else { return nil }
        var spoken = text[prefix.upperBound...].trimmingCharacters(in: CharacterSet(charactersIn: " 　、。，．,.!！"))
        // 英語の名前の後に残った「と」は、カタカナ語の最後の「ト」（コンテクスト → Contextと）なので除く
        if let last = spoken.last, "とをでに".contains(last), spoken.dropLast().allSatisfy(\.isASCII) { spoken.removeLast() }
        return spoken.isEmpty ? nil : spoken
    }

    /// 話した名前のローマ字。読みの分からない語があれば nil
    private static func romaji(_ spoken: String) -> String? {
        if spoken.allSatisfy(\.isASCII) { return latinKey(spoken) }
        let tokens = ScreenNameFixer.tokens(spoken)
        guard !tokens.isEmpty, tokens.allSatisfy({ !$0.reading.isEmpty || $0.surface.allSatisfy(\.isASCII) }) else { return nil }
        return latinKey(tokens.map { $0.reading.isEmpty ? $0.surface : $0.reading }.joined())
    }

    private static func match(_ spoken: String, commands: [String], common: [String]) -> String? {
        if spoken.allSatisfy({ $0.isASCII }) {
            let key = latinKey(spoken)
            if let exact = commands.first(where: { latinKey($0) == key }) ?? commands.first(where: { names($0).contains { latinKey($0) == key } }) {
                return "/" + exact
            }
            // 音声認識が英語の名前を崩して書いたもの（grill me → Grealmi・Giri me）は、英語として読んだ音とローマ字として読んだ音で比べる。
            // 子音が 1 つだけの音（hogehoge → s）は、短いコマンド（usage）に一致しやすいので使わない
            let sounds = [Phonetic.key(english: spoken), Phonetic.key(romaji: key)].filter { $0.count >= 2 }
            return nearest(commands, common) { closest(romaji: key, sounds: sounds, vowels: Phonetic.vowels(english: spoken), commands: $0) }
        }
        // 日本語で書いた名前は、読みのローマ字（読みやす → yomiyasu）と、英語の発音（コンパクト → compact）の近いほうで比べる
        let tokens = ScreenNameFixer.tokens(spoken)
        guard let romaji = romaji(spoken) else { return nil }
        let sound = Phonetic.key(romaji: romaji)
        // ひらがなと漢字だけの文は、子音の並びが偶然そろいやすい（消して → exit、いらない → run）。読みの綴りも名前に近いとき（読みやす・もでる）だけ拾う
        let isJapanese = !spoken.unicodeScalars.contains { (0x30A1...0x30FA).contains($0.value) || ($0.isASCII && $0.properties.isAlphabetic) }
        let match = { (commands: [String]) -> Match? in
            closest(romaji: romaji, sounds: [sound], vowels: Phonetic.vowels(romaji: romaji), commands: commands)
                .flatMap { isJapanese && $0.spelling > 0.5 ? nil : $0 }
        }
        let startsWithParticle = particles.contains(tokens[0].surface)
        if startsWithParticle || !common.isEmpty,
           let exact = commands.first(where: { names($0).contains { latinKey($0) == romaji } }) { return "/" + exact }
        if startsWithParticle {
            // 「スラッシュを付けて」は、記号の話をしている文。「でバッグ」「もでる」のように、コマンドの名前の頭が助詞に見えるだけのものは、
            // 残りがかなだけで、音が名前と同じときに限って拾う。ひらがなの文（とかいて）は音が偶然そろいやすいので、綴りの近さも確かめる
            let rest = tokens.dropFirst().map(\.surface).joined()
            guard tokens[0].surface != "を", sound.count >= 3, let found = match(commands), found.distance == 0,
                  isKana(rest, 0x30A1...0x30FC) || (isKana(rest, 0x3041...0x30FC) && found.spelling <= 0.34) else { return nil }
            return "/" + found.command
        }
        let kana = kanaKey(spoken)
        if let command = commands.first(where: { readings[$0].map(kanaKey) == kana }) { return "/" + command }
        return nearest(commands, common, match)
    }

    /// 「スラッシュ」の直後にあれば、コマンドの名前ではなく文の続きとみなす助詞
    private static let particles: Set = ["を", "の", "が", "は", "で", "に", "も", "と", "へ", "や", "から", "まで", "より", "だけ", "って", "とか",
                                         "には", "では", "など"]

    /// よく使うコマンドの、ふつうの言い方。音の近いスキル（サイドと wizard は、子音がどちらも s d）が増えても、ひらがなで書かれても、必ずこのコマンドにする
    private static let readings = ["compact": "コンパクト", "clear": "クリア", "fork": "フォーク", "goal": "ゴール", "model": "モデル",
                                   "side": "サイド", "usage-limits": "ユーセージリミッツ"]

    /// ひらがなをカタカナにそろえ、長音と区切りを除く
    private static func kanaKey(_ s: String) -> String {
        (s.applyingTransform(.hiraganaToKatakana, reverse: false) ?? s).filter { !"ー・".contains($0) && !$0.isWhitespace }
    }

    private static func isKana(_ s: String, _ range: ClosedRange<UInt32>) -> Bool {
        !s.isEmpty && s.unicodeScalars.allSatisfy { range.contains($0.value) }
    }

    private typealias Match = (command: String, distance: Double, spelling: Double)

    /// common だけで見つかる言い方は、そのコマンドにする。ただし、音が名前とまったく同じ候補がほかにあって、そちらのほうが近ければ
    /// （ウィザード → side ではなく wizard）、それを選ぶ
    private static func nearest(_ commands: [String], _ common: [String], _ match: ([String]) -> Match?) -> String? {
        let best = match(commands)
        guard !common.isEmpty, let usual = match(common) else { return best.map { "/" + $0.command } }
        return "/" + (best.flatMap { $0.distance == 0 ? $0 : nil } ?? usual).command
    }

    /// 音がいちばん近いコマンド。子音が 2 つまでの名前は子音の並びが同じものだけ、3 つなら濁点の有無の違い 1 つまで、
    /// それより長ければ違いが 4 分の 1 までのもの
    private static func closest(romaji: String, sounds: [[Character]], vowels: [Character], commands: [String]) -> Match? {
        let sounds = sounds.filter { !$0.isEmpty }
        guard let shortest = sounds.map(\.count).min() else { return nil }
        let scored = commands.map { command -> (command: String, distance: Double, spelling: Double) in
            let spelling = names(command).map { Phonetic.ratio(Array(romaji), Array(latinKey($0))) }.min() ?? 1
            let sound = names(command).flatMap { name in
                let english = Phonetic.key(english: name.replacingOccurrences(of: "-", with: " "))
                return sounds.map { Phonetic.distance($0, english) }
            }.min() ?? 1
            return (command, min(spelling, sound), spelling)
        }
        let limit = shortest < 3 ? 0 : shortest == 3 ? 0.5 / 3 : 0.25
        guard let best = scored.map(\.distance).min(), best <= limit + 1e-9 else { return nil }
        // 子音が同じ（クリア → clear・color）なら母音の並びが近いほう。それも同じなら綴りが近いほう（グリルのみ → grill-me・grilling）。
        // ただし子音が 3 つまでの短い名前は、綴りでは決めない（声浪 koerou → clear・color は、どちらとも言えない）
        let ranked = scored.filter { $0.distance == best }.map { candidate in
            (candidate.command, Phonetic.ratio(vowels, Phonetic.vowels(english: candidate.command.replacingOccurrences(of: "-", with: " "))),
             shortest > 3 ? candidate.spelling : 0)
        }
        guard let top = ranked.min(by: { ($0.1, $0.2) < ($1.1, $1.2) }),
              ranked.filter({ $0.1 == top.1 && $0.2 == top.2 }).count == 1
        else { return nil }
        return scored.first { $0.command == top.0 }
    }

    /// コマンドの呼び方。複数形のコマンドは単数でも呼べる（ワークフロー → workflows）
    private static func names(_ command: String) -> [String] {
        command.count > 3 && command.hasSuffix("s") ? [command, String(command.dropLast())] : [command]
    }

    /// 小文字の英字と数字だけにする（読みの長音の記号も外す: kopī → kopi）
    private static func latinKey(_ s: String) -> String {
        String(s.lowercased().folding(options: .diacriticInsensitive, locale: nil).filter { $0.isLetter || $0.isNumber })
    }
}

/// カタカナで書いた語と英語の綴りを、子音の並びで比べる（コンパクト・compact はどちらも k m p k t）。
/// 英語は発音の決まり（語末の er を読まない、ge・gi は濁った音など）で、カタカナはローマ字にしてから子音を取り出す
enum Phonetic {
    static func key(katakana: String) -> [Character] { key(romaji: romaji(katakana: katakana)) }

    static func romaji(katakana: String) -> String {
        let latin = katakana.filter { $0 != "・" && !$0.isWhitespace }.applyingTransform(.toLatin, reverse: false) ?? ""
        return latin.folding(options: .diacriticInsensitive, locale: nil).lowercased().filter(\.isLetter)
    }

    static func key(romaji: String) -> [Character] {
        // ン の後の p・b・m は m（コンパクト konpakuto → kompakuto）
        consonants(romaji.lowercased().replacingOccurrences(of: #"n(?=[pbm])"#, with: "m", options: .regularExpression))
    }

    /// 母音の並び（子音が同じ語を見分ける）。英語の y は i として数え、続いた同じ母音はまとめる
    static func vowels(romaji: String) -> [Character] { vowelSequence(romaji.lowercased()) }
    static func vowels(english: String) -> [Character] { vowelSequence(english.lowercased().replacingOccurrences(of: "y", with: "i")) }

    private static func vowelSequence(_ s: String) -> [Character] {
        var out: [Character] = []
        for c in s where "aeiou".contains(c) && out.last != c { out.append(c) }
        return out
    }

    static func key(english: String) -> [Character] {
        var s = english.lowercased().filter { $0.isLetter || $0 == " " }
        let rules: [(String, String)] = [
            (#"tion|sion"#, "syon"), (#"c(?=[eiy])"#, "s"), (#"g(?=[eiy])"#, "j"),
            // 母音の後の r は、次が母音でなければ読まない（recorder → レコーダー、clear → クリア）
            (#"(?<=[aeiou])r+(?![aeiouy])"#, ""),
        ]
        for (pattern, replacement) in rules {
            s = s.replacingOccurrences(of: pattern, with: replacement, options: .regularExpression)
        }
        return consonants(s.filter(\.isLetter))
    }

    /// 子音だけを残す。両方に共通の言い換え（sh → s、l → r、v → b など）をしてから、母音と h・w・y を除き、続いた同じ音をまとめる
    private static func consonants(_ s: String) -> [Character] {
        var s = s
        // ch は k と分けるため、大文字の C にしておく
        for (a, b) in [("tch", "C"), ("ch", "C"), ("sh", "s"), ("ph", "f"), ("th", "s"), ("ck", "k"), ("qu", "kw"), ("x", "ks")] {
            s = s.replacingOccurrences(of: a, with: b)
        }
        let map: [Character: Character] = ["l": "r", "v": "b", "z": "s", "j": "s", "c": "k", "q": "k"]
        var out: [Character] = []
        for c in s {
            guard !"aeiouhwy".contains(c) else { continue }
            let m = map[c] ?? c
            if out.last != m { out.append(m) }
        }
        return out
    }

    /// 子音の並びの違いの割合。0 なら同じ音。濁点の有無の違い（k と g、t と d、p と b）は半分と数える（グリルミー → クリーム）。
    /// 最初の子音が違えば別の語とみなす（say lang → seiran は近いが、grilling ではない）
    static func distance(_ a: [Character], _ b: [Character]) -> Double {
        guard let first = a.first, let other = b.first, first == other || voicingPairs.contains([first, other]) else { return 1 }
        var row = (0...b.count).map(Double.init)
        for (i, x) in a.enumerated() {
            var diagonal = row[0]
            row[0] = Double(i + 1)
            for (j, y) in b.enumerated() {
                let cost = x == y ? 0 : voicingPairs.contains([x, y]) ? 0.5 : 1
                (diagonal, row[j + 1]) = (row[j + 1], min(row[j + 1] + 1, row[j] + 1, diagonal + cost))
            }
        }
        return row[b.count] / Double(max(a.count, b.count))
    }

    private static let voicingPairs: Set<[Character]> = [["k", "g"], ["g", "k"], ["t", "d"], ["d", "t"], ["p", "b"], ["b", "p"]]

    /// 文字の違いの割合（編集距離を長いほうの長さで割る）
    static func ratio(_ a: [Character], _ b: [Character]) -> Double {
        guard max(a.count, b.count) > 0 else { return 0 }
        return Double(CorrectionDetector.levenshtein(a, b)) / Double(max(a.count, b.count))
    }
}
