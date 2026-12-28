import CoreGraphics
import Foundation

// 端のつまみと窓の動き。画面も時計も持たず、進めた時間だけで形が決まる。
// 途中で行き先が変わっても、今の形と速さから続ける。数は見本（docs の edge-motion-mock.html の Spring と S）と同じ

/// ばね。response は行き着くまでのおよその秒数、damping が 1 より小さいほど行き過ぎて戻る
struct EdgeSpring: Equatable {
    private(set) var value: Double
    private(set) var target: Double
    var velocity = 0.0
    var response: Double
    var damping: Double

    init(_ value: Double, _ response: Double = 0.3, _ damping: Double = 1) {
        (self.value, target, self.response, self.damping) = (value, value, response, damping)
    }

    /// 行き先を変える。形と速さはそのまま
    mutating func go(_ to: Double, _ response: Double? = nil, _ damping: Double? = nil) {
        target = to
        if let response { self.response = response }
        if let damping { self.damping = damping }
    }

    /// すぐそこに置く
    mutating func set(_ to: Double) { (value, target, velocity) = (to, to, 0) }

    mutating func step(_ dt: Double) {
        let w = 2 * Double.pi / response
        velocity += (w * w * (target - value) - 2 * damping * w * velocity) * dt
        value += velocity * dt
    }

    /// 残りの揺れが precision より小さければ、行き先に置く
    mutating func rest(within precision: Double) -> Bool {
        guard value != target || velocity != 0 else { return true }
        guard abs(target - value) < precision, abs(velocity) * response / 6 < precision else { return false }
        set(target)
        return true
    }
}

enum EdgeEase {
    /// 1 回に進める長さ。ばねの式を足し算で解くので、これより粗くすると形がずれる
    static let tick = 0.004

    static func clamp(_ v: Double, _ low: Double = 0, _ high: Double = 1) -> Double { min(high, max(low, v)) }
    static func out(_ x: Double) -> Double { 1 - pow(1 - clamp(x), 3) }
    static func mix(_ a: Double, _ b: Double, _ t: Double) -> Double { a + (b - a) * t }
    /// dt を細かく分けて進める。画面が止まっていた後は、残りを一度に飛ばさない
    static func each(_ dt: Double, _ body: (Double) -> Void) {
        let whole = min(0.05, dt)
        guard whole > 0 else { return }
        let count = max(1, Int((whole / tick).rounded(.up)))
        for _ in 0..<count { body(whole / Double(count)) }
    }
}

extension EdgeEase {
    /// 時計で測った秒数を、全部進める（光のように、Core Animation に任せていた間の分）。長い待ちでも、数えるのは数百回まで
    static func whole(_ time: Double, _ body: (Double) -> Void) {
        let count = min(600, max(1, Int((time / 0.008).rounded(.up))))
        for _ in 0..<count { body(time / Double(count)) }
    }
}

// MARK: - 縁を回る光

/// 質問に答えを考えている間、つまみの縁を回る光。縁の 1 周を 1 とする。窓の側の真ん中が 0 で、時計回りに進む
struct EdgeLight: Equatable {
    enum Phase: Equatable { case off, turning, landing, fading }
    /// 1 秒に進む長さと、尾の長さ
    static let speed = 0.95, longest = 0.34, growth = 1.2
    /// 尾を重ねて描く数。少ないと、濃さの段が目に見える
    static let parts = 12

    private(set) var phase = Phase.off
    private(set) var head = 0.0
    private(set) var tail = 0.0
    private var end = 0.0

    var isOn: Bool { phase != .off }

    mutating func turn() {
        guard phase != .turning else { return }
        // 消える途中で次の質問が来たら、そこから回す
        if phase == .off { (head, tail) = (0, 0) }
        phase = .turning
    }

    /// 答えが届いた。窓の側に着いて消える
    mutating func land() {
        guard phase == .turning else { return }
        (phase, end) = (.landing, (head + 0.15).rounded(.up))
    }

    /// 失敗・取り消し。その場で尾が縮んで消える
    mutating func fade() {
        if phase == .turning || phase == .landing { phase = .fading }
    }

