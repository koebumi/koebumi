import Foundation
import Testing
@testable import Koebumi

/// Claude Code と Codex のほかの、端末のエージェント
@Suite struct TerminalAgentTests {
    private let rule = String(repeating: "─", count: 80)
    private let shell = ["~/proj main", "❯ git status", "On branch main", "nothing to commit, working tree clean", "~/proj main", "❯ ls",
                         "Package.swift", "README.md", "Sources", "~/proj main", "❯ "]

    private func detect(_ rows: [String]) -> [CodingAgent] { CodingAgent.detect(in: rows.joined(separator: "\n")) }

    // MARK: - ログインが要るので、ソースにある形から作った画面

    private func gemini(_ input: String) -> [String] {
        ["✦ 直しました。", "", " ? for shortcuts", String(repeating: "▄", count: 80), input, String(repeating: "▀", count: 80),
         " workspace (/directory)        branch        sandbox        /model", " ~/proj                        main          no sandbox     gemini-3-pro"]
    }

    private func cursor(_ input: String) -> [String] {
        ["  直しました。", "", String(repeating: "▄", count: 78), " " + input, String(repeating: "▀", count: 78), "  Composer 2 · 12%", "  ~/proj · main"]
    }

    private func hermes(_ input: String, top: String? = nil) -> [String] {
        ["☤ Hermes", "直しました。", top ?? rule, input, rule, " ☤ claude-opus · 12% · ~/proj (main)"]
    }

    @Test func findsAgentsByTheShapesInTheirSource() {
        for input in [" >   Type your message or @path/to/file", " > README を直して", " ! ls", " * README を直して"] {
            #expect(detect(gemini(input)) == [.gemini], "\(input)")
        }
        // 24 ビットの色を使えない端末では、入力欄の上下の線が出ない
        #expect(detect(gemini(" > README を直して").filter { !$0.contains("▄") && !$0.contains("▀") }) == [.gemini])
        #expect(detect(cursor("→ Plan, search, build anything")) == [.cursor])
        #expect(detect(cursor("→ README を直して")) == [.cursor])
        #expect(detect(hermes("❯ README を直して")) == [.hermes])
        #expect(detect(hermes("☤ ", top: "── ⠹ Running tests · 14s " + String(repeating: "─", count: 40) + " calc helpers ─")) == [.hermes])
        // 前からある表示では、状態の行が上に出る。幅が狭いと、下の横線が出ない
        #expect(detect([" ☤ claude-opus │ 12%", rule, "❯ README を直して", rule]) == [.hermes])
        #expect(detect(["直しました。", rule, "❯ README を直して", " ☤ claude-opus · 12%"]) == [.hermes])
        #expect(detect(["  直しました。", "", " › Ask a question or describe a task ↵"]) == [.kiro])
    }

    /// 横線で挟んだ欄に「>」や「›」で始まる文を入れても、Claude Code や Codex と取り違えない
    @Test func draftsThatLookLikeOtherPrompts() throws {
        let typed = "テストを直して hello"
        let screen = try AgentScreens.text("pi/typed")
        for draft in ["> 引用", "› 引用", "❯ ls"] {
            let changed = screen.replacingOccurrences(of: "\n" + typed, with: "\n" + draft)
            #expect(changed != screen && CodingAgent.detect(in: changed) == [.pi], "\(draft)")
        }
    }

    @Test func readsTheStatusLineOfPi() throws {
        let screen = try AgentScreens.text("pi/typed")
        let old = try #require(screen.components(separatedBy: "\n").first { $0.hasPrefix("0.0%/0 (auto)") })
        for status in ["↑12k ↓3k R1.2M $0.123 (sub) 12.3%/200k (auto)       claude-opus-5 • high", "?/200k (auto)     gpt-6", "45.0%/1.0M     gpt-6"] {
            #expect(CodingAgent.detect(in: screen.replacingOccurrences(of: old, with: status)) == [.pi], "\(status)")
        }
        // 動作中は、上の横線に状態が入る
        let rows = screen.components(separatedBy: "\n")
        let top = try #require(rows.firstIndex { $0.hasPrefix("────") })
        var working = rows
        working[top] = "── ⠋ Working " + String(repeating: "─", count: 87)
        #expect(detect(working) == [.pi])
    }

