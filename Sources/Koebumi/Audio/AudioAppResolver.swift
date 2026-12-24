import AppKit
import Darwin

/// 音を使っているプロセスが、どのアプリのものかを決める。公開されている情報（bundle ID・実行ファイルの場所・起動中のアプリ）だけを使う
struct AudioAppResolver: Sendable {
    /// .app の bundle ID と名前
    var bundle: @Sendable (String) -> (id: String, name: String?)?
    /// bundle ID から、入っている .app の場所
    var installed: @Sendable (String) -> String?
    /// システムがプロセスに付けた名前。WebKit では「Safari Graphics and Media」のように、使っているアプリの名前が入る
    var processName: @Sendable (pid_t) -> String?
    /// 起動中のアプリ
    var running: @Sendable () -> [MeetingApp]

    /// Safari や、WebKit を使うアプリの音を扱うプロセス。どのアプリのものも、同じ場所の同じ bundle ID になる
    private static let webKit = "com.apple.WebKit.GPU"
    /// アプリの代わりに音を扱う、システムのプロセス
    private static let services = ["com.apple.avconferenced": MeetingApp(id: "com.apple.FaceTime", name: "FaceTime")]
    /// アプリの名前が「zoom.us」のように読みにくいもの
    private static let names = ["us.zoom.xos": "Zoom"]
    /// macOS の部品。Siri・コントロールセンターなど、ここにある .app も利用者が開くアプリではない（FaceTime などは /System/Applications にある）
    private static let systemFolders = ["/System/Library/", "/System/iOSSupport/", "/System/Volumes/Preboot/Cryptexes/OS/", "/System/Cryptexes/OS/", "/usr/", "/Library/Apple/"]

    /// 見張るプロセスか。ほとんどのプロセスはここで外れるので、Core Audio に状態を聞く回数が減る
    static func isWatched(pid: pid_t, path: String, bundleID: String) -> Bool {
        if pid == getpid() || isOwn(path: path, bundleID: bundleID) { return false }
        if bundleID == webKit || services[bundleID] != nil { return true }
        // iOS シミュレータは、動いているだけで音の装置を使う
        if path.contains("/CoreSimulator/") || bundleID.hasPrefix("com.apple.CoreSimulator") { return false }
        if systemFolders.contains(where: path.hasPrefix) { return false }
        // コマンドは会議のアプリではない
        return outerApp(path) != nil || !bundleID.isEmpty
    }

    /// 配った版・自分でビルドした版・ビルドのフォルダから直に動かした版のどれも、Koebumi とみなす
    private static func isOwn(path: String, bundleID: String) -> Bool {
        bundleID.lowercased().hasPrefix("io.github.koebumi.") || path.split(separator: "/").last == "Koebumi"
    }

    /// いちばん外側の .app。helper は、親のアプリの中に入っている
    static func outerApp(_ path: String) -> String? {
        let parts = path.split(separator: "/")
        // 最後は実行ファイル
        guard let i = parts.dropLast().firstIndex(where: { $0.lowercased().hasSuffix(".app") }) else { return nil }
        return "/" + parts[...i].joined(separator: "/")
    }

    func app(pid: pid_t, path: String, bundleID: String) -> MeetingApp {
        if let service = Self.services[bundleID] { return service }
        if bundleID == Self.webKit { return webKitApp(pid) }
        // helper が .app の外にあるときは、bundle ID を後ろから削って、入っているアプリを探す（com.example.App.helper.Renderer → com.example.App）
        let folder = Self.outerApp(path) ?? parent(of: bundleID)
        let found = folder.flatMap(bundle)
        let id = found?.id ?? bundleID
        return MeetingApp(id: id.isEmpty ? folder ?? path : id, name: Self.names[id] ?? found?.name)
    }

    private func parent(of bundleID: String) -> String? {
        var parts = bundleID.split(separator: ".")
        // com.example のような、会社だけの名前までは削らない
        while parts.count >= 3 {
            if let path = installed(parts.joined(separator: ".")) { return path }
            parts.removeLast()
        }
        return nil
    }

    private func webKitApp(_ pid: pid_t) -> MeetingApp {
        let name = processName(pid) ?? ""
        // 「Notes」と「Notes Pro」のように重なるときは、長い方
        let app = running().filter { app in app.name.map { !$0.isEmpty && name.contains($0) } ?? false }
            .max { ($0.name?.count ?? 0) < ($1.name?.count ?? 0) }
        return app ?? MeetingApp(id: Self.webKit)
    }
}

extension AudioAppResolver {
    static let live = AudioAppResolver(
        bundle: { path in
            guard let bundle = Bundle(path: path), let id = bundle.bundleIdentifier else { return nil }
            var name = FileManager.default.displayName(atPath: path)
            if name.hasSuffix(".app") { name.removeLast(4) }
            return (id, name.isEmpty ? nil : name)
        },
        installed: { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0)?.path },
        processName: { NSRunningApplication(processIdentifier: $0)?.localizedName },
        running: {
            NSWorkspace.shared.runningApplications.filter { $0.activationPolicy != .prohibited }.compactMap { app in
                guard let id = app.bundleIdentifier, id != webKit else { return nil }
                return MeetingApp(id: id, name: app.localizedName)
            }
        })

    /// 実行ファイルの場所
    static func path(_ pid: pid_t) -> String {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return "" }
        return String(cString: buffer)
    }

    /// プロセスが始まった時刻（マイクロ秒）。番号が使い回されても、前のプロセスと見分けられる。読めなければ nil
    static func started(_ pid: pid_t) -> UInt64? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return info.pbi_start_tvsec * 1_000_000 + info.pbi_start_tvusec
    }
}
