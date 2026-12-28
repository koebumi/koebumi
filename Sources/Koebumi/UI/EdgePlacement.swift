import AppKit

/// つまみを付ける、画面の左右の端
enum EdgeSide: String, Codable, Sendable { case left, right }

/// 利用者がつまみを置いた所
struct EdgePosition: Codable, Equatable, Sendable {
    var side: EdgeSide
    /// 置ける範囲の中での高さ。0 がいちばん上、1 がいちばん下
    var height: Double
    /// 画面の UUID。つなぎ直しても変わらない
    var screen: String
}

/// 画面 1 つ。テストでは、つないでいない画面を作れる
struct EdgeScreen: Equatable, Sendable {
    var id: String
    var frame: CGRect
    /// メニューバーと Dock を除いた範囲
    var visible: CGRect

    @MainActor static var all: [EdgeScreen] {
        NSScreen.screens.map { EdgeScreen(id: id($0), frame: $0.frame, visible: $0.visibleFrame) }
    }

    @MainActor static func id(_ screen: NSScreen) -> String {
        let number = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
        guard let uuid = CGDisplayCreateUUIDFromDisplayID(number)?.takeRetainedValue() else { return "\(number)" }
        return CFUUIDCreateString(nil, uuid) as String
    }
}

/// つまみと窓を置く場所の計算。どれも AppKit の座標（上が大きい）
enum EdgePlacement {
    /// つまみと、画面の左右の端との間
    static let edge: CGFloat = 4
    /// つまみと、画面の上下の端との間
    static let tabMargin: CGFloat = 20
    /// つまみの最初の場所と、画面の上の端との間。右上は通知が出るので、その下に置く
    static let top: CGFloat = 130
    /// 窓と、画面の上下の端との間
    static let windowMargin: CGFloat = 10
    /// つまみと窓の間
    static let gap: CGFloat = 8
    /// 窓の上下の端は、つまみの真ん中からこれより近づけない。画面の隅でも、窓がつまみの横にある
    static let overlap: CGFloat = 24
    /// 下の端をそろえる窓を、取っ手を除いたつまみの下の端より、どれだけ下まで出すか
    static let drop: CGFloat = 16
    /// 答えだけの低い窓を、つまみの真ん中より、これだけ上まで掛ける
    static let least: CGFloat = 10
    /// 答えだけの窓は、答えの場所をそろえるために、画面の上と下の端へここまで近づけてよい
    static let peekMargin: CGFloat = 4
    /// 離したつまみが、端に着くまでの時間
    static let settleTime = 0.42

    /// つまみの場所。position が nil なら、右の端の、通知の下
    static func tab(_ size: CGSize, at position: EdgePosition?, in visible: CGRect) -> CGRect {
        let room = max(0, visible.height - size.height - tabMargin * 2)
        let offset = position.map { room * min(1, max(0, $0.height)) } ?? min(room, top - tabMargin)
        return CGRect(x: position?.side == .left ? visible.minX + edge : visible.maxX - edge - size.width, y: visible.maxY - tabMargin - offset - size.height,
                      width: size.width, height: size.height)
    }

    /// 離したつまみが付く所。ポインタのある画面の、つまみの真ん中から近いほうの端
    static func position(dropping tab: CGRect, pointer: CGPoint, screens: [EdgeScreen]) -> EdgePosition? {
        guard let screen = screen(at: pointer, in: screens) else { return nil }
        let room = screen.visible.height - tab.height - tabMargin * 2
        let top = screen.visible.maxY - tabMargin - tab.maxY
        return EdgePosition(side: tab.midX < screen.frame.midX ? .left : .right, height: room > 0 ? min(1, max(0, top / room)) : 0, screen: screen.id)
    }

    /// 離してから time 秒後の場所。手の速さ（横、pt/秒）から続けてばねで飛び、端は壁なので行き過ぎない。高さは少し遅れて落ち着く
    static func settling(from: CGRect, to: CGRect, after time: Double, speed: Double = 0) -> CGRect {
        guard time > 0 else { return from }
        guard time < settleTime else { return to }
        let hit = impact(from: from, to: to, speed: speed), across = Swing(from.minX - to.minX, speed, 0.34, 0.7), down = Swing(from.minY - to.minY, 0, 0.34, 0.9)
        return CGRect(x: to.minX + (time < hit.time ? across.at(time) : 0), y: to.minY + down.at(time), width: to.width, height: to.height)
    }

    /// 端に当たるまでの秒数と、そのときの速さ（pt/秒）
    static func impact(from: CGRect, to: CGRect, speed: Double = 0) -> (time: Double, speed: Double) {
        let across = Swing(from.minX - to.minX, speed, 0.34, 0.7)
        return (across.crossing, abs(across.speed(across.crossing)))
    }

    /// 行き過ぎるばねを、時刻から直接求める。from は行き先からのずれ
    private struct Swing {
        private let decay: Double, turn: Double, a: Double, b: Double

