import Foundation
import NaturalLanguage

/// 字幕の 1 枚
struct SubtitleCue: Equatable {
    var start: TimeInterval
    var end: TimeInterval
    /// 1 行か 2 行
    var lines: [String]
}

/// 書き起こしの段落（画面と .txt）
struct TranscriptParagraph: Equatable, Identifiable {
    var start: TimeInterval
    var text: String
    var id: TimeInterval { start }
}

/// 書き起こした区間から、字幕（SRT）とテキストを組み立てる
enum Subtitles {
    /// 1 行の幅の上限。日本語 1 字を 1、英数字 1 字を 0.5 と数える（日本語で 20 字、英語で 40 字）
    static let lineWidth = 20.0
    static let maxLines = 2
    /// 短すぎて読めない字幕を出さないための長さ。次の字幕が始まるまでの間にだけ延ばす
    static let minDuration: TimeInterval = 1
    /// 語の間がこれより空いたら、文の途中でも字幕を分ける
    static let maxGap: TimeInterval = 1.5
    /// 文字数で割り振った文の終わりを、無音に合わせて動かす幅の上限
    static let maxShift: TimeInterval = 1.5
    /// 段落の長さの目安（字）
    static let paragraphLength = 250
    /// これより長くなったら、文が終わっていなくても区間の境目で改める（字）。句読点を付けないエンジンで、全部が 1 つの段落になるのを防ぐ
    static let longestParagraph = 400

    // MARK: - SRT

    static func srt(_ sections: [TranscribedSection]) -> String {
        cues(sections).enumerated().map { i, cue in
            "\(i + 1)\n\(timestamp(cue.start)) --> \(timestamp(cue.end))\n\(cue.lines.joined(separator: "\n"))\n"
        }.joined(separator: "\n")
    }

    /// 「01:02:03,456」
    static func timestamp(_ seconds: TimeInterval) -> String {
        let ms = Int((max(0, seconds) * 1000).rounded())
        return String(format: "%02d:%02d:%02d,%03d", ms / 3_600_000, ms / 60_000 % 60, ms / 1000 % 60, ms % 1000)
    }

    /// 字幕に分ける。時刻は重ならず、前に戻らない
    static func cues(_ sections: [TranscribedSection]) -> [SubtitleCue] {
        var cues = sections.sorted { $0.start < $1.start }.flatMap(cues(of:))
        for i in cues.indices {
            if i > 0 { cues[i].start = max(cues[i].start, cues[i - 1].end) }
            let next = i + 1 < cues.count ? cues[i + 1].start : .infinity
            let wanted = max(cues[i].end, cues[i].start + minDuration)
            // 次の字幕が始まっていても、SRT で長さが 0 にならないようにする
            cues[i].end = max(min(wanted, next), cues[i].start + 0.05)
        }
        return cues
    }

    private static func cues(of section: TranscribedSection) -> [SubtitleCue] {
        let chars = Array(section.text)
        let times = characterTimes(section)
        return phrases(chars, times).flatMap { phrase -> [SubtitleCue] in
            let lines = lines(chars, in: phrase)
            return stride(from: 0, to: lines.count, by: maxLines).map { i in
                let group = lines[i..<min(i + maxLines, lines.count)]
                return SubtitleCue(start: times[group.first!.lowerBound].lowerBound, end: times[group.last!.upperBound - 1].upperBound,
                                   lines: group.map { String(chars[$0]) })
            }
        }
    }

    // MARK: - 時刻

    /// 1 字ごとの時刻。
    /// 語の時刻があれば、認識したままの文と表記をそろえた文を突き合わせて使う。なければ、区間の長さを文字数で割り振る
    static func characterTimes(_ section: TranscribedSection) -> [ClosedRange<TimeInterval>] {
        let chars = Array(section.text)
        guard !section.words.isEmpty else { return estimate(chars, section) }
        var raw: [Character] = [], rawTimes: [ClosedRange<TimeInterval>] = []
        for word in section.words {
            let letters = Array(word.text)
            raw += letters
            rawTimes += spread(voiced(word.start...max(word.start, word.end), in: section.speech), over: letters.count)
        }
        guard !raw.isEmpty else { return estimate(chars, section) }
        var times: [ClosedRange<TimeInterval>] = []
        var i = 0
        for change in CorrectionDetector.changes(raw, chars) {
            times += rawTimes[i..<change.old.lowerBound]
            // 書き換わったところには、元の字が占めていた時間を割り振る。元の字がなければ、直前の字の終わりに置く
            let from = change.old.isEmpty ? (change.old.lowerBound > 0 ? rawTimes[change.old.lowerBound - 1].upperBound : rawTimes[0].lowerBound)
                                          : rawTimes[change.old.lowerBound].lowerBound
            let to = change.old.isEmpty ? from : rawTimes[change.old.upperBound - 1].upperBound
            times += spread(from...max(from, to), over: change.new.count)
            i = change.old.upperBound
        }
        times += rawTimes[i...]
        // 語の時刻が前後していても、戻らないようにする
        var latest = section.start
        return times.map {
            let start = max($0.lowerBound, latest)
            latest = max($0.upperBound, start)
            return start...latest
        }
    }