    mutating func advance(_ dt: Double) {
        switch phase {
        case .off: return
        case .turning:
            head += dt * Self.speed
            tail = min(Self.longest, tail + dt * Self.growth)
        case .landing:
            // 窓は、光を待たずに開く。離れていても 0.3 秒ほどで追いつかせる
            head = min(end, head + dt * max(1.7, (end - head) / 0.12))
            tail = min(tail, (end - head) * 1.4)
            if end - head < 0.002 { self = EdgeLight() }
        case .fading:
            tail -= dt * 1.7
            if tail <= 0 { self = EdgeLight() }
        }
    }

    struct Segment: Equatable {
        /// 縁の上の始まりと終わり。0 より小さいことも、1 より大きいこともある
        var from: Double, to: Double, opacity: Double
    }

    /// 頭から順に薄くなる尾。どれも頭から始め、長さだけを変えて重ねる（端どうしをつなぐと、つなぎ目が線に見える）
    var segments: [Segment] {
        (0..<Self.parts).map { Segment(from: head - tail * Double($0 + 1) / Double(Self.parts), to: head, opacity: Self.opacities[$0]) }
    }

    /// 重ねたときに、頭から i 番目の区間の濃さが (1 - i / parts) の 1.6 乗になる、1 本ずつの濃さ
    private static let opacities: [Double] = (0..<parts).map { i in
        func shown(_ i: Int) -> Double { pow(1 - Double(i) / Double(parts), 1.6) }
        return 1 - (1 - shown(i)) / (1 - shown(i + 1))
    }

    /// 光の通る道。右の端のつまみでは左の線の真ん中から、左の端では右の線の真ん中から始める。laps 周つなげる
    static func path(in size: CGSize, side: EdgeSide, laps: Int = 1) -> CGPath {
        let path = CGMutablePath(), r = size.width / 2 - 1, half = size.width / 2, w = size.width, h = size.height
        func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: side == .left ? w - x : x, y: y) }
        path.move(to: p(1, h / 2))
        for _ in 0..<laps {
            path.addLine(to: p(1, half))
            path.addRelativeArc(center: p(half, half), radius: r, startAngle: side == .left ? 0 : .pi, delta: side == .left ? -.pi : .pi)
            path.addLine(to: p(w - 1, h - half))
            path.addRelativeArc(center: p(half, h - half), radius: r, startAngle: side == .left ? .pi : 0, delta: side == .left ? -.pi : .pi)
            path.addLine(to: p(1, h / 2))
        }
        return path
    }
}

// MARK: - つまみ

/// つまみの、ある時の形。座標はつまみの左上から（下が大きい）
struct EdgeTabPose: Equatable {
    /// 36 × 66 の場所の中での、地の範囲。取っ手を出すと下へ伸びる
    var body = CGRect(x: 0, y: 0, width: EdgeTabMetrics.width, height: EdgeTabMetrics.height)
    var opacity = 1.0
    /// つまみ全体の伸びと大きさ
    var transform = CGAffineTransform.identity
    /// 鳥
    var mark = Part()
    /// 目の開き。1 で開いている
    var lid = 1.0
    /// 緑の棒。立ち上がりと、チェックに変わるときの集まり
    var bars = [1.0, 1, 1]
    var gather = 0.0
    var barOpacity = 1.0
    /// 取っ手の 6 つの点
    var dots = [Double](repeating: 0, count: 6)
    /// チェックの、描いた割合と濃さ
    var check = 0.0
    var checkOpacity = 0.0

    struct Part: Equatable {
        var x = 0.0, y = 0.0, scale = 1.0, opacity = 1.0
        /// 度
        var angle = 0.0
    }

    /// 落ち着いた形
    static func rest(isExpanded: Bool = false, side: EdgeSide = .right) -> EdgeTabPose {
        var motion = EdgeTabMotion()
        motion.appear()
        motion.expand(isExpanded)
        motion.settle()
        return motion.pose(side)
    }

    /// 伸びや傾きまで入れた、見えている範囲
    var bounds: CGRect { body.applying(transform) }
}

/// つまみの動き
struct EdgeTabMotion: Equatable {
    enum Phase: Equatable { case hidden, recording, done, leaving }
    /// チェックを見せておく時間
    static let doneTime = 1.2

