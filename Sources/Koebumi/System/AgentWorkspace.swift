import Darwin
import Foundation

/// 入力先のエージェントと、その作業フォルダ・使えるスラッシュコマンド
struct AgentTarget: Equatable {
    var agents: [CodingAgent] = []
    /// この Mac の作業フォルダ（見つからなければ nil）。そのフォルダの .claude にある自作のコマンドを探す
    var directory: String?
    /// SSH 先で動いていれば、そのマシン。この Mac か SSH 先か分からないときは、両方のコマンドを使う
    var hosts: [RemoteHost] = []
    /// この Mac で動いているか。SSH 先で動いているときだけ false（どちらか分からなければ true）
    var runsHere = true
    /// 声で入力できるスラッシュコマンド（「/」なし）
    var commands: [String] = []
    /// commands のうち、「/名前」とは違う形で入力するもの（yomiyasu → $yomiyasu）
    var typedForms: [String: String] = [:]
    /// herdr で選んでいる、Claude Code の区画
    var herdrPane: String?
    /// 作業フォルダのファイル。話したファイル名を、この表記に直す
    var files = ProjectFiles()

    /// 話した内容がスラッシュコマンドなら、入力する文字列
    func slashCommand(_ raw: String) -> String? {
        AgentInput.slashCommand(raw, commands: commands, common: agents == [.t3Code] ? T3Code.commands : []).map(typed)
    }

    /// 入力する形にしたコマンド（/yomiyasu。「$」で呼ぶスキルなら $yomiyasu）
    func typed(_ command: String) -> String { typedForms[String(command.dropFirst())] ?? command }
}

/// 前面の端末で、どのエージェントにどのフォルダで話しかけているかを調べる。録音と並行して呼ぶ
enum AgentWorkspace {
    static func locate(pid: pid_t, windowTitle: String?) -> AgentTarget {
        let start = Date()
        let target = find(pid: pid, windowTitle: windowTitle)
        // どの方法で何を取れたか（うまくいかなかったときに原因を追えるように。フォルダの名前や画面の文字は残さない）
        NSLog("Koebumi: agent=\(target.agents.map(\.name)) directory=\(target.directory != nil) hosts=\(target.hosts.count) "
              + "commands=\(target.commands.count) files=\(target.files.paths.count) ms=\(Int(Date().timeIntervalSince(start) * 1000))")
        return target
    }

    private static func find(pid: pid_t, windowTitle: String?) -> AgentTarget {
        var target = AgentTarget()
        var local = true
        if let pane = Herdr.focusedPane(windowTitle: windowTitle) {
            // herdr はどの区画を選んでいるかを知っているので、画面の文字より確か（左右に分けたシェルの区画も見分けられる）
            target.agents = pane.agent.map { [$0] } ?? []
            if pane.agent == .claudeCode { target.herdrPane = pane.id }
            if let remote = pane.remote {
                target.runsHere = false
                target.hosts = [RemoteHost(arguments: remote, directory: pane.directory)]
                local = false
            } else if pane.agent != nil {
                target.directory = pane.directory
            }
        } else {
            target.agents = CodingAgent.readScreen(pid: pid).map(CodingAgent.detect) ?? []
            guard target.agents.count == 1 else { return target }
            if let machine = Herdr.remoteMachine(windowTitle) {
                // herdr が SSH 先の区画を答えなかった
                target.hosts = [RemoteHost(arguments: [machine])]
                local = false
            } else {
                let running = terminalProcesses(pid)
                target.agents = checked(target.agents, against: running)
                // 端末から ssh でつないでいれば、SSH 先で動いているエージェントかもしれない
                target.hosts = unique(running.compactMap { SSH.connection($0.arguments) }).map { RemoteHost(arguments: $0) }
                local = target.hosts.isEmpty || running.contains { isInteractive(target.agents[0], $0) }
            }
            target.runsHere = local
            if local { target.directory = localDirectory(of: target.agents[0]) }
        }
        guard target.agents.count == 1 else { return target }
        let agent = target.agents[0]
        // SSH 先の自作のコマンドは ssh で読む（読めなければ組み込みのものだけ）
        var names = local ? commands(for: agent, directory: target.directory) : builtInCommands(for: agent)
        let remote = target.hosts.compactMap { RemoteFiles.read($0, for: agent) }
        for files in remote { names += commands(for: agent, directory: files.directory, in: files) }
        target.commands = unique(names)
        target.typedForms = typedForms(for: agent, commands: target.commands)
        // SSH 先のファイルは、コマンドと同じ接続で読んだもの
        if local, let directory = target.directory { target.files = ProjectFiles.read(directory: directory) }
        for files in remote where target.files.paths.isEmpty { target.files = files.projectFiles }
        return target
    }

    /// herdr の区画に許可の確認が出ているか。区画の文字を読めなければ nil。
    /// 区画だけを読むので、画面を区画に分けたり、確認がいちばん下にあるかを見たりしない
    static func asksPermission(inHerdrPane pane: String, windowTitle: String?) -> Bool? {
        Herdr.visibleText(of: pane, windowTitle: windowTitle)
            .map { CodingAgent.showsPermissionPrompt(in: $0.components(separatedBy: "\n"), atBottom: false) }
    }

