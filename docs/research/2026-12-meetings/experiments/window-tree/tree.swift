import AppKit
import ApplicationServices

// 自分で立ち上げた Chrome（引数の pid）だけを読む
setvbuf(stdout, nil, _IOLBF, 0)
let pid = pid_t(CommandLine.arguments[1])!
let app = AXUIElementCreateApplication(pid)
AXUIElementSetMessagingTimeout(app, 1)
func now() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e9 }
func get(_ e: AXUIElement, _ n: String) -> (AXError, CFTypeRef?) { var v: CFTypeRef?; let r = AXUIElementCopyAttributeValue(e, n as CFString, &v); return (r, v) }
func text(_ v: Any?) -> String { switch v { case let v as String: v; case let v as URL: v.absoluteString; case let v as NSNumber: v.stringValue; default: "nil" } }
func flag(_ n: String) -> String { let (r, v) = get(app, n); return "err=\(r.rawValue) value=\(text(v))" }
struct Node { var role = "", subrole = "", title = "", label = "", url = "", classes: [String] = [], children: [AXUIElement] = [] }
let names = ["AXRole", "AXSubrole", "AXTitle", "AXDescription", "AXURL", "AXDOMClassList", "AXChildren", "AXPosition", "AXSize", "AXValue", "AXIdentifier", "AXDOMIdentifier"]
func read(_ e: AXUIElement) -> (AXError, Node) {
    var c: CFArray?
    let r = AXUIElementCopyMultipleAttributeValues(e, names as CFArray, AXCopyMultipleAttributeOptions(), &c)
    guard r == .success, let v = c as [AnyObject]? else { return (r, Node()) }
    func t(_ i: Int) -> String { let s = text(v[i]); return s == "nil" ? "" : s }
    return (r, Node(role: t(0), subrole: t(1), title: t(2), label: t(3), url: t(4), classes: v[5] as? [String] ?? [], children: v[6] as? [AXUIElement] ?? []))
}
func windows() -> [AXUIElement] { get(app, kAXWindowsAttribute).1 as? [AXUIElement] ?? [] }
struct Page { var element: AXUIElement; var node: Node; var visited: Int; var ms: Double; var path: [String] }
func findPage(_ window: AXUIElement) -> Page? {
    let start = now(); var queue: [(AXUIElement, [String])] = [(window, [])], i = 0
    while i < queue.count, i < 5000 {
        let (r, n) = read(queue[i].0); let path = queue[i].1 + [n.role + (n.subrole.isEmpty ? "" : ":" + n.subrole)]; i += 1
        guard r == .success else { continue }
        if n.role == "AXWebArea" { return Page(element: queue[i - 1].0, node: n, visited: i, ms: (now() - start) * 1000, path: path) }
        queue += n.children.map { ($0, path) }
    }
    return nil
}
func all(_ root: AXUIElement) -> [(AXUIElement, Node)] {
    var out: [(AXUIElement, Node)] = [], queue = [root], i = 0
    while i < queue.count, i < 5000 { let (r, n) = read(queue[i]); if r == .success { out.append((queue[i], n)); queue += n.children }; i += 1 }
    return out
}
func show(_ p: Page?) { if let p { print("  ページ: url=\(p.node.url) title=\(p.node.title) 子=\(p.node.children.count) 見た要素=\(p.visited) \(Int(p.ms))ms 道=\(p.path.joined(separator: ">"))") } }

