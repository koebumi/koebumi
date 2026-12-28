import AppKit
import ApplicationServices
// 読むのは役割・クラス名・フォーカスの有無だけ。文字（値・ラベル・タイトル）は読まない
print("trusted", AXIsProcessTrusted())
func attr(_ e: AXUIElement, _ n: String) -> CFTypeRef? { var v: CFTypeRef?; return AXUIElementCopyAttributeValue(e, n as CFString, &v) == .success ? v : nil }
func describe(_ e: AXUIElement) -> String {
    let role = attr(e, "AXRole") as? String ?? "-", sub = attr(e, "AXSubrole") as? String ?? "-"
    let cls = (attr(e, "AXDOMClassList") as? [String]).map { $0.prefix(8).joined(separator: " ") } ?? "nil"
    return "role=\(role) sub=\(sub) class=[\(cls)]"
}
for app in NSWorkspace.shared.runningApplications where app.bundleIdentifier?.hasPrefix("com.t3tools.t3code") == true && app.activationPolicy == .regular {
    let root = AXUIElementCreateApplication(app.processIdentifier)
    AXUIElementSetMessagingTimeout(root, 1)
    print("app frontmost=\(app.isActive)")
    if let f = attr(root, "AXFocusedUIElement") {
        var e = f as! AXUIElement
        print("focused:", describe(e))
        for i in 1...4 { guard let p = attr(e, "AXParent") else { break }; e = p as! AXUIElement; print(" parent\(i):", describe(e)) }
    } else { print("focused: none") }
    let end = Date().addingTimeInterval(20)
    var queue = (attr(root, "AXWindows") as? [AXUIElement]) ?? [], seen = 0, texts = 0
    while !queue.isEmpty, Date() < end, seen < 20000 {
        let e = queue.removeFirst(); seen += 1
        let role = attr(e, "AXRole") as? String ?? ""
        if ["AXTextArea", "AXTextField", "AXComboBox"].contains(role) { texts += 1; print("text field:", describe(e), "focused=\(attr(e, "AXFocused") as? Bool ?? false)") }
        queue += (attr(e, "AXChildren") as? [AXUIElement]) ?? []
    }
    print("seen=\(seen) textFields=\(texts) finished=\(queue.isEmpty)")
}
