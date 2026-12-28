import AppKit
import NaturalLanguage

// 会議の窓の、画面に頼らない決まり。何をどの順に並べるか、どこを見せるか、答えの 1 行目をどこで折るか、メニューをどこに出すか

// MARK: - 並べるもの

/// 会話の中に置く、質問 1 つ分の答え。中身は ChatCard が持つので、続きが届いても並びは変わらない
struct ChatCue: Equatable, Identifiable {
    var id: Int
    /// 置く時刻（会議の始まりからの秒数）。相手の質問なら、その終わり。自分で頼んだものなら、頼んだ時。nil なら、いちばん下
    var place: TimeInterval?
    /// 相手の発言から見つけた質問。答えは、その発言のすぐ下に置く
    var isHeard: Bool
    /// 自分で打った質問
    var typed: String?
}

/// 会話の下に足す 1 行
enum ChatTail: Hashable {
    /// 「直前の話に答える」を押した後、話の途中を文にしている
    case catching
    /// 相手が話していて、文がまだない
    case speaking
    /// 資料を読んでいる
    case reading
}

enum ChatItem: Identifiable, Equatable {
    /// 発言・話している途中の文・録音が抜けた所
    case talk(TranscriptItem, showsName: Bool)
    case question(Int, String)
    case answer(Int)
    case tail(ChatTail)

    var id: AnyHashable {
        switch self {
        case .talk(let item, _): item.id
        case .question(let id, _): AnyHashable("question-\(id)")
        case .answer(let id): Self.answerID(id)
        case .tail(let tail): AnyHashable(tail)
        }
    }

    static func answerID(_ id: Int) -> AnyHashable { AnyHashable("answer-\(id)") }

    /// talk は話した順。間に答えが入っても、同じ人が続けて話していれば、名前を繰り返さない
    static func items(_ talk: [TranscriptItem], cues: [ChatCue], tails: [ChatTail] = []) -> [ChatItem] {
        var inserts: [Int: [ChatCue]] = [:]
        for cue in cues.sorted(by: { $0.id < $1.id }) { inserts[index(of: cue, in: talk), default: []].append(cue) }
        var items: [ChatItem] = [], last: String?
        items.reserveCapacity(talk.count + cues.count * 2 + tails.count)
        func insert(at i: Int) {
            for cue in inserts[i] ?? [] {
                if let typed = cue.typed { items.append(.question(cue.id, typed)) }
                items.append(.answer(cue.id))
            }
        }
        insert(at: 0)
        for (i, item) in talk.enumerated() {
            let voice = item.voice
            items.append(.talk(item, showsName: voice.map { !$0.name.isEmpty && $0.id != last } ?? false))
            last = voice?.id
            insert(at: i + 1)
        }
        return items + tails.map(ChatItem.tail)
    }

    /// 終わりから探す。答えを置くのは、ふつう最後の数行の間
    private static func index(of cue: ChatCue, in talk: [TranscriptItem]) -> Int {
        guard let place = cue.place else { return talk.count }
        guard let before = talk.lastIndex(where: { $0.start < place }) else { return 0 }
        // 相手の質問の答えは、その後に自分が話していても、質問のすぐ下に置く
        guard cue.isHeard else { return before + 1 }
        return (talk[...before].lastIndex { $0.voice.map { !$0.isMine } ?? false } ?? before) + 1
    }

    /// 答えより下にある、確定した発言の数
    static func rows(below id: Int, in items: [ChatItem]) -> Int {
        guard let i = items.lastIndex(of: .answer(id)) else { return 0 }
        return items[i...].count { if case .talk(.row, _) = $0 { true } else { false } }
    }
}

// MARK: - どこを見せるか

/// 会話の見せる所。ふだんは最新の発言を追い、答えが届いたら読む時間だけ止め、自分で動かしたら任せる
struct ChatFollow: Equatable {
    enum Place: Equatable {
        case latest
        /// 答えを読んでいる
        case answer(Int)
        /// 自分で動かして読んでいる
        case back
    }

