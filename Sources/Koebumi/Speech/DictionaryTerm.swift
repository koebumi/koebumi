import Foundation

/// 音声認識に渡す辞書の語。表記と、登録してある聞き取られ方を分けて持つ
struct DictionaryTerm: Equatable, Sendable {
    var term: String
    var heard: [String] = []

    /// 聞き取られ方のうち、かなだけのもの（音声認識に渡す読み）。漢字や英字が混ざるのは誤って書かれた文字なので、読みにならない。
    /// 「クロード・コード」の「・」と空白は、読みでは要らないので除く
    var readings: [String] {
        var seen = Set<String>()
        return heard
            .map { String($0.filter { !$0.isWhitespace && $0 != "・" }) }
            .filter { Self.isKana($0) && seen.insert($0).inserted }
    }

    static func isKana(_ text: String) -> Bool {
        !text.isEmpty && text.unicodeScalars.allSatisfy {
            (0x3041...0x3096).contains($0.value) || (0x30A1...0x30FA).contains($0.value) || $0.value == 0x30FC
        }
    }
}

extension DictionaryTerm {
    init(_ entry: DictionaryEntry) {
        self.init(term: entry.term, heard: entry.aliases)
    }
}

extension TranscriptionRequest {
    /// 辞書に登録した語を先に、画面から拾った語を後に並べる。渡せる数に上限があるエンジンで使う
    var dictionaryFirst: [DictionaryTerm] {
        var seen = Set<String>()
        return (dictionary + vocabulary.map { DictionaryTerm(term: $0) }).filter { !$0.term.isEmpty && seen.insert($0.term).inserted }
    }
}