        init(_ from: Double, _ speed: Double, _ response: Double, _ damping: Double) {
            let w = 2 * Double.pi / response
            decay = damping * w
            turn = w * (1 - damping * damping).squareRoot()
            a = from
            b = (speed + decay * from) / turn
        }

        func at(_ t: Double) -> Double { exp(-decay * t) * (a * cos(turn * t) + b * sin(turn * t)) }
        func speed(_ t: Double) -> Double { exp(-decay * t) * ((b * turn - a * decay) * cos(turn * t) - (a * turn + b * decay) * sin(turn * t)) }
        /// 初めて行き先を通る時刻
        var crossing: Double {
            guard abs(a) > 0.01 else { return 0 }
            let angle = atan2(-a, b)
            return (angle > 0 ? angle : angle + .pi) / turn
        }
    }

    /// ポインタのある画面。どの画面にも入っていなければ、いちばん近い画面
    static func screen(at point: CGPoint, in screens: [EdgeScreen]) -> EdgeScreen? {
        func distance(_ r: CGRect) -> CGFloat {
            hypot(max(r.minX - point.x, 0, point.x - r.maxX), max(r.minY - point.y, 0, point.y - r.maxY))
        }
        return screens.first { NSMouseInRect(point, $0.frame, false) } ?? screens.min { distance($0.frame) < distance($1.frame) }
    }

    /// 窓の場所。画面からはみ出す分は、窓だけをずらす。
    /// full は、会話の窓の高さ。その高さの窓を、下の端がつまみより少し下に来るように置く。nil なら、真ん中をつまみにそろえる。
    /// lift は、会話の窓の下の端より、どれだけ上に置くか。答えだけの窓が、答えの字の場所をそろえるのに使う。会話の窓では nil
    static func window(_ size: CGSize, tab: CGRect, side: EdgeSide, in visible: CGRect, full: CGFloat? = nil, lift: CGFloat? = nil) -> CGRect {
        let anchor = tab.maxY - min(tab.height, EdgeTabMetrics.height) / 2
        let highest = visible.maxY - windowMargin, lowest = visible.minY + windowMargin + size.height
        // 画面より高い窓は、上をそろえる
        var maxY = min(highest, max(anchor + size.height / 2, lowest))
        if var full {
            full = min(full, highest - visible.minY - windowMargin)
            let foot = tab.maxY - min(tab.height, EdgeTabMetrics.height) - drop
            maxY = min(max(foot, visible.minY + windowMargin), highest - full) + (lift ?? 0) + size.height
            if lift != nil { maxY = max(min(maxY, visible.maxY - peekMargin), visible.minY + peekMargin + size.height) }
        }
        // つまみの横から離さない。答えだけの窓は、横から外れるときだけ動かす
        let inset = min(full == nil ? overlap : least, size.height / 2)
        let (low, high) = lift == nil ? (anchor, anchor) : (tab.maxY - min(tab.height, EdgeTabMetrics.height), tab.maxY - overlap + inset)
        maxY = min(max(maxY, low + inset), high + size.height - inset)
        var frame = CGRect(x: side == .right ? tab.minX - gap - size.width : tab.maxX + gap, y: maxY - size.height, width: size.width, height: size.height)
        // 狭い画面では、下中央の音声バーと重なる。つまみの横にいられる範囲で、上へずらす
        let bar = MeetingNoticePlacement.voiceBarArea(in: visible)
        if frame.intersects(bar) {
            frame.origin.y = max(frame.minY, min(bar.maxY, highest - size.height, anchor - inset))
        }
        return frame
    }
}

/// 窓をいつ開き、いつ閉じるか。時刻は外から渡し、時計も画面も持たないので、テストで確かめられる
struct EdgeHover: Equatable {
    /// 端のスクロールバーへ向かう途中で通っただけでは開かない
    static let openDelay = 0.12
    /// つまみと窓のすき間を通る間に閉じない
    static let closeDelay = 0.45
    /// 動かした後に開いた窓は、ポインタが離れた所にあっても、これだけは出しておく。すぐ閉じると、ちらついて見える
    static let landedDelay = 2.0
    /// 一部だけを出しているとき、ポインタが離れてからと、開いた窓から移ってからは、短くてもこれだけは出しておく
    static let peekLeast = 2.0
    /// これより動いたら、押したのではなく動かしたとみなす（pt）
    static let slop: CGFloat = 3

    enum Stage: Equatable {
        case closed
        /// 届いた答えなど、一部だけを出している
        case peek
        case open
    }