    /// 語の時刻から、前後の無音を除く。Apple の音声認識は、文の最初の語の始まりを、前の文が終わったところに置く
    static func voiced(_ range: ClosedRange<TimeInterval>, in speech: [ClosedRange<TimeInterval>]) -> ClosedRange<TimeInterval> {
        var spans = speech.filter { $0.upperBound > range.lowerBound && $0.lowerBound < range.upperBound }
        // 前の文の終わりや、次の文の始まりに、わずかに掛かっているだけの分は数えない
        while spans.count > 1, spans[0].upperBound - range.lowerBound < 0.15 { spans.removeFirst() }
        while spans.count > 1, range.upperBound - spans[spans.count - 1].lowerBound < 0.15 { spans.removeLast() }
        guard let first = spans.first, let last = spans.last else { return range }
        let start = max(range.lowerBound, first.lowerBound)
        return start...max(start, min(range.upperBound, last.upperBound))
    }

    /// 時刻を返さないエンジンの文に、時刻の目安を付ける。声が出ている時間だけを、文字数で割り振る。
    /// 文の終わりは無音になることが多いので、割り振った位置の近くに無音があれば、そこに合わせる
    private static func estimate(_ chars: [Character], _ section: TranscribedSection) -> [ClosedRange<TimeInterval>] {
        let spans = section.speech.isEmpty ? [section.start...max(section.start, section.end)] : section.speech
        // 声が出ている時間だけを数えた、それぞれの無音の位置と長さ
        var pauses: [(at: TimeInterval, length: TimeInterval)] = []
        var total: TimeInterval = 0
        for (i, span) in spans.enumerated() {
            total += span.upperBound - span.lowerBound
            if i + 1 < spans.count { pauses.append((total, spans[i + 1].lowerBound - span.upperBound)) }
        }
        // 位置の分かった字（0 と最後を含む）と、その間の割り振り
        var fixed: [(char: Int, at: TimeInterval)] = [(0, 0)]
        for i in chars.indices.dropLast() where endsSentence(chars, at: i) {
            let last = fixed[fixed.count - 1]
            let expected = last.at + (total - last.at) * Double(i + 1 - last.char) / Double(chars.count - last.char)
            let near = pauses.filter { $0.at > last.at && abs($0.at - expected) <= maxShift }
            // 近い無音と、長い無音を選ぶ
            if let best = near.min(by: { abs($0.at - expected) - $0.length < abs($1.at - expected) - $1.length }) { fixed.append((i + 1, best.at)) }
        }
        fixed.append((chars.count, total))
        /// 声が出ている時間の at 秒目の、ファイルの中での時刻。無音に当たるときは、始まりなら無音の後、終わりなら無音の前
        func time(_ at: TimeInterval, isStart: Bool) -> TimeInterval {
            var before: TimeInterval = 0
            for (i, span) in spans.enumerated() {
                let end = before + span.upperBound - span.lowerBound
                if i + 1 == spans.count || (isStart ? at < end - 0.001 : at <= end + 0.001) { return min(span.upperBound, span.lowerBound + max(0, at - before)) }
                before = end
            }
            return section.end
        }
        var times: [ClosedRange<TimeInterval>] = []
        for (from, to) in zip(fixed, fixed.dropFirst()) {
            let step = (to.at - from.at) / Double(max(1, to.char - from.char))
            for n in 0..<(to.char - from.char) {
                let start = time(from.at + step * Double(n), isStart: true)
                times.append(start...max(start, time(from.at + step * Double(n + 1), isStart: false)))
            }
        }
        return times
    }

