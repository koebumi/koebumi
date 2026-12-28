import AppKit
import ApplicationServices
// 自分で立ち上げた Chrome（引数の pid）だけを触る。press <pid> tab <題名の一部> / flag / windows
let a = CommandLine.arguments, app = AXUIElementCreateApplication(pid_t(a[1])!)
AXUIElementSetMessagingTimeout(app, 1)
func get(_ e: AXUIElement, _ n: String) -> CFTypeRef? { var v: CFTypeRef?; return AXUIElementCopyAttributeValue(e, n as CFString, &v) == .success ? v : nil }
let windows = get(app, kAXWindowsAttribute) as? [AXUIElement] ?? []
switch a[2] {
case "flag": print("AXEnhancedUserInterface =", get(app, "AXEnhancedUserInterface") as? Bool as Any)
case "windows":
    for w in windows {
        var p = CGPoint.zero, s = CGSize.zero
        if let v = get(w, kAXPositionAttribute) { AXValueGetValue(v as! AXValue, .cgPoint, &p) }
        if let v = get(w, kAXSizeAttribute) { AXValueGetValue(v as! AXValue, .cgSize, &s) }
        print("窓", p, s, get(w, kAXDocumentAttribute) as? String ?? "URL なし")
    }
case "tab":
    for w in windows {
        var queue = [w], i = 0
        while i < queue.count, i < 5000 {
            let e = queue[i]; i += 1
            if get(e, kAXRoleAttribute) as? String == "AXWebArea" { continue }
            if get(e, kAXSubroleAttribute) as? String == "AXTabButton" {
                let t = (get(e, kAXTitleAttribute) as? String ?? "") + (get(e, kAXDescriptionAttribute) as? String ?? "")
                if t.contains(a[3]) { print("タブを押す:", AXUIElementPerformAction(e, kAXPressAction as CFString).rawValue); exit(0) }
            } else { queue += get(e, kAXChildrenAttribute) as? [AXUIElement] ?? [] }
        }
    }
    print("タブがない"); exit(1)
default: exit(2)
}