    static func unique<T: Hashable>(_ items: [T]) -> [T] {
        var seen = Set<T>()
        return items.filter { seen.insert($0).inserted }
    }

    // MARK: - スラッシュコマンド

    static func builtInCommands(for agent: CodingAgent) -> [String] {
        switch agent {
        case .claudeCode:
            // Claude Code 2.1 の実行ファイルにあるコマンドのうち、人が使うもの
            return ["add-dir", "agents", "branch", "btw", "clear", "color", "compact", "config", "context", "copy", "diff", "doctor",
                    "effort", "exit", "export", "fast", "feedback", "fork", "goal", "help", "hooks", "ide", "init", "insights",
                    "keybindings", "login", "logout", "loops", "mcp", "memory", "model", "permissions", "plan", "plugin", "recap",
                    "reload-plugins", "reload-skills", "rename", "restart", "resume", "rewind", "security-review", "session", "skills",
                    "status", "statusline", "stop", "tasks", "terminal-setup", "theme", "todos", "ultraplan", "ultrareview", "usage",
                    "voice", "workflows",
                    // 最初から入っているスキル
                    "simplify", "loop", "schedule", "run", "claude-api", "update-config", "keybindings-help", "fewer-permission-prompts"]
        case .codex:
            return ["approvals", "clear", "compact", "diff", "exit", "feedback", "fork", "init", "logout", "mcp", "mention", "model",
                    "new", "permissions", "plan", "quit", "rename", "resume", "review", "skills", "status", "theme"]
        // ここから下は、それぞれの実行ファイルか公式の文書にあるコマンドのうち、人が使うもの
        case .gemini:  // 0.65.0
            return ["about", "agents", "auth", "bug", "chat", "clear", "commands", "compress", "copy", "directory", "docs", "editor",
                    "exit", "extensions", "footer", "help", "hooks", "ide", "init", "mcp", "memory", "model", "permissions", "plan", "policies",
                    "privacy", "quit", "restore", "resume", "rewind", "settings", "setup-github", "skills", "stats", "tasks",
                    "terminal-setup", "theme", "tools", "upgrade", "vim",
                    // 別名
                    "background", "compact", "dir", "new", "statusline", "summarize", "usage"]
        case .openCode:  // 1.19.6
            return ["agents", "compact", "connect", "copy", "diff", "editor", "exit", "export", "fork", "help", "init", "mcps", "models",
                    "move", "new", "redo", "rename", "review", "sessions", "skills", "status", "themes", "thinking", "timeline",
                    "timestamps", "undo", "variants",
                    // 別名
                    "clear", "continue", "quit", "resume", "summarize"]
        case .cursor:  // 2026.05.27
            return ["about", "ask", "auto-run", "btw", "changes", "clear", "commit", "compress", "config", "context", "copy", "debug", "exit",
                    "feedback", "help", "jobs", "logout", "max-mode", "mcp", "model", "new", "plan", "plugin", "quit", "rename", "resume",
                    "rewind", "sandbox", "setup-terminal", "shell", "skills", "usage", "vim",
                    // 別名
                    "account", "continue", "history", "new-chat", "preferences", "restore", "settings", "undo", "whoami"]
        case .copilot:  // 1.0.32
            return ["add-dir", "agent", "allow-all", "ask", "changelog", "chronicle", "clear", "compact", "context", "copy", "cwd", "delegate",
                    "diagnose", "diff", "env", "exit", "experimental", "extensions", "feedback", "fleet", "help", "ide", "init",
                    "instructions", "keep-alive", "list-dirs", "login", "logout", "lsp", "mcp", "model", "new", "plan", "plugin", "pr", "quit",
                    "remote", "rename", "research", "reset-allowed-tools", "restart", "resume", "review", "rewind", "sandbox", "session",
                    "share", "skills", "statusline", "tasks", "terminal-setup", "theme", "undo", "update", "usage", "user", "version", "yolo",
                    // 別名
                    "cd", "extension", "footer", "models"]
        case .pi:  // 1.11.0
            return ["bug", "changelog", "clone", "compact", "copy", "export", "fork", "hotkeys", "import", "login", "logout", "mcp", "model",
                    "name", "new", "quit", "reload", "resume", "scoped-models", "session", "settings", "share", "thinking", "tree", "trust"]
        case .antigravity:  // 公式の文書（2026-12-24）
            return ["add-dir", "agents", "agy-customizations", "antigravity-guide", "artifact", "boost", "branch", "browser", "btw",
                    "changelog", "clear", "compact", "config", "context", "copy", "credentials", "credits", "detach", "diff", "effort", "exit",
                    "feedback", "fork", "goal", "grill-me", "help", "hooks", "keybindings", "learn", "logout", "mcp", "model", "new", "open",
                    "permissions", "plan", "plugin", "projects", "quit", "quota", "remote-control", "rename", "resume", "rewind",
                    "run-workflow", "schedule", "settings", "skills", "statusline", "swarm", "tasks", "teamwork", "theme", "thinking",
                    "title", "undo", "usage", "voice",
                    // 別名
                    "conversation", "creds", "plugins", "switch"]
        case .kiro:  // 公式の文書（2026-12-24）
            return ["agent", "autonomous", "changelog", "chat", "checkpoint", "clear", "code", "compact", "config", "context", "copy",
                    "diagram", "editor", "effort", "experiment", "fullscreen", "goal", "guide", "help", "hooks", "issue", "knowledge", "load",
                    "logdump", "mcp", "model", "paste", "permissions", "plan", "powers", "prompts", "quit", "recap", "reply", "review",
                    "rewind", "sandbox", "save", "session-id", "sessions", "settings", "spawn", "spec", "tangent", "theme", "title", "todos",
                    "tools", "transcript", "upgrade-agent", "usage", "workflow",
                    // 別名
                    "exit"]
        case .hermes:  // 1.0.4
            return ["agents", "approvals", "backup", "bg", "billing", "blueprint", "branch", "browser", "btw", "bundles", "busy", "clear",
                    "compact", "compress", "config", "context", "copy", "cron", "curator", "debug", "diff", "exit", "fast", "fork", "goal",
                    "handoff", "help", "history", "image", "init", "insights", "journey", "kanban", "learn", "login", "loop", "mcp", "memory",
                    "moa", "model", "new", "palette", "paste", "personality", "pet", "plan", "platforms", "plugins", "profile", "prompt",
                    "queue", "quit", "reasoning", "redraw", "refine", "reload", "resume", "retry", "review", "rewind", "rollback", "save",
                    "skills", "skin", "status", "statusbar", "steer", "stop", "suggestions", "tasks", "timestamps", "title", "tools",
                    "toolsets", "undo", "update", "usage", "verbose", "version", "voice", "wake", "worktree", "yolo",
                    // 別名
                    "compose", "learning", "memory-graph", "reset", "suggest"]
        case .muse, .fx:
            return []
        case .t3Code:
            return T3Code.commands
        }
    }