    private(set) var phase = Phase.hidden
    private var age = 0.0
    private var out = EdgeSpring(18, 0.36, 0.7), width = EdgeSpring(6, 0.32, 0.68), height = EdgeSpring(16, 0.44, 0.56)
    private var mark = EdgeSpring(0, 0.38, 0.52), grip = EdgeSpring(0, 0.32, 0.62), lean = EdgeSpring(0, 0.36, 0.6)
    private var nod = EdgeSpring(0, 0.36, 0.4), push = EdgeSpring(0, 0.34, 0.5), pop = EdgeSpring(0, 0.32, 0.45), squash = EdgeSpring(0, 0.34, 0.4)
    private var lift = EdgeSpring(0, 0.26, 0.6), join = EdgeSpring(0, 0.2, 1)
    private var rise = [0.0, 0, 0], check = 0.0, blink: Double?
    /// 手や端へ飛ぶ動きの速さ（pt/秒、下が大きい）
    private(set) var speed = CGVector.zero
    /// 端から離れている。伸びも大きさも、真ん中から変える
    var isLoose = false
    /// 動きを減らす。位置と大きさは変えず、濃さだけを変える
    var isReduced = false
    private var fade = 0.0

    enum Kick { case nod, push, pop, squash }

    var isGone: Bool { phase == .hidden }

    /// 端から出てきて、つまみに広がる。消える途中なら、そこから戻る
    mutating func appear() {
        guard phase != .recording else { return }
        (phase, age) = (.recording, 0)
        out.go(0, 0.36, 0.7)
        width.go(36, 0.32, 0.68)
        height.go(66, 0.44, 0.56)
        join.go(0)
    }

    /// しずくに戻って、端へ消える
    mutating func leave() {
        guard phase != .hidden, phase != .leaving else { return }
        (phase, age) = (.leaving, 0)
        expand(false)
        lift.go(0, 0.3, 0.6)
    }

    /// 棒が集まってチェックになり、少し後に消える
    mutating func finish() {
        guard phase == .recording else { return }
        (phase, age) = (.done, 0)
        expand(false)
        join.go(1)
    }

    mutating func expand(_ on: Bool) {
        grip.go(on ? 1 : 0, on ? 0.32 : 0.22, on ? 0.62 : 1)
        lean.go(on ? 1 : 0)
    }

    mutating func hold(_ on: Bool) { lift.go(on ? 1 : 0, on ? 0.26 : 0.3, 0.6) }

    mutating func kick(_ kick: Kick, _ velocity: Double) {
        guard !isReduced else { return }
        switch kick {
        case .nod: nod.velocity += velocity
        case .push: push.velocity += velocity
        case .pop: pop.velocity += velocity
        case .squash: squash.velocity += velocity
        }
    }

    /// after 秒後に、まばたきする
    mutating func shut(after: Double = 0) {
        if !isReduced, blink == nil { blink = -after }
    }

    /// 動いた量から、速さをならす
    mutating func track(_ moved: CGVector, _ dt: Double) {
        guard dt > 0 else { return }
        let share = min(1, dt * 22)
        speed.dx += (moved.dx / dt - speed.dx) * share
        speed.dy += (moved.dy / dt - speed.dy) * share
        if hypot(speed.dx, speed.dy) < 20 { speed = .zero }
    }

    /// 端に当たった。当たった速さの分だけ、つぶれる
    mutating func hit(_ speed: Double) {
        kick(.squash, EdgeEase.clamp(speed / 36, 8, 46))
        kick(.nod, 260)
    }

    mutating func advance(_ dt: Double) { EdgeEase.each(dt) { step($0) } }

