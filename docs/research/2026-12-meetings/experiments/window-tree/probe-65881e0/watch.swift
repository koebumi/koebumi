import AppKit
import ApplicationServices
// 自分で立ち上げた Chrome だけを見る。watch <pid> <秒> <真にする時刻（秒、-1 なら頼まない）>
setvbuf(stdout, nil, _IOLBF, 0)
let a = CommandLine.arguments, app = AXUIElementCreateApplication(pid_t(a[1])!), end = Double(a[2])!, askAt = Double(a[3])!
AXUIElementSetMessagingTimeout(app, 1)
func get(_ e: AXUIElement, _ n: String) -> (AXError, CFTypeRef?) { var v: CFTypeRef?; let r = AXUIElementCopyAttributeValue(e, n as CFString, &v); return (r, v) }
func kids(_ e: AXUIElement) -> [AXUIElement] { get(e, kAXChildrenAttribute).1 as? [AXUIElement] ?? [] }
func page(_ w: AXUIElement) -> (AXUIElement, Int)? {
    var q = [w], i = 0
    while i < q.count, i < 3000 { let e = q[i]; i += 1; if get(e, kAXRoleAttribute).1 as? String == "AXWebArea" { return (e, i) }; q += kids(e) }
    return nil
}
func count(_ e: AXUIElement) -> Int { var q = [e], i = 0; while i < q.count, i < 500 { q += kids(q[i]); i += 1 }; return q.count }
let s = Date(); var last = "", asked = false
while -s.timeIntervalSinceNow < end {
    let t = -s.timeIntervalSinceNow
    if askAt >= 0, t >= askAt, !asked { asked = true; print(String(format: "%5.1f", t), "真にする: 返事", AXUIElementSetAttributeValue(app, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue).rawValue) }
    let f = get(app, "AXEnhancedUserInterface"), w = get(app, kAXWindowsAttribute), list = w.1 as? [AXUIElement] ?? []
    var line = "設定 \(f.0.rawValue)/\(f.1 as? Bool as Any) 前面 \(NSRunningApplication(processIdentifier: pid_t(a[1])!)?.isActive ?? false) 窓 \(w.0.rawValue)/\(list.count)"
    for x in list { let p = page(x); line += " | \((get(x, kAXDocumentAttribute).1 as? String ?? "URL なし").prefix(40)) ページ \(p == nil ? "なし" : "要素 \(count(p!.0))")" }
    if line != last { print(String(format: "%5.1f", t), line); last = line }
    usleep(300_000)
}