    /// 組み込みのコマンドと、自分で作ったコマンド（Claude Code は skills と commands、Codex は prompts と skills、ほかは skills）。
    /// files を SSH 先のものにすれば、SSH 先で探す
    static func commands(for agent: CodingAgent, directory: String?, in files: any CommandFiles = LocalFiles()) -> [String] {
        var names = builtInCommands(for: agent)
        switch agent {
        case .claudeCode:
            for base in [files.home + "/.claude"] + (directory.map { [$0 + "/.claude"] } ?? []) {
                names += files.folders(in: base + "/skills") + files.files(in: base + "/commands", extension: "md")
            }
            names += pluginCommands(files)
        case .codex:
            names += files.files(in: files.home + "/.codex/prompts", extension: "md").map { "prompts:" + $0 }
            names += AgentSkills.names(for: agent, directory: directory, in: files)
        case .gemini, .openCode, .cursor, .copilot, .pi, .antigravity, .kiro, .muse, .fx, .hermes:
            names += AgentSkills.names(for: agent, directory: directory, in: files)
        case .t3Code:
            break  // 自作のスキルは、開いているスレッドで変わる（T3Thread.swift）
        }
        return unique(names)
    }

    /// 「/名前」とは違う形で呼ぶスキルの、入力する文字列。Codex は $名前、Pi は /skill:名前（ほかのエージェントは /名前）。
    /// 組み込みのコマンドと同じ名前のスキルは、コマンドのほうを入力する
    static func typedForms(for agent: CodingAgent, commands: [String]) -> [String: String] {
        guard let prefix = [CodingAgent.codex: "$", .pi: "/skill:"][agent] else { return [:] }
        let builtIn = Set(builtInCommands(for: agent))
        let skills = commands.filter { !builtIn.contains($0) && !$0.hasPrefix("prompts:") }
        return Dictionary(uniqueKeysWithValues: skills.map { ($0, prefix + $0) })
    }

    /// SSH 先のコマンド。ssh でつなげなければ nil
    static func remoteCommands(for agent: CodingAgent, on host: RemoteHost) -> [String]? {
        RemoteFiles.read(host, for: agent).map { commands(for: agent, directory: $0.directory, in: $0) }
    }

    /// プラグインのスキルとコマンド（「プラグイン名:スキル名」で呼ぶ）
    private static func pluginCommands(_ files: any CommandFiles) -> [String] {
        struct Installed: Decodable {
            struct Install: Decodable { var installPath: String }
            var plugins: [String: [Install]]
        }
        guard let data = files.read(files.home + "/.claude/plugins/installed_plugins.json"),
              let installed = try? JSONDecoder().decode(Installed.self, from: data)
        else { return [] }
        return installed.plugins.sorted { $0.key < $1.key }.flatMap { key, installs -> [String] in
            guard let path = installs.first?.installPath, let plugin = key.split(separator: "@").first else { return [] }
            let names = files.folders(in: path + "/skills") + files.files(in: path + "/commands", extension: "md")
            return names.map { "\(plugin):\($0)" }
        }
    }

