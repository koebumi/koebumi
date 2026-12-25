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

/// 会議アプリの設定（AXManualAccessibility など）のうち、変えたものの控え。変える前に書き、戻したことを確かめてから消す。
/// 戻す前に Koebumi が落ちても、次の起動か次の録音で戻せる。MeetingWindowProbe.queue でだけ使う
struct ProbeSettings: Sendable {
    /// どれも、元の値が偽だったと確かめたもの
    struct Entry: Codable, Equatable {
        var pid: pid_t
        var bundleID: String
        var startedAt: Int64
        var attribute: String
        /// 変えた Koebumi。まだ動いている別の Koebumi が使っている設定は、戻さない
        var owner: pid_t
        var ownerStartedAt: Int64
    }

    var file: @Sendable () -> URL = { Storage.root.appendingPathComponent("window-probe-settings.json") }

    var isEmpty: Bool { !FileManager.default.fileExists(atPath: file().path) }

    func entries() -> [Entry] { (try? JSONDecoder().decode([Entry].self, from: Data(contentsOf: file()))) ?? [] }

    @discardableResult
    private func save(_ entries: [Entry]) -> Bool {
        guard !entries.isEmpty else { return (try? FileManager.default.removeItem(at: file())) != nil }
        return (try? JSONEncoder().encode(entries).write(to: file(), options: .atomic)) != nil
    }

    /// 変える前に呼ぶ。false なら、後で戻せないかもしれないので変えない
    func remember(_ process: ProbeProcess, _ attribute: String) -> Bool {
        guard let startedAt = process.startedAt, let ownerStartedAt = ProbeProcess.startTime(getpid()) else { return false }
        let entry = Entry(pid: process.pid, bundleID: process.bundleID, startedAt: startedAt, attribute: attribute, owner: getpid(), ownerStartedAt: ownerStartedAt)
        let entries = entries()
        return entries.contains(entry) || save(entries + [entry])
    }

    /// 控えにある設定を偽に戻す。戻せなかったものは控えに残し、その数を返す。控えがなければ何もしない
    @discardableResult
    func restore(_ tree: any ProbeTreeSource, _ processes: () -> [ProbeProcess]) -> Int {
        guard !isEmpty else { return 0 }
        let entries = entries()
        guard entries.isEmpty || tree.isAllowed else { return entries.count }
        let running = Set(processes())
        var left: [Entry] = [], failed = 0
        for entry in entries.reversed() {
            if entry.owner != getpid(), ProbeProcess.startTime(entry.owner) == entry.ownerStartedAt {
                left.append(entry)
            } else if running.contains(ProbeProcess(pid: entry.pid, bundleID: entry.bundleID, startedAt: entry.startedAt)), !turnOff(entry, tree) {
                left.append(entry)
                failed += 1
            }
        }
        save(left.reversed())
        return failed
    }

    /// 頼みが時間切れになっても効いていることがあり、逆もあるので、返事ではなく読み直した値で確かめる
    private func turnOff(_ entry: Entry, _ tree: any ProbeTreeSource) -> Bool {
        for attempt in 0..<3 {
            if attempt > 0 { Thread.sleep(forTimeInterval: 0.05) }
            if tree.flag(entry.pid, entry.attribute) == false { return true }
            _ = tree.setFlag(entry.pid, entry.attribute, false)
            if tree.flag(entry.pid, entry.attribute) == false { return true }
        }
        return false
    }
}