    private mutating func step(_ dt: Double) {
        age += dt
        switch phase {
        case .hidden: return
        case .recording:
            mark.go(age > 0.1 || mark.value > 0.01 ? 1 : 0, 0.38, 0.52)
            for (i, delay) in [0.05, 0, 0.1].enumerated() where age > 0.26 + delay || rise[i] > 0 { rise[i] = min(1, rise[i] + dt / 0.2) }
            check = max(0, check - dt / 0.12)
        case .done:
            if age > 0.17 { check = min(1, check + dt / 0.28) }
            if age > Self.doneTime { leave() }
        case .leaving:
            mark.go(0, 0.2, 1)
            height.go(age < 0.12 ? 60 : 16, 0.28, 1)
            if age >= 0.12 { width.go(6, 0.28, 1) }
            if age >= 0.1 { out.go(18, 0.3, 1) }
        }
        if let time = blink { blink = time + dt < 0.2 ? time + dt : nil }
        fade = phase == .leaving ? max(0, fade - dt / Motion.fade.duration) : min(1, fade + dt / Motion.fade.duration)
        if isReduced { return settle(keepsPhase: true) }
        for spring in Self.springs { self[keyPath: spring].step(dt) }
        if phase == .leaving, out.value > 17.5 { self = EdgeTabMotion(isReduced: isReduced) }
    }

    private init(isReduced: Bool) { self.isReduced = isReduced }
    init() {}

    private static let springs: [WritableKeyPath<EdgeTabMotion, EdgeSpring>] = [\.out, \.width, \.height, \.mark, \.grip, \.lean, \.nod, \.push, \.pop, \.squash, \.lift, \.join]

    /// 動きを飛ばして、行き着いた形にする
    mutating func settle(keepsPhase: Bool = false) {
        if phase == .recording { mark.go(1); rise = [1, 1, 1]; check = 0 }
        for spring in Self.springs { self[keyPath: spring].set(self[keyPath: spring].target) }
        (speed, blink) = (.zero, nil)
        guard keepsPhase else { return fade = 1 }
        // 濃さだけで出し入れする。形は、出ている間のまま
        out.set(0)
        width.set(36)
        height.set(66)
        mark.set(1)
        lean.set(0)
        lift.set(0)
        rise = [1, 1, 1]
        if phase == .leaving, fade == 0 { self = EdgeTabMotion(isReduced: true) }
    }

    /// 動きが残っていないか。残っていなければ、時計を止めてよい
    mutating func rest() -> Bool {
        switch phase {
        case .hidden: return true
        case .done, .leaving: return false
        case .recording: break
        }
        guard rise == [1, 1, 1], check == 0, blink == nil, speed == .zero, fade == 1, mark.target == 1 else { return false }
        var isResting = true
        for spring in Self.springs {
            // pt で動くものと、割合で動くもの
            let precision = spring == \.width || spring == \.height || spring == \.out ? 0.04 : spring == \.nod || spring == \.push ? 0.1 : 0.003
            if !self[keyPath: spring].rest(within: precision) { isResting = false }
        }
        return isResting
    }