    // MARK: - プロセス

    /// 動いているプロセス
    struct Running {
        var arguments: [String]
        /// 制御端末があるか。裏で動き続けるサーバーなどにはない
        var hasTerminal = true
    }

    /// 画面が Claude Code に見えたときは、端末アプリから起動したプロセスでも確かめる。Copilot・Pi・Hermes・Antigravity の入力欄は、
    /// 設定や状態によって Claude Code と同じ形になるため。Claude Code が見つからず、ほかのエージェントの会話が 1 種類だけなら、それとする。
    /// SSH 先や tmux・コンテナの中のエージェントは端末アプリの子孫にならないので、それらを動かしているときは画面のとおりにする
    static func checked(_ seen: [CodingAgent], against running: [Running]) -> [CodingAgent] {
        guard seen == [.claudeCode], !running.contains(where: { hidesAgents($0.arguments) }) else { return seen }
        let others = [CodingAgent.copilot, .pi, .antigravity, .hermes].filter { agent in running.contains { isInteractive(agent, $0) } }
        return others.count == 1 ? others : seen
    }

    /// Claude Code か、その中で動くエージェントが端末アプリの子孫に見つからないもの
    private static func hidesAgents(_ arguments: [String]) -> Bool {
        let name = lastPathComponent(arguments.first ?? "").lowercased()
        if ["claude", "tmux", "screen", "zellij", "herdr", "mosh-client"].contains(name) || SSH.connection(arguments) != nil { return true }
        return ["docker", "podman", "nerdctl", "container", "kubectl", "oc", "limactl", "orb", "devcontainer", "vagrant", "multipass"].contains(name)
            && arguments.dropFirst().contains { ["exec", "run", "attach", "start", "shell", "ssh"].contains($0) }
    }

    /// この Mac で動いているエージェントのプロセスがみな同じフォルダにいれば、そのフォルダ。
    /// 別々のフォルダで複数動いていると、どれに話しかけているかわからないので nil
    static func localDirectory(of agent: CodingAgent) -> String? {
        let directories = Set(processes().filter { isInteractive(agent, arguments: arguments(of: $0.key), hasTerminal: $0.value.hasTerminal) }
            .compactMap { currentDirectory($0.key) })
        return directories.count == 1 ? directories.first : nil
    }

