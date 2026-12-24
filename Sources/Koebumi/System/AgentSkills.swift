import Foundation

/// 利用者が入れたスキルのうち、利用者が呼べるもの。切ってあるものや、エージェントだけが使うものを除く
enum AgentSkills {
    /// T3 Code とエージェントが、入力した文の中からスキルとして読み取る名前
    private static func isCallable(_ name: String) -> Bool {
        name.range(of: #"^(?=.*[A-Za-z])[A-Za-z0-9][A-Za-z0-9_-]*(:[A-Za-z0-9_-]+)*$"#, options: .regularExpression) != nil
    }

    /// エージェントごとの、スキルの探し方の違い。根拠は docs/research/2026-12-dictation/sources（t3code と agent-skills）
    private struct Rule {
        /// 名前の決まり。SKILL.md の name を使うエージェントには、name がないとフォルダの名前にするものと、読まないものがある
        enum Name { case folder, field, requiredField }
        /// 作業フォルダのほかに、どこまで上のフォルダを見るか
        enum Reach { case directory, repository, belowHome }

        /// ホームの下のフォルダ
        var user: [String]
        /// 作業フォルダの下のフォルダ
        var project: [String]
        var name = Name.folder
        var reach = Reach.directory
        /// 分類のフォルダに入ったスキルも読むか
        var nested = false
        var needsDescription = false
        /// 利用者からは呼べないことを表す項目と値
        var hidden: (field: String, value: Bool)?
    }

    private static func rule(for agent: CodingAgent) -> Rule? {
        switch agent {
        case .claudeCode: return Rule(user: [".claude/skills"], project: [".claude/skills"])
        case .codex: return Rule(user: [".codex/skills", ".agents/skills"], project: [".agents/skills"])
        case .cursor:
            let folders = [".cursor/skills", ".agents/skills", ".codex/skills", ".claude/skills"]
            return Rule(user: folders + [".cursor/skills-cursor"], project: folders, reach: .repository, nested: true, hidden: ("user-invocable", false))
        case .fx:
            let folders = [".fx/skills", ".codex/skills", ".claude/skills", ".agents/skills", ".claw/skills"]
            return Rule(user: folders + [".config/opencode/skills"], project: folders + [".opencode/skills", "skills"], name: .field, reach: .belowHome)
        case .openCode:
            return Rule(user: [".config/opencode/skills", ".claude/skills", ".agents/skills"],
                        project: [".opencode/skills", ".claude/skills", ".agents/skills"], reach: .repository, nested: true)
        case .antigravity:
            return Rule(user: [".gemini/config/skills", ".gemini/antigravity-cli/skills"],
                        project: [".gemini/skills", ".agents/skills", ".agent/skills"],
                        name: .requiredField, hidden: ("disable-slash-command", true))
        case .pi:
            return Rule(user: [".pi/agent/skills", ".agents/skills"], project: [".pi/skills", ".agents/skills"],
                        name: .field, reach: .repository, nested: true, needsDescription: true)
        case .gemini:
            return Rule(user: [".gemini/skills", ".agents/skills"], project: [".gemini/skills", ".agents/skills"],
                        name: .requiredField, needsDescription: true)
        case .copilot:
            return Rule(user: [".copilot/skills", ".agents/skills"], project: [".github/skills", ".agents/skills", ".claude/skills"],
                        name: .requiredField, reach: .repository, hidden: ("user-invocable", false))
        case .kiro: return Rule(user: [".kiro/skills", ".agents/skills"], project: [".kiro/skills", ".agents/skills"], name: .field)
        // 作業フォルダのスキルは、利用者が信頼したものだけが働くので入れない
        case .hermes: return Rule(user: [".hermes/skills"], project: [], name: .field, nested: true)
        // Muse Code がスキルを探す場所は、公式の文書で確かめられていない
        case .muse, .t3Code: return nil
        }
    }

    /// そのエージェントがスキルを探すフォルダ（SSH 先で一覧を取るときは、home と directory にシェルの変数を渡す）
    static func folders(for agent: CodingAgent, home: String, directory: String?) -> [String] {
        guard let rule = rule(for: agent) else { return [] }
        return rule.user.map { "\(home)/\($0)" } + (directory.map { directory in rule.project.map { "\(directory)/\($0)" } } ?? [])
    }

    /// そのエージェントが読むフォルダにあって、利用者が呼べるスキルの名前
    static func names(for agent: CodingAgent, directory: String?, in files: any CommandFiles) -> [String] {
        switch agent {
        case .claudeCode:
            let found = claude(directory: directory, in: files)
            return found.skills + found.commands
        case .codex: return codex(directory: directory, in: files)
        default: break
        }
        guard let rule = rule(for: agent) else { return [] }
        var folders = folders(for: agent, home: files.home, directory: directory)
        if let directory, rule.reach != .directory {
            let above = rule.reach == .repository ? repositoryFolders(directory, files)
                : Array(T3ThreadLocator.ancestors(of: directory).prefix { $0 != files.home })
            folders += above.dropFirst().flatMap { folder in rule.project.map { "\(folder)/\($0)" } }
        }
        let found = AgentWorkspace.unique(folders).flatMap { skills(in: $0, depth: rule.nested ? 3 : 1, files) }
        return Set(found.compactMap { skill -> String? in
            let fields = frontmatter(skill.data) ?? [:]
            if let hidden = rule.hidden, let value = fields[hidden.field], isTrue(value) == hidden.value { return nil }
            if rule.needsDescription, fields["description"]?.isEmpty ?? true { return nil }
            if agent == .cursor, isOnlyForCursorEditor(skill.data) { return nil }
            let field = fields["name"].flatMap { $0.isEmpty ? nil : $0 }
            switch rule.name {
            case .folder: return skill.folder
            case .field: return agent == .hermes ? hermesCommand(field ?? skill.folder) : field ?? skill.folder
            case .requiredField: return field
            }
        }).filter(isCallable).sorted()
    }

    /// フォルダの下のスキル。SKILL.md があるフォルダの中は、それより下を探さない
    private static func skills(in folder: String, depth: Int, _ files: any CommandFiles) -> [(folder: String, data: Data)] {
        guard depth > 0 else { return [] }
        return files.folders(in: folder).filter { $0 != "node_modules" }.flatMap { name -> [(folder: String, data: Data)] in
            if let data = files.read("\(folder)/\(name)/SKILL.md") { return [(name, data)] }
            return skills(in: "\(folder)/\(name)", depth: depth - 1, files)
        }
    }

    /// Cursor のスキルのうち、metadata の surfaces に cli がないもの（エディタでだけ働く）
    private static func isOnlyForCursorEditor(_ data: Data) -> Bool {
        let header = String(decoding: data, as: UTF8.self).components(separatedBy: "\n---").first ?? ""
        guard let surfaces = header.range(of: #"\n[ \t]+surfaces:.*(\n[ \t]+-.*)*"#, options: .regularExpression) else { return false }
        return header[surfaces].range(of: #"\bcli\b"#, options: [.regularExpression, .caseInsensitive]) == nil
    }

    /// Hermes は、名前を小文字にして、空白と「_」を「-」に変えたものをコマンドにする
    private static func hermesCommand(_ name: String) -> String {
        name.lowercased().replacingOccurrences(of: #"[ _]"#, with: "-", options: .regularExpression)
            .replacingOccurrences(of: #"[^a-z0-9-]"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"-{2,}"#, with: "-", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
    }

    /// YAML の「はい・いいえ」。どちらでもなければ nil
    private static func isTrue(_ value: String) -> Bool? {
        switch value.lowercased() {
        case "true", "yes", "on", "y", "1": return true
        case "false", "no", "off", "n", "0": return false
        default: return nil
        }
    }

    // MARK: - Claude Code

    /// ~/.claude と作業フォルダの .claude にあるスキルとコマンドと、使っているプラグインのもの。名前はフォルダの名前。
    /// commands フォルダのコマンドは、T3 Code ではスキルとして扱われないので分ける
    static func claude(directory: String?, in files: any CommandFiles) -> (skills: [String], commands: [String]) {
        struct Settings: Decodable {
            var skillOverrides: [String: String]?
            var enabledPlugins: [String: Bool]?
        }
        let bases = [files.home + "/.claude"] + (directory.map { [$0 + "/.claude"] } ?? [])
        var overrides: [String: String] = [:], plugins: [String: Bool] = [:]
        let project = directory.map { [$0 + "/.claude/settings.json", $0 + "/.claude/settings.local.json"] } ?? []
        for path in [files.home + "/.claude/settings.json"] + project {
            guard let settings = files.read(path).flatMap({ try? JSONDecoder().decode(Settings.self, from: $0) }) else { continue }
            overrides.merge(settings.skillOverrides ?? [:]) { $1 }
            plugins.merge(settings.enabledPlugins ?? [:]) { $1 }
        }
        var found = claudePlugins(enabled: plugins, files)
        for base in bases {
            found.skills += claudeSkills(in: base + "/skills", files).filter { overrides[$0] != "off" }
            found.commands += files.files(in: base + "/commands", extension: "md")
        }
        return (found.skills.filter(isCallable), found.commands.filter(isCallable))
    }

    private static func claudeSkills(in folder: String, _ files: any CommandFiles) -> [String] {
        files.folders(in: folder).filter { name in
            guard let fields = frontmatter(files.read("\(folder)/\(name)/SKILL.md")) else { return false }
            return fields["user-invocable"].flatMap(isTrue) != false
        }
    }

    /// 設定で使うことにしていて、どのフォルダでも働くように入れたプラグインだけ
    private static func claudePlugins(enabled: [String: Bool], _ files: any CommandFiles) -> (skills: [String], commands: [String]) {
        struct Installed: Decodable {
            struct Install: Decodable { var scope: String?; var installPath: String }
            var plugins: [String: [Install]]
        }
        struct Manifest: Decodable { var name: String? }
        guard let installed = files.read(files.home + "/.claude/plugins/installed_plugins.json")
            .flatMap({ try? JSONDecoder().decode(Installed.self, from: $0) }) else { return ([], []) }
        var found: (skills: [String], commands: [String]) = ([], [])
        for (key, installs) in installed.plugins.sorted(by: { $0.key < $1.key }) {
            guard enabled[key] == true, let path = installs.first(where: { $0.scope == "user" })?.installPath else { continue }
            let manifest = files.read(path + "/.claude-plugin/plugin.json").flatMap { try? JSONDecoder().decode(Manifest.self, from: $0) }
            guard let plugin = manifest?.name ?? key.split(separator: "@").first.map(String.init) else { continue }
            found.skills += claudeSkills(in: path + "/skills", files).map { "\(plugin):\($0)" }
            found.commands += files.files(in: path + "/commands", extension: "md").map { "\(plugin):\($0)" }
        }
        return found
    }

    // MARK: - Codex

    /// 最初から入っているスキルのうち、Codex 0.179.0 の app-server の一覧に出るもの。~/.codex/skills/.system には、
    /// ほかの版の Codex が置いた、ここでは使えないものもある
    private static let bundledCodexSkills: Set = ["create-statusline", "imagegen", "openai-docs", "review-agent", "skill-creator", "skill-installer"]

    /// ~/.codex/skills・~/.agents/skills と、作業フォルダからリポジトリのいちばん上までの .agents/skills。
    /// 名前は SKILL.md の name。同じ名前が 2 つあると Codex はどちらも使わないので除く。プラグインのスキルは入れない
    static func codex(directory: String?, in files: any CommandFiles) -> [String] {
        let system = files.home + "/.codex/skills/.system"
        let user = [files.home + "/.codex/skills", files.home + "/.agents/skills", system]
        let disabled = disabledCodexSkills(files.read(files.home + "/.codex/config.toml"))
        // リポジトリがプラグインなら、スキルの名前が変わるので読まない
        let inPlugin = directory.map { T3ThreadLocator.ancestors(of: $0).contains { isPlugin($0, files) } } ?? false
        let repository = inPlugin ? [] : directory.map { repositoryFolders($0, files) } ?? []
        var paths: [String: Set<String>] = [:]
        for folder in AgentWorkspace.unique(user + repository.map { $0 + "/.agents/skills" }) {
            for entry in files.folders(in: folder) where folder != system || bundledCodexSkills.contains(entry) {
                let skill = "\(folder)/\(entry)"
                // プラグインの中のスキルは「プラグイン名:名前」になる
                guard !isPlugin(skill, files), let fields = frontmatter(files.read(skill + "/SKILL.md")) else { continue }
                let name = fields["name"].flatMap { $0.isEmpty ? nil : $0 } ?? entry
                let path = URL(fileURLWithPath: skill + "/SKILL.md").resolvingSymlinksInPath().path
                guard !disabled.contains(name), !disabled.contains(skill + "/SKILL.md"), !disabled.contains(path) else { continue }
                paths[name, default: []].insert(path)
            }
        }
        // 環境変数の名前（$HOME など）は、Codex がスキルとして扱わない
        let variables: Set = ["PATH", "HOME", "USER", "SHELL", "PWD", "TMPDIR", "TEMP", "TMP", "LANG", "TERM", "XDG_CONFIG_HOME"]
        return paths.filter { $0.value.count == 1 && isCallable($0.key) && !variables.contains($0.key.uppercased()) }.keys.sorted()
    }

    /// 作業フォルダからリポジトリのいちばん上まで。リポジトリでなければ作業フォルダだけ
    private static func repositoryFolders(_ directory: String, _ files: any CommandFiles) -> [String] {
        let all = T3ThreadLocator.ancestors(of: directory)
        guard let root = all.firstIndex(where: { files.list($0).contains { $0 == ".git" || $0 == ".git/" } }) else { return Array(all.prefix(1)) }
        return Array(all[...root])
    }

    private static func isPlugin(_ folder: String, _ files: any CommandFiles) -> Bool {
        [".codex-plugin", ".claude-plugin"].contains { files.read("\(folder)/\($0)/plugin.json") != nil }
    }

    /// config.toml の [projects."…"] にあるフォルダ（Codex で開いたことのあるフォルダ）
    static func codexProjects(_ config: Data?) -> [String] {
        String(decoding: config ?? Data(), as: UTF8.self).split(whereSeparator: \.isNewline).compactMap { line in
            // 「\」で書き換えた文字があるパスは読まない
            line.firstMatch(of: #/^\s*\[projects\.(?:"([^"\\]+)"|'([^']+)')\]/#).flatMap { $0.1 ?? $0.2 }.map(String.init)
        }
    }

    /// config.toml の [[skills.config]] で切ってあるスキルの、SKILL.md のパスか名前
    static func disabledCodexSkills(_ config: Data?) -> Set<String> {
        var disabled = Set<String>(), entry: [String: String]?
        func close() {
            if let entry, entry["enabled"] == "false" { disabled.formUnion([entry["path"], entry["name"]].compactMap { $0 }) }
            entry = nil
        }
        for line in String(decoding: config ?? Data(), as: UTF8.self).split(whereSeparator: \.isNewline) {
            let line = line.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[") {
                close()
                if line.hasPrefix("[[skills.config]]") { entry = [:] }
            } else if entry != nil, let equal = line.firstIndex(of: "=") {
                entry?[line[..<equal].trimmingCharacters(in: .whitespaces)] = scalar(line[line.index(after: equal)...])
            }
        }
        close()
        return disabled
    }

    // MARK: - SKILL.md

    /// SKILL.md の先頭の「---」で挟んだ項目（1 行のものだけ）。ファイルがなければ nil、項目がなければ空
    private static func frontmatter(_ data: Data?) -> [String: String]? {
        guard let data else { return nil }
        let lines = String(decoding: data, as: UTF8.self).split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        guard lines.first == "---", let end = lines.dropFirst().firstIndex(of: "---") else { return [:] }
        var fields: [String: String] = [:]
        for line in lines[1..<end] where line.first?.isWhitespace == false {
            guard let colon = line.firstIndex(of: ":") else { continue }
            fields[String(line[..<colon])] = scalar(line[line.index(after: colon)...])
        }
        return fields
    }

    /// 引用符と、後ろのコメントを除いた値
    private static func scalar(_ text: Substring) -> String {
        let value = text.trimmingCharacters(in: .whitespaces)
        if let quote = value.first, quote == "\"" || quote == "'" {
            return String(value.dropFirst().prefix { $0 != quote })
        }
        return (value.range(of: " #").map { String(value[..<$0.lowerBound]) } ?? value).trimmingCharacters(in: .whitespaces)
    }
}