    struct Geometry: Equatable {
        var offset: CGFloat
        var contentHeight: CGFloat
        var viewHeight: CGFloat
        /// 並べたときに、会話の上と下に足してあった空き
        var lead: CGFloat = 0, tail: CGFloat = 0
        var end: CGFloat { max(0, contentHeight - viewHeight) }
        /// 最新の発言の下に rest だけ空けて見せる位置
        func latest(_ rest: CGFloat) -> CGFloat { max(0, end - tail - (ChatFollow.reserve - rest)) }
    }

    /// 会話の下に、いつも取っておく高さ。欄を出すときは、並べ直さずに、ここまで送る
    static let reserve: CGFloat = 96
    /// 会話の下に空ける高さ。ふだん、欄を出したとき、欄の上に「直前の話に答える」も出したとき
    static let rest: CGFloat = 14, footRest: CGFloat = 58, typingRest: CGFloat = 94
    /// 欄の上に、出典の札がはみ出す分
    static let sourceRoom: CGFloat = 8
    /// 答えの下に、初めから空ける高さ。欄と「…」が後から出ても、読んでいる字を動かさずに済む
    static let below: CGFloat = footRest + sourceRoom
    /// 上の端のぼかし。答えが高いときは、答えに掛からない所まで縮める
    static let fade: CGFloat = 40, leastFade: CGFloat = 10
    /// 低い画面で、長い答えの上と下に空ける高さ。lowFootBelow は、欄が出ているとき
    static let lowTop: CGFloat = 5, lowBelow: CGFloat = 8, lowFootBelow: CGFloat = 54
    /// 下の端から、これだけ離れるまでは「いちばん下」とみなす
    static let slack: CGFloat = 24

    private(set) var place = Place.latest
    /// 隠れている、新しい発言の数
    private(set) var unread = 0
    /// 見せている答えの上の端と、見える範囲の上の端との間
    private(set) var gap: CGFloat?
    /// 止めている答えより下の発言が、窓の下に隠れているか
    private(set) var hidesLatest = false
    /// 答えを決めた高さで見せるために、会話の上と下に足す空き。会話が短いと、送るだけでは届かない
    private(set) var lead: CGFloat = 0, tail: CGFloat = 0
    /// 窓を開いたときに、答えの上の端を置く所。答えだけの窓で読んでいた字を動かさない
    private(set) var start: CGFloat?
    /// 届いた答えの全体を見せるか。前からある答えに載せただけなら、今の位置で止める
    private var fits = true
    /// 読む時間が残っている答えと、そのうち自分で離れたもの。離れた答えへは引き戻さない
    private var reading: Int?, left: Int?
    /// 一度、決めた所で見せた答え。まだ見せていない答えは、触っている間に届いても「離れた」とみなさず、動かし終えてから見せる
    private var seen: Set<Int> = []
    /// 止まっていた所から、利用者が上へ動かした長さ。会話が伸びて最新が遠のいた分は入らない
    private var pulled: CGFloat = 0
    /// 止めたときに、答えの下にあった発言の数。nil なら、まだ数えていない
    private var known: Int? = 0

    init(place: Place = .latest, unread: Int = 0) { (self.place, self.unread) = (place, unread) }

    /// 答えの高さの上限。ふだんは、欄を出しても収まる高さにして、ポインタの出入りで変えない。
    /// 低い画面では、欄が出ていない間は下まで使い、出たら下から縮める
    static func limit(_ viewHeight: CGFloat, isLow: Bool = false, hasFoot: Bool = false) -> CGFloat {
        max(0, viewHeight - (!isLow ? leastFade + below : lowTop + (hasFoot ? lowFootBelow : lowBelow)))
    }

    /// 窓を開いたときから、答えを読むところ。start は、見える範囲の上の端から、答えの上の端まで
    init(opening id: Int, start: CGFloat?) { (place, reading, self.start, known) = (.answer(id), id, start, nil) }