    /// 起動したときの名前で見分ける（Claude Code の実行ファイル名は版の番号なので、プロセス名では探せない）。
    /// Codex が裏で動かすサーバー（codex app-server など）は、話しかける相手ではないので除く。
    /// Claude Code と Codex のほかは、制御端末のないプロセスも除く
    static func isInteractive(_ agent: CodingAgent, arguments: [String], hasTerminal: Bool = true) -> Bool {
        guard let first = arguments.first else { return false }
        let name = lastPathComponent(first)
        switch agent {
        case .claudeCode:
            return name == "claude" && !["mcp", "doctor", "update", "install"].contains(arguments[safe: 1] ?? "")
        case .codex:
            return name == "codex" && !codexSubcommands.contains(arguments[safe: 1] ?? "")
        case .gemini, .openCode, .cursor, .copilot, .pi, .antigravity, .kiro, .muse, .fx, .hermes, .t3Code:
            guard hasTerminal, let (conversation, other) = launchPatterns[agent] else { return false }
            // 引数の中の空白は、引数の区切りと区別する
            let line = arguments.map { $0.replacing(#/\s/#, with: "\u{A0}") }.joined(separator: " ")
            func matches(_ pattern: NSRegularExpression) -> Bool {
                pattern.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) != nil
            }
            return matches(conversation) && !matches(other)
        }
    }

    private static func isInteractive(_ agent: CodingAgent, _ process: Running) -> Bool {
        isInteractive(agent, arguments: process.arguments, hasTerminal: process.hasTerminal)
    }

    private static let codexSubcommands = ["app-server", "mcp", "mcp-server", "exec", "login", "logout", "proto"]

    /// エージェントの起動のしかた。SSH 先の pgrep にも渡すので、パターンは POSIX の拡張正規表現の範囲で書く
    private struct Launch {
        /// 起動したときの名前。node・bun・python で動くものは、動かしているスクリプトの名前
        var name: String
        /// 名前で見分けられない起動のしかた
        var script: String?
        /// 会話の画面を出さないサブコマンド。名前のすぐ後にあるときだけ数える（「opencode --agent debug」は会話）
        var subcommands: [String] = []
        /// 会話の画面を出す、ただ 1 つのサブコマンド。ほかはどれも会話ではない（数が多く、subcommands に並べきれないとき）
        var onlyConversation: String?
        /// onlyConversation の前に書ける、値のあるオプション
        var leading: [String] = []
        /// 会話の画面を出さないオプション
        var options: [String] = []

        private var start: String {
            let named = "([^ ]*/)?((node|bun|[Pp]ython[^ ]*)( -[^ ]*)* ([^ ]*/)?)?" + name
            return "^(" + [named, script].compactMap { $0 }.joined(separator: "|") + ")"
        }
        var conversation: String { start + "( |$)" }
        var other: String {
            var patterns: [String] = []
            if !subcommands.isEmpty { patterns.append(start + " (" + subcommands.joined(separator: "|") + ")( |$)") }
            if !options.isEmpty { patterns.append(start + "( .*)? (" + options.joined(separator: "|") + ")([ =]|$)") }
            if let word = onlyConversation {
                // 「オプションでも word でもない語」。拡張正規表現には否定の先読みがないので、1 文字ずつ違う形を並べる（[^- c]|c([^h]|$)|…|chat[^ ]）
                let differing = word.indices.map { $0 == word.startIndex ? "[^- \(word[$0])]" : "\(word[..<$0])([^\(word[$0])]|$)" } + [word + "[^ ]"]
                patterns.append(start + "( (" + leading.joined(separator: "|") + ")[ =][^ ]+)* (" + differing.joined(separator: "|") + ")")
            }
            return patterns.joined(separator: "|")
        }
    }

    private static let launches: [CodingAgent: Launch] = [
        .gemini: Launch(name: "gemini", subcommands: ["mcp", "extensions?", "skills?", "hooks?", "gemma"],
                        options: ["-p", "--prompt", "--acp", "--experimental-acp", "-l", "--list-extensions", "--list-sessions", "--delete-session"]),
        .openCode: Launch(name: "opencode", subcommands: ["completion", "acp", "mcp", "run", "debug", "providers", "auth", "agent", "upgrade",
                                                          "uninstall", "serve", "web", "models", "stats", "export", "import", "github", "session",
                                                          "plugin", "plug", "db"]),
        // 「agent」でも起動するので、動かしている index.js の場所でも見分ける
        .cursor: Launch(name: "cursor-agent", script: #".*/cursor-agent/versions/[^ ]*/index\.js"#,
                        subcommands: ["install-shell-integration", "uninstall-shell-integration", "shell-integration", "login", "logout", "mcp",
                                      "worker", "worker-server", "local-worker", "acp", "status", "whoami", "models", "about", "update",
                                      "create-chat", "generate-rule", "rule", "record", "repo", "help"],
                        options: ["-p", "--print", "--list-models"]),
        .copilot: Launch(name: "copilot", subcommands: ["help", "init", "login", "mcp", "plugin", "update", "version"],
                         options: ["-p", "--prompt", "--acp"]),
        .pi: Launch(name: "pi", script: #"([^ ]*/)?(node|bun)( -[^ ]*)* [^ ]*/pi-coding-agent/[^ ]*/cli\.js"#,
                    subcommands: ["install", "remove", "uninstall", "update", "list", "config", "auth", "mcp"],
                    options: ["-p", "--print", "--mode[= ](rpc|json)", "--export", "--list-models"]),
        .antigravity: Launch(name: "agy", subcommands: ["acp", "agents?", "changelog", "conversations", "help", "install", "login", "logout", "mcp",
                                                        "mic-serve", "models", "plugins?", "remote-control", "server", "update", "usage"],
                             options: ["-p", "--print", "--prompt", "--hub"]),
        // 公式のインストール用のスクリプトは、kiro-cli-chat を会話の実行ファイルとして入れる
        .kiro: Launch(name: "kiro-cli(-chat)?", subcommands: ["acp", "agent", "crew", "diagnostic", "integrations", "issue", "login", "logout", "mcp",
                                                              "settings", "update", "version", "whoami"],
                      options: ["--no-interactive", "--list-sessions", "--list-models", "--delete-session"]),
        // python -c に、本体を読み込む短いコードを渡しても起動する
        .hermes: Launch(name: "hermes", script: #"([^ ]*/)?[Pp]ython[^ ]*( -[^ ]*)* (-m hermes_cli\.main|-c .*hermes_cli\.main.*\(main\(\)\))"#,
                        onlyConversation: "chat", leading: ["-p", "--profile"],
                        options: ["-z", "--oneshot", "-Q", "--quiet", "--run-module"]),
    ]

    private static let launchPatterns = launches.compactMapValues { launch -> (conversation: NSRegularExpression, other: NSRegularExpression)? in
        guard let conversation = try? NSRegularExpression(pattern: launch.conversation), let other = try? NSRegularExpression(pattern: launch.other)
        else { return nil }
        return (conversation, other)
    }

    /// SSH 先でエージェントのプロセスを pgrep -f で探すパターンと、そこから除くパターン（なければ空）。
    /// needsTerminal なら、制御端末のないプロセスも除く
    static func remotePatterns(for agent: CodingAgent) -> (conversation: String, other: String, needsTerminal: Bool)? {
        switch agent {
        case .claudeCode: return ("^([^ ]*/)?claude( |$)", "", false)
        case .codex: return ("^([^ ]*/)?codex( |$)", "^([^ ]*/)?codex (" + codexSubcommands.joined(separator: "|") + ")( |$)", false)
        default: return launches[agent].map { ($0.conversation, $0.other, true) }
        }
    }

    private static func lastPathComponent(_ path: String) -> String { (path as NSString).lastPathComponent }

    /// T3 Code がスレッドのために動かしている Claude Code の作業フォルダ
    static func directoriesOfThreads(in app: pid_t) -> [String] {
        let parents = processes().mapValues(\.parent)
        return unique(parents.keys.sorted().compactMap { pid in
            guard let parent = parents[pid], parent > 1, T3Code.runsThread(arguments(of: pid), parent: parent == app ? nil : arguments(of: parent))
            else { return nil }
            return currentDirectory(pid)
        })
    }

    /// 端末アプリから起動したプロセス。herdr や tmux の中で動くものは端末アプリの子ではないので、ここでは見つからない
    private static func terminalProcesses(_ terminal: pid_t) -> [Running] {
        let all = processes()
        func launched(_ pid: pid_t) -> Bool {
            var p = pid
            for _ in 0..<32 {
                guard let parent = all[p]?.parent, parent > 1 else { return false }
                if parent == terminal { return true }
                p = parent
            }
            return false
        }
        return all.filter { launched($0.key) }.map { Running(arguments: arguments(of: $0.key), hasTerminal: $0.value.hasTerminal) }
    }

    /// すべてのプロセスの、親と、制御端末があるか（proc_pidinfo では root で動く login の親を読めないので、sysctl で読む）
    private static func processes() -> [pid_t: (parent: pid_t, hasTerminal: Bool)] {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0]
        var size = 0
        guard sysctl(&mib, 4, nil, &size, nil, 0) == 0 else { return [:] }
        // 読むまでのあいだに増えたプロセスのぶん、少し多めに取る
        var procs = [kinfo_proc](repeating: kinfo_proc(), count: size / MemoryLayout<kinfo_proc>.stride + 32)
        size = procs.count * MemoryLayout<kinfo_proc>.stride
        guard sysctl(&mib, 4, &procs, &size, nil, 0) == 0 else { return [:] }
        // 制御端末がなければ、e_tdev は NODEV（-1）
        return Dictionary(procs.prefix(size / MemoryLayout<kinfo_proc>.stride).map {
            ($0.kp_proc.p_pid, ($0.kp_eproc.e_ppid, $0.kp_eproc.e_tdev != -1))
        }, uniquingKeysWith: { a, _ in a })
    }