    func pose(_ side: EdgeSide) -> EdgeTabPose {
        var pose = EdgeTabPose()
        let dir = side == .left ? -1.0 : 1, box = EdgeTabMetrics.width
        let w = max(2, width.value), h = max(4, height.value + grip.value * EdgeTabMetrics.grip)
        pose.body = CGRect(x: (side == .left ? 0 : box - w) + dir * (out.value - push.value * 0.4), y: (EdgeTabMetrics.height - height.value) / 2, width: w, height: h)
        // 動きを減らす設定では、伸びも大きさも変えない
        pose.opacity = isReduced ? fade : EdgeEase.clamp((18 - out.value) / 6)

        // 動く向きに伸び、直角の向きに細る
        let stretch = isReduced ? 0 : EdgeEase.clamp(hypot(speed.dx, speed.dy) / 6000, 0, 0.18), angle = atan2(speed.dy, speed.dx)
        let size = 1 + lift.value * 0.07 + pop.value * 0.12, sq = squash.value * 0.14
        let fast = width.value > 30 ? EdgeEase.clamp(height.velocity / 9000, -0.06, 0.08) : 0
        let anchor = CGPoint(x: isLoose ? pose.body.midX : side == .left ? pose.body.minX : pose.body.maxX, y: pose.body.midY)
        let transform = CGAffineTransform(scaleX: size * (1 - sq - fast), y: size * (1 + sq * 0.45))
            .concatenating(CGAffineTransform(rotationAngle: -angle))
            .concatenating(CGAffineTransform(scaleX: 1 + stretch, y: 1 - stretch * 0.6))
            .concatenating(CGAffineTransform(rotationAngle: angle))
        // ほとんど変わらないときは、字や線をにじませない
        if abs(transform.a - 1) + abs(transform.d - 1) + abs(transform.b) + abs(transform.c) > 0.0005 {
            pose.transform = CGAffineTransform(translationX: -anchor.x, y: -anchor.y).concatenating(transform)
                .concatenating(CGAffineTransform(translationX: anchor.x, y: anchor.y))
        }

        let m = mark.value
        pose.mark = .init(x: -dir * lean.value * 1.5, y: (1 - m) * 10 - abs(nod.value) * 0.14, scale: max(0.01, m), opacity: EdgeEase.clamp(m * 1.6 - 0.2),
                          angle: nod.value * 0.9 - dir * lean.value * 7)
        if let blink, blink > 0 { pose.lid = abs(1 - blink / 0.1) }
        pose.bars = rise
        pose.gather = join.value
        pose.barOpacity = check > 0 || phase == .leaving && join.target == 1 ? 0 : phase == .leaving ? EdgeEase.clamp(1 - age / 0.12) : 1
        if isReduced { pose.barOpacity = check > 0 ? 0 : 1 }
        pose.dots = (0..<6).map { EdgeEase.clamp((grip.value - 0.35 - Double($0 % 3) * 0.13 - ($0 > 2 ? 0.1 : 0)) * 3.5) }
        pose.check = isReduced ? (check > 0 ? 1 : 0) : EdgeEase.out(check)
        pose.checkOpacity = check == 0 ? 0 : phase == .leaving ? EdgeEase.clamp(m * 1.4 - 0.2) : phase == .recording ? check : 1
        if isReduced, check > 0 { pose.checkOpacity = 1 }
        return pose
    }
}

// MARK: - 窓の枠

/// 窓の、ある時の見え方。shape は、窓が落ち着く範囲の左上からの座標（下が大きい）
struct EdgeWindowPose: Equatable {
    /// nil なら、落ち着いた形
    var shape: CGRect?
    var radius = EdgeWindowMetrics.radius
    var opacity = 1.0
    /// 中身の濃さ。閉じるときは、枠より先に消す
    var ink = 1.0

    static let rest = EdgeWindowPose()
}

/// 窓の枠の動き。つまみの陰の小さな丸から分かれて出る。中身は最後の場所に置いたまま、枠だけを広げる。
/// 中身の大きさは知らないので、落ち着く範囲を毎回受け取る
struct EdgeWindowMotion: Equatable {
    private(set) var isOpen = false
    private var wide = EdgeSpring(0, 0.34, 0.8), tall = EdgeSpring(0, 0.4, 0.78), apart = EdgeSpring(0, 0.3, 0.72)
    /// 落ち着く範囲。画面の座標（上が大きい）
    private var top = EdgeSpring(0, 0.36, 0.86), bottom = EdgeSpring(0, 0.36, 0.86), width = EdgeSpring(0, 0.36, 0.86)
    private var ink = 0.0, fade = 0.0
    var isReduced = false
    /// 出始めてからの秒数。中身を順に出すのに使う
    private(set) var age = 0.0

    /// つまみの陰にいるときの丸の大きさと、つまみに重ねる長さ
    static let seed = 30.0, hidden = 26.0
    /// 行き過ぎる分。これより外へは出さないので、ウインドウの余白もこれで足りる
    static let spill = 0.05
    static let inkTime = 0.1

    /// まだ落ち着く範囲を受け取っていない
    var isUnplaced: Bool { width.value == 0 }
    /// 見えなくなった
    var isGone: Bool { !isOpen && (isReduced ? fade <= 0 : wide.value < 0.02) }

    mutating func open() {
        guard !isOpen else { return }
        if isGone { (age, ink) = (0, 1) }
        isOpen = true
        wide.go(1, 0.34, 0.8)
        tall.go(1, 0.4, 0.78)
        apart.go(1, 0.3, 0.72)
    }

    mutating func close() {
        guard isOpen else { return }
        isOpen = false
        wide.go(0, 0.24, 1)
        tall.go(0, 0.22, 1)
        apart.go(0, 0.26, 1)
    }

