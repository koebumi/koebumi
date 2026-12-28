import AppKit
import ApplicationServices

// 木のウインドウから、撮る側の番号（CGWindowID）を直接引けるかを確かめる。題名と中身は読まず、番号と位置だけを見る
typealias GetWindow = @convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError
guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "_AXUIElementGetWindow") else { print("symbol: ない"); exit(1) }
let getWindow = unsafeBitCast(symbol, to: GetWindow.self)
print("symbol: ある, trusted:", AXIsProcessTrusted())

struct Info { var pid: pid_t; var frame: CGRect }
let list = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
var known: [CGWindowID: Info] = [:]
for entry in list {
    guard let id = entry[kCGWindowNumber as String] as? CGWindowID, let pid = entry[kCGWindowOwnerPID as String] as? pid_t,
          let bounds = entry[kCGWindowBounds as String] as? NSDictionary, let frame = CGRect(dictionaryRepresentation: bounds) else { continue }
    known[id] = Info(pid: pid, frame: frame)
}

func copy(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
    var value: CFTypeRef?
    return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
}

var total = 0, matched = 0
for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular {
    let pid = app.processIdentifier, element = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(element, 0.5)
    let windows = copy(element, kAXWindowsAttribute) as? [AXUIElement] ?? []
    var results: [String] = []
    var sameFrame = 0
    for window in windows {
        var id: CGWindowID = 0
        let start = DispatchTime.now().uptimeNanoseconds
        let error = getWindow(window, &id)
        let us = (DispatchTime.now().uptimeNanoseconds - start) / 1000
        var origin = CGPoint.zero, size = CGSize.zero
        if let value = copy(window, kAXPositionAttribute) { AXValueGetValue(value as! AXValue, .cgPoint, &origin) }
        if let value = copy(window, kAXSizeAttribute) { AXValueGetValue(value as! AXValue, .cgSize, &size) }
        let frame = CGRect(origin: origin, size: size)
        let info = known[id], isSamePid = info?.pid == pid
        let isSameFrame = info.map { abs($0.frame.minX - frame.minX) < 2 && abs($0.frame.minY - frame.minY) < 2 && abs($0.frame.width - frame.width) < 2 && abs($0.frame.height - frame.height) < 2 } ?? false
        total += 1
        if error == .success, isSamePid { matched += 1 }
        sameFrame = known.values.filter { $0.pid == pid && abs($0.frame.minX - frame.minX) < 2 && abs($0.frame.minY - frame.minY) < 2 && abs($0.frame.width - frame.width) < 2 && abs($0.frame.height - frame.height) < 2 }.count
        results.append("err=\(error.rawValue) 番号あり=\(id != 0) 同じアプリ=\(isSamePid) 同じ位置=\(isSameFrame) 位置が同じ窓の数=\(sameFrame) \(us)µs")
    }
    print("\(app.bundleIdentifier ?? "?") 窓=\(windows.count)")
    for result in results { print("   ", result) }
}
print("合計 \(matched)/\(total)")
