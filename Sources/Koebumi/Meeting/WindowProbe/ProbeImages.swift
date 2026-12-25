import CoreGraphics
import Foundation
import ImageIO

struct ProbeColor: Equatable, Sendable {
    var red: Int, green: Int, blue: Int

    func distance(_ other: ProbeColor) -> Int { abs(red - other.red) + abs(green - other.green) + abs(blue - other.blue) }
    var vividness: Int { max(red, green, blue) - min(red, green, blue) }
    var text: String { String(format: "#%02X%02X%02X", red, green, blue) }
}

/// 比べるために、1 ポイントを 1 画素に縮めた画像
struct ProbePixels {
    let width: Int, height: Int
    /// 赤・緑・青・使わない値の順
    fileprivate let bytes: [UInt8]

    init?(_ image: CGImage, width: Int) {
        guard image.width > 0, image.height > 0, width > 0 else { return nil }
        let width = min(width, image.width, 2000), height = max(1, Int((Double(image.height) * Double(width) / Double(image.width)).rounded()))
        guard height <= 4000 else { return nil }
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let isDrawn = bytes.withUnsafeMutableBytes { buffer in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                          space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
            context.interpolationQuality = .medium
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard isDrawn else { return nil }
        (self.width, self.height, self.bytes) = (width, height, bytes)
    }

    static func load(_ url: URL, width: Int) -> ProbePixels? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil), let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        return ProbePixels(image, width: width)
    }

    // MARK: - 枠

    struct Border: Equatable, Sendable {
        var rect: CGRect
        var color: ProbeColor
    }

    /// 横か縦の細い線
    private struct Line {
        /// 線の太さの方向の、始まりと終わり
        var near: Int, far: Int
        var start: Int, end: Int
        var color: ProbeColor
    }

    /// 枠の太さは、この半分ほどまで見つかる（画素）
    private static let reach = 7
    private static let minSide = 48

    /// 4 辺が同じ色の細い線で囲まれた矩形。色は決めない。いつもある枠も見つかるので、話し中の印かどうかは、時間の変化で決める
    func borders() -> [Border] {
        let horizontal = lines(count: height, length: width, step: 4, next: width * 4)
        let vertical = lines(count: width, length: height, step: width * 4, next: 4)
        var found: [(border: Border, weight: Int)] = []
        for top in horizontal {
            for bottom in horizontal where bottom.near - top.far >= Self.minSide - 8 {
                guard abs(top.start - bottom.start) <= 14, abs(top.end - bottom.end) <= 14, top.color.distance(bottom.color) <= 90 else { continue }
                let y = top.near, end = bottom.far + 1
                // 角が丸いと、横の線は縦の線より内側から始まる。
                // 共有中の小さいタイル（高さ 84）では、角の丸みと、枠に似た色の映像のせいで、縦の線が 62% しか残らないことがあった
                func side(_ range: ClosedRange<Int>) -> Line? {
                    vertical.first { line in
                        range.contains(line.near) && line.color.distance(top.color) <= 90 && min(line.end, end) - max(line.start, y) >= (end - y) * 6 / 10
                    }
                }
                guard let left = side(top.start - 24...top.start + 8), let right = side(top.end - 8...top.end + 24) else { continue }
                let rect = CGRect(x: left.near, y: y, width: right.far + 1 - left.near, height: end - y)
                // 圧縮で、枠のすぐ内と外に、色の混ざった 1 画素ほどの線ができる。重なるものの中では、太くて鮮やかなものを残す
                let thickness = [top, bottom, left, right].map { $0.far - $0.near + 1 }.reduce(0, +)
                let new = (border: Border(rect: rect, color: top.color), weight: thickness * 64 + top.color.vividness)
                if let i = found.firstIndex(where: { Self.isSame($0.border.rect, rect, within: 10) }) {
                    if found[i].weight < new.weight { found[i] = new }
                } else {
                    found.append(new)
                }
            }
        }
        return found.map(\.border)
    }

    static func isSame(_ a: CGRect, _ b: CGRect, within limit: CGFloat) -> Bool {
        abs(a.minX - b.minX) <= limit && abs(a.minY - b.minY) <= limit && abs(a.maxX - b.maxX) <= limit && abs(a.maxY - b.maxY) <= limit
    }

    /// 両側と色が違う画素が、同じ色で長く続くところ。step は線に沿った隣、next は隣の線までのバイト数
    private func lines(count: Int, length: Int, step: Int, next: Int) -> [Line] {
        var done: [Line] = [], open: [Line] = []
        bytes.withUnsafeBufferPointer { buffer in
            let base = buffer.baseAddress!
            func differs(_ a: UnsafePointer<UInt8>, _ b: UnsafePointer<UInt8>) -> Bool {
                abs(Int(a[0]) - Int(b[0])) + abs(Int(a[1]) - Int(b[1])) + abs(Int(a[2]) - Int(b[2])) >= 45
            }
            for row in 0..<count {
                var runs: [Line] = []
                var start = -1, last = 0, others = 0, n = 0, red = 0, green = 0, blue = 0
                func close() {
                    if start >= 0, last - start + 1 >= Self.minSide - 12 {
                        runs.append(Line(near: row, far: row, start: start, end: last + 1, color: ProbeColor(red: red / n, green: green / n, blue: blue / n)))
                    }
                    start = -1
                }
                for i in 0..<length {
                    let p = base + row * next + i * step
                    let isLine = (row < Self.reach || differs(p, p - Self.reach * next)) && (row + Self.reach >= count || differs(p, p + Self.reach * next))
                    if start >= 0 {
                        let r = Int(p[0]), g = Int(p[1]), b = Int(p[2])
                        let isSameColor = abs(r - red / n) + abs(g - green / n) + abs(b - blue / n) <= 75
                        if isLine, isSameColor {
                            (red, green, blue, n, last, others) = (red + r, green + g, blue + b, n + 1, i, 0)
                            continue
                        }
                        // 中の映像がたまたま枠と似た色のところでは、線に見えなくても色は続いている。
                        // 色が途切れたら、隣のタイルの枠とつながないように、すぐに終わりにする
                        others += isSameColor ? 0 : 1
                        if others <= 6, i - last <= 64 { continue }
                        close()
                    }
                    if isLine { (start, last, others, n, red, green, blue) = (i, i, 0, 1, Int(p[0]), Int(p[1]), Int(p[2])) }
                }
                close()
                // 太い線は、隣の行にも同じ線がある
                for i in open.indices {
                    guard let j = runs.firstIndex(where: { abs($0.start - open[i].start) <= 12 && abs($0.end - open[i].end) <= 12 && $0.color.distance(open[i].color) <= 90 }) else { continue }
                    open[i].far = row
                    open[i].start = min(open[i].start, runs[j].start)
                    open[i].end = max(open[i].end, runs[j].end)
                    runs.remove(at: j)
                }
                done += open.filter { $0.far != row }
                open = open.filter { $0.far == row } + runs
            }
        }
        done += open
        // 映像の中の模様などで増えすぎたら、長いものを使う
        return Array(done.filter { $0.end - $0.start >= Self.minSide - 12 }.sorted { $0.end - $0.start > $1.end - $1.start }.prefix(500))
    }

    // MARK: - 動かない領域

    static let cell = 24

    struct Cells: Sendable {
        var columns: Int, rows: Int
        /// マスごとの明るさの平均と、ばらつき
        var means: [Float], spreads: [Float]

        /// どこも同じ色（真っ黒など）
        var isBlank: Bool {
            guard let low = means.min(), let high = means.max() else { return true }
            return high - low < 2 && (spreads.max() ?? 0) < 2
        }
    }

    func cells() -> Cells {
        let columns = width / Self.cell, rows = height / Self.cell
        var cells = Cells(columns: columns, rows: rows, means: [], spreads: [])
        for row in 0..<rows {
            for column in 0..<columns {
                var sum: Float = 0, squares: Float = 0
                for y in row * Self.cell..<(row + 1) * Self.cell {
                    for x in column * Self.cell..<(column + 1) * Self.cell {
                        let i = (y * width + x) * 4
                        let value = (Float(bytes[i]) * 3 + Float(bytes[i + 1]) * 6 + Float(bytes[i + 2])) / 10
                        sum += value
                        squares += value * value
                    }
                }
                let n = Float(Self.cell * Self.cell), mean = sum / n
                cells.means.append(mean)
                cells.spreads.append(max(0, squares / n - mean * mean).squareRoot())
            }
        }
        return cells
    }

    /// どの画像でも変わらないマスだけで出来た、いちばん大きい矩形（マスの単位）と、その中で模様のあるマスの割合
    static func largestStill(_ frames: [Cells]) -> (rect: CGRect, detail: Double)? {
        guard let first = frames.first, frames.count >= 2, frames.allSatisfy({ $0.columns == first.columns && $0.rows == first.rows }) else { return nil }
        func range(_ values: (Cells) -> Float) -> Float {
            let all = frames.map(values)
            return all.max()! - all.min()!
        }
        let still = first.means.indices.map { i in range { $0.means[i] } <= 2 && range { $0.spreads[i] } <= 2 }
        var heights = [Int](repeating: 0, count: first.columns), best = CGRect.zero
        for row in 0..<first.rows {
            for column in 0..<first.columns { heights[column] = still[row * first.columns + column] ? heights[column] + 1 : 0 }
            for left in 0..<first.columns {
                var low = Int.max
                for right in left..<first.columns {
                    low = min(low, heights[right])
                    if low == 0 { break }
                    if CGFloat(low * (right - left + 1)) > best.width * best.height {
                        best = CGRect(x: left, y: row - low + 1, width: right - left + 1, height: low)
                    }
                }
            }
        }
        guard best.width > 0 else { return nil }
        var detailed = 0
        for y in Int(best.minY)..<Int(best.maxY) { for x in Int(best.minX)..<Int(best.maxX) where first.spreads[y * first.columns + x] >= 3 { detailed += 1 } }
        return (best, Double(detailed) / Double(best.width * best.height))
    }
}