print("A 立ち上げ直後: Manual \(flag("AXManualAccessibility")) / Enhanced \(flag("AXEnhancedUserInterface"))")
var window: AXUIElement!
for _ in 0..<50 { if let w = windows().first { window = w; break }; usleep(200_000) }
guard window != nil else { print("ウインドウがない"); exit(1) }
print("  窓 \(windows().count) 題名=\(text(get(window, kAXTitleAttribute).1)) AXDocument=\(get(window, kAXDocumentAttribute).0.rawValue) \(text(get(window, kAXDocumentAttribute).1))")
show(findPage(window))
let begin = now(); var isReady = false
while now() - begin < 2 { if let p = findPage(window), all(p.element).count > 10 { print("B 何も頼まずに中身が出た: \(now() - begin) 秒"); isReady = true; break }; usleep(300_000) }
let before = text(get(app, "AXEnhancedUserInterface").1)
if !isReady {
    print("B 2 秒待っても中身なし。今の値 \(before)")
    let r = AXUIElementSetAttributeValue(app, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
    print("C 真にする: 返事 \(r.rawValue) → \(flag("AXEnhancedUserInterface"))")
    let s = now()
    while now() - s < 10 { if let p = findPage(window), all(p.element).count > 10 { print("  中身が出た: \(now() - s) 秒"); isReady = true; break }; usleep(100_000) }
}
guard let meet = findPage(window) else { print("終わり"); exit(1) }
show(meet)
print("  AXDocument=\(get(window, kAXDocumentAttribute).0.rawValue) \(text(get(window, kAXDocumentAttribute).1))")
let t = now(), nodes = all(meet.element)
print("D ページの要素 \(nodes.count)、\(String(format: "%.2f", (now() - t) * 1000 / Double(max(1, nodes.count)))) ms/要素、名前の入った要素 \(nodes.filter { ($0.1.title + $0.1.label).contains("架空") }.count)")
let inds = nodes.filter { $0.1.classes.contains("ind") }.map(\.0)
var last = -1, turns: [Double] = [], s = now()
while now() - s < 6, !inds.isEmpty { let k = inds.firstIndex { read($0).1.classes.contains("talkingZ") } ?? -1; if k != last, k >= 0 { turns.append(now() - s); last = k }; usleep(50_000) }
print("E 6 秒で話し手の入れ替わりを \(turns.count) 回（正解 約 6）、印の要素 \(inds.count)")

func tabs() -> [(AXUIElement, Node)] {
    var out: [(AXUIElement, Node)] = [], queue = [window!], i = 0
    while i < queue.count, i < 5000 { let (r, n) = read(queue[i]); i += 1; guard r == .success, n.role != "AXWebArea" else { continue }; if n.subrole == "AXTabButton" { out.append((queue[i - 1], n)) } else { queue += n.children } }
    return out
}
let list = tabs()
print("F タブ \(list.count)、最初のタブの役割 \(list.first?.1.role ?? "")、最初の題名 \(list.first?.1.title ?? "") \(list.first?.1.label ?? "")")
guard list.count >= 2 else { exit(0) }
var wid: CGWindowID = 0
typealias GetWindow = @convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError
let getWindow = unsafeBitCast(dlsym(UnsafeMutableRawPointer(bitPattern: -2), "_AXUIElementGetWindow")!, to: GetWindow.self)
_ = getWindow(window, &wid); let idBefore = wid
let child = nodes.first { $0.1.classes.contains("ind") }!.0
print("  銀行のタブを押す: \(AXUIElementPerformAction(list[1].0, kAXPressAction as CFString).rawValue)")
s = now()
var changedAt = -1.0
while now() - s < 3 {
    let (r, n) = read(meet.element); let p = findPage(window)
    if changedAt < 0, let p, p.node.url != meet.node.url { changedAt = now() - s; print("  \(String(format: "%.2f", changedAt)) 秒で別のページ。前のページの要素: err=\(r.rawValue) url=\(n.url) 子=\(n.children.count)、同じ要素か=\(CFEqual(p.element, meet.element))"); show(p) }
    usleep(30_000)
}
var (r, n) = read(meet.element); print("  3 秒後、前のページの要素: err=\(r.rawValue) 役割=\(n.role) url=\(n.url) 子=\(n.children.count)、中の要素 err=\(read(child).0.rawValue) クラス=\(read(child).1.classes)")
if let p = findPage(window) { let bank = all(p.element); print("  銀行のページの要素 \(bank.count)、会議の要素から銀行の文に届くか=\(all(meet.element).contains { ($0.1.title + $0.1.label).contains("GINKO") })") }
_ = getWindow(window, &wid); print("  窓の番号は同じか=\(wid == idBefore) 窓の題名=\(text(get(window, kAXTitleAttribute).1))")
s = now(); last = -1; turns = []
while now() - s < 6 { let k = inds.firstIndex { read($0).1.classes.contains("talkingZ") } ?? -1; if k != last, k >= 0 { turns.append(now() - s); last = k }; usleep(50_000) }
print("  会議のタブが裏にある 6 秒で、入れ替わりを \(turns.count) 回")
print("  会議のタブへ戻る: \(AXUIElementPerformAction(list[0].0, kAXPressAction as CFString).rawValue)"); usleep(1_500_000)
if let p = findPage(window) { show(p); print("  元と同じ要素か=\(CFEqual(p.element, meet.element))、中の要素 err=\(read(child).0.rawValue)") }
if before == "0" {
    print("G 元に戻す: \(AXUIElementSetAttributeValue(app, "AXEnhancedUserInterface" as CFString, kCFBooleanFalse).rawValue) → \(flag("AXEnhancedUserInterface"))"); usleep(1_000_000)
    if let p = findPage(window) { print("  戻した後の要素 \(all(p.element).count)") }
}
