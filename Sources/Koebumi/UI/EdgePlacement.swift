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
    /// つまみと、画面の上下の端との間
    static let tabMargin: CGFloat = 20
    /// 窓と、画面の上下の端との間
    static let windowMargin: CGFloat = 10
    /// つまみと窓の間。しっぽが入る
    static let gap: CGFloat = 14
    /// しっぽの長さと、付け根の高さ
    static let tail = CGSize(width: 9, height: 18)
    /// しっぽの真ん中と、窓の上下の端との間。角の丸みに掛からない
    static let tailInset: CGFloat = 24

    /// つまみの場所。position が nil なら、右の端の、通知の下
    static func tab(_ size: CGSize, at position: EdgePosition?, in visible: CGRect) -> CGRect {
        let room = max(0, visible.height - size.height - tabMargin * 2)
        let top = position.map { room * min(1, max(0, $0.height)) } ?? min(room, MeetingNoticePlacement.top - tabMargin)
        return CGRect(x: position?.side == .left ? visible.minX : visible.maxX - size.width, y: visible.maxY - tabMargin - top - size.height,
                      width: size.width, height: size.height)
    }

    /// つかんで動かしている間の場所。grab は、つまみの上の端から、つかんだ所までの長さ
    static func position(pointer: CGPoint, grab: CGFloat, size: CGSize, screens: [EdgeScreen]) -> EdgePosition? {
        guard let screen = screen(at: pointer, in: screens) else { return nil }
        let room = screen.visible.height - size.height - tabMargin * 2
        let top = screen.visible.maxY - tabMargin - (pointer.y + grab)
        return EdgePosition(side: pointer.x < screen.frame.midX ? .left : .right, height: room > 0 ? min(1, max(0, top / room)) : 0, screen: screen.id)
    }

    /// ポインタのある画面。どの画面にも入っていなければ、いちばん近い画面
    static func screen(at point: CGPoint, in screens: [EdgeScreen]) -> EdgeScreen? {
        func distance(_ r: CGRect) -> CGFloat {
            hypot(max(r.minX - point.x, 0, point.x - r.maxX), max(r.minY - point.y, 0, point.y - r.maxY))
        }
        return screens.first { NSMouseInRect(point, $0.frame, false) } ?? screens.min { distance($0.frame) < distance($1.frame) }
    }

    /// 窓（しっぽを除く）の場所と、窓の上の端からしっぽの真ん中までの長さ。
    /// 真ん中をつまみにそろえ、画面からはみ出す分は窓だけをずらす。top を渡すと、上の端をそこにそろえる（文が増えても、読んでいる所を動かさない）
    static func window(_ size: CGSize, tab: CGRect, side: EdgeSide, in visible: CGRect, top: CGFloat? = nil) -> (frame: CGRect, tail: CGFloat) {
        let anchor = tab.maxY - min(tab.height, 64) / 2
        let highest = visible.maxY - windowMargin, lowest = visible.minY + windowMargin + size.height
        // 画面より高い窓は、上をそろえる
        var maxY = min(highest, max(top ?? anchor + size.height / 2, lowest))
        // しっぽがつまみに届く範囲から出さない
        let inset = min(tailInset, size.height / 2)
        maxY = min(max(maxY, anchor + inset), anchor + size.height - inset)
        let x = side == .right ? tab.minX - gap - size.width : tab.maxX + gap
        var frame = CGRect(x: x, y: maxY - size.height, width: size.width, height: size.height)
        // 狭い画面では、下中央の音声バーと重なる。しっぽが届く範囲で、上へずらす
        let bar = MeetingNoticePlacement.voiceBarArea(in: visible)
        if frame.intersects(bar) {
            frame.origin.y = max(frame.minY, min(bar.maxY, highest - size.height, anchor - inset))
        }
        return (frame, frame.maxY - anchor)
    }
}

/// 窓をいつ開き、いつ閉じるか。時刻は外から渡し、時計も画面も持たないので、テストで確かめられる
struct EdgeHover: Equatable {
    /// 端のスクロールバーへ向かう途中で通っただけでは開かない
    static let openDelay = 0.12
    /// つまみと窓のすき間を通る間に閉じない
    static let closeDelay = 0.45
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
    private(set) var isInside = false
    private var isPeeking = false
    private var openAt: Double?
    private var closeAt: Double?
    /// 押して閉じた後は、いったん離れるまで開かない
    private var needsExit = false

    var stage: Stage { isDragging ? .closed : isOpen ? .open : isPeeking ? .peek : .closed }
    /// 次に tick を呼ぶ時刻
    var nextCheck: Double? { [openAt, closeAt].compactMap { $0 }.min() }

    /// ポインタが、つまみか窓の上にあるか。buttonDown は、マウスのボタンが押されているか（ほかのアプリでドラッグしている）
    mutating func pointer(inside: Bool, buttonDown: Bool, at now: Double) {
        isInside = inside
        guard !isDragging else { return }
        if inside {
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
        }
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

    mutating func beginDrag() {
        isDragging = true
        (openAt, closeAt) = (nil, nil)
        (isOpen, isPeeking) = (false, false)
    }

    mutating func endDrag() {
        isDragging = false
        open()
    }

    /// 開いている窓は、そのままにする
    mutating func peek(_ on: Bool) { isPeeking = on && !isOpen && !isDragging }

    private mutating func open() {
        (isOpen, isPeeking, needsExit) = (true, false, false)
        (openAt, closeAt) = (nil, nil)
    }

    private mutating func close() {
        (isOpen, isPeeking) = (false, false)
        (openAt, closeAt) = (nil, nil)
    }

    /// 離れていて、開いておく理由がなければ、少し後に閉じる
    private mutating func settle(at now: Double) {
        guard isOpen, !isInside, !isPinned, !isTyping, !isHeld else { return closeAt = nil }
        if closeAt == nil { closeAt = now + Self.closeDelay }
    }
}
