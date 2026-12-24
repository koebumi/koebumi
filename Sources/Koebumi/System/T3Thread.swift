import AppKit
import ApplicationServices

/// T3 Code で開いているスレッドの、エージェントと作業フォルダを調べる。録音と並行して呼ぶ。
/// 読むのは、ウインドウの URL と、公式のコマンド（t3 thread show・t3 thread list）が返す ID・種類・フォルダだけ。
/// 題名・会話や、~/.t3 のデータベースと設定は読まない。調べられなければ T3Code.anyThread を返す（エラーは出さない）
struct T3ThreadLocator {
    /// 開いているスレッドの ID
    var threadID: (pid_t) -> String? = T3ThreadLocator.openThread(pid:)
    /// t3 コマンドの標準出力。失敗したか、時間内に終わらなければ nil
    var t3: @Sendable ([String]) -> Data? = T3ThreadLocator.command()
    /// T3 Code が動かしているエージェントの作業フォルダ
    var agentDirectories: (pid_t) -> [String] = AgentWorkspace.directoriesOfAgents(startedBy:)
    var projects = T3Projects()
    var commandFiles: any CommandFiles = LocalFiles()
    var projectFiles: (String) -> ProjectFiles = ProjectFiles.read(directory:)

    func locate(pid: pid_t) -> AgentTarget {
        let start = Date()
        let thread = threadID(pid).flatMap(thread)
        let directory = thread.flatMap { directory(of: $0, pid: pid) }
        var target = T3Code.target(for: thread?.agent, directory: directory, in: commandFiles)
        if let directory { target.files = projectFiles(directory) }
        // 何を取れたかだけを残す（ID・フォルダの名前は残さない）
        NSLog("Koebumi: t3 thread=\(thread != nil) agent=\(thread?.agent?.name ?? "-") directory=\(directory != nil) "
              + "commands=\(target.commands.count) files=\(target.files.paths.count) ms=\(Int(Date().timeIntervalSince(start) * 1000))")
        return target
    }

    // MARK: - スレッド

    struct Thread: Equatable {
        var projectID: String
        /// Claude Code か Codex だと確かに分かるときだけ入れる
        var agent: CodingAgent?
        var worktree: String?
    }

    private func thread(_ id: String) -> Thread? {
        t3(["thread", "show", id, "--messages", "0", "--json"]).flatMap { Self.parseThread($0, id: id) }
    }

    /// t3 thread show の返事。別のスレッドのものや、知っている形でなければ nil
    static func parseThread(_ data: Data, id: String) -> Thread? {
        struct Response: Decodable {
            var thread: Shown
            struct Shown: Decodable {
                var threadId: String
                var projectId: String
                var providerInstanceId: String
                var worktreePath: String?

                enum CodingKeys: CodingKey { case threadId, projectId, providerInstanceId, worktreePath }

                init(from decoder: Decoder) throws {
                    let c = try decoder.container(keyedBy: CodingKeys.self)
                    threadId = try c.decode(String.self, forKey: .threadId)
                    projectId = try c.decode(String.self, forKey: .projectId)
                    providerInstanceId = try c.decode(String.self, forKey: .providerInstanceId)
                    // 項目ごとなくなったら、worktree がないとはみなさずに失敗にする（違うフォルダの名前に直さないように）
                    worktreePath = try c.decode(String?.self, forKey: .worktreePath)
                }
            }
        }
        guard let shown = try? JSONDecoder().decode(Response.self, from: data).thread, shown.threadId == id else { return nil }
        return Thread(projectID: shown.projectId, agent: agent(providerInstance: shown.providerInstanceId), worktree: shown.worktreePath)
    }

    /// 最初からある接続の ID だけを見分ける。足した接続の ID は利用者が決められるので（codex_work など）、名前からは判断しない
    static func agent(providerInstance id: String) -> CodingAgent? {
        switch id {
        case "claudeAgent": return .claudeCode
        case "codex": return .codex
        default: return nil
        }
    }

    // MARK: - 作業フォルダ

    /// worktree があればそのフォルダ、なければプロジェクトのフォルダ
    private func directory(of thread: Thread, pid: pid_t) -> String? {
        if let worktree = thread.worktree { return T3Projects.isFolder(worktree) ? worktree : nil }
        if let known = projects.folder(of: thread.projectID) { return known }
        guard let found = findFolder(of: thread.projectID, pid: pid) else { return nil }
        projects.remember(found, for: thread.projectID)
        return found
    }