    private static func spread(_ range: ClosedRange<TimeInterval>, over count: Int) -> [ClosedRange<TimeInterval>] {
        let step = count > 0 ? (range.upperBound - range.lowerBound) / Double(count) : 0
        return (0..<count).map { range.lowerBound + step * Double($0)...range.lowerBound + step * Double($0 + 1) }
    }

    // MARK: - 分け方

    /// 字幕を分けるところで区切る（文の終わり、改行、語の間が空いたところ）。続けて 1 行に収まる短い文は、まとめて 1 枚にする
    private static func phrases(_ chars: [Character], _ times: [ClosedRange<TimeInterval>]) -> [Range<Int>] {
        var phrases: [Range<Int>] = []
        var breaksBefore: [Bool] = []
        var start = 0, forced = true
        func close(_ end: Int, forcesNext: Bool) {
            let range = trimmed(chars, start..<end)
            if !range.isEmpty {
                phrases.append(range)
                breaksBefore.append(forced)
                forced = false
            }
            forced = forced || forcesNext
            start = end
        }
        for i in chars.indices {
            // 文が終わった直後の間でも、次の文とまとめない
            if i > 0, times[i].lowerBound - times[i - 1].upperBound >= maxGap { close(i, forcesNext: true) }
            if chars[i].isNewline {
                close(i + 1, forcesNext: true)
            } else if endsSentence(chars, at: i) {
                close(i + 1, forcesNext: false)
            }
        }
        close(chars.count, forcesNext: false)
        var merged: [Range<Int>] = []
        for (phrase, forced) in zip(phrases, breaksBefore) {
            if !forced, let last = merged.last, width(chars[last.lowerBound..<phrase.upperBound]) <= lineWidth {
                merged[merged.count - 1] = last.lowerBound..<phrase.upperBound
            } else {
                merged.append(phrase)
            }
        }
        return merged
    }

    private static let enders: Set<Character> = ["。", "！", "？", "!", "?", "."]
    private static let closers: Set<Character> = ["」", "』", "）", "”", "’", ")", "\"", "'", "】", "〉", "》", "〕"]

    /// i が文の最後の字か。「3.5」や「example.com」の点では区切らない
    private static func endsSentence(_ chars: [Character], at i: Int) -> Bool {
        let next = i + 1 < chars.count ? chars[i + 1] : " "
        if enders.contains(next) || closers.contains(next) { return false }
        var last = i
        while last > 0, closers.contains(chars[last]) { last -= 1 }
        guard enders.contains(chars[last]) else { return false }
        // 「」の中の文が終わって、地の文が続くところ（「はい。」と答えた）では区切らない
        if last < i, chars[i].unicodeScalars.first!.value > 0x7F, !next.isWhitespace { return false }
        return !(chars[last].isASCII && !next.isWhitespace && next.isASCII)
    }

    /// 行の頭に置かない字と、行の終わりに置かない字
    private static let notAtStart = Set("、。，．！？!?,.:;)）」』】〕〉》”’…・ーぁぃぅぇぉっゃゅょゎァィゥェォッャュョヮヵヶ々%％")
    private static let notAtEnd = Set("(（「『【〔〈《“‘")

    /// lineWidth に収まる行に分ける。長さがそろうように、読点の後、空白、ひらがなの後の順に良い区切りを選び、語の途中では切らない
    static func lines(_ chars: [Character], in phrase: Range<Int>) -> [Range<Int>] {
        guard width(chars[phrase]) > lineWidth else { return phrase.isEmpty ? [] : [phrase] }
        let wordStarts = wordStarts(chars, in: phrase)
        var lines: [Range<Int>] = []
        var start = phrase.lowerBound
        while start < phrase.upperBound {
            let rest = width(chars[start..<phrase.upperBound])
            if rest <= lineWidth {
                lines.append(start..<phrase.upperBound)
                break
            }
            let target = rest / (rest / lineWidth).rounded(.up)
            var best: (cut: Int, score: Double)?
            var hardCut = start + 1
            var used = 0.0
            for i in (start + 1)..<phrase.upperBound {
                used += width(of: chars[i - 1])
                // 行の終わりの空白は出さない
                guard used - (chars[i - 1].isWhitespace ? 0.5 : 0) <= lineWidth else { break }
                hardCut = i
                guard wordStarts.contains(i), !notAtStart.contains(chars[i]), !notAtEnd.contains(chars[i - 1]) else { continue }
                let score = quality(chars[i - 1], chars[i]) - abs(used - target) / lineWidth
                if best.map({ score > $0.score }) ?? true { best = (i, score) }
            }
            let cut = best?.cut ?? hardCut
            let line = trimmed(chars, start..<cut)
            if !line.isEmpty { lines.append(line) }
            start = cut
            while start < phrase.upperBound, chars[start].isWhitespace { start += 1 }
        }
        return lines
    }