    /// プロセスを起動したときの引数（argv）。自分のものでないプロセスは読めないので空
    private static func arguments(of pid: pid_t) -> [String] {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return [] }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return [] }
        // 先頭に引数の数、その後に実行ファイルのパスと、0 で区切った引数が並ぶ
        let argc = Int(buffer.withUnsafeBytes { $0.load(as: Int32.self) })
        var i = MemoryLayout<Int32>.size
        while i < size, buffer[i] != 0 { i += 1 }
        while i < size, buffer[i] == 0 { i += 1 }
        var args: [String] = []
        while args.count < argc, i < size {
            let start = i
            while i < size, buffer[i] != 0 { i += 1 }
            args.append(String(decoding: buffer[start..<i], as: UTF8.self))
            i += 1
        }
        return args
    }

    private static func currentDirectory(_ pid: pid_t) -> String? {
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size else { return nil }
        let path = withUnsafeBytes(of: &info.pvi_cdir.vip_path) { raw in
            String(cString: raw.bindMemory(to: CChar.self).baseAddress!)
        }
        return path.isEmpty ? nil : path
    }
}

/// スラッシュコマンドを探すファイルの読み方（この Mac か、ssh で読んだ SSH 先）
protocol CommandFiles {
    var home: String { get }
    /// フォルダの中身。フォルダは名前の最後に「/」を付ける
    func list(_ path: String) -> [String]
    func read(_ path: String) -> Data?
    /// リンクをたどった先のパス。同じフォルダやファイルかを比べるのと、実体より上のフォルダを見るのに使う
    func resolved(_ path: String) -> String
}

extension CommandFiles {
    /// この Mac のファイルとして、リンクをたどる
    func resolved(_ path: String) -> String { URL(fileURLWithPath: path).resolvingSymlinksInPath().path }

    func folders(in path: String) -> [String] {
        list(path).filter { $0.hasSuffix("/") && !$0.hasPrefix(".") }.map { String($0.dropLast()) }
    }

    func files(in path: String, extension ext: String) -> [String] {
        list(path).filter { !$0.hasSuffix("/") && !$0.hasPrefix(".") && ($0 as NSString).pathExtension == ext }
            .map { ($0 as NSString).deletingPathExtension }
    }
}

struct LocalFiles: CommandFiles {
    var home: String { NSHomeDirectory() }

