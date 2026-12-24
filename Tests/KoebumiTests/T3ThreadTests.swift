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
        // 利用者が名前を付けた接続は、名前から種類を決めない
        for provider in ["codex_2", "claudeAgent_work", "claude", "cursor"] {
            #expect(T3ThreadLocator.parseThread(Self.shown(provider: provider), id: threadID) == Thread(projectID: "p1", agent: nil, worktree: nil))
        }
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
        let parse = { (text: String) in T3ThreadLocator.parseProject(Data(text.utf8)) }
        #expect(parse(#"[{"projectId":"p1","title":"ひみつ"},{"projectId":"p1"}]"#) == "p1")
        #expect(parse(#"[{"projectId":"p1"},{"projectId":"p2"}]"#) == nil)
        for text in ["[]", "", "{}", #"[{"id":"p1"}]"#] { #expect(parse(text) == nil, "\(text)") }
    }

    /// コマンドがない・失敗した・終わらないときは nil
    @Test func theCommandCanFail() throws {
        func script(_ name: String, _ body: String) throws -> String {
            let path = root + "/" + name
            try Data("#!/bin/sh\n\(body)\n".utf8).write(to: URL(fileURLWithPath: path))
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
            return path
        }
        let good = try script("good", "echo \"$@\"")
        #expect(T3ThreadLocator.command(at: [root + "/none", good])(["a", "b"], 5) == Data("a b\n".utf8))
        #expect(T3ThreadLocator.command(at: [root + "/none"])([], 5) == nil)
        #expect(T3ThreadLocator.command(at: [try script("bad", "echo x; exit 1")])([], 5) == nil)
        let start = Date()
        #expect(T3ThreadLocator.command(at: [try script("slow", "exec sleep 20")])([], 0.2) == nil)
        #expect(Date().timeIntervalSince(start) < 10)
    }

    // MARK: - 作業フォルダ

    /// t3 の代わり。projects は、フォルダとプロジェクトの ID。頼まれたことを calls に残す
    private func locator(_ answer: Data?, projects: [String: String] = [:], running: [String] = [], calls: Locked<[[String]]> = Locked([])) -> T3ThreadLocator {
        T3ThreadLocator(threadID: { _ in threadID }, t3: { arguments, _ in
            calls.withLock { $0.append(arguments) }
            if arguments[1] == "show" { return answer }
            return projects[arguments[3]].map { Data(#"[{"projectId":"\#($0)"}]"#.utf8) }
        }, agentDirectories: { _ in running }, commandFiles: FakeFiles(),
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
        #expect(locator(answer, projects: [project: id], running: [project, tracked]).locate(pid: 1).directory == project)
        #expect(T3Projects().folder(of: id) == nil)
        // エージェントが、プロジェクトの下のフォルダに移っている
        let inside = try folder("project/a")
        #expect(locator(answer, projects: [project: id, inside: id], running: [inside]).locate(pid: 1).directory == nil)
        #expect(T3Projects().folder(of: id) == nil)
    }

    /// 失敗や中断で終わった長いスレッドでは t3 thread show が遅いので、長めに待つ
    @Test func waitsLongerForTheThread() {
        let limits = Locked([String: TimeInterval]())
        var slow = locator(nil)
        slow.t3 = { arguments, limit in
            limits.withLock { $0[arguments[1]] = limit }
            return arguments[1] == "show" ? Self.shown(project: "p-slow") : nil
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
        let named = locator(Self.shown(provider: "codex_2", worktree: "\"\(root)\"")).locate(pid: 1)
        #expect(named.commands == T3Code.commands && named.dollarSkills.isEmpty && named.directory == root)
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
            "/p/unused/skills/no/SKILL.md": Self.skill(),
            "/p/local/skills/no/SKILL.md": Self.skill(),
        ])
        #expect(Set(AgentSkills.claude(directory: "/work", in: files)) == ["yomiyasu", "ship", "deploy", "toolbox:draw"])
        #expect(Set(AgentSkills.claude(directory: nil, in: files)) == ["yomiyasu", "off", "ship", "toolbox:draw"])

        let target = T3Code.target(for: .claudeCode, directory: "/work", in: files)
        #expect(target.dollarSkills.isEmpty && Set(T3Code.commands).isSubset(of: target.commands))
        #expect(AgentInput.slashCommand("スラッシュ よみやす", commands: target.commands).map(target.typed) == "/yomiyasu")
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
            "/home/.codex/skills/packed/.codex-plugin/plugin.json": "{}",
            "/home/.codex/skills/.system/imagegen/SKILL.md": Self.skill("name: imagegen"),
            "/home/.codex/skills/.system/newer/SKILL.md": Self.skill("name: newer"),
            "/home/.codex/prompts/draft.md": "",
            "/home/.codex/config.toml": "[[skills.config]]\npath = \"/home/.codex/skills/off/SKILL.md\"\nenabled = false\n",
            "/repo/.git/HEAD": "",
            "/repo/.agents/skills/release/SKILL.md": Self.skill("name: release"),
            "/repo/app/.agents/skills/build/SKILL.md": Self.skill("name: build"),
            "/.agents/skills/outside/SKILL.md": Self.skill("name: outside"),
        ])
        #expect(AgentSkills.codex(directory: "/repo/app", in: files) == ["build", "imagegen", "release", "unnamed", "yomiyasu"])
        #expect(AgentSkills.codex(directory: nil, in: files) == ["imagegen", "unnamed", "yomiyasu"])

        let target = T3Code.target(for: .codex, directory: "/repo", in: files)
        #expect(AgentInput.slashCommand("スラッシュ よみやす", commands: target.commands).map(target.typed) == "$yomiyasu")
        #expect(AgentInput.slashCommand("スラッシュ コンパクト", commands: target.commands).map(target.typed) == "/compact")
        #expect(target.commands.contains("feedback") && !target.commands.contains("context"))
        // 後ろに空白を足して、候補の一覧を閉じる
        #expect(T3Code.textToInsert("$yomiyasu") == "$yomiyasu ")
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