    /// 動いているエージェントの作業フォルダのうち、同じプロジェクトにあるもの。
    /// 下の階層で動いていることもあるので、同じプロジェクトが続く間は上にたどる
    private func findFolder(of project: String, pid: pid_t) -> String? {
        // git の worktree は、元のリポジトリのプロジェクトとして返ってくる。プロジェクトのフォルダではないので外す
        let candidates = Array(AgentWorkspace.unique(agentDirectories(pid)).filter { !Self.isLinkedWorktree($0) }.prefix(Self.maxCandidates))
        let matches = Locked([Int]())
        DispatchQueue.concurrentPerform(iterations: candidates.count) { i in
            if projectID(at: candidates[i]) == project { matches.withLock { $0.append(i) } }
        }
        guard let first = matches.value.min() else { return nil }
        var folder = candidates[first]
        while folder != "/", case let parent = (folder as NSString).deletingLastPathComponent, projectID(at: parent) == project {
            folder = parent
        }
        return folder
    }

    /// t3 は 1 回に 0.3 秒ほどかかり、同時に動かすので、数を区切る
    private static let maxCandidates = 6

    private func projectID(at folder: String) -> String? {
        t3(["thread", "list", "--project", folder, "--json"]).flatMap(Self.parseProject)
    }

    /// t3 thread list の返事から、プロジェクトの ID。スレッドがなければ nil
    static func parseProject(_ data: Data) -> String? {
        struct Listed: Decodable { var projectId: String }
        let ids = Set(((try? JSONDecoder().decode([Listed].self, from: data)) ?? []).map(\.projectId))
        return ids.count == 1 ? ids.first : nil
    }

    /// git worktree add で作ったフォルダの中か。その「.git」はフォルダではなく、元のリポジトリの .git/worktrees/〜 を指すファイル
    static func isLinkedWorktree(_ folder: String) -> Bool {
        for path in ancestors(of: folder) {
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: path + "/.git", isDirectory: &isDirectory) else { continue }
            return !isDirectory.boolValue
                && (try? String(contentsOfFile: path + "/.git", encoding: .utf8))?.contains("/worktrees/") == true
        }
        return false
    }

    /// そのフォルダと、上のフォルダ（下から順に）
    static func ancestors(of folder: String) -> [String] {
        var all: [String] = [], path = (folder as NSString).standardizingPath
        while path.count > 1 {
            all.append(path)
            path = (path as NSString).deletingLastPathComponent
        }
        return all
    }

    // MARK: - t3 コマンド

    static let commandPaths = [NSHomeDirectory() + "/.local/bin/t3", NSHomeDirectory() + "/.t3/bin/t3",
                               "/opt/homebrew/bin/t3", "/usr/local/bin/t3"]

    /// 見つかった t3 を動かす。なければ何もせずに nil
    static func command(at paths: [String] = commandPaths, timeout: TimeInterval = 2) -> @Sendable ([String]) -> Data? {
        { arguments in
            guard let binary = paths.first(where: FileManager.default.isExecutableFile(atPath:)) else { return nil }
            return Subprocess.run(binary, arguments, timeout: timeout)
        }
    }

    // MARK: - 開いているスレッド

    /// 「t3code://app/#/環境の ID/スレッドの ID」から、スレッドの ID。設定や、まだ送っていない新しいスレッド（/draft/〜）は nil
    static func threadID(in url: String) -> String? {
        guard let parts = URLComponents(string: url), parts.scheme == "t3code", parts.host == "app",
              let route = parts.fragment?.prefix(while: { $0 != "?" && $0 != "#" }), route.hasPrefix("/") else { return nil }
        let path = route.dropFirst().split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        // コマンドの引数にするので、「-」で始まるものなど、ID らしくない文字列は使わない
        guard path.count == 2, !["draft", "settings", "projects", "threads"].contains(path[0]), !path[0].isEmpty,
              path[1].range(of: #"^[A-Za-z0-9][A-Za-z0-9_-]{7,}$"#, options: .regularExpression) != nil else { return nil }
        return path[1]
    }

    /// 前面のウインドウの Web 表示の URL から読む。T3 Code が画面の情報を用意し終えていないことがあるので、少し待って読み直す
    private static func openThread(pid: pid_t) -> String? {
        for attempt in 0..<3 {
            if attempt > 0 { usleep(100_000) }
            if let url = openURL(pid: pid) { return threadID(in: url) }
        }
        return nil
    }

    /// 要素の役割と URL だけを読む（値・ラベル・題名には会話が入っている）
    private static func openURL(pid: pid_t) -> String? {
        func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
            var value: CFTypeRef?
            return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
        }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.3)
        guard let window = attribute(app, kAXFocusedWindowAttribute), CFGetTypeID(window) == AXUIElementGetTypeID() else { return nil }
        var queue = [window as! AXUIElement], next = 0
        while next < queue.count, next < 400 {
            let element = queue[next]
            next += 1
            AXUIElementSetMessagingTimeout(element, 0.3)
            // 中のブラウザで開いているページも Web 表示なので、T3 Code 自身の画面だけを使う
            if attribute(element, kAXRoleAttribute) as? String == "AXWebArea", let url = (attribute(element, kAXURLAttribute) as? URL)?.absoluteString,
               url.hasPrefix("t3code://") {
                return url
            }
            queue += attribute(element, kAXChildrenAttribute) as? [AXUIElement] ?? []
        }
        return nil
    }
}

