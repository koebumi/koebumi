import Foundation
import Testing
@testable import Koebumi

private let threadID = "11111111-2222-4333-8444-555555555555"

/// 見本のファイル。フォルダの中身は、パスから組み立てる
private struct FakeFiles: CommandFiles {
    let home = "/home"
    var contents: [String: String] = [:]

    func list(_ path: String) -> [String] {
        Set(contents.keys.filter { $0.hasPrefix(path + "/") }.map { file -> String in
            let parts = file.dropFirst(path.count + 1).split(separator: "/", omittingEmptySubsequences: false)
            return parts.count > 1 ? parts[0] + "/" : String(parts[0])
        }).sorted()
    }

    func read(_ path: String) -> Data? { contents[path].map { Data($0.utf8) } }
}

@Suite(.serialized) final class T3ThreadTests {
    /// 使い捨てのフォルダ。/var と /private/var の違いは、ここでそろえておく
    private let root: String

    init() throws {
        TestHome.use()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("koebumi-t3-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        root = folder.resolvingSymlinksInPath().path
    }

    deinit { try? FileManager.default.removeItem(atPath: root) }

    private func folder(_ name: String) throws -> String {
        try FileManager.default.createDirectory(atPath: root + "/" + name, withIntermediateDirectories: true)
        return root + "/" + name
    }

    // MARK: - URL

    @Test(arguments: [
        ("t3code://app/#/env-1/\(threadID)", threadID),
        ("t3code://app/#/env-1/\(threadID)?panel=diff", threadID),
        ("t3code://app/index.html#/env-1/\(threadID)", threadID),
        ("t3code://app/#/draft/\(threadID)", nil),
        ("t3code://app/#/settings/providers", nil),
        ("t3code://app/#/", nil),
        ("t3code://app/", nil),
        ("t3code://app/#/env-1/\(threadID)/files", nil),
        ("t3code://other/#/env-1/\(threadID)", nil),
        ("https://example.com/#/env-1/\(threadID)", nil),
        // コマンドの引数にするので、オプションに見えるものや空白は通さない
        ("t3code://app/#/env-1/--project", nil),
        ("t3code://app/#/env-1/abc%20defghijk", nil),
        ("", nil),
    ] as [(String, String?)])
    func readsTheThreadFromTheURL(url: String, id: String?) {
        #expect(T3ThreadLocator.threadID(in: url) == id)
    }

    // MARK: - コマンドの返事

    private static func shown(id: String = threadID, project: String = "p1", provider: String = "claudeAgent", worktree: String? = "null") -> Data {
        let path = worktree.map { #","worktreePath":\#($0)"# } ?? ""
        return Data(#"{"thread":{"threadId":"\#(id)","projectId":"\#(project)","providerInstanceId":"\#(provider)","title":"ひみつ"\#(path)},"messages":[]}"#.utf8)
    }

    @Test func readsTheThread() {
        typealias Thread = T3ThreadLocator.Thread
        #expect(T3ThreadLocator.parseThread(Self.shown(), id: threadID) == Thread(projectID: "p1", agent: .claudeCode, worktree: nil))
        #expect(T3ThreadLocator.parseThread(Self.shown(provider: "codex", worktree: #""/w""#), id: threadID)
                == Thread(projectID: "p1", agent: .codex, worktree: "/w"))
        #expect(T3ThreadLocator.parseThread(Self.shown(provider: "mystery"), id: threadID) == Thread(projectID: "p1", agent: nil, worktree: nil))
    }

    /// 接続の ID は「種類」か「種類_名前」
    @Test func recognizesTheAgentOfTheProvider() {
        let kinds: [(String, CodingAgent)] = [
            ("claudeAgent", .claudeCode), ("codex", .codex), ("cursor", .cursor), ("opencode", .openCode), ("antigravity", .antigravity),
            ("fx", .fx), ("kiro", .kiro), ("muse", .muse), ("pi", .pi),
        ]
        for (kind, agent) in kinds {
            for id in [kind, kind + "_2", kind + "_work_2"] { #expect(T3ThreadLocator.agent(providerInstance: id) == agent, "\(id)") }
            // 種類の名前で始まるだけの、別の ID
            for id in [kind + "2", kind + "-work", kind + "Next_2", "my_" + kind] { #expect(T3ThreadLocator.agent(providerInstance: id) == nil, "\(id)") }
        }
        // ACP の一覧から足した接続は、中のエージェントを決めない
        for id in ["acpRegistry", "acpRegistry_codex", "claude", "Codex", "", "_"] { #expect(T3ThreadLocator.agent(providerInstance: id) == nil, "\(id)") }
    }

    /// 形が変わったら、推測せずに「分からない」とする
    @Test func rejectsUnknownAnswers() {
        #expect(T3ThreadLocator.parseThread(Self.shown(id: "another-thread"), id: threadID) == nil)
        #expect(T3ThreadLocator.parseThread(Self.shown(worktree: nil), id: threadID) == nil)
        #expect(T3ThreadLocator.parseThread(Self.shown(worktree: "3"), id: threadID) == nil)
        for text in ["", "[]", "{}", #"{"error":"no longer available"}"#, #"{"thread":null}"#, "Thread not found"] {
            #expect(T3ThreadLocator.parseThread(Data(text.utf8), id: threadID) == nil, "\(text)")
        }
    }

    @Test func readsTheProject() {
        let parse = { (text: String) in T3ThreadLocator.parseProject(.success(Data(text.utf8))) }
        #expect(parse(#"[{"projectId":"p1","title":"ひみつ"},{"projectId":"p1"}]"#) == .id("p1"))
        // 開いているスレッドのプロジェクトなら、スレッドが 1 つはある
        #expect(parse("[]") == .other)
        for text in [#"[{"projectId":"p1"},{"projectId":"p2"}]"#, "", "{}", #"[{"id":"p1"}]"#] { #expect(parse(text) == .unknown, "\(text)") }
        // 「プロジェクトではない」という答えと、ほかの失敗を分ける
        #expect(T3ThreadLocator.parseProject(.failure(Self.notAProject)) == .other)
        for text in ["", "No running T3 Code server uses /home/.t3. Start T3 Code, then retry."] {
            #expect(T3ThreadLocator.parseProject(.failure(text)) == .unknown, "\(text)")
        }
    }

    /// コマンドがない・失敗した・終わらないとき
    @Test func theCommandCanFail() throws {
        func script(_ name: String, _ body: String) throws -> String {
            let path = root + "/" + name
            try Data("#!/bin/sh\n\(body)\n".utf8).write(to: URL(fileURLWithPath: path))
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
            return path
        }
        let good = try script("good", "echo \"$@\"")
        #expect(T3ThreadLocator.command(at: [root + "/none", good])(["a", "b"], 5) == .success(Data("a b\n".utf8)))
        #expect(T3ThreadLocator.command(at: [root + "/none"])([], 5) == .failure(""))
        // 失敗の理由は、標準エラーの文で見分ける
        #expect(T3ThreadLocator.command(at: [try script("bad", "echo x; echo why >&2; exit 1")])([], 5) == .failure("why\n"))
        let start = Date()
        #expect(T3ThreadLocator.command(at: [try script("slow", "echo partial >&2; exec sleep 20")])([], 0.2) == .failure(""))
        #expect(Date().timeIntervalSince(start) < 10)
    }

    // MARK: - 作業フォルダ

    private static let notAProject = "No T3 Code project matches '/x'. Pass a project id or a path inside a project.\n"

    /// t3 の代わり。projects は、フォルダとプロジェクトの ID。ほかのフォルダはプロジェクトではないと答え、silent のフォルダには答えない。
    /// 頼まれたことを calls に残す
    private func locator(_ answer: Data?, projects: [String: String] = [:], running: [String] = [], opened: [String] = [],
                         silent: Set<String> = [], calls: Locked<[[String]]> = Locked([])) -> T3ThreadLocator {
        T3ThreadLocator(threadID: { _ in threadID }, t3: { arguments, _ in
            calls.withLock { $0.append(arguments) }
            if arguments[1] == "show" { return answer.map { .success($0) } ?? .failure("") }
            if silent.contains(arguments[3]) { return .failure("") }
            return projects[arguments[3]].map { .success(Data(#"[{"projectId":"\#($0)"}]"#.utf8)) } ?? .failure(Self.notAProject)
        }, agentDirectories: { _ in running },
        commandFiles: FakeFiles(contents: ["/home/.codex/config.toml": opened.map { "[projects.\"\($0)\"]\ntrust_level = \"trusted\"\n" }.joined()]),
        projectFiles: { ProjectFiles(paths: [$0 + "/AgentInput.swift"]) })
    }

    private func projectID() -> String { "p-" + UUID().uuidString }

    @Test func usesTheWorktree() throws {
        let worktree = try folder("worktree"), calls = Locked([[String]]())
        let found = locator(Self.shown(worktree: "\"\(worktree)\""), running: [root], calls: calls).locate(pid: 1)
        #expect(found.directory == worktree && found.files.paths == [worktree + "/AgentInput.swift"])
        #expect(found.agents == [.t3Code] && found.commands.contains("context"))
        #expect(calls.value == [["thread", "show", threadID, "--messages", "0", "--json"]])
        // なくなった worktree の代わりに、プロジェクトのフォルダを使わない
        let gone = locator(Self.shown(worktree: "\"\(root)/gone\""), projects: [root: "p1"], running: [root]).locate(pid: 1)
        #expect(gone.directory == nil && gone.files == ProjectFiles() && gone.commands.contains("context"))
    }

    /// 動いているスレッドの作業フォルダから、同じプロジェクトのものを探して覚える
    @Test func findsAndRemembersTheProjectFolder() throws {
        let id = projectID(), project = try folder("project"), other = try folder("other")
        let answer = Self.shown(project: id), calls = Locked([[String]]())
        #expect(locator(answer, projects: [project: id, other: "p-other"], running: [other, project, project], calls: calls)
            .locate(pid: 1).directory == project)
        // 聞くのは、動いているスレッドのフォルダと、見つけたフォルダの 1 つ上だけ
        #expect(Set(calls.value.dropFirst().map { $0[3] }) == [project, other, root] && calls.value.count == 4)
        calls.value = []
        #expect(locator(answer, calls: calls).locate(pid: 1).directory == project)
        #expect(calls.value.count == 1)
        // 覚えるのは ID とフォルダの組だけ
        let saved = try #require(Storage.load([String: String].self, from: "t3code-projects.json"))
        #expect(saved[id] == project)
        // 消えたフォルダは使わず、もう一度探す
        try FileManager.default.removeItem(atPath: project)
        #expect(locator(answer).locate(pid: 1).directory == nil)
        #expect(T3Projects().folder(of: id) == nil)
        #expect(Storage.load([String: String].self, from: "t3code-projects.json")?[id] == nil)
    }

    /// 同じプロジェクトのフォルダが 2 つ見つかったら、どちらも使わない。確かめられないフォルダが残ったら、覚えない
    @Test func doesNotGuessTheProjectFolder() throws {
        let id = projectID(), project = try folder("project"), tracked = try folder("tracked"), answer = Self.shown(project: id)
        #expect(locator(answer, projects: [project: id, tracked: id], running: [project, tracked]).locate(pid: 1).directory == nil)
        #expect(T3Projects().folder(of: id) == nil)
        #expect(locator(answer, projects: [project: id], running: [project, tracked], silent: [tracked]).locate(pid: 1).directory == project)
        #expect(T3Projects().folder(of: id) == nil)
        // エージェントが、プロジェクトの下のフォルダに移っている
        let inside = try folder("project/a")
        #expect(locator(answer, projects: [project: id, inside: id], running: [inside]).locate(pid: 1).directory == nil)
        #expect(T3Projects().folder(of: id) == nil)
    }

    /// Codex で開いたことのあるフォルダも調べる。T3 Code の記録（refs/t3）があるものだけを t3 に聞く
    @Test func findsTheProjectAmongFoldersOpenedInCodex() throws {
        let id = projectID(), project = try folder("codex/project"), other = try folder("codex/other"), plain = try folder("codex/plain")
        for repository in [project, other] { _ = try folder(repository.dropFirst(root.count + 1) + "/.git/refs/t3") }
        _ = try folder("codex/plain/.git/refs/heads")
        let answer = Self.shown(project: id, provider: "cursor"), calls = Locked([[String]]())
        #expect(locator(answer, projects: [project: id, other: "p-other", plain: id], opened: [plain, other, project, root + "/gone"], calls: calls)
            .locate(pid: 1).directory == project)
        #expect(Set(calls.value.dropFirst().map { $0[3] }) == [project, other, root + "/codex"] && calls.value.count == 4)
        #expect(T3Projects().folder(of: id) == project)
    }

    /// 足した候補にも、同じ決まりを当てはめる
    @Test func checksFoldersOpenedInCodex() throws {
        let id = projectID(), answer = Self.shown(project: id)
        let folders = try (0..<13).map { try folder("many/\($0)/.git/refs/t3") }.map { String($0.dropLast("/.git/refs/t3".count)) }
        // 違うプロジェクトだけ、2 つ見つかった、動いているスレッドのフォルダと食い違う
        #expect(locator(answer, projects: [folders[0]: "p-other"], opened: [folders[0]]).locate(pid: 1).directory == nil)
        #expect(locator(answer, projects: [folders[0]: id, folders[1]: id], opened: Array(folders[0...1])).locate(pid: 1).directory == nil)
        #expect(locator(answer, projects: [folders[0]: id, folders[1]: id], running: [folders[0]], opened: [folders[1]]).locate(pid: 1).directory == nil)
        // t3 が答えなかったフォルダや、数が多くて聞かなかったフォルダが残ったら、覚えない
        #expect(locator(answer, projects: [folders[0]: id], opened: Array(folders[0...1]), silent: [folders[1]]).locate(pid: 1).directory == folders[0])
        #expect(T3Projects().folder(of: id) == nil)
        let all = Dictionary(uniqueKeysWithValues: folders.map { ($0, $0 == folders[0] ? id : "p-other") }), calls = Locked([[String]]())
        for (i, folder) in folders.enumerated() { try setAge(of: folder, days: i) }
        #expect(locator(answer, projects: all, opened: folders, calls: calls).locate(pid: 1).directory == folders[0])
        #expect(calls.value.count == 14 && T3Projects().folder(of: id) == nil)
        #expect(locator(answer, projects: all, opened: Array(folders.prefix(12))).locate(pid: 1).directory == folders[0])
        #expect(T3Projects().folder(of: id) == folders[0])
    }

    /// フォルダの refs/t3 と、その下の記録が、days 日前に変わったことにする
    private func setAge(of folder: String, days: Int) throws {
        let top = folder + "/.git/refs/t3"
        for path in [top] + (FileManager.default.subpaths(atPath: top) ?? []).map({ top + "/" + $0 }) {
            try FileManager.default.setAttributes([.modificationDate: Date() - Double(days) * 86400], ofItemAtPath: path)
        }
    }

    /// 候補が多いときは、動いているスレッドのフォルダを先に、残りは最近 T3 Code で使った順に聞く
    @Test func asksAboutRecentFoldersFirst() throws {
        let folders = try (0..<20).map { try folder("recent/\($0)/.git/refs/t3/v2/checkpoints") }
            .map { String($0.dropLast("/.git/refs/t3/v2/checkpoints".count)) }
        for (i, folder) in folders.enumerated() { try setAge(of: folder, days: 30 - i) }
        // 上のフォルダは古いまま、新しいスレッドの記録だけが増えたもの
        try FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: folders[0] + "/.git/refs/t3/v2/checkpoints")
        let running = try folder("running"), calls = Locked([[String]]())
        _ = locator(Self.shown(project: projectID()), running: [running], opened: folders, calls: calls).locate(pid: 1)
        #expect(Set(calls.value.dropFirst().map { $0[3] }) == Set([running, folders[0]] + folders.suffix(10)))
    }

    /// 同じフォルダを、実体とシンボリックリンクの両方で見つけても、1 つと数える
    @Test func countsALinkedFolderOnce() throws {
        let id = projectID(), project = try folder("real/project"), link = root + "/link"
        _ = try folder("real/project/.git/refs/t3")
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: project)
        let l = locator(Self.shown(project: id), projects: [project: id, link: id], running: [project], opened: [link])
        #expect(l.locate(pid: 1).directory == project && T3Projects().folder(of: id) == project)
    }

    /// プロジェクトではないと確かめられたフォルダがあっても、覚える
    @Test func remembersDespiteFoldersThatAreNotProjects() throws {
        let id = projectID(), project = try folder("project"), former = try folder("former")
        #expect(locator(Self.shown(project: id), projects: [project: id], running: [project, former]).locate(pid: 1).directory == project)
        #expect(T3Projects().folder(of: id) == project)
    }

    /// 上のフォルダを確かめられなければ、下のフォルダに移っているのかもしれないので、覚えない
    @Test func doesNotRememberWhenTheParentIsUnknown() throws {
        let id = projectID(), project = try folder("project")
        #expect(locator(Self.shown(project: id), projects: [project: id], running: [project], silent: [root]).locate(pid: 1).directory == project)
        #expect(T3Projects().folder(of: id) == nil)
    }

    @Test func readsTheFoldersOpenedInCodex() {
        let config = """
        model = "x"
        [projects."/a/b c"]
        trust_level = "trusted"
          [projects.'/d'] # メモ
        [projects."/e\\u0041"]
        [projectsX."/f"]
        note = '[projects."/g"]'
        [mcp_servers."/h"]
        """
        #expect(AgentSkills.codexProjects(Data(config.utf8)) == ["/a/b c", "/d"])
        #expect(AgentSkills.codexProjects(nil).isEmpty)
    }

    /// 失敗や中断で終わった長いスレッドでは t3 thread show が遅いので、長めに待つ
    @Test func waitsLongerForTheThread() {
        let limits = Locked([String: TimeInterval]())
        var slow = locator(nil)
        slow.t3 = { arguments, limit in
            limits.withLock { $0[arguments[1]] = limit }
            return arguments[1] == "show" ? .success(Self.shown(project: "p-slow")) : .failure("")
        }
        slow.agentDirectories = { _ in [NSTemporaryDirectory()] }
        #expect(slow.locate(pid: 1).directory == nil)
        #expect(limits.value == ["show": 5, "list": 2])
    }

    @Test func recognizesTheAgentsOfThreads() {
        let server = ["/Applications/T3 Code (Nightly).app/Contents/MacOS/T3 Code (Nightly)", "server.mjs"]
        let resumed = ["/Users/me/.local/bin/claude", "--verbose", "--resume", "s1"]
        #expect(T3Code.runsThread(resumed, parent: server) && T3Code.runsThread(resumed, parent: nil))
        #expect(T3Code.runsThread(["claude", "--session-id=s1"], parent: ["node", "/Users/me/.t3/bin/t3", "serve"]))
        // エージェントや中の端末が動かしたもの
        for parent in [["/bin/zsh", "-c", "claude"], ["claude", "--resume", "s0"], ["codex", "app-server"], []] {
            #expect(!T3Code.runsThread(resumed, parent: parent), "\(parent)")
        }
        // 題名を作るときなどの、会話ではないもの
        #expect(!T3Code.runsThread(["claude", "-p", "--output-format", "json"], parent: server))
        #expect(!T3Code.runsThread(["codex", "app-server", "--resume"], parent: server))
    }

    /// 画面の要素がいくつあっても、T3 Code の返事が遅くても、決めた時間でやめる
    @Test func stopsReadingTheScreenInTime() {
        let seen = Locked(0)
        let slow = T3ThreadLocator.firstURL(from: 0, until: Date() + 0.2, url: { _ in
            seen.withLock { $0 += 1 }
            usleep(20_000)
            return nil
        }, children: { [$0 + 1] })
        #expect(slow == nil && seen.value <= 11)
        #expect(T3ThreadLocator.firstURL(from: 0, until: Date() + 20, url: { $0 == 5 ? "found" : nil }, children: { [$0 + 1] }) == "found")
        #expect(T3ThreadLocator.firstURL(from: 0, until: Date() + 20, url: { $0 == 500 ? "far" : nil }, children: { [$0 + 1] }) == nil)
    }

    /// git の worktree は、元のリポジトリと同じプロジェクトとして返ってくるが、プロジェクトのフォルダではない
    @Test func doesNotMistakeAWorktreeForTheProject() throws {
        let id = projectID(), linked = try folder("linked/src"), main = try folder("main/.git"), submodule = try folder("submodule")
        try Data("gitdir: /repo/.git/worktrees/linked\n".utf8).write(to: URL(fileURLWithPath: root + "/linked/.git"))
        try Data("gitdir: ../.git/modules/submodule\n".utf8).write(to: URL(fileURLWithPath: submodule + "/.git"))
        #expect(T3ThreadLocator.isLinkedWorktree(linked))
        #expect(!T3ThreadLocator.isLinkedWorktree(main) && !T3ThreadLocator.isLinkedWorktree(submodule))
        #expect(locator(Self.shown(project: id), projects: [linked: id], running: [linked]).locate(pid: 1).directory == nil)
    }

    /// 調べられなければ、どのスレッドでも使えるコマンドだけにする（別のマシンのスレッドも、t3 は見つからないと答える）
    @Test func fallsBackWhenNothingIsKnown() {
        var noThread = locator(Self.shown())
        noThread.threadID = { _ in nil }
        for l in [noThread, locator(nil), locator(Data("{}".utf8))] { #expect(l.locate(pid: 1) == T3Code.anyThread) }
        // 接続の種類が分からなくても、ファイル名は直せる
        let named = locator(Self.shown(provider: "acpRegistry_goose", worktree: "\"\(root)\"")).locate(pid: 1)
        #expect(named.commands == T3Code.commands && named.typedForms.isEmpty && named.directory == root)
    }

    // MARK: - 待たない仕組み

    @Test func cancellingDoesNotWait() async {
        let release = DispatchSemaphore(value: 0), finished = Locked(false)
        let slow = T3Code.lookup(slots: T3Code.Slots(1)) {
            _ = release.wait(timeout: .now() + 20)
            finished.withLock { $0 = true }
            return AgentTarget(agents: [.t3Code], commands: ["late"])
        }
        slow.cancel()
        #expect(await slow.value == T3Code.anyThread)
        #expect(!finished.value)
        // 調べる処理は最後まで続ける（分かったフォルダを次に使う）
        release.signal()
        for _ in 0..<500 where !finished.value { try? await Task.sleep(for: .milliseconds(10)) }
        #expect(finished.value)
    }

    /// 音声認識のヒントは少しだけ待つ。待つのをやめても、調べは続く
    @Test func hintsWaitOnlyBriefly() async {
        let release = DispatchSemaphore(value: 0), found = AgentTarget(agents: [.t3Code], commands: ["found"])
        let slow = T3Code.lookup(slots: T3Code.Slots(1)) {
            _ = release.wait(timeout: .now() + 20)
            return found
        }
        #expect(await T3Code.soon(slow, within: 0.05).value == T3Code.anyThread)
        release.signal()
        #expect(await slow.value == found)
        #expect(await T3Code.soon(slow, within: 20).value == found)
    }

    /// 取り消した調べが残っている間は、決めた数より多く始めない
    @Test func limitsConcurrentLookups() async {
        let release = DispatchSemaphore(value: 0), started = Locked(0), slots = T3Code.Slots(2)
        let lookups = (0..<5).map { _ in
            T3Code.lookup(slots: slots) {
                started.withLock { $0 += 1 }
                _ = release.wait(timeout: .now() + 20)
                return AgentTarget(agents: [.t3Code], commands: ["late"])
            }
        }
        for l in lookups.dropFirst(2) { #expect(await l.value == T3Code.anyThread) }
        for _ in 0..<500 where started.value < 2 { try? await Task.sleep(for: .milliseconds(10)) }
        #expect(started.value == 2)
        for _ in 0..<2 { release.signal() }
        for l in lookups.prefix(2) { #expect(await l.value.commands == ["late"]) }
        // 終われば、また調べられる
        #expect(await T3Code.lookup(slots: slots) { AgentTarget(commands: ["again"]) }.value.commands == ["again"])
    }

    /// 調べ終えていれば、話し終えて取り消しても結果を使う
    @Test func keepsAFinishedResult() async {
        let found = AgentTarget(agents: [.t3Code], commands: ["found"])
        let quick = T3Code.lookup(slots: T3Code.Slots(1)) { found }
        #expect(await quick.value == found)
        quick.cancel()
        #expect(await quick.value == found)
    }

    // MARK: - コマンドとスキル

    private static func skill(_ fields: String = "") -> String { "---\n\(fields)\n---\n本文" }

    @Test func listsClaudeSkills() {
        let files = FakeFiles(contents: [
            "/home/.claude/skills/yomiyasu/SKILL.md": Self.skill("name: 別の名前"),
            "/home/.claude/skills/background/SKILL.md": Self.skill("user-invocable: false # 自動で使う"),
            "/home/.claude/skills/off/SKILL.md": Self.skill(),
            "/home/.claude/skills/empty/README.md": "",
            "/home/.claude/commands/ship.md": "",
            "/work/.claude/skills/deploy/SKILL.md": "本文だけ",
            "/work/.claude/settings.json": #"{"skillOverrides":{"off":"off"},"enabledPlugins":{"local@m":true}}"#,
            "/home/.claude/settings.json": #"{"enabledPlugins":{"tool@m":true,"unused@m":false,"local@m":true}}"#,
            "/home/.claude/plugins/installed_plugins.json": #"""
            {"version":2,"plugins":{"tool@m":[{"scope":"user","installPath":"/p/tool"}],"unused@m":[{"scope":"user","installPath":"/p/unused"}],
            "local@m":[{"scope":"project","installPath":"/p/local"}]}}
            """#,
            "/p/tool/.claude-plugin/plugin.json": #"{"name":"toolbox"}"#,
            "/p/tool/skills/draw/SKILL.md": Self.skill(),
            "/p/tool/commands/paint.md": "",
            "/work/.claude/skills/code-review/SKILL.md": Self.skill(),
            "/p/unused/skills/no/SKILL.md": Self.skill(),
            "/p/local/skills/no/SKILL.md": Self.skill(),
        ])
        #expect(Set(AgentSkills.names(for: .claudeCode, directory: "/work", in: files)) == ["yomiyasu", "ship", "deploy", "toolbox:draw", "toolbox:paint", "code-review"])
        #expect(Set(AgentSkills.names(for: .claudeCode, directory: nil, in: files)) == ["yomiyasu", "off", "ship", "toolbox:draw", "toolbox:paint"])

        let target = T3Code.target(for: .claudeCode, directory: "/work", in: files)
        #expect(Set(T3Code.commands).isSubset(of: target.commands) && Set(target.commands).count == target.commands.count)
        // スキルは「$」。commands フォルダのものと、最初から入っているスキルは「/」
        #expect(target.typedForms == ["yomiyasu": "$yomiyasu", "deploy": "$deploy", "toolbox:draw": "$toolbox:draw"])
        for name in ["ship", "toolbox:paint", "code-review"] { #expect(target.commands.contains(name) && target.typed("/" + name) == "/" + name) }
        #expect(AgentInput.slashCommand("スラッシュ よみやす", commands: target.commands).map(target.typed) == "$yomiyasu")
        #expect(AgentInput.slashCommand("スラッシュ コンテキスト", commands: target.commands).map(target.typed) == "/context")
        // 端末でしか働かないものは候補にしない
        for name in ["permissions", "memory", "help", "status", "fast"] { #expect(!target.commands.contains(name)) }
    }

    @Test func listsCodexSkills() {
        let files = FakeFiles(contents: [
            "/home/.codex/skills/folder/SKILL.md": Self.skill("name: \"yomiyasu\""),
            "/home/.agents/skills/unnamed/SKILL.md": Self.skill("description: x"),
            "/home/.codex/skills/twice/SKILL.md": Self.skill("name: twice"),
            "/home/.agents/skills/twice/SKILL.md": Self.skill("name: twice"),
            "/home/.codex/skills/off/SKILL.md": Self.skill("name: off"),
            "/home/.codex/skills/japanese/SKILL.md": Self.skill("name: 日本語"),
            "/home/.codex/skills/home/SKILL.md": Self.skill("name: home"),
            "/home/.codex/skills/packed/SKILL.md": Self.skill("name: packed"),
            "/home/.codex/skills/packed/.codex-plugin/plugin.json": #"{"name":"box"}"#,
            "/home/.codex/skills/.system/imagegen/SKILL.md": Self.skill("name: imagegen"),
            "/home/.codex/skills/.system/newer/SKILL.md": Self.skill("name: newer"),
            "/home/.codex/prompts/draft.md": "",
            "/home/.codex/config.toml": "[[skills.config]]\npath = \"/home/.codex/skills/off/SKILL.md\"\nenabled = false\n",
            "/repo/.git/HEAD": "",
            "/repo/.agents/skills/release/SKILL.md": Self.skill("name: release"),
            "/repo/app/.agents/skills/build/SKILL.md": Self.skill("name: build"),
            "/.agents/skills/outside/SKILL.md": Self.skill("name: outside"),
        ])
        #expect(AgentSkills.codex(directory: "/repo/app", in: files) == ["box:packed", "build", "imagegen", "release", "unnamed", "yomiyasu"])
        #expect(AgentSkills.codex(directory: nil, in: files) == ["box:packed", "imagegen", "unnamed", "yomiyasu"])

        let target = T3Code.target(for: .codex, directory: "/repo", in: files)
        #expect(AgentInput.slashCommand("スラッシュ よみやす", commands: target.commands).map(target.typed) == "$yomiyasu")
        #expect(AgentInput.slashCommand("スラッシュ コンパクト", commands: target.commands).map(target.typed) == "/compact")
        #expect(target.commands.contains("feedback") && !target.commands.contains("context"))
        // 後ろに空白を足して、候補の一覧を閉じる
        #expect(T3Code.textToInsert("$yomiyasu") == "$yomiyasu ")
    }

    /// Codex は、スキルのフォルダから上へたどっていちばん近いプラグインの名前を、スキルの名前の前に付ける
    @Test func namesCodexSkillsAfterTheirPlugin() {
        var files = FakeFiles(contents: [
            "/home/.agents/skills/yomiyasu/SKILL.md": Self.skill("name: yomiyasu"),
            "/home/.agents/skills/yomiyasu/.codex-plugin/plugin.json": #"{"name":"yomiyasu"}"#,
            // 名前が空なら、フォルダの名前。読めない plugin.json は、ないものとして扱う
            "/home/.agents/skills/blank/SKILL.md": Self.skill("name: draw"),
            "/home/.agents/skills/blank/.claude-plugin/plugin.json": #"{"name":" "}"#,
            "/home/.agents/skills/broken/SKILL.md": Self.skill("name: broken"),
            "/home/.agents/skills/broken/.codex-plugin/plugin.json": "{",
            "/repo/.git/HEAD": "",
            "/repo/.agents/skills/release/SKILL.md": Self.skill("name: release"),
        ])
        #expect(AgentSkills.codex(directory: "/repo", in: files) == ["blank:draw", "broken", "release", "yomiyasu:yomiyasu"])
        // リポジトリ全体がプラグイン
        files.contents["/repo/.cursor-plugin/plugin.json"] = #"{"name":"kit"}"#
        #expect(AgentSkills.codex(directory: "/repo", in: files) == ["blank:draw", "broken", "kit:release", "yomiyasu:yomiyasu"])
        // 切ってあるスキルは、プラグインの名前も付けて書く
        files.contents["/home/.codex/config.toml"] = "[[skills.config]]\nname = \"yomiyasu:yomiyasu\"\nenabled = false\n"
        #expect(!AgentSkills.codex(directory: nil, in: files).contains("yomiyasu:yomiyasu"))
        files.contents["/home/.codex/config.toml"] = nil
        #expect(T3Code.target(for: .codex, directory: "/repo", in: files).slashCommand("スラッシュ よみやす") == "$yomiyasu:yomiyasu")
    }

    /// ほかのエージェントのスキル。/repo は git のリポジトリで、/home の外にある
    private static let shared = FakeFiles(contents: [
        "/home/.agents/skills/agents/SKILL.md": skill("name: agents-name\ndescription: x"),
        "/home/.agents/skills/plain/SKILL.md": "本文だけ",
        "/home/.claude/skills/claude/SKILL.md": skill("name: claude-name\ndescription: x"),
        "/home/.claude/skills/hidden/SKILL.md": skill("name: hidden\ndescription: x\nuser-invocable: false"),
        "/home/.cursor/skills/group/inner/SKILL.md": skill("name: inner-name"),
        "/home/.cursor/skills/node_modules/package/SKILL.md": skill("name: package"),
        "/home/.cursor/skills-cursor/editor/SKILL.md": skill("name: editor\nmetadata:\n  surfaces:\n    - ide\nother: cli"),
        "/home/.cursor/skills-cursor/both/SKILL.md": skill("metadata:\n  surfaces:\n    - ide\n    - cli"),
        "/home/.fx/skills/fx/SKILL.md": skill("name: fx-name"),
        "/home/.config/opencode/skills/open/SKILL.md": skill("name: open"),
        "/home/.gemini/config/skills/agy/SKILL.md": skill("name: agy-name"),
        "/home/.gemini/config/skills/quiet/SKILL.md": skill("name: quiet\ndisable-slash-command: true"),
        "/home/.gemini/skills/gemini/SKILL.md": skill("name: gemini-name\ndescription: x"),
        "/home/.gemini/skills/short/SKILL.md": skill("name: short"),
        "/home/.gemini/config/skills/unnamed/SKILL.md": skill("description: x"),
        "/home/.pi/agent/skills/pi/SKILL.md": skill("description: x"),
        "/home/.kiro/skills/kiro/SKILL.md": skill("name: kiro-name"),
        "/home/.copilot/skills/copilot/SKILL.md": skill("name: copilot-name"),
        "/home/.hermes/skills/writing/blog/SKILL.md": skill("name: Blog_Post  Draft"),
        "/repo/.git/HEAD": "",
        "/repo/.agents/skills/top/SKILL.md": skill("name: top\ndescription: x"),
        "/repo/.pi/skills/upper/SKILL.md": skill("name: upper\ndescription: x"),
        "/repo/app/.agents/skills/here/SKILL.md": skill("name: here\ndescription: x"),
        "/repo/app/.cursor/skills/cursor/SKILL.md": skill(),
        "/repo/app/skills/bare/SKILL.md": skill("name: bare"),
        "/repo/app/.github/skills/hub/SKILL.md": skill("name: hub"),
        "/repo/app/.hermes/skills/untrusted/SKILL.md": skill("name: untrusted"),
        "/.agents/skills/outside/SKILL.md": skill("name: outside\ndescription: x"),
    ])

    @Test(arguments: [
        (.cursor, ["agents", "both", "claude", "cursor", "here", "inner", "plain", "top"]),
        (.fx, ["agents-name", "bare", "claude-name", "fx-name", "here", "hidden", "open", "plain", "top"]),
        (.openCode, ["agents", "claude", "here", "hidden", "open", "plain", "top"]),
        (.antigravity, ["agents-name", "agy-name", "gemini-name", "here", "plain", "short", "top", "unnamed"]),
        (.pi, ["agents-name", "here", "pi", "top"]),
        (.gemini, ["agents-name", "gemini-name", "here"]),
        (.copilot, ["agents-name", "copilot-name", "here", "hub", "top"]),
        (.kiro, ["agents-name", "here", "kiro-name", "plain"]),
        (.hermes, ["blog-post-draft"]),
        (.muse, []), (.t3Code, []),
    ] as [(CodingAgent, [String])])
    func listsSkillsOfOtherAgents(agent: CodingAgent, names: [String]) {
        #expect(AgentSkills.names(for: agent, directory: "/repo/app", in: Self.shared) == names)
        // T3 Code では「$」で入れる。Kiro のスキルは T3 Code が扱わない。Antigravity は別のテストで確かめる
        guard agent != .antigravity else { return }
        let target = T3Code.target(for: agent, directory: "/repo/app", in: Self.shared), skills = agent == .kiro ? [] : names
        #expect(target.commands.filter { !T3Code.commands.contains($0) } == skills && target.directory == "/repo/app")
        #expect(target.typedForms == Dictionary(uniqueKeysWithValues: skills.map { ($0, "$" + $0) }))
    }

    /// Antigravity CLI は、T3 Code が読まない場所と、name のないスキルも使う。T3 Code は「$名前」を変えずに送るので、スキルは「/名前」で入れる
    @Test func distinguishesAntigravityInT3Code() {
        #expect(AgentSkills.names(for: .antigravity, directory: "/repo/app", in: Self.shared, inT3Code: true) == ["agy-name", "here"])
        #expect(AgentSkills.folders(for: .antigravity, home: "/h", directory: nil) == ["/h/.gemini/config/skills", "/h/.gemini/antigravity-cli/skills",
                                                                                       "/h/.agents/skills", "/h/.gemini/skills"])
        #expect(AgentSkills.folders(for: .antigravity, home: "/h", directory: nil, inT3Code: true) == ["/h/.gemini/config/skills", "/h/.gemini/antigravity-cli/skills"])
        let target = T3Code.target(for: .antigravity, directory: "/repo/app", in: Self.shared)
        #expect(target.commands == T3Code.commands + ["agy-name", "here"] && target.typedForms.isEmpty)
    }

    /// T3 Code が受け付けないと分かっているコマンドは、そのエージェントのスレッドでは候補にしない
    @Test(arguments: [
        (.claudeCode, []), (.codex, []), (.openCode, []), (.antigravity, []), (nil, []),
        (.cursor, ["goal"]), (.muse, ["goal"]), (.kiro, ["goal", "usage-limits"]), (.pi, ["goal", "usage-limits"]),
        (.fx, ["compact", "goal", "usage-limits"]),
    ] as [(CodingAgent?, [String])])
    func omitsCommandsTheThreadRefuses(agent: CodingAgent?, refused: [String]) {
        let target = T3Code.target(for: agent, directory: nil, in: FakeFiles())
        #expect(T3Code.commands.filter { !target.commands.contains($0) } == refused)
        // 外したコマンドを話しても、入力しない
        #expect(target.slashCommand("スラッシュ ゴール") == (refused.contains("goal") ? nil : "/goal"))
        #expect(target.slashCommand("スラッシュ コンパクト") == (refused.contains("compact") ? nil : "/compact"))
        #expect(target.slashCommand("スラッシュ クリア") == "/clear")
    }

    /// スキルを探す深さと、見つけたスキルの中や隠しフォルダも探すかは、エージェントによって違う
    @Test func searchesAsDeepAsTheAgent() {
        func path(_ count: Int) -> String { (1...count).map { "d\($0)" }.joined(separator: "/") }
        func names(_ agent: CodingAgent, _ root: String) -> [String] {
            let places = ["outer", "outer/inner", "outer/scripts/tool", ".hidden/dot", ".archive/old", "node_modules/package"]
                + [6, 7, 10, 11, 30].map { path($0 - 1) + "/deep\($0)" }
            let files = FakeFiles(contents: Dictionary(uniqueKeysWithValues: places.map {
                ("/home/\(root)/\($0)/SKILL.md", Self.skill("description: x"))
            }))
            return AgentSkills.names(for: agent, directory: nil, in: files)
        }
        #expect(names(.cursor, ".cursor/skills") == ["deep10", "deep6", "deep7", "dot", "inner", "old", "outer", "tool"])
        #expect(names(.openCode, ".config/opencode/skills") == ["deep6", "outer"])
        #expect(names(.pi, ".pi/agent/skills") == ["deep10", "deep11", "deep30", "deep6", "deep7", "outer"])
        #expect(names(.hermes, ".hermes/skills") == ["deep10", "deep11", "deep30", "deep6", "deep7", "dot", "inner", "outer"])
        #expect(names(.copilot, ".copilot/skills").isEmpty && names(.kiro, ".kiro/skills") == ["outer"])
    }

    /// リンクが輪になっていても止まる。Cursor は、外のフォルダへのリンクは、そのフォルダの SKILL.md だけを読む
    @Test func followsLinksToSkills() throws {
        struct Files: CommandFiles {
            let home: String
            func list(_ path: String) -> [String] { LocalFiles().list(path) }
            func read(_ path: String) -> Data? { LocalFiles().read(path) }
        }
        for name in [".cursor/skills/group/in", "outside", "outside/below"] {
            try Data(Self.skill("description: x").utf8).write(to: URL(fileURLWithPath: try folder(name) + "/SKILL.md"))
        }
        try FileManager.default.createDirectory(atPath: root + "/.pi/agent", withIntermediateDirectories: true)
        for (link, target) in [(".cursor/skills/group/loop", ".cursor/skills"), (".cursor/skills/linked", "outside"), (".pi/agent/skills", ".cursor/skills")] {
            try FileManager.default.createSymbolicLink(atPath: root + "/" + link, withDestinationPath: root + "/" + target)
        }
        #expect(AgentSkills.names(for: .cursor, directory: nil, in: Files(home: root)) == ["in", "linked"])
        #expect(AgentSkills.names(for: .pi, directory: nil, in: Files(home: root)) == ["in", "linked"])
    }

    /// 大文字と小文字だけが違う名前は、声では区別できない。両方を候補にすると決められないので、浅いフォルダのほうを使う
    @Test func usesTheShallowerSkillWhenNamesDifferOnlyInCase() {
        let files = FakeFiles(contents: ["/home/.claude/skills/Kit/skills/Research/SKILL.md": Self.skill(),
                                         "/home/.claude/skills/research/SKILL.md": Self.skill()])
        let target = T3Code.target(for: .cursor, directory: nil, in: files)
        #expect(target.slashCommand("スラッシュ リサーチ") == "$research" && target.slashCommand("slash research") == "$research")
        #expect(AgentSkills.names(for: .cursor, directory: nil, in: files) == ["research"])
    }

    /// fx は、1 行ずつ決まった形で読む。name がないものや、読めない書き方のものは使わない
    @Test func skipsSkillsFxCannotRead() {
        let texts = ["plain": "本文だけ", "good": Self.skill("# メモ\nname: 'good'\ndescription: a: b"), "block": Self.skill("name: block\ndescription: >-\n  a\n\n  b\nother: x"),
                     "nested": Self.skill("name: nested\nmetadata:\n  a: b"),
                     "unnamed": Self.skill("description: x"), "open": "---\nname: open\n", "twice": Self.skill("name: twice\nname: twice"),
                     "continued": Self.skill("name: continued\n  more"), "folded": Self.skill("name: >\n  folded"), "quote": Self.skill("name: \"quote"),
                     "description": Self.skill("name: description\ndescription: a\n  b"), "keep": Self.skill("name: keep\ndescription: |-\n  a"),
                     "blank": Self.skill("name:\ndescription: x"), "empty": Self.skill("name: \"\""), "space": "---\nname: space\n--- \n本文",
                     "dashes": "---\nname: dashes\n-----\n本文", "control": Self.skill("name: control\ndescription: a\tb"),
                     "shrinks": Self.skill("name: shrinks\ndescription: |\n    a\n  b"), "tab": Self.skill("name: tab\ndescription: |\n  \ta"),
                     "grows": Self.skill("name: grows\ndescription: |\n  a\n    b")]
        let files = FakeFiles(contents: Dictionary(uniqueKeysWithValues: texts.map { ("/home/.claude/skills/\($0)/SKILL.md", $1) }))
        #expect(AgentSkills.names(for: .fx, directory: nil, in: files) == ["block", "good", "grows", "nested", "plain"])
    }

    /// T3 Code は、Cursor のスキルのうち、先頭の項目が YAML として読めないものを一覧に入れない
    @Test func skipsCursorSkillsWithBrokenHeaders() {
        let good = ["none": "本文だけ", "open": "---\na: b: c\n", "empty": Self.skill("name:\ndescription: x"), "quoted": Self.skill("description: \"a: b\" # c: d"),
                    "url": Self.skill("description: https://example.com a:b"), "comment": Self.skill("description: a # b: c"),
                    "block": Self.skill("description: >\n  a: b\n  c: d"), "list": Self.skill("tools:\n- a\n- b: c"), "flow": Self.skill("tools: [a, \"b]\"] # x"),
                    "lines": Self.skill("description: a\n  b\n\nname: x"), "longquote": Self.skill("description: \"a\n  b: c\""), "longflow": Self.skill("tools: [a,\n  b]"),
                    "nested": Self.skill("metadata:\n  a: b"), "dashes": "---\ndescription: x\n-----\na: b: c\n",
                    "surfaces": Self.skill("metadata:\n  surfaces: []")]
        let broken = ["colon": Self.skill("description: a: b"), "tail": Self.skill("description: a:"), "after": Self.skill("argument-hint: [a] [b]"),
                      "afterquote": Self.skill("description: \"a\" b"), "at": Self.skill("description: @a"), "tick": Self.skill("description: `a`"),
                      "alias": Self.skill("description: *a"), "continued": Self.skill("description: a\n  b: c"), "twice": Self.skill("name: a\nname: b"),
                      "bare": Self.skill("name: a\njust text")]
        let files = FakeFiles(contents: Dictionary(uniqueKeysWithValues: good.merging(broken) { $1 }.map { ("/home/.cursor/skills/\($0)/SKILL.md", $1) }))
        #expect(AgentSkills.names(for: .cursor, directory: nil, in: files) == good.keys.sorted())
    }

    /// Pi と Gemini CLI は、次の行に字下げで書いた説明も読む。Gemini CLI は、説明の項目があれば空でも使う
    @Test func readsDescriptionsOnTheNextLine() {
        let texts = ["below": "name: below\ndescription:\n  説明", "block": "name: block\ndescription: |\n  説明", "blank": "name: blank\ndescription:", "none": "name: none"]
        for (agent, root, names) in [(CodingAgent.pi, ".pi/agent/skills", ["below", "block"]), (.gemini, ".gemini/skills", ["below", "blank", "block"])] {
            let files = FakeFiles(contents: Dictionary(uniqueKeysWithValues: texts.map { ("/home/\(root)/\($0)/SKILL.md", Self.skill($1)) }))
            #expect(AgentSkills.names(for: agent, directory: nil, in: files) == names)
        }
    }

    /// Pi も、先頭の項目が YAML として読めないスキルは使わない。リポジトリの外では、いちばん上のフォルダまで見る
    @Test func listsPiSkillsOutsideRepositories() {
        let files = FakeFiles(contents: ["/work/.agents/skills/upper/SKILL.md": Self.skill("description: x"),
                                         "/work/app/.agents/skills/here/SKILL.md": Self.skill("description: x"),
                                         "/work/app/.agents/skills/broken/SKILL.md": Self.skill("description: Use when: x")])
        #expect(AgentSkills.names(for: .pi, directory: "/work/app", in: files) == ["here", "upper"])
    }

    /// Hermes は、日本語の文字もコマンドの名前に残す。声では入力しない名前なので、残りの英字だけの別の名前にしない
    @Test func omitsHermesSkillsWithJapaneseNames() {
        let names = ["小説tool", "Blog_Post  Draft!", "a+b"], files = FakeFiles(contents: Dictionary(uniqueKeysWithValues: names.enumerated().map {
            ("/home/.hermes/skills/\($0)/SKILL.md", Self.skill("name: \($1)"))
        }))
        #expect(AgentSkills.names(for: .hermes, directory: nil, in: files) == ["ab", "blog-post-draft"])
    }

    /// SSH 先で一覧を取るときは、ホームと作業フォルダにシェルの変数を渡す
    @Test func listsSkillFolders() {
        #expect(AgentSkills.folders(for: .claudeCode, home: "$HOME", directory: "$d") == ["$HOME/.claude/skills", "$d/.claude/skills"])
        #expect(AgentSkills.folders(for: .codex, home: "$HOME", directory: nil) == ["$HOME/.codex/skills", "$HOME/.agents/skills"])
        #expect(AgentSkills.folders(for: .gemini, home: "/h", directory: "/w")
                == ["/h/.gemini/skills", "/h/.agents/skills", "/w/.gemini/skills", "/w/.agents/skills"])
        #expect(AgentSkills.folders(for: .muse, home: "/h", directory: "/w").isEmpty)
    }

    @Test func readsDisabledCodexSkills() {
        let config = """
        model = "x"
        [[skills.config]]
        path = "/a/SKILL.md"
        enabled = false
        [[skills.config]]
        name = 'b'
        enabled = false # 使わない
        [[skills.config]]
        name = "c"
        enabled = true
        [other]
        name = "d"
        enabled = false
        """
        #expect(AgentSkills.disabledCodexSkills(Data(config.utf8)) == ["/a/SKILL.md", "b"])
        #expect(AgentSkills.disabledCodexSkills(nil).isEmpty)
    }
}
