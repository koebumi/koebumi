import CoreGraphics

/// ペンで描いた 1 本の線。点は、描いた画面の左上を原点にした座標（単位はポイント、y は下向き。ScreenCaptureKit の sourceRect と同じ）
struct PenStroke: Equatable, Sendable {
    var id: Int
    var display: CGDirectDisplayID
    /// 描いた画面の大きさ
    var screen: CGSize
    var points: [CGPoint]
}

/// 画面から切り取る 1 枚。線は、近いものをまとめてある
struct PenShot: Equatable, Sendable {
    var strokes: [PenStroke]
    var display: CGDirectDisplayID
    /// 切り取る範囲（線と同じ座標）
    var crop: CGRect
}

/// 線の座標・まとめ方・切り取る範囲の計算
enum PenLayout {
    static let lineWidth: CGFloat = 4
    /// これより短い線は、押し間違いとみなして残さない
    static let minimumLength: CGFloat = 8
    /// 線を囲む四角のまわりに足す余白
    static let padding: CGFloat = 60
    /// 小さい印でも、何の画面のどこかが分かる大きさ
    static let minimumSize = CGSize(width: 480, height: 320)
    /// 線を囲む四角どうしの空きがこれ以下なら、1 枚にまとめる
    static let nearby: CGFloat = 120
    /// 1 回の録音で貼り付ける画像の上限
    static let maximumShots = 5

    /// macOS の画面全体の座標（主画面の左下が原点で、y は上向き）を、その画面の左上を原点にした座標に直す。画面の外は端に寄せる
    static func local(_ point: CGPoint, in frame: CGRect) -> CGPoint {
        CGPoint(x: min(max(point.x - frame.minX, 0), frame.width), y: min(max(frame.maxY - point.y, 0), frame.height))
    }

    /// 線を引いた長さ
    static func length(_ points: [CGPoint]) -> CGFloat {
        zip(points, points.dropFirst()).reduce(0) { $0 + hypot($1.1.x - $1.0.x, $1.1.y - $1.0.y) }
    }

    static func bounds(_ points: [CGPoint]) -> CGRect {
        guard let first = points.first else { return .null }
        return points.reduce(CGRect(origin: first, size: .zero)) { $0.union(CGRect(origin: $1, size: .zero)) }
    }

    /// 2 つの四角の空き。重なっていれば 0
    static func gap(_ a: CGRect, _ b: CGRect) -> CGFloat {
        max(0, a.minX - b.maxX, b.minX - a.maxX, a.minY - b.maxY, b.minY - a.maxY)
    }

    /// 近い線を 1 枚にまとめる。別の画面の線はまとめない。間をつなぐ線があれば、離れた線も 1 枚になる。順番は、いちばん先に描いた線の順
    static func shots(_ strokes: [PenStroke]) -> [PenShot] {
        var groups: [[PenStroke]] = []
        for stroke in strokes {
            let box = bounds(stroke.points)
            let near = groups.indices.filter { i in
                groups[i].contains { $0.display == stroke.display && gap(bounds($0.points), box) <= nearby }
            }
            guard let first = near.first else {
                groups.append([stroke])
                continue
            }
            let merged = (near.flatMap { groups[$0] } + [stroke]).sorted { $0.id < $1.id }
            for i in near.dropFirst().reversed() { groups.remove(at: i) }
            groups[first] = merged
        }
        return groups.map { group in
            let box = group.map { bounds($0.points) }.reduce(CGRect.null) { $0.union($1) }
            return PenShot(strokes: group, display: group[0].display, crop: crop(around: box, in: group[0].screen))
        }
    }

    /// 線を囲む四角に余白を足し、最小の大きさまで広げる。画面からはみ出すときは、大きさを保ったまま内側へずらす
    static func crop(around box: CGRect, in screen: CGSize) -> CGRect {
        func span(_ low: CGFloat, _ high: CGFloat, minimum: CGFloat, limit: CGFloat) -> (start: CGFloat, length: CGFloat) {
            let length = min(max(high - low + padding * 2, minimum), limit).rounded(.up)
            let start = ((low + high - length) / 2).rounded()
            return (max(0, min(start, limit - length)), min(length, limit))
        }
        let x = span(box.minX, box.maxX, minimum: minimumSize.width, limit: screen.width)
        let y = span(box.minY, box.maxY, minimum: minimumSize.height, limit: screen.height)
        return CGRect(x: x.start, y: y.start, width: x.length, height: y.length)
    }

    /// 撮る画像の大きさ（ピクセル）
    static func pixelSize(_ crop: CGRect, scale: CGFloat) -> (width: Int, height: Int) {
        (Int((crop.width * scale).rounded()), Int((crop.height * scale).rounded()))
    }

    /// 線の座標を、切り取った画像のピクセル（左下が原点で、y は上向き）に直す
    static func imageTransform(_ crop: CGRect, width: Int, height: Int) -> CGAffineTransform {
        let sx = CGFloat(width) / crop.width, sy = CGFloat(height) / crop.height
        return CGAffineTransform(a: sx, b: 0, c: 0, d: -sy, tx: -crop.minX * sx, ty: CGFloat(height) + crop.minY * sy)
    }

    /// 点をなめらかにつないだ線
    static func path(_ points: [CGPoint]) -> CGPath {
        let path = CGMutablePath()
        guard let first = points.first, let last = points.last else { return path }
        path.move(to: first)
        for (a, b) in zip(points.dropFirst(), points.dropFirst(2)) {
            path.addQuadCurve(to: CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2), control: a)
        }
        path.addLine(to: last)
        return path
    }
}
