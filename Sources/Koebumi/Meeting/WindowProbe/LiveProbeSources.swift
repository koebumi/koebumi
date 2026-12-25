import AppKit
import ApplicationServices
import ScreenCaptureKit

/// 本物のアクセシビリティ。どの呼び出しも相手のアプリの返事を待つので、メインスレッドから呼ばない
struct LiveProbeTree: ProbeTreeSource {
    /// 1 つの要素の返事を待つ時間（秒）。Koebumi のほかの読み取りの待ち時間を変えないように、要素ごとに決める
    private static let timeout: Float = 0.25

    var isAllowed: Bool { AXIsProcessTrusted() }

    private static func app(_ pid: pid_t) -> AXUIElement {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, timeout)
        return app
    }

    private static func copy(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
    }

    static func element(_ element: ProbeElement) -> AXUIElement? {
        guard let value = element.raw.base as CFTypeRef?, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return unsafeDowncast(value, to: AXUIElement.self)
    }

    /// 値がないのか、返事がないのかを分ける
    private static func ask<T>(_ element: AXUIElement, _ name: String, _ convert: (CFTypeRef) -> T?) -> ProbeAnswer<T> {
        var value: CFTypeRef?
        switch AXUIElementCopyAttributeValue(element, name as CFString, &value) {
        case .success: return value.flatMap(convert).map { .value($0) } ?? .missing
        case .attributeUnsupported, .noValue, .notImplemented: return .missing
        case .invalidUIElement: return .gone
        default: return .busy
        }
    }

    func windows(_ pid: pid_t) -> [ProbeElement]? {
        (Self.copy(Self.app(pid), kAXWindowsAttribute) as? [AXUIElement])?.map { ProbeElement(AnyHashable($0)) }
    }

    func document(_ window: ProbeElement) -> ProbeAnswer<String> {
        guard let element = Self.element(window) else { return .gone }
        AXUIElementSetMessagingTimeout(element, Self.timeout)
        return Self.ask(element, kAXDocumentAttribute) { Self.text($0, limit: 2000) }
    }

    /// 公開の方法がないので、macOS の中の関数を探して使う。なくなっていたら nil を返し、撮らない
    private static let getWindow: (@convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError)? =
        dlsym(UnsafeMutableRawPointer(bitPattern: -2), "_AXUIElementGetWindow").map { unsafeBitCast($0, to: (@convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError).self) }

    func windowID(_ window: ProbeElement) -> UInt32? {
        guard let getWindow = Self.getWindow, let element = Self.element(window) else { return nil }
        var id = CGWindowID(0)
        return getWindow(element, &id) == .success && id != 0 ? id : nil
    }

    func flag(_ pid: pid_t, _ attribute: String) -> ProbeAnswer<Bool> { Self.ask(Self.app(pid), attribute) { $0 as? Bool } }

    func setFlag(_ pid: pid_t, _ attribute: String, _ value: Bool) -> Bool {
        AXUIElementSetAttributeValue(Self.app(pid), attribute as CFString, value ? kCFBooleanTrue : kCFBooleanFalse) == .success
    }

    private static let names = [
        kAXRoleAttribute, kAXSubroleAttribute, kAXIdentifierAttribute, "AXDOMIdentifier", "AXDOMClassList", kAXTitleAttribute, kAXDescriptionAttribute,
        kAXValueAttribute, kAXPositionAttribute, kAXSizeAttribute, kAXChildrenAttribute, "AXURL",
    ]

    func read(_ element: ProbeElement) -> ProbeRead {
        guard let element = Self.element(element) else { return .gone }
        AXUIElementSetMessagingTimeout(element, Self.timeout)
        // まとめて聞くと、相手のアプリとのやり取りが 1 回で済む。ない属性には、エラーを表す値が入る
        var copied: CFArray?
        switch AXUIElementCopyMultipleAttributeValues(element, Self.names as CFArray, AXCopyMultipleAttributeOptions(), &copied) {
        case .success: break
        case .invalidUIElement: return .gone
        default: return .busy
        }
        guard let values = copied as [AnyObject]?, values.count == Self.names.count else { return .busy }
        var node = ProbeNode(role: Self.text(values[0]) ?? "")
        node.subrole = Self.text(values[1])
        node.identifier = Self.text(values[2])
        node.domID = Self.text(values[3])
        node.classes = (values[4] as? [String]).flatMap { $0.isEmpty ? nil : $0.prefix(60).map { String($0.prefix(ProbeNode.maxText)) } }
        node.title = Self.text(values[5])
        node.label = Self.text(values[6])
        // パスワードの欄の値は読まない
        if node.subrole != kAXSecureTextFieldSubrole { node.value = Self.text(values[7]) }
        var origin = CGPoint.zero, size = CGSize.zero
        if Self.value(values[8], .cgPoint, &origin), Self.value(values[9], .cgSize, &size) { node.frame = ProbeRect(CGRect(origin: origin, size: size)) }
        if node.role == ProbeNode.webArea { node.url = Self.text(values[11], limit: 2000) }
        return .node(node, children: (values[10] as? [AXUIElement] ?? []).map { ProbeElement(AnyHashable($0)) })
    }

    private static func value<T: BitwiseCopyable>(_ value: AnyObject, _ type: AXValueType, _ result: inout T) -> Bool {
        guard CFGetTypeID(value) == AXValueGetTypeID() else { return false }
        return AXValueGetValue(unsafeDowncast(value, to: AXValue.self), type, &result)
    }

    /// 文か数。空なら nil
    private static func text(_ value: Any?, limit: Int = ProbeNode.maxText) -> String? {
        let text: String
        switch value {
        case let value as String: text = value
        case let value as URL: text = value.absoluteString
        case let value as NSNumber: text = value.stringValue
        default: return nil
        }
        return text.isEmpty ? nil : String(text.prefix(limit))
    }
}

/// 本物のウインドウを撮る
final class LiveProbeCamera: ProbeCamera, @unchecked Sendable {
    private let known = Locked<[UInt32: SCWindow]>([:])

    /// ペンと同じ許可を使う。ここで確かめるのは、許可がないときに撮ろうとして、許可を求めるダイアログを出さないため。
    /// 許可があっても、画面収録を続けるかを macOS が確かめるダイアログは、出ることがあるかもしれない。本物の Mac ではまだ確かめていない
    var isAllowed: Bool { ScreenCapture.isAllowed }

    /// 隠れているウインドウと、しまったウインドウも入れる。撮れるかどうかも調べる
    func windows() async throws -> [ProbeCameraWindow] {
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false)
        known.value = Dictionary(content.windows.map { ($0.windowID, $0) }) { a, _ in a }
        return content.windows.map { window in
            ProbeCameraWindow(id: window.windowID, size: window.frame.size, isOnScreen: window.isOnScreen)
        }
    }

    func capture(_ id: UInt32) async throws -> CGImage {
        guard let window = known.value[id] else { throw ScreenCapture.Failure.noImage }
        let filter = SCContentFilter(desktopIndependentWindow: window)
        let configuration = SCStreamConfiguration()
        let scale = CGFloat(filter.pointPixelScale)
        configuration.width = max(1, Int((filter.contentRect.width * scale).rounded()))
        configuration.height = max(1, Int((filter.contentRect.height * scale).rounded()))
        configuration.showsCursor = false
        configuration.captureResolution = .best
        // 影の分だけ中身がずれると、木の位置と合わなくなる
        configuration.ignoreShadowsSingleWindow = true
        return try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
    }
}
