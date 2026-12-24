import AppKit
import ApplicationServices

/// T3 Code で開いているスレッドの、エージェントと作業フォルダを調べる。録音と並行して呼ぶ。
/// 読むのは、ウインドウの URL と、公式のコマンド（t3 thread show・t3 thread list）が返す ID・種類・フォルダだけ。
/// 題名・会話や、~/.t3 のデータベースと設定は読まない。調べられなければ T3Code.anyThread を返す（エラーは出さない）
struct T3ThreadLocator {
    /// 開いているスレッドの ID
    var threadID: (pid_t) -> String? = T3ThreadLocator.openThread(pid:)
    /// t3 コマンドを、時間内（秒）で動かす
    var t3: @Sendable ([String], TimeInterval) -> Reply = T3ThreadLocator.command()
    /// T3 Code がスレッドのために動かしている Claude Code の作業フォルダ
    var agentDirectories: (pid_t) -> [String] = AgentWorkspace.directoriesOfThreads(in:)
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
        /// 接続の ID から種類が分かるときだけ入れる
        var agent: CodingAgent?
        var worktree: String?
    }

    private func thread(_ id: String) -> Thread? {
        // 最後の実行が失敗や中断で終わった長いスレッドでは、t3 が記録を最後まで読むので 1 秒近くかかる。話している間は待てるので、長めに待つ
        guard case .success(let data) = t3(["thread", "show", id, "--messages", "0", "--json"], 5) else { return nil }
        return Self.parseThread(data, id: id)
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

    /// T3 Code の接続の種類。ACP の一覧から足した接続（acpRegistry）は、中のエージェントを ID から決められないので入れない
    private static let providers: [(kind: String, agent: CodingAgent)] = [
        ("claudeAgent", .claudeCode), ("antigravity", .antigravity), ("opencode", .openCode), ("cursor", .cursor),
        ("codex", .codex), ("kiro", .kiro), ("muse", .muse), ("fx", .fx), ("pi", .pi),
    ]

    /// T3 Code が作る接続の ID は「種類」か「種類_名前」（codex_2 など）
    static func agent(providerInstance id: String) -> CodingAgent? {
        providers.first { id == $0.kind || id.hasPrefix($0.kind + "_") }?.agent
    }

    // MARK: - 作業フォルダ

    /// worktree があればそのフォルダ、なければプロジェクトのフォルダ
    private func directory(of thread: Thread, pid: pid_t) -> String? {
        if let worktree = thread.worktree { return T3Projects.isFolder(worktree) ? worktree : nil }
        if let known = projects.folder(of: thread.projectID) { return known }
        return findFolder(of: thread.projectID, pid: pid)
    }

    /// 動いているスレッドの作業フォルダと、Codex で開いたことのあるフォルダのうち、同じプロジェクトのもの。T3 Code は、
    /// worktree のないスレッドのエージェントを、プロジェクトのフォルダそのもので動かす。違うフォルダが 2 つ見つかったら、どちらとも決めない
    private func findFolder(of project: String, pid: pid_t) -> String? {
        // 同じフォルダがシンボリックリンクでも見つかるので、実体のパスにそろえる
        let resolve = { (path: String) in URL(fileURLWithPath: path).resolvingSymlinksInPath().path }
        // git の worktree は、元のリポジトリのプロジェクトとして返ってくる。プロジェクトのフォルダではないので外す
        let running = AgentWorkspace.unique(agentDirectories(pid).map(resolve)).filter { !Self.isLinkedWorktree($0) }
        let opened = AgentWorkspace.unique(AgentSkills.codexProjects(commandFiles.read(commandFiles.home + "/.codex/config.toml")).map(resolve))
            .filter { Self.hasT3Checkpoints($0) && !running.contains($0) }
        let folders = running + opened
        // 多すぎて全部は聞けないときは、最近 T3 Code で使ったものから聞く
        let candidates = folders.count <= Self.maxCandidates ? folders
            : Array((running + opened.map { ($0, Self.lastCheckpoint($0)) }.sorted { $0.1 > $1.1 }.map(\.0)).prefix(Self.maxCandidates))
        let answers = Locked([String: Project]())
        DispatchQueue.concurrentPerform(iterations: candidates.count) { i in
            let answer = self.project(at: candidates[i])
            answers.withLock { $0[candidates[i]] = answer }
        }
        let matches = candidates.filter { answers.value[$0] == .id(project) }
        guard matches.count == 1 else { return nil }
        // 上のフォルダも同じプロジェクトなら、エージェントが下のフォルダに移っている。覚えると違うフォルダを使い続けるので、使わない
        let above = self.project(at: (matches[0] as NSString).deletingLastPathComponent)
        guard above != .id(project) else { return nil }
        // 確かめられなかったフォルダが残っていれば、食い違いに気づけないので、覚えずに今回だけ使う
        if above != .unknown, folders.allSatisfy({ ![nil, .unknown].contains(answers.value[$0]) }) { projects.remember(matches[0], for: project) }
        return matches[0]
    }

    /// t3 は 1 回に 0.3 秒ほどかかり、同時に動かすのは 6 個までなので、数を区切る
    private static let maxCandidates = 12

    /// T3 Code は、スレッドの変更を戻せるように、リポジトリの refs/t3 に記録を残す。Codex で開いたフォルダは何十個もあり、
    /// 全部を t3 に聞くと 10 秒以上かかるので、この記録があるものだけに絞る（中身は読まない）
    static func hasT3Checkpoints(_ folder: String) -> Bool { T3Projects.isFolder(folder + "/.git/refs/t3") }

    /// refs/t3 の記録がいちばん最近増えた日時。refs/t3/〜/checkpoints/（スレッド）/ の並びなので、3 段下のフォルダまで見る
    private static func lastCheckpoint(_ folder: String) -> Date {
        func latest(_ path: String, depth: Int) -> Date {
            let date = (try? FileManager.default.attributesOfItem(atPath: path)[.modificationDate]) as? Date ?? .distantPast
            guard depth > 0 else { return date }
            return ((try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []).map { latest("\(path)/\($0)", depth: depth - 1) }.reduce(date, max)
        }
        return latest(folder + "/.git/refs/t3", depth: 3)
    }

    enum Project: Equatable {
        case id(String)
        /// プロジェクトではないか、スレッドがない（開いているスレッドのプロジェクトではない）
        case other
        /// 時間切れなどで、確かめられなかった
        case unknown
    }

    private func project(at folder: String) -> Project {
        Self.parseProject(t3(["thread", "list", "--project", folder, "--json"], 2))
    }

    /// t3 thread list の返事。t3 はどの失敗でも終了コード 1 を返すので、プロジェクトではないことは文で見分ける
    static func parseProject(_ reply: Reply) -> Project {
        struct Listed: Decodable { var projectId: String }
        switch reply {
        case .failure(let message): return message.contains("No T3 Code project matches") ? .other : .unknown
        case .success(let data):
            let ids = (try? JSONDecoder().decode([Listed].self, from: data)).map { Set($0.map(\.projectId)) }
            guard let ids, ids.count < 2 else { return .unknown }
            return ids.first.map { .id($0) } ?? .other
        }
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

    enum Reply: Equatable {
        /// 標準出力
        case success(Data)
        /// 標準エラーの文。動かせなかったか、時間内に終わらなければ空
        case failure(String)
    }

    static let commandPaths = [NSHomeDirectory() + "/.local/bin/t3", NSHomeDirectory() + "/.t3/bin/t3",
                               "/opt/homebrew/bin/t3", "/usr/local/bin/t3"]

    /// 同時に動かす t3 の数の上限。短い録音を繰り返しても増え続けない
    private static let running = DispatchSemaphore(value: 6)

    /// 見つかった t3 を動かす。Subprocess.run と違い、失敗の理由を見分けるために標準エラーも読む
    static func command(at paths: [String] = commandPaths) -> @Sendable ([String], TimeInterval) -> Reply {
        { arguments, timeout in
            guard let binary = paths.first(where: FileManager.default.isExecutableFile(atPath:)) else { return .failure("") }
            running.wait()
            defer { running.signal() }
            let process = Process(), output = Pipe(), errors = Pipe()
            process.executableURL = URL(fileURLWithPath: binary)
            process.arguments = arguments
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = output
            process.standardError = errors
            do { try process.run() } catch { return .failure("") }
            let deadline = DispatchWorkItem { if process.isRunning { process.terminate() } }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: deadline)
            // 標準エラーは短い文だけなので、標準出力の後に読む。あふれて止まっても、時間切れで終わる
            let data = output.fileHandleForReading.readDataToEndOfFile()
            let message = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            process.waitUntilExit()
            deadline.cancel()
            guard process.terminationReason == .exit else { return .failure("") }
            return process.terminationStatus == 0 ? .success(data) : .failure(message)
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

    /// 前面のウインドウの Web 表示の URL から読む。T3 Code が画面の情報を用意し終えていないことがあるので、少し待って読み直す。
    /// T3 Code が固まっていても、全体で 1 秒までにする
    private static func openThread(pid: pid_t) -> String? {
        let deadline = Date() + 1
        for attempt in 0..<3 where Date() < deadline {
            if attempt > 0 { usleep(100_000) }
            if let url = openURL(pid: pid, until: deadline) { return threadID(in: url) }
        }
        return nil
    }

    /// 要素の役割と URL だけを読む（値・ラベル・題名には会話が入っている）
    private static func openURL(pid: pid_t, until deadline: Date) -> String? {
        func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
            // 0 は「既定の時間（6 秒）」の意味になるので渡さない
            let left = deadline.timeIntervalSinceNow
            guard left > 0 else { return nil }
            AXUIElementSetMessagingTimeout(element, Float(min(0.3, left)))
            var value: CFTypeRef?
            return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
        }
        guard let window = attribute(AXUIElementCreateApplication(pid), kAXFocusedWindowAttribute),
              CFGetTypeID(window) == AXUIElementGetTypeID() else { return nil }
        return firstURL(from: window as! AXUIElement, until: deadline) { element in
            // 中のブラウザで開いているページも Web 表示なので、T3 Code 自身の画面だけを使う
            guard attribute(element, kAXRoleAttribute) as? String == "AXWebArea",
                  let url = (attribute(element, kAXURLAttribute) as? URL)?.absoluteString, url.hasPrefix("t3code://") else { return nil }
            return url
        } children: { attribute($0, kAXChildrenAttribute) as? [AXUIElement] ?? [] }
    }

    /// 浅いほうから順に 400 個まで、時間の限り探す
    static func firstURL<Element>(from root: Element, until deadline: Date, url: (Element) -> String?, children: (Element) -> [Element]) -> String? {
        var queue = [root], next = 0
        while next < queue.count, next < 400, Date() < deadline {
            if let found = url(queue[next]) { return found }
            queue += children(queue[next])
            next += 1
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

    /// 裏で調べる。取り消すと、待たずに anyThread を返す（調べ終えていれば、取り消しても結果は変わらない）。
    /// 話している間は待てるので、時間では打ち切らない（t3 の 1 回ずつには時間切れがある）。
    /// 取り消した後も、調べる処理は最後まで続けるので、分かったフォルダは次から使える。前の処理が slots の数だけ残っていれば、調べない
    static func lookup(slots: Slots = .shared, _ locate: @escaping @Sendable () -> AgentTarget) -> Task<AgentTarget, Never> {
        guard slots.take() else { return Task { anyThread } }
        let (results, answer) = AsyncStream.makeStream(of: AgentTarget.self, bufferingPolicy: .bufferingOldest(1))
        DispatchQueue.global(qos: .userInitiated).async {
            let target = locate()
            slots.release()
            answer.yield(target)
            answer.finish()
        }
        return first(of: results)
    }

    /// 調べ終わるのを limit 秒だけ待つ。間に合わなければ anyThread。lookup は取り消さない
    static func soon(_ lookup: Task<AgentTarget, Never>, within limit: TimeInterval = 0.5) -> Task<AgentTarget, Never> {
        let (results, answer) = AsyncStream.makeStream(of: AgentTarget.self, bufferingPolicy: .bufferingOldest(1))
        Task.detached(priority: .userInitiated) {
            answer.yield(await lookup.value)
            answer.finish()
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + limit) { answer.finish() }
        return first(of: results)
    }

    private static func first(of results: AsyncStream<AgentTarget>) -> Task<AgentTarget, Never> {
        Task.detached(priority: .userInitiated) {
            // 取り消すと、届いていない結果を待たずに nil になる
            for await target in results { return target }
            return anyThread
        }
    }

    /// 同時に調べる数の上限。T3 Code の応答が遅いときに短い録音を繰り返しても、スレッドが増え続けない
    final class Slots: Sendable {
        static let shared = Slots(2)
        private let free: Locked<Int>
        init(_ count: Int) { free = Locked(count) }

        func take() -> Bool {
            free.withLock { count in
                guard count > 0 else { return false }
                count -= 1
                return true
            }
        }

        func release() { free.withLock { $0 += 1 } }
    }

    /// スレッドの会話のために、T3 Code が直接動かした Claude Code か。parent は親のプロセスの引数（T3 Code のアプリ自身なら nil）。
    /// エージェントや中の端末が動かした claude は、別のフォルダで動くことがあるので外す。題名を作るときなどの claude には、会話の ID が付かない。
    /// Codex の app-server は、スレッドのフォルダではなくサーバーのフォルダで動くので、手がかりにならない
    static func runsThread(_ arguments: [String], parent: [String]?) -> Bool {
        guard let command = arguments.first, (command as NSString).lastPathComponent == "claude",
              arguments.contains(where: { ["--session-id", "--resume"].contains($0.prefix { $0 != "=" }) }) else { return false }
        return parent?.prefix(2).contains { $0.contains("/T3 Code") || $0.contains("/.t3/bin/") } ?? true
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

    /// commands のうち、T3 Code がそのエージェントのスレッドでは受け付けないもの。送っても、ただの文としてエージェントに届く。
    /// OpenCode と Antigravity の /goal は、エージェントの版によって使えるので外さない
    private static func refusedCommands(for agent: CodingAgent?) -> [String] {
        switch agent {
        case .cursor, .muse: ["goal"]
        case .kiro, .pi: ["goal", "usage-limits"]
        case .fx: ["goal", "usage-limits", "compact"]
        default: []
        }
    }

    /// 入力欄で使えるコマンドとスキル。スキルは、T3 Code の候補から選んだときと同じ「$名前」で入れる。多くのエージェントでは、
    /// T3 Code が送るときにそのエージェントの形に変え、fx と OpenCode 1.x では、そのまま届いた名前をモデルが読む。
    /// Antigravity にもそのまま届くが、スキルが agy の「/」のコマンドにもなっているので、確実に動く「/名前」で入れる。
    /// Claude Code の commands フォルダのコマンドと最初から入っているスキルは、T3 Code がスキルとして扱わないので「/名前」のままにする。
    /// Codex の ~/.codex/prompts は、T3 Code が使う app-server では働かないので入れない
    static func target(for agent: CodingAgent?, directory: String?, in files: any CommandFiles) -> AgentTarget {
        var target = anyThread, skills: [String] = []
        target.directory = directory
        target.commands.removeAll(where: refusedCommands(for: agent).contains)
        switch agent {
        case .claudeCode:
            let found = AgentSkills.claude(directory: directory, in: files)
            target.commands += claudeCommands + found.commands
            skills = found.skills
        case .codex:
            target.commands.append("feedback")
            skills = AgentSkills.codex(directory: directory, in: files)
        // T3 Code は、Kiro と Muse Code のスキルを扱わない
        case .kiro, .muse, nil: break
        case let agent?: skills = AgentSkills.names(for: agent, directory: directory, in: files, inT3Code: true)
        }
        // コマンドと同じ名前のスキルは、コマンドとして入れる
        skills.removeAll(where: target.commands.contains)
        target.commands = AgentWorkspace.unique(target.commands + skills)
        if agent == .antigravity { return target }
        target.typedForms = Dictionary(skills.map { ($0, "$" + $0) }) { first, _ in first }
        return target
    }
}
