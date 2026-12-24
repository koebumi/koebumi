import Foundation

/// 利用者が入れたスキルのうち、T3 Code の入力欄から呼べるもの。端末の一覧（AgentWorkspace.commands）と違い、
/// 切ってあるものや、利用者からは呼べないものを除く
enum AgentSkills {
    /// T3 Code と Codex が、入力した文の中からスキルとして読み取る名前
    private static func isCallable(_ name: String) -> Bool {
        name.range(of: #"^(?=.*[A-Za-z])[A-Za-z0-9][A-Za-z0-9_-]*(:[A-Za-z0-9_-]+)*$"#, options: .regularExpression) != nil
    }

    /// そのエージェントがスキルを探すフォルダ（SSH 先で一覧を取るときは、home と directory にシェルの変数を渡す）
    static func folders(for agent: CodingAgent, home: String, directory: String?) -> [String] {
        switch agent {
        case .claudeCode: return [home, directory].compactMap { $0.map { $0 + "/.claude/skills" } }
        case .codex: return [home + "/.codex/skills", home + "/.agents/skills"] + (directory.map { [$0 + "/.agents/skills"] } ?? [])
        case .gemini, .openCode, .cursor, .copilot, .pi, .antigravity, .kiro, .muse, .fx, .hermes, .t3Code: return []
        }
    }

    /// そのエージェントが読むフォルダにあって、利用者が呼べるスキルの名前
    static func names(for agent: CodingAgent, directory: String?, in files: any CommandFiles) -> [String] {
        switch agent {
        case .claudeCode: return claude(directory: directory, in: files)
        case .codex: return codex(directory: directory, in: files)
        case .gemini, .openCode, .cursor, .copilot, .pi, .antigravity, .kiro, .muse, .fx, .hermes, .t3Code: return []
        }
    }

    // MARK: - Claude Code

    /// ~/.claude と作業フォルダの .claude にあるスキルとコマンドと、使っているプラグインのもの。名前はフォルダの名前
    static func claude(directory: String?, in files: any CommandFiles) -> [String] {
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
        var names: [String] = []
        for base in bases {
            names += claudeSkills(in: base + "/skills", files).filter { overrides[$0] != "off" }
            names += files.files(in: base + "/commands", extension: "md")
        }
        return (names + claudePlugins(enabled: plugins, files)).filter(isCallable)
    }

    private static func claudeSkills(in folder: String, _ files: any CommandFiles) -> [String] {
        files.folders(in: folder).filter { name in
            guard let fields = frontmatter(files.read("\(folder)/\(name)/SKILL.md")) else { return false }
            return !["false", "no", "off", "n", "0"].contains(fields["user-invocable"]?.lowercased() ?? "")
        }
    }

    /// 設定で使うことにしていて、どのフォルダでも働くように入れたプラグインだけ
    private static func claudePlugins(enabled: [String: Bool], _ files: any CommandFiles) -> [String] {
        struct Installed: Decodable {
            struct Install: Decodable { var scope: String?; var installPath: String }
            var plugins: [String: [Install]]
        }
        struct Manifest: Decodable { var name: String? }
        guard let installed = files.read(files.home + "/.claude/plugins/installed_plugins.json")
            .flatMap({ try? JSONDecoder().decode(Installed.self, from: $0) }) else { return [] }
        return installed.plugins.sorted { $0.key < $1.key }.flatMap { key, installs -> [String] in
            guard enabled[key] == true, let path = installs.first(where: { $0.scope == "user" })?.installPath else { return [] }
            let manifest = files.read(path + "/.claude-plugin/plugin.json").flatMap { try? JSONDecoder().decode(Manifest.self, from: $0) }
            guard let plugin = manifest?.name ?? key.split(separator: "@").first.map(String.init) else { return [] }
            return (claudeSkills(in: path + "/skills", files) + files.files(in: path + "/commands", extension: "md")).map { "\(plugin):\($0)" }
        }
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
        var paths: [String: Set<String>] = [:]
        for folder in AgentWorkspace.unique(user + repositoryFolders(directory, files).map { $0 + "/.agents/skills" }) {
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

    /// 作業フォルダからリポジトリのいちばん上まで。リポジトリでなければ作業フォルダだけ。
    /// リポジトリがプラグインなら、スキルの名前が変わるので空
    private static func repositoryFolders(_ directory: String?, _ files: any CommandFiles) -> [String] {
        guard let directory else { return [] }
        let all = T3ThreadLocator.ancestors(of: directory)
        guard !all.contains(where: { isPlugin($0, files) }) else { return [] }
        guard let root = all.firstIndex(where: { files.list($0).contains { $0 == ".git" || $0 == ".git/" } }) else { return Array(all.prefix(1)) }
        return Array(all[...root])
    }

    private static func isPlugin(_ folder: String, _ files: any CommandFiles) -> Bool {
        [".codex-plugin", ".claude-plugin"].contains { files.read("\(folder)/\($0)/plugin.json") != nil }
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