    /// 左右に並べた画面でも、シェルの隣にいるエージェントを見つける
    @Test func findsAgentsNextToAShell() throws {
        for (name, agent) in [("copilot/typed", CodingAgent.copilot), ("opencode/typed", .openCode), ("pi/typed", .pi)] {
            let rows = try AgentScreens.text(name).components(separatedBy: "\n")
            let screen = rows.indices.map { i in
                let left = rows[i] + String(repeating: " ", count: max(0, 100 - TerminalView.displayWidth(rows[i])))
                return left + "│" + (shell[safe: i] ?? "").padding(toLength: 50, withPad: " ", startingAt: 0)
            }
            #expect(detect(screen) == [agent], "\(name)")
        }
    }

    // MARK: - 取り違えない

    /// 画面を書き出したログや、終わった後にシェルへ残った画面は、下にシェルの行が続く
    @Test func ignoresScreensLeftInTheShell() throws {
        let saved = try ["copilot/typed", "opencode/typed", "pi/typed"].map { try AgentScreens.text($0).components(separatedBy: "\n") }
        for rows in saved + [gemini(" > README を直して"), gemini(" >   Type your message or @path/to/file"), cursor("→ README を直して"), hermes("❯ README を直して"),
                             ["› Ask a question or describe a task"]] {
            #expect(!detect(rows).isEmpty)
            #expect(detect(rows + shell).isEmpty, "\(rows.suffix(3))")
        }
    }