    private static func quality(_ before: Character, _ after: Character) -> Double {
        if "、，,；;：:".contains(before) { return 0.5 }
        if before.isWhitespace || after.isWhitespace { return 0.25 }
        // 助詞や活用語尾の後（「会議を|始めます」）
        if isHiragana(before), !isHiragana(after) { return 0.25 }
        return 0
    }

    private static func isHiragana(_ c: Character) -> Bool {
        c.unicodeScalars.first.map { (0x3041...0x309F).contains($0.value) } ?? false
    }

    private static func wordStarts(_ chars: [Character], in range: Range<Int>) -> Set<Int> {
        let text = String(chars[range])
        let tokenizer = NLTokenizer(unit: .word)
        tokenizer.string = text
        var starts: Set<Int> = []
        var index = text.startIndex, count = range.lowerBound
        tokenizer.enumerateTokens(in: text.startIndex..<text.endIndex) { token, _ in
            count += text.distance(from: index, to: token.lowerBound)
            index = token.lowerBound
            starts.insert(count)
            return true
        }
        // 句読点の後は、語として数えられない記号が続いても切ってよい
        for i in range.dropFirst() where "、，。".contains(chars[i - 1]) { starts.insert(i) }
        return starts
    }

    private static func trimmed(_ chars: [Character], _ range: Range<Int>) -> Range<Int> {
        var lower = range.lowerBound, upper = range.upperBound
        while lower < upper, chars[lower].isWhitespace { lower += 1 }
        while lower < upper, chars[upper - 1].isWhitespace { upper -= 1 }
        return lower..<upper
    }

    static func width(_ chars: some Sequence<Character>) -> Double { chars.reduce(0) { $0 + width(of: $1) } }

    private static func width(of c: Character) -> Double { (c.unicodeScalars.first?.value ?? 0) >= 0x1100 ? 1 : 0.5 }

    // MARK: - テキスト

    /// 読みやすい段落にまとめる。長い間があるところと、長くなって文が終わったところで改める
    static func paragraphs(_ sections: [TranscribedSection]) -> [TranscriptParagraph] {
        var paragraphs: [TranscriptParagraph] = []
        var end: TimeInterval = 0
        for section in sections.sorted(by: { $0.start < $1.start }) {
            defer { end = section.end }
            guard var last = paragraphs.last, section.start - end < AudioSectioner.longPause,
                  last.text.count < paragraphLength
                    || last.text.count < longestParagraph && !(last.text.last.map { enders.contains($0) || closers.contains($0) } ?? true)
            else {
                paragraphs.append(TranscriptParagraph(start: section.start, text: section.text))
                continue
            }
            last.text = join(last.text, section.text)
            paragraphs[paragraphs.count - 1] = last
        }
        return paragraphs
    }

    static func text(_ sections: [TranscribedSection]) -> String {
        paragraphs(sections).map(\.text).joined(separator: "\n\n")
    }

    /// 区間の文をつなぐ。日本語・中国語の字の隣には空白を入れない
    static func join(_ a: String, _ b: String) -> String {
        guard let last = a.last, let first = b.first else { return a + b }
        func unspaced(_ c: Character) -> Bool { CharClass(c).isCJK || CharClass(c) == .cjkPunct || Self.unspacedLetters(c) }
        return a + (unspaced(last) || unspaced(first) || last.isWhitespace || first.isWhitespace ? "" : " ") + b
    }

    /// タイ語・ラオ語・ミャンマー語・クメール語の字
    private static func unspacedLetters(_ c: Character) -> Bool {
        guard let v = c.unicodeScalars.first?.value else { return false }
        return (0x0E00...0x0EFF).contains(v) || (0x1000...0x109F).contains(v) || (0x1780...0x17FF).contains(v)
    }
}
