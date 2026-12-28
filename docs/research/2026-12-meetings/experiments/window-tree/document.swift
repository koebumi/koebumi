import AppKit
import ApplicationServices
// 動いているブラウザのウインドウが、今のページの URL を教えるか。URL は出さず、形だけを出す
for app in NSWorkspace.shared.runningApplications where app.bundleIdentifier == "at.studio.AsideBrowser" {
    let e = AXUIElementCreateApplication(app.processIdentifier); AXUIElementSetMessagingTimeout(e, 0.5)
    var v: CFTypeRef?; AXUIElementCopyAttributeValue(e, kAXWindowsAttribute as CFString, &v)
    for w in v as? [AXUIElement] ?? [] {
        var d: CFTypeRef?; let r = AXUIElementCopyAttributeValue(w, kAXDocumentAttribute as CFString, &d)
        let u = (d as? String).flatMap(URLComponents.init(string:))
        print("Aside: err=\(r.rawValue) 文字あり=\(d != nil) ホストあり=\(u?.host != nil) パスあり=\((u?.path.count ?? 0) > 0)")
    }
}