/// T3 Code のプロジェクトの ID と、そのフォルダ。一度分かった組を覚えておき、次からは探さない
struct T3Projects {
    private static let fileName = "t3code-projects.json"
    private static let lock = NSLock()

    /// 覚えているフォルダ。なくなっていたら、その組を捨てて nil
    func folder(of project: String) -> String? {
        Self.lock.withLock {
            var saved = Self.load()
            guard let folder = saved[project] else { return nil }
            if Self.isFolder(folder) { return folder }
            saved[project] = nil
            Storage.save(saved, to: Self.fileName)
            return nil
        }
    }

    func remember(_ folder: String, for project: String) {
        Self.lock.withLock {
            var saved = Self.load()
            saved[project] = folder
            Storage.save(saved, to: Self.fileName)
        }
    }

    private static func load() -> [String: String] { Storage.load([String: String].self, from: fileName) ?? [:] }

    static func isFolder(_ path: String) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) && isDirectory.boolValue
    }
}

extension T3Code {
    /// スレッドを調べられなかったときの入力先。どのスレッドでも使えるコマンドだけを候補にする
    static let anyThread = AgentTarget(agents: [.t3Code], commands: commands)

    /// 裏で調べる。取り消すか、2 秒たつと、待たずに anyThread を返す（調べ終えていれば、取り消しても結果は変わらない）。
    /// 調べる処理は最後まで続けるので、分かったフォルダは次から使える
    static func lookup(within limit: TimeInterval = 2, _ locate: @escaping @Sendable () -> AgentTarget) -> Task<AgentTarget, Never> {
        let (results, answer) = AsyncStream.makeStream(of: AgentTarget.self, bufferingPolicy: .bufferingOldest(1))
        DispatchQueue.global(qos: .userInitiated).async {
            answer.yield(locate())
            answer.finish()
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + limit) { answer.finish() }
        return Task.detached(priority: .userInitiated) {
            // 取り消すと、届いていない結果を待たずに nil になる
            for await target in results { return target }
            return anyThread
        }
    }

    // MARK: - コマンドとスキル

    /// Claude Code 2.1.357 を、T3 Code と同じ SDK の形で動かして、働くことを確かめたコマンド。/permissions や /memory のように
    /// 端末でしか働かないものと、続けて値を書かないと何もしないもの（/effort・/config）は入れない
    private static let claudeCommands = [
        "context", "init", "insights", "mcp", "recap", "reload-plugins", "reload-skills", "security-review", "usage",
        // 最初から入っているスキル
        "batch", "claude-api", "code-review", "debug", "deep-research", "doctor", "fewer-permission-prompts", "loop", "run",
        "simplify", "update-config", "verify",
    ]

    /// 入力欄で使えるコマンドとスキル。Claude Code のスキルは「/名前」、Codex のスキルは「$名前」で働く。
    /// Codex の ~/.codex/prompts は、T3 Code が使う app-server では働かないので入れない
    static func target(for agent: CodingAgent?, directory: String?, in files: any CommandFiles) -> AgentTarget {
        var target = anyThread
        target.directory = directory
        switch agent {
        case .claudeCode:
            target.commands = AgentWorkspace.unique(commands + claudeCommands + AgentSkills.claude(directory: directory, in: files))
        case .codex:
            target.commands.append("feedback")
            target.dollarSkills = Set(AgentSkills.codex(directory: directory, in: files)).subtracting(target.commands)
            target.commands += target.dollarSkills.sorted()
        case .t3Code, nil:
            break
        }
        return target
    }
}