    func list(_ path: String) -> [String] {
        let fm = FileManager.default
        return ((try? fm.contentsOfDirectory(atPath: path)) ?? []).map { name in
            var isDirectory: ObjCBool = false
            return fm.fileExists(atPath: path + "/" + name, isDirectory: &isDirectory) && isDirectory.boolValue ? name + "/" : name
        }
    }

    /// 読むファイルの大きさの上限。作業フォルダは、よそから取ってきたリポジトリのこともある
    static let sizeLimit = 4 << 20

    func read(_ path: String) -> Data? {
        // リンクなら、その先のファイルの大きさを見る
        var info = stat()
        guard stat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size <= Self.sizeLimit else { return nil }
        return FileManager.default.contents(atPath: path)
    }
}

/// herdr（AI エージェント向けの端末の分割ツール）に、選んでいる区画を聞く
enum Herdr {
    struct Pane: Equatable {
        var id = ""
        var agent: CodingAgent?
        /// 作業フォルダ（SSH 先のマシンの区画なら、SSH 先のパス）
        var directory: String?
        /// SSH 先で動いていれば、ssh に渡す接続先
        var remote: [String]?
    }

    private static let candidates = ["/opt/homebrew/bin/herdr", "/usr/local/bin/herdr", NSHomeDirectory() + "/.local/bin/herdr",
                                     NSHomeDirectory() + "/.cargo/bin/herdr"]
    private static var binary: String? { candidates.first(where: FileManager.default.isExecutableFile(atPath:)) }

    /// herdr のウィンドウなら、選んでいる区画。SSH 先のマシンを開いていれば、そのマシンの herdr に聞く
    static func focusedPane(windowTitle: String?) -> Pane? {
        guard let windowTitle, let binary, let machine = splitTitle(windowTitle)?.machine else { return nil }
        let host = ProcessInfo.processInfo.hostName
        if isThisMac(machine, hostName: host) {
            guard let data = Subprocess.run(binary, ["api", "snapshot"], timeout: 0.5),
                  var pane = parse(data, windowTitle: windowTitle, hostName: host)
            else { return nil }
            // 区画で ssh を動かしていると、SSH 先で動くエージェントを herdr は見分けない。区画の文字で見分ける
            if pane.agent == nil, let info = Subprocess.run(binary, ["pane", "process-info", "--pane", pane.id], timeout: 0.5),
               let ssh = sshConnection(info),
               let screen = Subprocess.run(binary, ["pane", "read", pane.id, "--source", "visible"], timeout: 0.5),
               case let agents = CodingAgent.detect(in: String(decoding: screen, as: UTF8.self)), agents.count == 1 {
                pane = Pane(id: pane.id, agent: agents[0], remote: ssh)
            }
            return pane
        }
        guard let target = machines()?[machine] else { return nil }
        if let data = Subprocess.run(binary, ["--machine", machine, "api", "snapshot"], timeout: 2),
           var pane = parse(data, windowTitle: windowTitle, hostName: machine) {
            pane.remote = [target]
            lock.withLock { paneCache[windowTitle] = (Date(), pane) }
            return pane
        }
        // SSH 先の herdr がときどき答えないので、同じウィンドウで 30 秒以内に取れた区画を使う
        if let hit = lock.withLock({ paneCache[windowTitle] }), Date().timeIntervalSince(hit.date) < 30 { return hit.pane }
        return nil
    }

    /// 区画に表示している文字列。SSH 先のマシンを開いていれば、そのマシンの herdr に聞く
    static func visibleText(of pane: String, windowTitle: String?) -> String? {
        guard let windowTitle, let binary, let machine = splitTitle(windowTitle)?.machine else { return nil }
        let remote = isThisMac(machine, hostName: ProcessInfo.processInfo.hostName) ? [] : ["--machine", machine]
        let data = Subprocess.run(binary, remote + ["pane", "read", pane, "--source", "visible"], timeout: remote.isEmpty ? 0.5 : 2)
        return data.map { String(decoding: $0, as: UTF8.self) }
    }

    /// herdr で SSH 先のマシンを開いているウィンドウなら、その接続先。herdr にマシンの一覧を聞けないときも、
    /// タイトルのマシン名がこの Mac でなく、マシン名らしい（空白や「/」「~」がない）ものなら、その名前で ssh につなぐ
    static func remoteMachine(_ windowTitle: String?) -> String? {
        guard let windowTitle, binary != nil, let machine = splitTitle(windowTitle)?.machine,
              !isThisMac(machine, hostName: ProcessInfo.processInfo.hostName)
        else { return nil }
        if let machines = machines() { return machines[machine] }
        return !machine.isEmpty && !machine.contains(where: { $0.isWhitespace || "/~".contains($0) }) ? machine : nil
    }

