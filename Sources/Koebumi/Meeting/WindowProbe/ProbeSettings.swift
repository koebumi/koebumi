import Darwin
import Foundation

struct ProbeProcess: Hashable, Sendable {
    var pid: pid_t
    var bundleID: String
    /// 起動した時刻（マイクロ秒）。pid は使い回されるので、同じプロセスかをこれで確かめる
    var startedAt: Int64?

    static func startTime(_ pid: pid_t) -> Int64? {
        var info = kinfo_proc(), size = MemoryLayout<kinfo_proc>.stride, name = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&name, 4, &info, &size, nil, 0) == 0, size > 0 else { return nil }
        let start = info.kp_proc.p_un.__p_starttime
        return Int64(start.tv_sec) * 1_000_000 + Int64(start.tv_usec)
    }
}

/// 会議アプリの設定（AXManualAccessibility など）のうち、変えたものの控え。メモリと、Koebumi ごとに別のファイルに持つ。
/// ファイルが消えてもメモリから戻せ、Koebumi が落ちてもファイルから戻せる。MeetingWindowProbe の queue でだけ使う
final class ProbeSettings: @unchecked Sendable {
    static let shared = ProbeSettings()

    /// どれも、元の値が偽だったと確かめたもの
    struct Entry: Codable, Equatable {
        var pid: pid_t
        var bundleID: String
        var startedAt: Int64
        var attribute: String
    }

    private static let prefix = "window-probe-settings-"
    private let folder: @Sendable () -> URL
    /// この Koebumi の pid と起動時刻
    private let me: String
    private var changed: [Entry] = []

    init(owner: pid_t = getpid(), folder: @escaping @Sendable () -> URL = { Storage.root }) {
        self.folder = folder
        me = Self.owner(owner) ?? "\(owner)"
    }

    private static func owner(_ pid: pid_t) -> String? { ProbeProcess.startTime(pid).map { "\(pid)-\($0)" } }
    private func file(_ owner: String) -> URL { folder().appendingPathComponent("\(Self.prefix)\(owner).json") }

    /// 控えのファイルを書いた Koebumi
    private var owners: [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder().path)) ?? []).filter { $0.hasPrefix(Self.prefix) && $0.hasSuffix(".json") }
            .map { String($0.dropFirst(Self.prefix.count).dropLast(5)) }
    }

    var isEmpty: Bool { changed.isEmpty && owners.isEmpty }

    private func load(_ owner: String) -> [Entry] { (try? JSONDecoder().decode([Entry].self, from: Data(contentsOf: file(owner)))) ?? [] }

    @discardableResult
    private func save(_ entries: [Entry], _ owner: String) -> Bool {
        guard !entries.isEmpty else { return (try? FileManager.default.removeItem(at: file(owner))) != nil }
        return (try? JSONEncoder().encode(entries).write(to: file(owner), options: .atomic)) != nil
    }

    /// 変える前に呼ぶ。false なら、後で戻せないかもしれないので変えない
    func remember(_ process: ProbeProcess, _ attribute: String) -> Bool {
        guard let startedAt = process.startedAt else { return false }
        let entry = Entry(pid: process.pid, bundleID: process.bundleID, startedAt: startedAt, attribute: attribute)
        guard save(changed.filter { $0 != entry } + [entry], me) else { return false }
        changed = changed.filter { $0 != entry } + [entry]
        return true
    }

    /// 控えにある設定を偽に戻す。戻せなかったものは控えに残し、その数を返す。控えがなければ何もしない
    @discardableResult
    func restore(_ tree: any ProbeTreeSource, _ processes: () -> [ProbeProcess]) -> Int {
        guard !isEmpty else { return 0 }
        guard tree.isAllowed else { return changed.count }
        let running = Set(processes())
        func turnOff(_ entries: [Entry]) -> [Entry] {
            entries.reversed().filter {
                running.contains(ProbeProcess(pid: $0.pid, bundleID: $0.bundleID, startedAt: $0.startedAt)) && !Self.turnOff($0, tree)
            }.reversed()
        }
        changed = turnOff(changed + load(me).filter { !changed.contains($0) })
        save(changed, me)
        var failed = changed.count
        // まだ動いている別の Koebumi が使っている設定は、戻さない
        for owner in owners where owner != me && owner.split(separator: "-").first.flatMap({ pid_t($0) }).flatMap(Self.owner) != owner {
            let left = turnOff(load(owner))
            save(left, owner)
            failed += left.count
        }
        return failed
    }

    /// 頼みが失敗と返っても効いていることがあり、逆もあるので、返事ではなく読み直した値で確かめる
    private static func turnOff(_ entry: Entry, _ tree: any ProbeTreeSource) -> Bool {
        for attempt in 0..<3 {
            if attempt > 0 { Thread.sleep(forTimeInterval: 0.05) }
            if tree.flag(entry.pid, entry.attribute) == .value(false) { return true }
            _ = tree.setFlag(entry.pid, entry.attribute, false)
            if tree.flag(entry.pid, entry.attribute) == .value(false) { return true }
        }
        return false
    }
}
