import AppKit
import ScreenCaptureKit
import SwiftUI
import UniformTypeIdentifiers

/// ペンの線の見た目。画面に出す線と、画像に入れる線で同じものを使う
enum PenInk {
    /// 明るい画面でも暗い画面でも見えるよう、赤い線を白で縁取る。画面の外観が変わっても色は変えない
    static let color: CGColor = {
        var color = CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1)
        NSAppearance(named: .aqua)?.performAsCurrentDrawingAppearance {
            color = NSColor(Palette.danger).usingColorSpace(.sRGB)?.cgColor ?? color
        }
        return color
    }()
    static let outline = CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.9)
    static let outlineWidth: CGFloat = 1.5

    static func draw(_ lines: [[CGPoint]], in context: CGContext) {
        context.setLineCap(.round)
        context.setLineJoin(.round)
        let paths = lines.map(PenLayout.path)
        for (color, width) in [(outline, PenLayout.lineWidth + outlineWidth * 2), (color, PenLayout.lineWidth)] {
            context.setStrokeColor(color)
            context.setLineWidth(width)
            for path in paths {
                context.addPath(path)
                context.strokePath()
            }
        }
    }
}

/// ペンで囲んだ所の撮影
enum ScreenCapture {
    static var isAllowed: Bool { CGPreflightScreenCaptureAccess() }

    enum Failure: Error { case noDisplay, noImage }

    /// shot の範囲を撮り、線を描き足して PNG にする。excluding のウインドウ（ペンの層・音声バーなど）は写さない。
    /// 画像はメモリの中だけに置き、ファイルには書かない
    static func png(_ shot: PenShot, excluding windows: @escaping @MainActor () -> Set<CGWindowID>) async throws -> Data {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first(where: { $0.displayID == shot.display }) else { throw Failure.noDisplay }
        let hidden = await windows()
        let filter: SCContentFilter
        if let koebumi = content.applications.first(where: { $0.processID == getpid() }) {
            // 一覧を作ってから撮るまでの間に出た札も写さないように、Koebumi を丸ごと除き、ほかのウインドウ（設定の画面など）だけを戻す
            filter = SCContentFilter(display: display, excludingApplications: [koebumi],
                                     exceptingWindows: content.windows.filter { $0.owningApplication?.processID == getpid() && !hidden.contains($0.windowID) })
        } else {
            filter = SCContentFilter(display: display, excludingWindows: content.windows.filter { hidden.contains($0.windowID) })
        }
        let size = PenLayout.pixelSize(shot.crop, scale: CGFloat(filter.pointPixelScale))
        let configuration = SCStreamConfiguration()
        configuration.sourceRect = shot.crop
        configuration.width = size.width
        configuration.height = size.height
        configuration.showsCursor = false
        configuration.captureResolution = .best
        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
        guard let data = compose(image, shot: shot) else { throw Failure.noImage }
        return data
    }

    /// 撮った画像に線を描き足す
    static func compose(_ image: CGImage, shot: PenShot) -> Data? {
        let rect = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        context.draw(image, in: rect)
        context.concatenate(PenLayout.imageTransform(shot.crop, width: image.width, height: image.height))
        PenInk.draw(shot.strokes.map(\.points), in: context)
        let data = NSMutableData()
        guard let result = context.makeImage(),
              let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, result, nil)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }
}