    /// herdr pane process-info の出力から、区画の前面で動いている ssh の接続先
    static func sshConnection(_ data: Data) -> [String]? {
        struct Response: Decodable {
            var result: Result
            struct Result: Decodable { var process_info: Info }
            struct Info: Decodable { var foreground_processes: [Foreground] }
            struct Foreground: Decodable { var argv: [String] }
        }
        let processes = (try? JSONDecoder().decode(Response.self, from: data))?.result.process_info.foreground_processes ?? []
        return processes.lazy.compactMap { SSH.connection($0.argv) }.first
    }

    /// 「マシン名: ワークスペース名」
    static func splitTitle(_ title: String) -> (machine: String, workspace: String)? {
        guard let r = title.range(of: ": ") else { return nil }
        return (String(title[..<r.lowerBound]), String(title[r.upperBound...]))
    }

    private static func isThisMac(_ machine: String, hostName: String) -> Bool {
        let host = hostName.lowercased()
        return [host, host.replacingOccurrences(of: ".local", with: "")].contains(machine.lowercased())
    }

    private static let lock = NSLock()
    private static var machineCache: (date: Date, machines: [String: String])?
    private static var paneCache: [String: (date: Date, pane: Pane)] = [:]

    /// herdr に登録した SSH 先のマシン（名前 → 接続先）。1 分のあいだ覚えておき、聞けなかったときは前に聞いたものを使う。
    /// 一度も聞けていなければ nil
    private static func machines() -> [String: String]? {
        let cached = lock.withLock { machineCache }
        if let cached, Date().timeIntervalSince(cached.date) < 60 { return cached.machines }
        guard let binary, let data = Subprocess.run(binary, ["machine", "list"], timeout: 1) else { return cached?.machines }
        let machines = parseMachines(String(decoding: data, as: UTF8.self))
        lock.withLock { machineCache = (Date(), machines) }
        return machines
    }

    /// herdr machine list の出力（ID・名前・接続先・プロファイル・状態をタブで区切った行）
    static func parseMachines(_ text: String) -> [String: String] {
        var machines: [String: String] = [:]
        for line in text.split(separator: "\n") {
            let fields = line.split(separator: "\t").map(String.init)
            guard fields.count >= 5, fields[4] == "enabled" else { continue }
            machines[fields[1]] = fields[2]
        }
        return machines
    }

    private struct Response: Decodable {
        var result: Result
        struct Result: Decodable { var snapshot: Snapshot }
        struct Snapshot: Decodable {
            var focused_workspace_id: String?
            var focused_pane_id: String?
            var workspaces: [Workspace]
            var panes: [PaneInfo]
        }
        struct Workspace: Decodable {
            var workspace_id: String
            var label: String?
        }
        struct PaneInfo: Decodable {
            var pane_id: String
            var agent: String?
            var cwd: String?
            var foreground_cwd: String?
        }
    }

    /// herdr のウィンドウのタイトルは「マシン名: ワークスペース名」。この Mac のワークスペースを開いているときだけ答える
    /// （SSH 先のマシンを開いていると、この Mac の herdr が選んでいる区画は画面に出ていない）
    static func parse(_ data: Data, windowTitle: String, hostName: String) -> Pane? {
        guard let s = try? JSONDecoder().decode(Response.self, from: data).result.snapshot,
              let label = s.workspaces.first(where: { $0.workspace_id == s.focused_workspace_id })?.label,
              let pane = s.panes.first(where: { $0.pane_id == s.focused_pane_id })
        else { return nil }
        let host = hostName.lowercased()
        let titles = [host, host.replacingOccurrences(of: ".local", with: "")].map { "\($0): \(label.lowercased())" }
        guard titles.contains(windowTitle.lowercased()) else { return nil }
        return Pane(id: pane.pane_id, agent: pane.agent.flatMap { agents[$0] }, directory: pane.foreground_cwd ?? pane.cwd)
    }

    /// herdr が返すエージェントの名前（0.9.5 の src/detect/mod.rs の agent_label）
    private static let agents: [String: CodingAgent] = [
        "claude": .claudeCode, "codex": .codex, "gemini": .gemini, "opencode": .openCode, "cursor": .cursor, "copilot": .copilot,
        "pi": .pi, "agy": .antigravity, "kiro": .kiro, "muse": .muse, "hermes": .hermes,
    ]
}

enum Subprocess {
    /// コマンドを実行して標準出力を返す。input は標準入力に渡す。失敗したときや、時間内に終わらなかったときは nil
    static func run(_ path: String, _ arguments: [String], input: Data? = nil, timeout: TimeInterval) -> Data? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        let stdin = Pipe()
        process.standardInput = input == nil ? FileHandle.nullDevice : stdin
        do { try process.run() } catch { return nil }
        if let input {
            // 先に終わったコマンドに書き込んでも、SIGPIPE でアプリが落ちないようにする
            _ = fcntl(stdin.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
            try? stdin.fileHandleForWriting.write(contentsOf: input)
            try? stdin.fileHandleForWriting.close()
        }
        let deadline = DispatchWorkItem { if process.isRunning { process.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: deadline)
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        deadline.cancel()
        return process.terminationReason == .exit && process.terminationStatus == 0 ? data : nil
    }
}
