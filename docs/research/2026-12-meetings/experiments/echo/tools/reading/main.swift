// 標準入力の 1 行ごとに読み（ローマ字）を出す。表記の違い（明日/あした、綺麗/きれい）を誤りに数えないため
import Foundation
while let line = readLine() {
    let s = line.precomposedStringWithCompatibilityMapping as NSString
    let tok = CFStringTokenizerCreate(nil, s, CFRangeMake(0, s.length), kCFStringTokenizerUnitWordBoundary, Locale(identifier: "ja") as CFLocale)
    var out = ""
    while CFStringTokenizerAdvanceToNextToken(tok) != [] {
        let r = CFStringTokenizerGetCurrentTokenRange(tok)
        let surface = s.substring(with: NSRange(location: r.location, length: r.length))
        guard surface.rangeOfCharacter(from: .alphanumerics) != nil else { continue }
        out += (CFStringTokenizerCopyCurrentTokenAttribute(tok, kCFStringTokenizerAttributeLatinTranscription) as? String) ?? surface
    }
    print(out.lowercased().filter { $0.isLetter || $0.isNumber })
}
