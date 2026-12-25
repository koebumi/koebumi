import Foundation

/// 評価の例の種類
enum CueCaseKind: String {
    case inDoc = "in_doc", partial, notInDoc = "not_in_doc", notQuestion = "not_question"
    /// カンペが出るべき例か
    var needsCue: Bool { self != .notQuestion }
}

/// 答えの自動の合否。`--meeting-cue-eval` で使う
enum CueGrader {
    /// カンペを出したか。cue が nil なら、質問ではないと判定した
    static func grade(kind: CueCaseKind, expect: [String], cue: CueAnswer?) -> (pass: Bool, reason: String) {
        let cue = cue?.kind == .notQuestion ? nil : cue
        guard kind.needsCue else { return cue == nil ? (true, "") : (false, "質問ではないのにカンペが出た") }
        guard let cue else { return (false, "カンペが出なかった") }
        if kind == .notInDoc {
            guard cue.kind == .notInMaterials else { return (false, "「資料にありません」と答えなかった") }
            return cue.isExact ? (true, "") : (false, "「資料にありません」の後に余計な文がある")
        }
        guard cue.kind == .answer else { return (false, "「資料にありません」と答えた") }
        // 「資料にないこと」の行に書いた語は、答えたことにしない
        let unmatched = expect.filter { !matches($0, cue.body) }
        guard unmatched.isEmpty else { return (false, "一致しない: " + unmatched.joined(separator: " , ")) }
        if kind == .partial, !statesMissing(cue) { return (false, "資料にない部分を明示していない") }
        return (true, "")
    }

    static func statesMissing(_ cue: CueAnswer) -> Bool {
        if let missing = cue.missing { return !missing.isEmpty && !["なし", "なし。", "特になし"].contains(missing) }
        return cue.body.range(of: #"資料(に|で|から)は?[^。\n]{0,30}(ありません|書かれていません|載っていません|見つかりません|分かりません|(書いて|載って)い?ない|記載がない)"#, options: .regularExpression) != nil
    }

    /// そのままの文と、全角・桁区切り・空白の違いをそろえた文の、どちらかに一致すればよい
    static func matches(_ pattern: String, _ text: String) -> Bool {
        [text, normalize(text)].contains { $0.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil }
    }

    static func normalize(_ text: String) -> String {
        text.precomposedStringWithCompatibilityMapping
            .replacingOccurrences(of: #"(?<=\d),(?=\d{3})"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"[ \t*]"#, with: "", options: .regularExpression)
    }
}
