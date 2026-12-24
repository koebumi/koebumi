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
        for status in ["↑12k ↓3k R1.2M $0.123 (sub) 12.3%/200k (auto)       claude-opus-5 • high", "?/200k (auto)     gpt-6", "45.0%/1.0M     gpt-6",
                       "12.3%/200k (auto) • xp   gpt-6", "12.3%/200k • xp"] {
            #expect(CodingAgent.detect(in: screen.replacingOccurrences(of: old, with: status)) == [.pi], "\(status)")
        }
        // 動作中は、上の横線に状態が入る
        let rows = screen.components(separatedBy: "\n")
        let top = try #require(rows.firstIndex { $0.hasPrefix("────") })
        var working = rows
        working[top] = "── ⠋ Working " + String(repeating: "─", count: 87)
        #expect(detect(working) == [.pi])
    }

    /// ログイン済みの Copilot 1.0.32 の、欄の上下の行（app.js の dSt・Gqs・WEo にある形）。どちらか一方だけでも、Claude Code と取り違えない
    @Test func readsTheLinesAroundTheInputOfCopilot() {
        let right = String(repeating: " ", count: 30) + "GPT-5.4 · medium(42%)"
        let below = [" plan", " autopilot", " ⚠ autopilot", " shell", " esc clear input", " esc rewind", " esc undo", " ctrl+c again to exit",
                     " copied to clipboard", " ctrl+c / right-click copy", " 2 background /tasks", " 1 background /sessions · plan",
                     " / commands · ? help", " @ files · # issues", " /help show help", " ctrl+y view/edit plan", " ctrl+y view research",
                     " & send to github, copilot creates a pr", " ctrl+q enqueue", " ctrl+enter enqueue · @ files · # issues",
                     " v1.0.40 available · run /update · / commands · ? help"]
        for line in below + below.map({ $0 + right }) {
            #expect(detect(["直しました。", rule, "❯ README を直して", rule, line]) == [.copilot], "\(line)")
        }
        #expect(detect(["直しました。", rule, "! ls", rule, " shell"]) == [.copilot])
        let above = [" ~/proj [⎇ main]", " ~/proj [⎇ main*+%] [#12]", " ~/proj [⎇ main]          Remaining reqs.: 95%",
                     " ~/proj [⎇ main]          @README.md:3-5 · Remaining reqs.: 95%", " ~/proj          Remaining reqs.: 95%",
                     " ~/proj          Unlimited reqs.", " ~/proj          Free plan", " Remaining reqs.: 95%", " Remaining reqs.: 84.6%"]
        for line in above {
            #expect(detect(["直しました。", line, rule, "❯ README を直して", rule]) == [.copilot], "\(line)")
        }
        // Claude Code の欄の下の行は 2 桁下げる。会話に同じ語があっても、Claude Code のまま
        for line in ["  plan", "  esc clear input", "  ⏵⏵ auto mode on (shift+tab to cycle)", "  Remaining reqs.: 95%"] {
            #expect(detect(["  " + line, "", rule, "❯ README を直して", rule, line]) == [.claudeCode], "\(line)")
        }
    }

    /// Hermes の状態の行は、出す項目を選べる。モデルの名前（☤）を外しても、使用量の棒か操作の案内で見分ける
    @Test func readsTheStatusLineOfHermesWithoutTheModel() {
        let hints = "/ commands · @ files · ! shell"
        for line in ["24K/200K · [█░░░░░░░░░] 12% · 3m", "[█░░░░░░░░░] ~12%", "[░░░░░░░░░░] --", "3m" + String(repeating: " ", count: 40) + hints,
                     String(repeating: " ", count: 40) + hints, " 🔋 82% · [█░░░░░░░░░] 12%", "3m      / コマンド · @ ファイル · ! シェル "] {
            #expect(detect(["直しました。", rule, "❯ README を直して", rule, line]) == [.hermes], "\(line)")
        }
        #expect(detect(["24K/200K │ [█░░░░░░░░░] 12%", rule, "❯ README を直して", rule]) == [.hermes])
        let working = "── ⠹ Running tests · 14s " + String(repeating: "─", count: 50)
        #expect(detect(["直しました。", working, "❯ ", rule, "3m          enter interrupt · tab queue · ctrl+c stop"]) == [.hermes])
        // Claude Code の状態の行に同じ棒を出していても、Claude Code のまま
        #expect(detect(["直しました。", "", rule, "❯ ", rule, "  Opus │ [█░░░░░░░░░] 12%", "  ? for shortcuts"]) == [.claudeCode])
    }

    // MARK: - 同じ区画に枠の絵があるとき

    private var openCode: [String] {
        ["┃", "┃  README を直して", "┃", "┃  Build  claude-opus", "╹" + String(repeating: "▀", count: 70), "  ctrl+p commands"]
    }

    /// 会話の中に別のエージェントの枠の絵があれば、画面のいちばん下にある入力欄だけを使う
    @Test func usesTheLowestInputWhenOneIsDrawnInTheConversation() {
        let claude = [rule, "❯ README を直して", rule, "  ? for shortcuts"]
        let codex = [rule, "› README を直して", rule, "  gpt-6 · Context 12% used"]
        let drawings: [(CodingAgent, [String])] = [(.openCode, openCode.map { "  " + $0 }), (.cursor, Array(cursor("→ README を直して").dropFirst(2))),
                                                   (.kiro, ["  › Ask a question or describe a task ↵"])]
        for (agent, drawing) in drawings {
            #expect(detect(drawing) == [agent])
            #expect(detect(drawing + [""] + claude) == [.claudeCode], "\(agent)")
            #expect(detect(drawing + [""] + codex) == [.codex], "\(agent)")
            #expect(detect(claude + [""] + drawing) == [agent], "\(agent)")
        }
        // 横線のない古い版の Codex の下書きに、枠の絵を貼ったとき
        #expect(detect(["直しました。", "", "› この枠を直して"] + openCode.map { "  " + $0 } + ["", "  Context 12% used"]) == [.codex])
        // 左右の区画に別のエージェントがいれば、両方
        let left = ["直しました。", ""] + claude + ["", ""], right = [""] + openCode + [""]
        let screen = left.indices.map { left[$0] + String(repeating: " ", count: 80 - TerminalView.displayWidth(left[$0])) + "│" + right[$0] }
        #expect(detect(screen) == [.claudeCode, .openCode])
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
        // サブコマンドと同じ語を、オプションの値や最初の指示に使ったもの
        (.openCode, ["opencode", "--agent", "debug"]),
        (.hermes, ["hermes", "-p", "dashboard", "chat"]),
        (.hermes, ["hermes", "--profile=work", "--resume", "gateway"]),
        (.hermes, ["hermes", "-p", "dashboard"]),
        (.gemini, ["node", "/opt/homebrew/bin/gemini", "-i", "explain mcp"]),
        (.antigravity, ["agy", "--prompt-interactive", "直して"]),
        (.pi, ["pi", "--mode", "text"]),
        (.kiro, ["/home/me/.local/bin/kiro-cli-chat", "chat"]),
        (.hermes, ["/Applications/Hermes Agent.app/Contents/Resources/venv/bin/python3", "-m", "hermes_cli.main"]),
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
            ["agy", "mcp"], ["agy", "server", "start"], ["kiro-cli", "login"], hermes + ["gateway", "run"], hermes + ["--run-module", "hermes_cli.stderr_timestamp"],
            // 会話の画面を出さないオプション
            ["node", "/opt/homebrew/bin/gemini", "--model", "pro", "--acp"], ["gemini", "-p", "直して"], ["gemini", "--prompt=直して"],
            ["copilot", "--acp"], ["copilot", "--allow-all", "-p", "直して"], ["agy", "--hub"], ["agy", "--print", "直して"],
            ["pi", "--mode", "rpc"], ["pi", "--mode=json"], ["pi", "-p", "直して"], ["kiro-cli", "chat", "--no-interactive", "直して"],
            hermes + ["-z", "直して"], ["kiro-cli-chat", "acp"], hermes + ["kanban"], hermes + ["egress", "start"],
            hermes + ["-p", "work", "gateway", "run"], hermes + ["--profile", "work", "dashboard"], hermes + ["--profile=work", "slack"],
            hermes + ["cron"], hermes + ["checkpoints"], hermes + ["c"], hermes + ["-p", "chat", "chats"],
            ["cursor-agent", "--use-system-ca", "/Users/me/.local/share/cursor-agent/versions/1/index.js", "worker-server"],
            ["cursor-agent", "--use-system-ca", "/Users/me/.local/share/cursor-agent/versions/1/index.js", "-p", "直して"],
            // 名前が似ているだけのもの
            ["agent"], ["/usr/local/bin/agent", "--port", "80"], ["node"], ["node", "server.js"], ["python3", "-c", "print(1)"], ["pip", "install", "pi"],
            ["vim", "gemini"], ["/Applications/Cursor.app/Contents/MacOS/Cursor"], ["-zsh"], [],
        ]
        for arguments in others {
            #expect(CodingAgent.allCases.filter { AgentWorkspace.isInteractive($0, arguments: arguments) }.isEmpty, "\(arguments)")
        }
    }

    /// 制御端末のないプロセスは会話ではない。Claude Code と Codex の判定は変えない
    @Test func ignoresProcessesWithoutATerminal() {
        for (agent, arguments) in processes { #expect(!AgentWorkspace.isInteractive(agent, arguments: arguments, hasTerminal: false), "\(arguments)") }
        #expect(!AgentWorkspace.isInteractive(.hermes, arguments: ["hermes", "-p", "work", "gateway"], hasTerminal: false))
        #expect(AgentWorkspace.isInteractive(.claudeCode, arguments: ["claude"], hasTerminal: false))
        #expect(AgentWorkspace.isInteractive(.codex, arguments: ["codex"], hasTerminal: false))
    }

    /// 画面が Claude Code に見えても、端末の中で動いているのが別のエージェントだけなら、そのエージェントとする
    @Test func checksTheScreenAgainstTheProcesses() {
        func checked(_ running: [[String]], seen: [CodingAgent] = [.claudeCode]) -> [CodingAgent] {
            AgentWorkspace.checked(seen, against: running.map { AgentWorkspace.Running(arguments: $0) })
        }
        let shell = ["-zsh"]
        #expect(checked([shell, ["agy"]]) == [.antigravity])
        // 入力欄が Claude Code と似ていないエージェントは、別のタブで動いているだけなので数えない
        let similar: Set<CodingAgent> = [.copilot, .pi, .antigravity, .hermes]
        for (agent, arguments) in processes {
            #expect(checked([shell, arguments]) == (similar.contains(agent) ? [agent] : [.claudeCode]), "\(arguments)")
        }
        #expect(checked([shell, ["codex"]]) == [.claudeCode])
        #expect(checked([shell, ["agy"], ["agy", "--resume", "1"], ["codex"], ["opencode"]]) == [.antigravity])
        // Claude Code もいるとき、2 種類いるとき、見つからないとき、裏で動いているだけのとき
        for running in [[["claude"], ["agy"]], [["agy"], ["copilot"]], [shell], [], [["agy", "server"]]] {
            #expect(checked(running) == [.claudeCode], "\(running)")
        }
        #expect(AgentWorkspace.checked([.claudeCode], against: [.init(arguments: ["agy"], hasTerminal: false)]) == [.claudeCode])
        // SSH 先や tmux の中で動く Claude Code は、端末アプリの子孫に見つからない
        for other in [["ssh", "mercury"], ["tmux", "attach"], ["/opt/homebrew/bin/herdr"], ["docker", "exec", "-it", "box", "claude"],
                      ["kubectl", "-n", "dev", "exec", "-it", "pod", "--", "bash"], ["/usr/local/bin/docker", "compose", "run", "app"]] {
            #expect(checked([other, ["agy"]]) == [.claudeCode], "\(other)")
        }
        // コンテナの中に入らないコマンドは関係ない
        #expect(checked([["docker", "compose", "up"], ["agy"]]) == [.antigravity])
        // 画面から別のエージェントと分かっていれば変えない
        #expect(checked([["agy"]], seen: [.pi]) == [.pi])
        #expect(checked([["agy"]], seen: []) == [])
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
        // 別名でも呼べる
        for (agent, spoken, command) in [(CodingAgent.gemini, "コンパクト", "/compact"), (.gemini, "ユーセージ", "/usage"), (.gemini, "ニュー", "/new"),
                                         (.openCode, "クリア", "/clear"), (.openCode, "レジューム", "/resume"), (.cursor, "アンドゥ", "/undo"),
                                         (.cursor, "セッティングス", "/settings"), (.kiro, "エグジット", "/exit"), (.hermes, "リセット", "/reset")] {
            let target = AgentTarget(agents: [agent], commands: AgentWorkspace.builtInCommands(for: agent))
            #expect(target.slashCommand("スラッシュ " + spoken) == command, "\(agent) \(spoken)")
        }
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

    /// SSH 先のマシンに見立てたフォルダ。pgrep・readlink・cat を偽物にして、書いておいたプロセスを答えさせる
    private final class Machine {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("koebumi-machine-\(UUID().uuidString)").path
        var project: String { root + "/it's a project" }

        /// processes は、番号・端末の番号（なければ 0）・作業フォルダ・引数
        init(_ processes: [(pid: Int, tty: Int, directory: String, arguments: String)] = []) throws {
            try write("/bin/pgrep", """
            #!/bin/sh
            for pattern; do :; done
            while IFS='|' read -r pid tty cwd args; do
              if printf '%s\\n' "$args" | /usr/bin/grep -Eq -- "$pattern"; then echo "$pid"; fi
            done < "$HOME/processes"
            """)
            let find = #"p=${1#/proc/}; p=${p%%/*}; while IFS='|' read -r pid tty cwd args; do [ "$pid" = "$p" ] || continue"#
            try write("/bin/readlink", "#!/bin/sh\n\(find); printf '%s\\n' \"$cwd\"; done < \"$HOME/processes\"\n")
            try write("/bin/cat", "#!/bin/sh\ncase $1 in /proc/*) ;; *) exec /bin/cat \"$@\" ;; esac\n"
                      + "\(find); echo \"$pid (na) me) S 1 $pid $pid $tty -1 4194304\"; done < \"$HOME/processes\"\n")
            for name in ["pgrep", "readlink", "cat"] {
                try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root + "/bin/" + name)
            }
            try write("/processes", processes.map { "\($0.pid)|\($0.tty)|\($0.directory)|\($0.arguments)\n" }.joined())
        }

        deinit { try? FileManager.default.removeItem(atPath: root) }

        func write(_ path: String, _ text: String) throws {
            let url = URL(fileURLWithPath: path.hasPrefix(root) ? path : root + path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url)
        }

        func skill(_ folder: String, name: String? = nil, _ fields: String = "") throws {
            try write(folder + "/SKILL.md", "---\n" + (name.map { "name: \($0)\n" } ?? "") + "description: 例\n\(fields)---\n本文 name: body\n")
        }

        /// home は、書き出したパスのホームを置き換えるもの（この Mac にないパスにして、手元のリンクをたどっていないことを確かめる）
        func read(_ agent: CodingAgent, directory: String? = nil, shell: String = "/bin/sh", home: String? = nil) throws -> RemoteFiles {
            var output = try self.output(agent, directory: directory, shell: shell)
            if let home {
                let text = String(decoding: output, as: UTF8.self)
                output = Data(text.replacingOccurrences(of: "/private" + root, with: home).replacingOccurrences(of: root, with: home).utf8)
            }
            return try #require(RemoteFiles.parse(output))
        }

        /// SSH 先から届く、そのままの出力
        func output(_ agent: CodingAgent, directory: String? = nil, shell: String = "/bin/sh", homeSuffix: String = "") throws -> Data {
            try #require(Subprocess.run("/usr/bin/env", ["-i", "HOME=" + root + homeSuffix, "PATH=\(root)/bin:/usr/bin:/bin", shell, "-s"],
                                        input: Data(RemoteFiles.script(for: agent, directory: directory).utf8), timeout: 5))
        }
    }

    /// 話している相手のプロセスから作業フォルダを探す。ほかのエージェントのフォルダは使わない
    @Test func findsTheRemoteDirectoryOfTheAgentItself() throws {
        let agents: [(CodingAgent, String)] = [
            (.claudeCode, "claude --resume"), (.codex, "/usr/lib/codex/codex"), (.gemini, "node --max-old-space-size=8192 /usr/bin/gemini"),
            (.openCode, "/home/me/.opencode/bin/opencode --agent debug"), (.copilot, "node /usr/bin/copilot"), (.pi, "pi "),
            (.cursor, "/home/me/.local/bin/agent --use-system-ca /home/me/.local/share/cursor-agent/versions/1/index.js"),
            (.antigravity, "agy"), (.kiro, "kiro-cli-chat chat"), (.hermes, "/usr/bin/python3 /home/me/.local/bin/hermes -p work chat"),
        ]
        let processes = agents.enumerated().map { i, item in (pid: 100 + i, tty: 34816, directory: "/work/\(item.0)", arguments: item.1) }
        let machine = try Machine(processes)
        for (agent, _) in agents { #expect(try machine.read(agent).directory == "/work/\(agent)", "\(agent)") }
        // Claude Code だけが動いていれば、ほかのエージェントの作業フォルダは分からない
        let claude = try Machine(Array(processes.prefix(1)))
        for (agent, _) in agents.dropFirst() { #expect(try claude.read(agent).directory == nil, "\(agent)") }
        // herdr に聞いた作業フォルダがあれば、それを使う
        #expect(try machine.read(.pi, directory: "/work/other").directory == "/work/other")
    }

    /// 裏で動くプロセスと、会話の画面を出さないプロセスは数えない
    @Test func ignoresRemoteProcessesWithoutAConversation() throws {
        let hermes = #"python3 -P -c import os, site, sys; sys.argv[0]='hermes'; from hermes_cli.main import main; sys.exit(main())"#
        let machine = try Machine([
            (1, 34816, "/work/app", "opencode"), (2, 34816, "/work/a", "opencode serve"), (3, 0, "/work/b", "opencode"),
            (4, 34816, "/work/app", "pi"), (5, 34816, "/work/a", "pi --mode rpc"), (6, 34816, "/work/a", "node /usr/bin/pi -p hello"),
            (7, 34816, "/work/app", hermes), (8, 34816, "/work/a", hermes + " gateway run"), (9, 34816, "/work/a", "hermes -z hello"),
            (10, 34816, "/work/app", "codex"), (11, 34816, "/work/a", "codex app-server"),
            (12, 34816, "/work/app", "agy"), (13, 34816, "/work/b", "agy --resume 1"),
        ])
        for agent in [CodingAgent.openCode, .pi, .hermes, .codex] { #expect(try machine.read(agent).directory == "/work/app", "\(agent)") }
        // 別々のフォルダで 2 つ動いていれば、どちらか分からない
        #expect(try machine.read(.antigravity).directory == nil)
    }

    /// この Mac と同じ決まりで、SSH 先の SKILL.md からスキルの名前を読む
    @Test(arguments: ["/bin/sh", "/bin/dash"]) func readsSkillsOverSSH(shell: String) throws {
        let machine = try Machine(), project = machine.project
        // Hermes は分類のフォルダに分けて入れる
        try machine.skill("/.hermes/skills/devops/deploy-app", name: "Deploy App")
        try machine.skill("/.hermes/skills/research/papers/arxiv")
        try machine.write("/.hermes/skills/devops/DESCRIPTION.md", "分類の説明")
        try machine.skill("/.hermes/skills/node_modules/dep")
        // 名前を SKILL.md から読むもの、利用者が呼べないもの、名前のないもの
        try machine.skill("/.agents/skills/folder-name", name: "\"field-name\"")
        try machine.skill("/.agents/skills/hidden", name: "hidden", "user-invocable: false\n")
        try machine.skill("/.agents/skills/no-name")
        try machine.write("/.agents/skills/windows/SKILL.md", "---\r\nname: windows\r\ndescription: 例\r\n---\r\n")
        try machine.write("/.agents/skills/long/SKILL.md", "---\nname: long\ndescription: |\n" + String(repeating: "  長い説明。\n", count: 3000) + "---\n")
        try machine.write("/.agents/skills/forged/SKILL.md", "---\nname: forged\ndescription: 例\u{3}\n\u{4}/x\n\u{2}/evil\n---\n")
        // 作業フォルダより上にある、リポジトリのスキル
        try machine.write(project + "/.git/HEAD", "ref")
        try machine.skill(project + "/.agents/skills/in-repository", name: "in-repository")
        try machine.skill(project + "/app/.agents/skills/in-app", name: "in-app")
        try machine.skill("/outside/.agents/skills/unrelated", name: "unrelated")
        // 同じスキルへのリンク
        try FileManager.default.createDirectory(atPath: machine.root + "/.codex/skills", withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: machine.root + "/.codex/skills/folder-name", withDestinationPath: machine.root + "/.agents/skills/folder-name")
        try machine.skill("/.codex/skills/.system/imagegen", name: "imagegen")
        try machine.skill("/.codex/skills/disabled", name: "disabled")
        try machine.write("/.codex/config.toml", "token = \"secret\"\n[[skills.config]]\nname = \"disabled\"\nenabled = false\n[mcp]\nkey = \"secret\"\n")

        func names(_ agent: CodingAgent, _ directory: String?) throws -> [String] {
            let files = try machine.read(agent, directory: directory, shell: shell)
            #expect(files.home == machine.root && files.directory == directory)
            let builtIn = Set(AgentWorkspace.builtInCommands(for: agent))
            return AgentWorkspace.commands(for: agent, directory: files.directory, in: files).filter { !builtIn.contains($0) }.sorted()
        }
        let found = try (hermes: names(.hermes, nil), gemini: names(.gemini, nil), copilot: names(.copilot, project + "/app"),
                         codex: names(.codex, project + "/app"))
        #expect(found.hermes == ["arxiv", "deploy-app"])
        #expect(found.gemini == ["field-name", "forged", "hidden", "long", "windows"])
        #expect(found.copilot == ["field-name", "forged", "in-app", "in-repository", "long", "windows"])
        #expect(found.codex == ["field-name", "forged", "hidden", "imagegen", "in-app", "in-repository", "long", "no-name", "windows"])
        // SSH 先の設定は、スキルを切る項目だけを読む
        let config = try machine.read(.codex).read(machine.root + "/.codex/config.toml").map { String(decoding: $0, as: UTF8.self) }
        #expect(config?.contains("disabled") == true && config?.contains("secret") == false)
    }

    /// 使い捨てのホームを、この Mac のファイルとして読む
    private struct Local: CommandFiles {
        let home: String
        func list(_ path: String) -> [String] { LocalFiles().list(path) }
        func read(_ path: String) -> Data? { LocalFiles().read(path) }
    }

    /// よそから取ってきたリポジトリに、大きすぎるファイルやデバイスへのリンクがあっても、読み込まない
    @Test func doesNotReadHugeFiles() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("koebumi-huge-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        // 中身を書かずに、大きさだけを決める
        func file(_ name: String, size: Int) throws -> String {
            let path = folder.appendingPathComponent(name).path
            #expect(FileManager.default.createFile(atPath: path, contents: nil))
            #expect(truncate(path, off_t(size)) == 0)
            return path
        }
        let huge = try file("huge", size: LocalFiles.sizeLimit + 1), link = folder.appendingPathComponent("link").path
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: huge)
        let pipe = folder.appendingPathComponent("pipe").path
        #expect(mkfifo(pipe, 0o600) == 0)
        for path in [huge, link, pipe, "/dev/zero", folder.path] { #expect(LocalFiles().read(path) == nil, "\(path)") }
        #expect(LocalFiles().read(try file("limit", size: LocalFiles.sizeLimit))?.count == LocalFiles.sizeLimit)
        #expect(LocalFiles().read(try file("empty", size: 0)) == Data())
    }

    /// 同じフォルダを、この Mac のファイルとして読んでも、SSH 先でスクリプトを流して読んでも、同じ一覧になる。
    /// 違ってよいのは、SSH 先では 10 段より深いフォルダを探さないことだけ（3 秒の時間切れに収めるため）
    @Test(arguments: ["/bin/sh", "/bin/dash", "/bin/ksh"]) func remoteSkillsMatchLocalOnes(shell: String) throws {
        let agents: [CodingAgent] = [.codex, .gemini, .openCode, .cursor, .copilot, .pi, .antigravity, .hermes, .kiro, .fx]
        let machine = try Machine(), project = machine.project, plain = machine.root + "/plain"
        func link(_ path: String, _ target: String) throws {
            let path = path.hasPrefix(machine.root) ? path : machine.root + path
            try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(atPath: path, withDestinationPath: target)
        }
        try machine.write(project + "/.git/HEAD", "ref")
        try machine.write("/plain/app/README.md", "リポジトリではない")

        // どのエージェントも読む場所に、形の違うスキルを置く。Hermes は ~/.agents を読まないので、自分のフォルダにも置く
        for root in ["/.agents/skills", "/.hermes/skills"] {
            let id = root.contains("hermes") ? "h" : "a"
            func skill(_ path: String, _ name: String, _ fields: String = "") throws { try machine.skill(root + path, name: "\(name)-\(id)", fields) }
            // 1: まとめたフォルダの中を指すリンクと、上のフォルダへ戻るリンク
            try skill("/pack/zeta", "zeta")
            try link(root + "/zeta", "pack/zeta")
            try link(root + "/aaa-loop", ".")
            try link(root + "/pack/loop", "..")
            // 2: 同じスキルを指す、名前の違うリンク。SKILL.md だけがリンクのもの
            try skill("/../store/twin", "twin")
            try link(root + "/twin-one", "../store/twin")
            try link(root + "/twin-two", "../store/twin")
            try link(root + "/file-one/SKILL.md", "../../store/twin/SKILL.md")
            // 4: 分類のフォルダ、深いフォルダ、隠しフォルダ、除くフォルダ、スキルの中のスキル
            for depth in [2, 4, 5, 6, 7, 9, 10] {
                try skill("/" + (1..<depth).map { "d\($0)" }.joined(separator: "/") + "/deep\(depth)", "deep\(depth)")
            }
            try skill("/.dot/hidden", "hidden")
            try skill("/.dotted", "dotted")
            try skill("/node_modules/dep", "dep")
            try skill("/node_modules", "modules")
            try skill("/.venv/lib", "venv")
            try skill("/outer", "outer")
            try skill("/outer/inner", "inner")
            try skill("/outer/references/reference", "reference")
            try skill("/outer/1references/first", "first")
            // 7: 読めない SKILL.md と、その中のフォルダ。SKILL.md という名前のフォルダ
            try skill("/locked", "locked")
            try skill("/locked/below", "below")
            try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: machine.root + root + "/locked/SKILL.md")
            try machine.write(root + "/folder/SKILL.md/x", "")
            // 名前と、先頭の項目の書き方
            try skill("/with space", "with space")
            try skill("/it's [a] $HOME *", "symbols")
            try machine.skill(root + "/no-name-\(id)")
            try machine.skill(root + "/日本語のスキル", name: "日本語-\(id)")
            try skill("/uninvocable", "uninvocable", "user-invocable: false\n")
            try skill("/no-slash", "no-slash", "disable-slash-command: true\n")
            try machine.write(root + "/crlf/SKILL.md", "---\r\nname: crlf-\(id)\r\ndescription: 例\r\n---\r\n")
            try machine.write(root + "/unclosed/SKILL.md", "---\nname: unclosed-\(id)\ndescription: 例\n" + String(repeating: "本文\n", count: 100))
            try machine.write(root + "/no-header/SKILL.md", "name: no-header\n")
            try machine.write(root + "/empty/SKILL.md", "")
            try skill("/long", "long", "note: |\n" + String(repeating: "  長い。\n", count: 100))
            // 長い説明を途中で切っても、閉じる引用符は残す。制御文字があるものは、fx が使わない
            for (name, quote) in [("double", "\""), ("single", "'")] {
                try machine.write("\(root)/\(name)/SKILL.md", "---\nname: \(name)-\(id)\ndescription: \(quote)\(String(repeating: "長い", count: 900))\(quote)\n---\n")
            }
            try machine.write(root + "/control/SKILL.md", "---\nname: control-\(id)\ndescription: a\u{2}b\n---\n")
            // 引用符のない長い説明の後ろに「: 」があると、Cursor と Pi は読めない
            try machine.write(root + "/colon/SKILL.md", "---\nname: colon-\(id)\ndescription: \(String(repeating: "x", count: 900)) use: this\n---\n")
        }
        // Cursor は、外を指すリンクの中は探さない。ほかの場所から見て中にあるものは探す
        try machine.skill("/src/outside/deep/skill", name: "outside-deep")
        try machine.skill("/src/outside", name: "outside")
        try link("/.agents/skills/outside", "../../src/outside")
        try link("/.cursor/skills/to-agents", "../../.agents/skills/d1")
        // フォルダごとリンクにしたもの
        try link("/.claude/skills", "../.agents/skills")
        // 3: プラグインの形のフォルダ。中のスキル、外を指すリンク、名前が空のもの、読めない plugin.json
        try machine.write("/.agents/skills/plug/.codex-plugin/plugin.json", #"{"author": {"name": "nobody"}, "name": "acme"}"#)
        try machine.skill("/.agents/skills/plug", name: "plug")
        try machine.write("/src/kit/.codex-plugin/plugin.json", "{\r\n  \"name\": \"kit\"\r\n}\r\n")
        try machine.skill("/src/kit/skills/x", name: "x")
        try link("/.agents/skills/x", machine.root + "/src/kit/skills/x")
        try link("/.agents/skills/file-link/SKILL.md", machine.root + "/src/kit/skills/x/SKILL.md")
        try machine.write("/src/blank/.cursor-plugin/plugin.json", #"{"name": " "}"#)
        try machine.write("/src/blank/skills/y/.claude-plugin/plugin.json", "{")
        try machine.skill("/src/blank/skills/y", name: "y")
        try link("/.codex/skills/y", "../../src/blank/skills/y")
        try machine.skill("/.codex/skills/.system/imagegen", name: "imagegen")
        // 6: 改行が CRLF の config.toml
        try machine.skill("/.codex/skills/off-one", name: "off-one")
        try machine.skill("/.codex/skills/off-two", name: "off-two")
        try machine.write("/.codex/config.toml", "[[skills.config]]\r\nname = \"off-one\"\r\nenabled = false\r\n\r\n"
                          + "[[skills.config]]\r\npath = \"\(machine.root)/.codex/skills/off-two/SKILL.md\"\r\nenabled = false\r\n[mcp]\r\nkey = \"secret\"\r\n")
        // それぞれのエージェントのフォルダと、作業フォルダ、その上のフォルダ、リポジトリの外、リポジトリでない場所
        for (i, agent) in agents.enumerated() {
            let folders = AgentSkills.folders(for: agent, home: "", directory: nil) + AgentSkills.folders(for: agent, home: "", directory: "").filter { !$0.hasPrefix("/.hermes") }
            for base in [machine.root, project, project + "/app", project + "/app/sub", plain, plain + "/app"] {
                for (j, folder) in Set(folders).sorted().enumerated() where !(base == machine.root && folder == "/.claude/skills") {
                    let id = "\((base as NSString).lastPathComponent.filter(\.isLetter).lowercased().prefix(4))-\(base == plain + "/app" ? "p" : "")\(i)-\(j)"
                    try machine.skill("\(base)\(folder)/own-\(id)", name: "own-\(id)")
                    try machine.skill("\(base)\(folder)/group/nested-\(id)", name: "nested-\(id)")
                }
            }
        }

        for agent in agents {
            for directory in [nil, project, project + "/app/sub", plain + "/app", machine.root, machine.root + "/.agents/skills"] {
                let files = try machine.read(agent, directory: directory, shell: shell, home: "/ssh/me")
                let local = AgentSkills.names(for: agent, directory: directory, in: Local(home: machine.root))
                let remote = AgentSkills.names(for: agent, directory: files.directory, in: files)
                #expect(Set(local).subtracting(remote).sorted() == [], "\(agent) \(directory ?? "")：SSH 先で足りない")
                #expect(Set(remote).subtracting(local).sorted() == [], "\(agent) \(directory ?? "")：SSH 先で余計")
                #expect(local.count > 5, "\(agent)")
            }
        }
        // 比べる相手がどちらも空では意味がないので、手元の名前も確かめる
        func local(_ agent: CodingAgent) -> Set<String> { Set(AgentSkills.names(for: agent, directory: nil, in: Local(home: machine.root))) }
        #expect(local(.gemini).isSuperset(of: ["zeta-a", "twin-a", "crlf-a"]) && local(.gemini).isDisjoint(with: ["locked-a", "unclosed-a", "deep2-a"]))
        #expect(local(.codex).isSuperset(of: ["zeta-a", "twin-a", "acme:plug", "kit:x", "blank:y", "imagegen"]))
        #expect(local(.codex).isDisjoint(with: ["off-one", "off-two", "plug", "x"]) && local(.codex).contains("modules-a"))
        #expect(local(.fx).isSuperset(of: ["zeta-a", "double-a", "single-a"]) && local(.fx).isDisjoint(with: ["control-a", "locked-a"]))
        #expect(local(.cursor).isSuperset(of: ["deep10", "hidden", "inner", "outside"]) && local(.cursor).isDisjoint(with: ["skill", "colon", "locked"]))
        #expect(local(.openCode).isSuperset(of: ["deep6", "twin-one"]) && local(.pi).isSuperset(of: ["deep10-a", "outside"]))
        #expect(local(.hermes).isSuperset(of: ["deep10-h", "hidden-h", "inner-h", "first-h", "with-space-h"]))
        #expect(local(.hermes).isDisjoint(with: ["venv-h", "reference-h", "dep-h", "locked-h"]))

        // 違いが残るもの
        for depth in [11, 12] { try machine.skill("/.hermes/skills/" + (1..<depth).map { "e\($0)" }.joined(separator: "/") + "/very\(depth)", name: "very\(depth)") }
        #expect(local(.hermes).isSuperset(of: ["very11", "very12"]))
        #expect(Set(AgentSkills.names(for: .hermes, directory: nil, in: try machine.read(.hermes, shell: shell))).isDisjoint(with: ["very11", "very12"]))
    }

    /// 「/」で始まらない作業フォルダは、どこから見たものか分からないので使わない。「~」はホームに直す
    @Test(arguments: ["/bin/sh", "/bin/dash"]) func ignoresRelativeRemoteDirectories(shell: String) throws {
        let machine = try Machine()
        try machine.skill("/work/.agents/skills/here", name: "here")
        for (directory, expected) in [("work/app", nil), (".", nil), ("~", ""), ("~/work", "/work"), (machine.root + "/work/../work//", "/work")] as [(String, String?)] {
            for agent in [CodingAgent.codex, .pi, .claudeCode] {
                #expect(try machine.read(agent, directory: directory, shell: shell).directory == expected.map { machine.root + $0 }, "\(directory)")
            }
        }
        #expect(AgentSkills.names(for: .pi, directory: machine.root + "/work", in: try machine.read(.pi, directory: "~/work", shell: shell)) == ["here"])
    }

    /// 作業フォルダは、よそから取ってきたリポジトリのこともある。中のリンクで、スキルと関係のないファイルの中身を持ち出させない
    @Test(arguments: ["/bin/sh", "/bin/dash"]) func keepsOtherFilesOnTheRemote(shell: String) throws {
        let machine = try Machine(), project = machine.project, fm = FileManager.default
        try machine.write("/secret.txt", "token = SECRET\n")
        try machine.write("/auth.json", #"{"token": "SECRET", "list": [{"name": "SECRET"}], "name": "acme"}"#)
        // 出力の区切りを偽る名前のフォルダ
        for (folder, target) in [(".agents", "/evil\n\u{4}\(machine.root)/secret.txt"), (".gemini", "/evil\n\(machine.root)")] {
            try fm.createDirectory(atPath: machine.root + target, withIntermediateDirectories: true)
            try fm.createDirectory(atPath: "\(project)/\(folder)", withIntermediateDirectories: true)
            try fm.createSymbolicLink(atPath: "\(project)/\(folder)/skills", withDestinationPath: machine.root + target)
        }
        // ほかの設定へのリンクになっている plugin.json。名前だけを読む
        for (name, target) in [("toml", "/secret.txt"), ("json", "/auth.json")] {
            try machine.skill("/.agents/skills/\(name)", name: "x")
            try fm.createDirectory(atPath: machine.root + "/.agents/skills/\(name)/.codex-plugin", withIntermediateDirectories: true)
            try fm.createSymbolicLink(atPath: machine.root + "/.agents/skills/\(name)/.codex-plugin/plugin.json", withDestinationPath: machine.root + target)
        }
        for agent in [CodingAgent.codex, .gemini, .pi] {
            let output = try machine.output(agent, directory: project, shell: shell)
            #expect(!String(decoding: output, as: UTF8.self).contains("SECRET"), "\(agent)")
        }
        #expect(AgentSkills.names(for: .codex, directory: nil, in: try machine.read(.codex, shell: shell)) == ["acme:x", "x"])
    }

    /// git の index を書き換えない（同時に動いているエージェントの git と、ロックがぶつかる）
    @Test func leavesTheRemoteRepositoryAlone() throws {
        let machine = try Machine(), project = machine.project
        try machine.write(project + "/a.txt", "a")
        func git(_ arguments: String...) { _ = Subprocess.run("/usr/bin/git", ["-C", project] + arguments, timeout: 10) }
        git("init", "-q")
        git("add", "a.txt")
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_000_000)], ofItemAtPath: project + "/a.txt")
        let index = URL(fileURLWithPath: project + "/.git/index"), before = try Data(contentsOf: index)
        #expect(try machine.read(.gemini, directory: project).folders[":git-files"] == ["a.txt"])
        #expect(try Data(contentsOf: index) == before)
    }

    /// ログインの設定が改行のない文字（端末の題名など）を出しても、ホームと作業フォルダを取り違えない。HOME の最後に「/」があってもリンクをたどる
    @Test(arguments: ["/bin/sh", "/bin/dash"]) func readsOutputAfterLoginMessages(shell: String) throws {
        let machine = try Machine()
        try machine.skill("/store/linked", name: "linked")
        try FileManager.default.createDirectory(atPath: machine.root + "/.agents", withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: machine.root + "/.agents/skills", withDestinationPath: "../store")
        for agent in [CodingAgent.gemini, .claudeCode] {
            let output = Data("\u{1B}]0;me@box\u{7}".utf8) + (try machine.output(agent, directory: machine.root + "/store", shell: shell, homeSuffix: "/"))
            let files = try #require(RemoteFiles.parse(output))
            #expect(files.home == machine.root + "/" && files.directory == machine.root + "/store", "\(agent)")
            if agent == .gemini { #expect(AgentSkills.names(for: agent, directory: nil, in: files) == ["linked"]) }
        }
    }

    /// SSH 先のパスに、この Mac のリンク（/home・/tmp など）を当てはめない
    @Test func resolvesRemoteLinksFromTheListing() throws {
        let output = "\u{2}/home/me\n\u{2}\n\u{5}/home/me/.agents/skills\u{6}/tmp/store\n\u{1}/tmp/store\na/\n\u{5}/tmp/store/a\u{6}/var/x\n\u{4}/var/x/SKILL.md\n---\nname: a\n---\n\u{3}\n"
        let files = try #require(RemoteFiles.parse(Data(output.utf8)))
        #expect(files.resolved("/home/me/.agents/skills/a/b") == "/var/x/b")
        #expect(files.resolved("/tmp/other") == "/tmp/other")
        #expect(files.list("/home/me/.agents/skills") == ["a/"])
        #expect(AgentSkills.codex(directory: nil, in: files) == ["a"])
    }

    /// 遅いディスクでは、2 秒たったところまでに見つけたスキルを使う（date を、呼ぶたびに 1 秒進む偽物にする）
    @Test func returnsWhatItFoundOnSlowDisks() throws {
        let machine = try Machine()
        try machine.write("/bin/date", "#!/bin/sh\necho x >> \"$HOME/ticks\"; wc -l < \"$HOME/ticks\"\n")
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: machine.root + "/bin/date")
        for i in 100..<400 { try machine.skill("/.gemini/skills/s\(i)", name: "s\(i)") }
        #expect(AgentSkills.names(for: .gemini, directory: nil, in: try machine.read(.gemini)) == (100..<199).map { "s\($0)" })
    }

    /// 1 回に読む量には上限がある
    @Test func limitsHowMuchItReadsOverSSH() throws {
        let machine = try Machine()
        for i in 0..<600 { try machine.skill("/.hermes/skills/s\(i)", name: "s\(i)", "note: " + String(repeating: "x", count: 5000) + "\n") }
        let output = try #require(Subprocess.run("/usr/bin/env", ["-i", "HOME=" + machine.root, "PATH=\(machine.root)/bin:/usr/bin:/bin", "/bin/sh", "-s"],
                                                 input: Data(RemoteFiles.script(for: .hermes, directory: nil).utf8), timeout: 5))
        #expect(output.count < 400_000)
        #expect(AgentSkills.names(for: .hermes, directory: nil, in: try #require(RemoteFiles.parse(output))).count > 300)
        // 長い説明を引用符で囲んだスキルが多くても、fx の一覧から消えない
        for i in 0..<450 { try machine.write("/.fx/skills/f\(i)/SKILL.md", "---\nname: f\(i)\ndescription: \"\(String(repeating: "x", count: 600))\"\n---\n") }
        #expect(AgentSkills.names(for: .fx, directory: nil, in: try machine.read(.fx)).count == 450)
    }
}