    /// 止める答えが変わった。reading は読む時間が残っている答え、pointed はポインタを載せている答え、below はその下の発言の数を数える
    mutating func hold(reading: Int?, pointed: Int?, below: (Int) -> Int = { _ in 0 }) {
        self.reading = reading
        if case .answer(let id) = place, known == nil { known = below(id) }
        if left != reading { left = nil }
        guard place != .back else { return }
        guard let id = pointed ?? (reading == left ? nil : reading) else {
            if place != .latest { (place, unread, gap, start) = (.latest, 0, nil, nil) }
            return
        }
        guard place != .answer(id) else {
            // 載せて止めていた答えの、読む時間が残っている。ポインタが離れてから、全体が見える所へ動かす
            if reading == id, pointed != id { fits = true }
            return
        }
        (place, gap, start, fits, known, unread, pulled) = (.answer(id), nil, nil, reading == id, below(id), 0, 0)
    }

    /// 利用者が最新を選んだ。読む時間が残っている答えへは、もう戻さない
    mutating func toLatest() { (place, unread, gap, start, left, pulled) = (.latest, 0, nil, nil, reading, 0) }

    /// 読み返している間に、答えの全体が見えた
    mutating func saw(_ id: Int) { seen.insert(id) }
    /// 読む時間があるのに、まだ見せていない答えがあるか
    var owes: Bool { reading.map { !seen.contains($0) && $0 != left } ?? false }

    /// 見える高さが、上の端から lost だけ減った。画面の上での、答えの場所は変えない
    mutating func resized(_ lost: CGFloat) { gap = gap.map { $0 - lost } }

    /// 確定した発言が added 件増えた。below は、見せている答えの下にある発言の数
    mutating func added(_ added: Int, below: (Int) -> Int) {
        switch place {
        case .latest: break
        case .answer(let id): unread = max(0, below(id) - (known ?? 0))
        case .back: unread = max(0, unread + added)
        }
    }

    /// 利用者が動かした
    mutating func scrolled(from old: Geometry, to new: Geometry, rest: CGFloat) {
        // 仮の文が消えて中身が縮むと、動かしていなくても、縮んだ分までは位置が戻る
        let isUp = new.offset < old.offset - max(0, old.contentHeight - new.contentHeight) - 0.5, isDown = new.offset > old.offset + 0.5
        let isLatest = new.latest(rest) - new.offset <= Self.slack
        if isUp || isDown { pulled = max(0, pulled + old.offset - new.offset - (isUp ? max(0, old.contentHeight - new.contentHeight) : 0)) }
        switch place {
        case .latest: if isUp, !isLatest, pulled > Self.slack { place = .back }
        case .answer(let id):
            guard isUp || isDown else { return }
            if reading == id, !seen.contains(id) {
                // 上へ読み返し始めたときだけ、任せる
                if pulled > Self.slack { (place, gap, start) = (.back, nil, nil) }
                return
            }
            if isLatest { toLatest() } else { (place, left, gap, start) = (.back, reading, nil, nil) }
        case .back:
            guard isLatest, !isUp else { return }
            let isOwed = owes
            toLatest()
            if isOwed { left = nil }
        }
    }

