import Foundation

/// 会議の前に渡しておく資料 1 つ。出典に短い範囲を示せるよう、段落・箇条書きの項目・表の行に分けて持つ
struct MaterialDocument: Equatable, Sendable {
    /// 文字があったところの番号（1 から）
    enum Place: Equatable, Codable, Sendable {
        case page(Int), slide(Int)

        var label: String {
            switch self {
            case .page(let n): return t("\(n) ページ", "p. \(n)")
            case .slide(let n): return t("スライド \(n)", "slide \(n)")
            }
        }
    }

    struct Block: Equatable, Codable, Sendable {
        var text: String
        var place: Place?
    }

    var title: String
    var blocks: [Block]
}

/// 1 回の会議で渡す資料。0 件でもよい
struct CueMaterials: Equatable, Sendable {
    var documents: [MaterialDocument] = []

    /// 渡す資料の合計の上限（トークン）。画面では「約 12 万字」と見せる。測ったのは約 2.7 万トークンまで。これより多いと、OpenAI の 1 分あたりの上限に当たりやすくなる
    static let limit = 102_000
    /// 出典の一節として見せられる長さ（文字）。これより長い段落は、文の終わりで分ける
    static let longestBlock = 600

    /// 段落・箇条書きの項目・表の行に分ける。見出しは、続く段落と同じまとまりに入れる
    static func split(_ text: String) -> [String] {
        var blocks: [String] = [], paragraph: [String] = []
        func flush() {
            if !paragraph.isEmpty { blocks += shorten(paragraph.joined(separator: "\n") + "\n") }
            paragraph = []
        }
        for line in text.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            let isHeading = trimmed.hasPrefix("#")
            let isItem = trimmed.range(of: #"^([-*+・•|]|\d+[.)])\s*\S"#, options: .regularExpression) != nil
            if trimmed.isEmpty {
                // 見出しの後の空行では区切らない
                if !(paragraph.count == 1 && paragraph[0].hasPrefix("#")) { flush() }
            } else {
                if isHeading || (isItem && !(paragraph.count == 1 && paragraph[0].hasPrefix("#"))) { flush() }
                paragraph.append(isHeading ? trimmed : line)
            }
        }
        flush()
        return blocks
    }

    /// PDF の 1 ページのように、空行のない長い文を、文か行の終わりで分ける
    private static func shorten(_ text: String) -> [String] {
        guard text.count > longestBlock else { return [text] }
        var blocks: [String] = [], current = "", length = 0
        for character in text {
            current.append(character)
            length += 1
            let isEnd = character == "\n" || character == "。" || character == "．"
            if (isEnd && length >= longestBlock / 2) || length >= longestBlock * 2 {
                blocks.append(current)
                (current, length) = ("", 0)
            }
        }
        // 短い残りは、前のまとまりに付ける
        if length < 40, !blocks.isEmpty { blocks[blocks.count - 1] += current } else { blocks.append(current) }
        return blocks
    }

    /// OpenAI に渡す資料。区切りごとに、資料を通した番号（1 から）を付ける
    var numberedText: String {
        var number = 0
        return documents.map { document in
            "\n# 資料: \(Self.safe(document.title.replacingOccurrences(of: "\n", with: " ")))\n" + document.blocks.map { block in
                number += 1
                return "[\(number)] " + Self.safe(block.text.hasSuffix("\n") ? String(block.text.dropLast()) : block.text) + "\n"
            }.joined()
        }.joined()
    }

    /// 資料を囲む印と、こちらが付ける番号を、資料の中の文字でまねられないようにする。ほかの文字は、測ったときと同じまま送る
    static func safe(_ text: String) -> String {
        text.replacingOccurrences(of: #"<(?=\s*/?\s*(資料|発言|直近の会話|質問))"#, with: "＜", options: .regularExpression)
            .replacingOccurrences(of: #"(?m)^([ \t]*)\[(\d+)\]"#, with: "$1［$2］", options: .regularExpression)
    }

    /// 番号の一節。範囲の外なら nil
    func citation(number: Int) -> CueCitation? {
        var index = number - 1
        guard index >= 0 else { return nil }
        for document in documents {
            if index < document.blocks.count {
                let block = document.blocks[index]
                return CueCitation(document: document.title, place: block.place, quote: block.text.trimmingCharacters(in: .whitespacesAndNewlines), number: number)
            }
            index -= document.blocks.count
        }
        return nil
    }
}

struct CueCitation: Equatable, Sendable {
    var document: String
    var place: MaterialDocument.Place?
    /// 原文の一節
    var quote: String
    /// OpenAI に渡した番号
    var number: Int

    /// 「準備メモ.pdf　2 ページ」
    var source: String { document + (place.map { t("　", ", ") + $0.label } ?? "") }
}

/// 資料の合計が多すぎるときの案内
struct CueMaterialsOverflow: LocalizedError, Equatable, Sendable {
    var tokens: Int
    var limit: Int
    /// 外せば収まる資料。1 つで足りるなら 1 つだけ
    var removable: [String] = []

    /// sizes は、資料の名前とトークン数。収まっていれば nil
    init?(_ sizes: [(title: String, tokens: Int)], limit: Int = CueMaterials.limit) {
        let total = sizes.reduce(0) { $0 + $1.tokens }
        guard total > limit else { return nil }
        self.limit = limit
        tokens = total
        // 1 つで足りるなら、足りる中でいちばん小さいもの。足りなければ大きい順に
        if let one = sizes.filter({ total - $0.tokens <= limit }).min(by: { $0.tokens < $1.tokens }) {
            removable = [one.title]
        } else {
            var rest = total
            for item in sizes.sorted(by: { $0.tokens > $1.tokens }) where rest > limit {
                removable.append(item.title)
                rest -= item.tokens
            }
        }
    }

    var errorDescription: String? {
        // 資料が多いか名前が長いと、案内が画面からあふれるので、名前は 3 つまで、長い名前は途中を省く
        let names = removable.prefix(3).map { $0.count > 40 ? $0.prefix(24) + "…" + $0.suffix(15) : $0 }, more = removable.count - names.count
        let ja = names.map { "「\($0)」" }.joined() + (more > 0 ? "ほか \(more) 件" : ""), en = names.map { "“\($0)”" }.joined(separator: ", ") + (more > 0 ? " and \(more) more" : "")
        let size = MaterialsSize.characters(tokens, isOver: true), limit = MaterialsSize.characters(limit)
        return t("資料が多すぎるので、何も送っていません（合計\(size)、上限は\(limit)）。\(ja)を外すと収まります",
                 "Nothing was sent because the documents are too long (\(size) in total; the limit is \(limit)). Remove \(en) to fit")
    }
}