    /// 動きを飛ばして消す
    mutating func vanish() { self = EdgeWindowMotion(isReduced: isReduced) }

    /// 落ち着く範囲を変える。出始めなら、すぐ替える
    mutating func aim(_ frame: CGRect, at once: Bool = false) {
        if once || isReduced || tall.value < 0.3 || width.value == 0 {
            top.set(frame.maxY)
            bottom.set(frame.minY)
            width.set(frame.width)
        } else {
            top.go(frame.maxY)
            bottom.go(frame.minY)
            width.go(frame.width)
        }
    }

    private static let springs: [WritableKeyPath<EdgeWindowMotion, EdgeSpring>] = [\.wide, \.tall, \.apart, \.top, \.bottom, \.width]

    mutating func advance(_ dt: Double) {
        EdgeEase.each(dt) { dt in
            age += dt
            ink = isOpen ? min(1, ink + dt / Self.inkTime) : max(0, ink - dt / Self.inkTime)
            fade = isOpen ? min(1, fade + dt / 0.16) : max(0, fade - dt / 0.12)
            for spring in Self.springs {
                if isReduced { self[keyPath: spring].set(self[keyPath: spring].target) } else { self[keyPath: spring].step(dt) }
            }
        }
    }

    /// 開いたまま、動きが残っていないか
    mutating func rest() -> Bool {
        guard isOpen, ink == 1, fade == 1 else { return false }
        var isResting = true
        for spring in Self.springs {
            let isShare = spring == \.wide || spring == \.tall || spring == \.apart
            if !self[keyPath: spring].rest(within: isShare ? 0.0007 : 0.25) { isResting = false }
        }
        return isResting
    }

    /// 見えている形（画面の座標）。goal は落ち着く範囲、anchor はつまみの真ん中の高さ
    func shape(_ goal: CGRect, anchor: Double, side: EdgeSide) -> CGRect {
        // 動きを減らす設定では、枠を動かさない（閉じるときも、その場で薄くする）
        if isReduced { return goal }
        func share(_ spring: EdgeSpring) -> Double { EdgeEase.clamp(spring.value, 0, 1 + Self.spill) }
        let w = EdgeEase.mix(Self.seed, width.value, share(wide)), h = EdgeEase.mix(Self.seed, top.value - bottom.value, share(tall))
        let gap = Double(EdgePlacement.gap), near = EdgeEase.mix(-Self.hidden, gap, min(1.4, apart.value))
        let high = EdgeEase.mix(anchor + Self.seed / 2, top.value, share(tall))
        return CGRect(x: side == .right ? goal.maxX + gap - near - w : goal.minX - gap + near, y: high - h, width: w, height: h)
    }

    /// 動いている間のウインドウの範囲。行き過ぎる分と、つまみの陰の分だけ広い
    func room(_ goal: CGRect, anchor: Double, side: EdgeSide) -> CGRect {
        guard !isReduced else { return goal }
        let w = max(goal.width, width.value), extra = Self.hidden + EdgePlacement.gap + 2
        var room = shape(goal, anchor: anchor, side: side).union(goal).union(CGRect(x: goal.minX, y: anchor - Self.seed / 2, width: 1, height: Self.seed))
        room = room.insetBy(dx: -(w * Self.spill + 14), dy: -(goal.height * Self.spill + 2))
        return side == .right ? room.union(CGRect(x: goal.maxX, y: goal.minY, width: extra, height: 1)) : room.union(CGRect(x: goal.minX - extra, y: goal.minY, width: extra, height: 1))
    }

    func pose(_ goal: CGRect, anchor: Double, side: EdgeSide) -> EdgeWindowPose {
        let frame = shape(goal, anchor: anchor, side: side)
        return EdgeWindowPose(shape: CGRect(x: frame.minX - goal.minX, y: goal.maxY - frame.maxY, width: frame.width, height: frame.height),
                              radius: min(EdgeWindowMetrics.radius, frame.height / 2, frame.width / 2), opacity: isReduced ? fade : EdgeEase.clamp(wide.value * 6), ink: isReduced ? 1 : ink)
    }

    private init(isReduced: Bool) { self.isReduced = isReduced }
    init() {}
}