    /// 見せる位置。answer は見せている答えの上下の端、rest は会話の下に空ける高さ。nil なら動かさない。
    /// 送るだけでは届かなければ、足りない分を lead と tail に足す。並べ直した後に、もう一度決める。
    /// isOpening は、窓を画面に出す前。並びかけの場所で止めないように、毎回決め直す
    mutating func goal(_ now: Geometry, answer: ClosedRange<CGFloat>?, rest: CGFloat, isLow: Bool = false, isOpening: Bool = false) -> CGFloat? {
        switch place {
        case .latest:
            let goal = now.latest(rest)
            if abs(goal - now.offset) <= 0.5 { pulled = 0 }
            return goal
        case .back: return nil
        case .answer:
            guard let answer else { return nil }
            if isOpening, start == nil { gap = nil }
            let hasFoot = rest > Self.rest, top = gap ?? start
            // 窓を開いた直後は、いちばん下に取っておいた空きまで見えていることがある。最新を見せる所より下からは始めない
            var goal = top.map { answer.lowerBound - $0 } ?? (fits ? min(now.offset, now.latest(rest)) : now.offset)
            if fits {
                // 欄が出入りした直後は、答えの高さがまだ変わっていない
                let height = min(answer.upperBound - answer.lowerBound, Self.limit(now.viewHeight, isLow: isLow, hasFoot: hasFoot)), room = now.viewHeight - Self.below - height
                // 低い画面の長い答えは、下を空けずに、上の端から見せる
                let isTight = isLow && room < Self.leastFade
                let clear = isTight && rest <= Self.footRest ? (hasFoot ? Self.lowFootBelow : Self.lowBelow) : max(Self.below, rest + Self.sourceRoom)
                // 読み始めた後は、知らせの行が出て上の空きが減っても、字を動かさない
                let least = isTight || gap ?? 0 >= Self.lowTop ? Self.lowTop : start == nil ? min(Self.fade, max(Self.leastFade, room)) : Self.leastFade
                // 両方が入らなければ、下を優先する。注意は答えの下のほうにある
                goal = max(min(goal, answer.lowerBound - least), answer.lowerBound + height + clear - now.viewHeight)
            }
            if start != nil {
                if goal < 0 { lead = now.lead - goal }
                if goal > now.end { tail = now.tail + goal - now.end }
            }
            // 足した空きは、並べ直すまで now に入らない
            gap = answer.lowerBound - (start == nil ? min(max(0, goal), now.end) : goal)
            goal = min(max(0, goal), now.end)
            hidesLatest = now.latest(rest) - goal > 1
            if abs(goal - now.offset) <= 0.5 {
                pulled = 0
                if case .answer(let id) = place { seen.insert(id) }
            }
            return goal
        }
    }

    /// 上の端をぼかす高さ
    var topFade: CGFloat { fits ? gap.map { min(Self.fade, max(Self.lowTop, $0)) } ?? Self.fade : Self.fade }
}

// MARK: - 相手が話しているか

/// 音の大きさから、相手が話しているかを決める。一瞬の物音では出さず、息継ぎでは消さない
struct ChatVoice: Equatable {
    static let loud: Float = 0.22, after = 0.25, holds = 1.2
    private var began: Double?, last = -Double.infinity
    private(set) var isSpeaking = false
    /// 次に大きな音がなければ、話し終わったとみなす時刻
    var ends: Double { last + Self.holds }

    mutating func hear(_ level: Float, at now: Double) {
        if level >= Self.loud {
            if now - last > Self.holds { began = now }
            last = now
        }
        isSpeaking = now - last <= Self.holds && began.map { last - $0 >= Self.after } ?? false
    }
}

// MARK: - 答えの字の折り方

/// 答えの 1 行目と補足を、言葉の切れ目で折る。Text に任せると「請求|書」のように語の途中で折れる。
/// 折った行は見せるためだけに使い、写し取る文と読み上げる文には、元の文を渡す
enum ChatHeadline {
    static func lines(_ text: String, width: CGFloat, measure: (String) -> CGFloat) -> [String] {
        var lines: [String] = [], line = ""
        func fits(_ text: String) -> Bool { measure(trimmed(text)) <= width }
        func add(_ part: String, _ smaller: (String) -> [String]) {
            if fits(line + part) { line += part; return }
            if fits(part) {
                if !line.isEmpty { lines.append(trimmed(line)) }
                line = part
                return
            }
            // 1 行に収まらないまとまりは、もっと細かく分ける
            let parts = smaller(part)
            guard parts.count > 1 else { line += part; return }
            for part in parts { add(part) { smaller($0) == [$0] ? letters($0) : smaller($0) } }
        }
        for phrase in phrases(text) { add(phrase) { words($0).count > 1 ? words($0) : letters($0) } }
        if !trimmed(line).isEmpty { lines.append(trimmed(line)) }
        return lines
    }

