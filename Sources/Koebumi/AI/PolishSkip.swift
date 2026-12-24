import Foundation

/// 短くて直す所のない文を、AI を待たずに入力してよいかを決める。迷うときは AI に渡す。
///
/// 条件は、利用者の録音を Haas ja v1.5 で認識し直し、決まった処理だけの文と Apple のオンデバイスモデルの文を比べて決めた（2026-12-24）。
/// 決めるのに使った 109 件では、語が変わった割合は 20 字以下で 74 件中 8 件、21〜30 字で 23 件中 15 件だった。
/// 20 字以下で変わった語は、カタカナを英字に直したもの、助詞の足し引き、言い直しの反映など。前と後ろのものは AI が要るので、下の条件で AI に渡す。
/// 助詞の足し引きは、話した言葉をそのまま残すという整形の決まりから外れるので、防ぐ条件は置かない。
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
        // 文脈を見て直す聞き取られ方と、前に利用者が直した語
        let heard = Array(request.aliasHints.keys) + request.corrections.map(\.original)
        return !heard.contains { !$0.isEmpty && text.localizedCaseInsensitiveContains($0) }
    }

    /// かな・漢字・数字と記号だけの日本語か。英字は大文字・小文字や綴りの直しが要ることがあるので AI に渡す。
    /// 漢字だけの文（「了解。」）は中国語と見分けられないので、話す言語の先頭が日本語のときだけ日本語とみなす
    private static func isPlainJapanese(_ text: String, languages: [String]) -> Bool {
        let classes = text.map { CharClass($0) }
        guard !classes.contains(where: { $0 == .latin || $0 == .newline }) else { return false }
        return classes.contains(.kana) || (classes.contains(.han) && languages.first?.hasPrefix("ja") == true)
    }

    /// AI で直す所がありそうな書き方
    private static let needsPolish = [
        // フィラー（「あの人」「うん」のように違うこともあるが、AI に渡しておく）
        "えー|えっ|ええ|あー|うー|うん|んー|あの|そのー|その、|こう、|なんか|まあ|まぁ",
        // 言い直し
        "いや|違う|ちがう|違います|間違え|まちがえ|訂正|やっぱ|じゃなく|ではなく|じゃない|というか|ていうか|もとい|[、，]あ[、，]",
        // 繰り返し（「明日、明日」「わ、わたし」）
        #"(.{2,})[、，。]?\1|(.)[、，]\2"#,
        // 列挙と改行の合図
        "つ目|まず|最初に|はじめに|次に|最後に|第[0-9一二三]|箇条書き|改行|段落|新しい行|次の行",
        // 音声認識がカタカナで書いた英語の名前かもしれない語。測った中で英字に直された語は 4 字と 7 字だった
        "[ァ-ヺー]{4,}",
        // 疑問文なのに句点で終わっている
        "(?:何|なに|なん[でかの]|誰|だれ|どこ|いつ|どう|なぜ|どれ|どの|どっち|どちら|どんな|いくら|いくつ).*。|[かの]。",
    ].joined(separator: "|")
}
