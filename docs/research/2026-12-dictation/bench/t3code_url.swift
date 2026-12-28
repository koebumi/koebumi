import AppKit
import ApplicationServices
// 読むのは、フォーカス中の要素から上にたどった Web 表示の URL の形だけ。ID は先頭 4 字にして出す。文字（値・ラベル・タイトル）は読まない
func attr(_ e: AXUIElement, _ n: String) -> CFTypeRef? { var v: CFTypeRef?; return AXUIElementCopyAttributeValue(e, n as CFString, &v) == .success ? v : nil }
func mask(_ s: String) -> String { s.replacingOccurrences(of: "[0-9a-f]{8}-[0-9a-f-]{27}", with: "<uuid>", options: .regularExpression).split(separator: "/", omittingEmptySubsequences: false).map { $0.count > 24 ? $0.prefix(8) + "…(\($0.count))" : $0 }.joined(separator: "/") }
for app in NSWorkspace.shared.runningApplications where app.bundleIdentifier?.hasPrefix("com.t3tools.t3code") == true && app.activationPolicy == .regular {
    let root = AXUIElementCreateApplication(app.processIdentifier)
    AXUIElementSetMessagingTimeout(root, 1)
    let t = Date()
    var queue = (attr(root, "AXWindows") as? [AXUIElement]) ?? [], seen = 0
    print("windows", queue.count, "active", app.isActive)
    while !queue.isEmpty, seen < 400 {
        let e = queue.removeFirst(); seen += 1
        if attr(e, "AXRole") as? String == "AXWebArea" {
            let u = attr(e, "AXURL") as? URL ?? (attr(e, "AXURL") as? NSURL) as URL?
            print("webarea url:", mask(u?.absoluteString ?? "nil"), "ms", Int(Date().timeIntervalSince(t) * 1000)); continue
        }
        queue += (attr(e, "AXChildren") as? [AXUIElement]) ?? []
    }
}