    private static func trimmed(_ text: String) -> String { text.trimmingCharacters(in: .whitespaces) }

    /// 行の頭に置かない字と、行の終わりに置かない字
    private static let closing = Set("、。，．,.:;：；!?！？）)」』】〉》］]｝}ー〜～・…％%ぁぃぅぇぉっゃゅょァィゥェォッャュョ々"), opening = Set("（(「『【〈《［[｛{")

    private static func letters(_ text: String) -> [String] {
        text.reduce(into: []) { parts, letter in
            if let last = parts.last?.last, closing.contains(letter) || opening.contains(last) { parts[parts.count - 1].append(letter) } else { parts.append(String(letter)) }
        }
    }

    /// 語と、語の間の記号や空白。つなぐと元の文になる
    static func words(_ text: String) -> [String] {
        let tokenizer = NLTokenizer(unit: .word)
        tokenizer.string = text
        var words: [String] = [], end = text.startIndex
        tokenizer.enumerateTokens(in: text.startIndex..<text.endIndex) { range, _ in
            // 文の頭の「1,200」では、「1,200」の後に、その中の「200」も返る
            guard range.upperBound > end else { return true }
            if range.lowerBound > end { words += text[end..<range.lowerBound].map(String.init) }
            words.append(String(text[max(end, range.lowerBound)..<range.upperBound]))
            end = range.upperBound
            return true
        }
        return words + text[end...].map(String.init)
    }

    /// 間で折らないまとまり。助詞などのひらがなは前の語に、単位は数字に、かっこと句読点は中の語に付ける
    static func phrases(_ text: String) -> [String] {
        words(text).reduce(into: []) { phrases, word in
            guard let last = phrases.last?.last, let first = word.first else { return phrases.append(word) }
            let isKana = word.allSatisfy { ("ぁ"..."ゖ").contains($0) }
            // 空白の後は、いつでも折れる
            let joins = first.isWhitespace || (!last.isWhitespace && (opening.contains(last) || closing.contains(first) && !opening.contains(first) || isKana && !closing.contains(last)
                || last.isNumber && !first.isWhitespace || first.isNumber && (last == "." || last == "," || last == "$" || last == "¥")))
            if joins { phrases[phrases.count - 1] += word } else { phrases.append(word) }
        }
    }
}

// MARK: - 「…」のメニュー

/// メニューを出す所。「…」を続けて 2 回押しても項目に当たらないように、「…」には重ねない。
/// 「記録を止める」は、いつも「…」から遠い側に置く
struct ChatMenuPlace: Equatable {
    /// メニューの範囲（画面の座標。上が大きい）
    var frame: CGRect
    /// 「記録を止める」を、いちばん上に置くか
    var stopsFirst: Bool

    static let gap: CGFloat = 6

    static func place(_ size: CGSize, button: CGRect, visible: CGRect) -> ChatMenuPlace {
        func x(_ x: CGFloat) -> CGFloat { min(max(visible.minX, x), visible.maxX - size.width) }
        let right = x(button.maxX - size.width)
        if button.minY - gap - size.height >= visible.minY {
            return ChatMenuPlace(frame: CGRect(origin: CGPoint(x: right, y: button.minY - gap - size.height), size: size), stopsFirst: false)
        }
        if button.maxY + gap + size.height <= visible.maxY {
            return ChatMenuPlace(frame: CGRect(origin: CGPoint(x: right, y: button.maxY + gap), size: size), stopsFirst: true)
        }
        // 上にも下にも入らないほど低い画面では、横に出す
        let y = min(max(visible.minY, button.midY - size.height / 2), visible.maxY - size.height), isLeft = button.minX - gap - size.width >= visible.minX
        return ChatMenuPlace(frame: CGRect(origin: CGPoint(x: isLeft ? button.minX - gap - size.width : button.maxX + gap, y: y), size: size), stopsFirst: false)
    }
}