    private(set) var isOpen = false
    /// 押して、開いたままにした
    private(set) var isPinned = false
    private(set) var isDragging = false
    /// 窓の欄に文字を打っている
    private(set) var isTyping = false
    /// 読んでほしいことがあり、閉じずに出している
    private(set) var isHeld = false
    /// ポインタが離れても閉じない理由。メニューのボタンを押している、メニューが出ている
    enum Keep { case press, menu }
    private(set) var keeps: Set<Keep> = []
    private(set) var isInside = false
    /// 頼まれて、一部だけを出す。left は出しておく残りの秒数、since は数え始めた時刻（ポインタが載っていて止めている間は nil）
    private struct Peek: Equatable {
        var left: Double
        var since: Double?
        var end: Double? { since.map { $0 + left } }
    }
    private var peeking: Peek?
    private var openAt: Double?
    private var closeAt: Double?
    /// 押して閉じた後は、いったん離れるまで開かない
    private var needsExit = false

    var stage: Stage { isDragging ? .closed : isOpen ? .open : peeking != nil ? .peek : .closed }
    /// つまみに載せていて、もうすぐ開く
    var isOpening: Bool { openAt != nil && stage == .closed }
    /// 次に tick を呼ぶ時刻
    var nextCheck: Double? { [openAt, closeAt, isOpen ? nil : peeking?.end].compactMap { $0 }.filter(\.isFinite).min() }

    /// ポインタが、つまみか窓の上にあるか。開くのは、つまみに載せたときだけ（読んでいる答えを動かさない）。buttonDown は、マウスのボタンが押されているか（ほかのアプリでドラッグしている）
    mutating func pointer(inside: Bool, onTab: Bool = true, buttonDown: Bool, at now: Double) {
        isInside = inside
        guard !isDragging else { return }
        if !isOpen, let peek = peeking {
            if inside, let end = peek.end {
                peeking = Peek(left: max(0, end - now), since: nil)
            } else if !inside, peek.since == nil {
                peeking = Peek(left: max(Self.peekLeast, peek.left), since: now)
            }
        }
        if inside, !onTab {
            (openAt, closeAt) = (nil, nil)
            needsExit = false
        } else if inside {
            closeAt = nil
            if isOpen || needsExit || buttonDown { openAt = nil } else if openAt == nil { openAt = now + Self.openDelay }
        } else {
            openAt = nil
            needsExit = false
            settle(at: now)
        }
    }

    mutating func tick(buttonDown: Bool, at now: Double) {
        if let openAt, openAt <= now {
            self.openAt = nil
            if !buttonDown { open() }
        }
        if let closeAt, closeAt <= now {
            self.closeAt = nil
            isOpen = false
            // 開いている間に届いた答えの時間が残っていれば、閉じる代わりに、それだけを出す
            if let end = peeking?.end, end > now { peeking = Peek(left: max(Self.peekLeast, end - now), since: now) }
        }
        if let end = peeking?.end, end <= now { peeking = nil }
    }

    /// つまみを押した
    mutating func press() {
        if isPinned || (isHeld && isOpen) {
            isPinned = false
            close()
            needsExit = isInside
        } else {
            isPinned = !isHeld
            open()
        }
    }

    mutating func pin(_ on: Bool, at now: Double) {
        isPinned = on
        if on { open() } else { settle(at: now) }
    }

    mutating func hold(_ on: Bool, at now: Double) {
        isHeld = on
        if on { open() } else { settle(at: now) }
    }

    mutating func type(_ on: Bool, at now: Double) {
        isTyping = on
        if on { closeAt = nil } else { settle(at: now) }
    }

    mutating func keep(_ reason: Keep, _ on: Bool, at now: Double) {
        if on { keeps.insert(reason) } else { keeps.remove(reason) }
        settle(at: now)
    }

    mutating func beginDrag() {
        isDragging = true
        (openAt, closeAt) = (nil, nil)
        (isOpen, peeking) = (false, nil)
    }

    /// 端に着いた
    mutating func endDrag(at now: Double) {
        isDragging = false
        open()
        if !isPinned, !isHeld { closeAt = now + Self.landedDelay }
    }

    /// 一部だけを、seconds の間出す。開いている窓はそのままにし、閉じるときに時間が残っていれば出す
    mutating func peek(for seconds: Double, at now: Double) {
        guard !isDragging else { return }
        peeking = Peek(left: seconds, since: isInside && !isOpen ? nil : now)
    }

    mutating func endPeek() { peeking = nil }

    private mutating func open() {
        // 出していた分は、開いた窓で読める。読み終わる前に閉じるなら、頼んだ側が開いている間に頼み直す
        if !isOpen { peeking = nil }
        (isOpen, needsExit) = (true, false)
        (openAt, closeAt) = (nil, nil)
    }

    private mutating func close() {
        (isOpen, peeking) = (false, nil)
        (openAt, closeAt) = (nil, nil)
    }

    /// 離れていて、開いておく理由がなければ、少し後に閉じる
    private mutating func settle(at now: Double) {
        guard isOpen, !isInside, !isPinned, !isTyping, !isHeld, keeps.isEmpty else { return closeAt = nil }
        if closeAt == nil { closeAt = now + Self.closeDelay }
    }
}