    /// エージェントの話をしている文や設定に、入力欄の一部の文字だけが出ても見分けない
    @Test func ignoresTextAboutAgents() {
        let talk = [
            ["Copilot の案内は「 / commands · ? help」です。", " / commands · ? help", " ~/proj [⎇ main]"],
            ["Pi の状態の行", "~/proj (main)", "12.3%/200k (auto)   model"],
            ["disk usage", rule, "/dev/disk1", rule, "12.3%/200k"],
            [" ☤ Hermes Agent", " ☤ claude-opus · 12%", "$ hermes --version"],
            [" > 引用した文", " workspace (/directory) の行と /model で見分けます", "$ "].reversed(),
            [String(repeating: "▀", count: 40), "→ 次へ", String(repeating: "▄", count: 40)],
            ["┃ 引用", "┃ 引用", "╹▀▀▀"],
            ["空の欄に「ask a question or describe a task」と出ます", "    › ask a question or describe a task"],
            ["gemini", "opencode", "cursor-agent", "copilot", "pi", "agy", "hermes", "kiro-cli"],
        ]
        for rows in talk { #expect(detect(rows).isEmpty, "\(rows)") }
        // Claude Code との会話に出てきても、Claude Code だけを見つける
        for rows in talk {
            let claude = rows.map { "  " + $0 } + ["", rule, "❯ README を直して", rule, "  ? for shortcuts", "  / commands · ? help"]
            #expect(detect(claude) == [.claudeCode], "\(rows)")
        }
    }

    // MARK: - herdr

    @Test func mapsTheNamesHerdrReports() {
        let names: [String: CodingAgent] = ["claude": .claudeCode, "codex": .codex, "gemini": .gemini, "opencode": .openCode, "cursor": .cursor,
                                            "copilot": .copilot, "pi": .pi, "agy": .antigravity, "kiro": .kiro, "muse": .muse, "hermes": .hermes]
        func agent(_ name: String) -> CodingAgent? {
            let json = #"{"result": {"snapshot": {"focused_workspace_id": "w", "focused_pane_id": "p", "workspaces": [{"workspace_id": "w", "label": "proj"}],"#
                + #" "panes": [{"pane_id": "p", "agent": "\#(name)", "cwd": "/proj"}]}}}"#
            return Herdr.parse(Data(json.utf8), windowTitle: "mac: proj", hostName: "mac.local")?.agent
        }
        for (name, expected) in names { #expect(agent(name) == expected, "\(name)") }
        #expect(agent("droid") == nil)
    }

    // MARK: - プロセス

    /// この Mac で動かしたときの引数（Kiro だけは公式の文書から）
    private let processes: [(CodingAgent, [String])] = [
        (.gemini, ["node", "/opt/homebrew/bin/gemini"]),
        (.gemini, ["/opt/homebrew/Cellar/node/25.2.1/bin/node", "--max-old-space-size=12288", "/opt/homebrew/bin/gemini"]),
        (.openCode, ["/Users/me/.bun/bin/opencode"]),
        (.openCode, ["opencode", "/Users/me/proj"]),
        (.cursor, ["/Users/me/.local/bin/cursor-agent", "--use-system-ca", "/Users/me/.local/share/cursor-agent/versions/2026.05.27-fe9a6e2/index.js"]),
        (.cursor, ["/Users/me/.local/bin/agent", "--use-system-ca", "/Users/me/.local/share/cursor-agent/versions/2026.05.27-fe9a6e2/index.js", "resume"]),
        (.copilot, ["/opt/homebrew/bin/copilot"]),
        (.pi, ["pi", ""]),
        (.pi, ["node", "/Users/me/.pi/agent/install/releases/1.11.0/node_modules/@earendil-works/pi-coding-agent/dist/bundle/cli.js"]),
        (.antigravity, ["agy"]),
        (.kiro, ["kiro-cli", "chat"]),
        (.hermes, ["/payload/venv/bin/python3", "-P", "-c", "import os, site, sys; sys.argv[0]='hermes'; from hermes_cli.main import main; sys.exit(main())"]),
        (.hermes, ["/usr/bin/python3", "/Users/me/.local/bin/hermes", "-p", "work", "chat"]),
    ]

    @Test func findsAgentsByTheirArguments() {
        for (agent, arguments) in processes {
            #expect(CodingAgent.allCases.filter { AgentWorkspace.isInteractive($0, arguments: arguments) } == [agent], "\(arguments)")
        }
    }

    @Test func ignoresProcessesWithoutAConversation() {
        let hermes = processes.first { $0.0 == .hermes }!.1
        let others = [
            ["node", "/opt/homebrew/bin/gemini", "mcp", "list"], ["opencode", "serve"], ["opencode", "run", "hello"], ["copilot", "login"],
            ["cursor-agent", "--use-system-ca", "/Users/me/.local/share/cursor-agent/versions/1/index.js", "login"], ["pi", "update"],
            ["agy", "mcp"], ["agy", "server", "start"], ["kiro-cli", "login"], hermes + ["gateway", "run"], hermes + ["-p", "work", "gateway"],
            hermes + ["--run-module", "hermes_cli.stderr_timestamp"],
            // 名前が似ているだけのもの
            ["agent"], ["/usr/local/bin/agent", "--port", "80"], ["node"], ["node", "server.js"], ["python3", "-c", "print(1)"], ["pip", "install", "pi"],
            ["vim", "gemini"], ["/Applications/Cursor.app/Contents/MacOS/Cursor"], ["-zsh"], [],
        ]
        for arguments in others {
            #expect(CodingAgent.allCases.filter { AgentWorkspace.isInteractive($0, arguments: arguments) }.isEmpty, "\(arguments)")
        }
    }

    // MARK: - コマンドとスキル

    private static let terminalAgents = CodingAgent.allCases.filter { ![.t3Code, .muse, .fx].contains($0) }

    @Test func builtInCommandsCanBeSpoken() {
        for agent in Self.terminalAgents {
            let commands = AgentWorkspace.builtInCommands(for: agent)
            #expect(Set(commands).count == commands.count && !commands.isEmpty, "\(agent)")
            #expect(commands.allSatisfy { $0.range(of: "^[a-z][a-z-]*$", options: .regularExpression) != nil }, "\(agent)")
            let target = AgentTarget(agents: [agent], commands: commands, typedForms: AgentWorkspace.typedForms(for: agent, commands: commands))
            #expect(target.slashCommand("スラッシュ モデル") == (agent == .openCode ? "/models" : "/model"), "\(agent)")
        }
        let gemini = AgentTarget(agents: [.gemini], commands: AgentWorkspace.builtInCommands(for: .gemini))
        #expect(gemini.slashCommand("スラッシュ コンプレス") == "/compress")
    }

    /// スキルは、エージェントごとの形で入力する。組み込みのコマンドと同じ名前なら、コマンドのほうを入力する
    @Test func typesSkillsInTheFormOfEachAgent() {
        for agent in Self.terminalAgents {
            let commands = AgentWorkspace.unique(AgentWorkspace.builtInCommands(for: agent) + ["yomiyasu", "model"] + (agent == .codex ? ["prompts:ship"] : []))
            let target = AgentTarget(agents: [agent], commands: commands, typedForms: AgentWorkspace.typedForms(for: agent, commands: commands))
            let expected = [CodingAgent.codex: "$yomiyasu", .pi: "/skill:yomiyasu"][agent] ?? "/yomiyasu"
            #expect(target.slashCommand("スラッシュ よみやす") == expected, "\(agent)")
            #expect(target.typed("/model") == "/model")
            #expect(target.typed("/prompts:ship") == "/prompts:ship")
        }
    }

    /// 端末の Codex のスキルも候補に入れる
    @Test func offersCodexSkillsInTheTerminal() throws {
        struct Files: CommandFiles {
            let home = "/home/me"
            func list(_ path: String) -> [String] { ["/home/me/.codex/skills": ["yomiyasu/"], "/home/me/.codex/prompts": ["ship.md"]][path] ?? [] }
            func read(_ path: String) -> Data? { path == "/home/me/.codex/skills/yomiyasu/SKILL.md" ? Data("---\nname: yomiyasu\n---\n".utf8) : nil }
        }
        let commands = AgentWorkspace.commands(for: .codex, directory: nil, in: Files())
        #expect(commands.contains("yomiyasu") && commands.contains("prompts:ship"))
        #expect(AgentWorkspace.typedForms(for: .codex, commands: commands) == ["yomiyasu": "$yomiyasu"])
    }

    // MARK: - SSH 先

    /// すべてのエージェントのスキルのフォルダを 1 回で読み、SKILL.md を読まずにフォルダの名前を使う
    @Test func listsSkillFoldersOverSSH() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("koebumi-skills-\(UUID().uuidString)").path
        defer { try? fm.removeItem(atPath: root) }
        let project = root + "/it's a project"
        for (i, agent) in CodingAgent.allCases.enumerated() {
            for (j, folder) in AgentSkills.folders(for: agent, home: root, directory: project).enumerated() {
                try fm.createDirectory(atPath: "\(folder)/skill-\(i)-\(j)", withIntermediateDirectories: true)
            }
        }
        try fm.createDirectory(atPath: root + "/.agents/skills/two words", withIntermediateDirectories: true)
        for directory in [project, nil] {
            // 作業フォルダが分からないときに、この Mac で動いているエージェントを探さないよう、pgrep のない PATH で動かす
            let output = try #require(Subprocess.run("/usr/bin/env", ["-i", "HOME=" + root, "PATH=/bin", "/bin/sh", "-s"],
                                                     input: Data(RemoteFiles.script(directory: directory).utf8), timeout: 5))
            let files = try #require(RemoteFiles.parse(output))
            #expect(files.directory == directory)
            for (i, agent) in CodingAgent.allCases.enumerated() where agent != .t3Code {
                let commands = AgentWorkspace.commands(for: agent, directory: files.directory, in: files)
                for j in AgentSkills.folders(for: agent, home: root, directory: directory).indices {
                    #expect(commands.contains("skill-\(i)-\(j)"), "\(agent) \(j)")
                }
                #expect(!commands.contains("two words"))
            }
        }
        // 同じフォルダを 2 度読まない
        let lists = RemoteFiles.script(directory: nil).components(separatedBy: "list \"").dropFirst().map { $0.prefix { $0 != "\"" } }
        #expect(Set(lists).count == lists.count)
    }
}
