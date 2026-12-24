import Foundation

/// 利用者が入れたスキルのうち、利用者が呼べるもの。切ってあるものや、エージェントだけが使うものを除く
enum AgentSkills {
    /// T3 Code とエージェントが、入力した文の中からスキルとして読み取る名前
    private static func isCallable(_ name: String) -> Bool {
        name.range(of: #"^(?=.*[A-Za-z])[A-Za-z0-9][A-Za-z0-9_-]*(:[A-Za-z0-9_-]+)*$"#, options: .regularExpression) != nil
    }

    /// エージェントごとの、スキルの探し方の違い（SSH 先で読むものも、これから決める。RemoteFiles.swift）。根拠は docs/research/2026-12-dictation/sources（t3code と agent-skills）
    struct Rule {
        /// 名前の決まり。SKILL.md の name を使うエージェントには、name がないとフォルダの名前にするものと、読まないものがある
        enum Name { case folder, field, requiredField }
        /// 作業フォルダのほかに、どこまで上のフォルダを見るか。repositoryOrTop は、リポジトリでなければいちばん上まで見る
        enum Reach { case directory, repository, repositoryOrTop, belowHome }
        /// 説明（description）が要るか。present は、項目があれば空でもよい
        enum Description { case optional, present, filled }

        /// ホームの下のフォルダ
        var user: [String]
        /// 作業フォルダの下のフォルダ
        var project: [String]
        var name = Name.folder
        var reach = Reach.directory
        /// 上のフォルダで見る場所。nil なら project と同じ
        var above: [String]?
        /// 何段下のフォルダまで SKILL.md を探すか
        var depth = 1
        /// 見つけたスキルの中も探すか
        var insideSkills = false
        /// 「.」で始まるフォルダも探すか
        var hiddenFolders = false
        /// 探さないフォルダ
        var ignored: Set = ["node_modules"]
        /// 見つけたスキルの中では探さないフォルダ
        var ignoredInSkills: Set<String> = []
        /// スキルのフォルダの外を指すリンクの中も探すか
        var entersOutsideLinks = true
        var description = Description.optional
        /// 利用者からは呼べないことを表す項目と値
        var hidden: (field: String, value: Bool)?
    }

    static func rule(for agent: CodingAgent, inT3Code: Bool = false) -> Rule? {
        switch agent {
        case .claudeCode: return Rule(user: [".claude/skills"], project: [".claude/skills"])
        case .codex:
            return Rule(user: [".codex/skills", ".agents/skills"], project: [".agents/skills"], name: .field, reach: .repository, ignored: [])
        case .cursor:
            let folders = [".cursor/skills", ".agents/skills", ".codex/skills", ".claude/skills"]
            return Rule(user: folders + [".cursor/skills-cursor"], project: folders, reach: .repository, depth: 10, insideSkills: true,
                        hiddenFolders: true, entersOutsideLinks: false, hidden: ("user-invocable", false))
        case .fx:
            let folders = [".fx/skills", ".codex/skills", ".claude/skills", ".agents/skills", ".claw/skills"]
            return Rule(user: folders + [".config/opencode/skills"], project: folders + [".opencode/skills", "skills"], name: .field, reach: .belowHome)
        case .openCode:
            return Rule(user: [".config/opencode/skills", ".claude/skills", ".agents/skills"],
                        project: [".opencode/skills", ".claude/skills", ".agents/skills"], reach: .repository, depth: 6)
        case .antigravity:
            // T3 Code の一覧は、CLI が読む場所の一部と、name のあるスキルだけ
            let user = [".gemini/config/skills", ".gemini/antigravity-cli/skills"] + (inT3Code ? [] : [".agents/skills", ".gemini/skills"])
            return Rule(user: user, project: [".gemini/skills", ".agents/skills", ".agent/skills"], name: inT3Code ? .requiredField : .field,
                        reach: inT3Code ? .directory : .repository, above: [".agents/skills"], hidden: ("disable-slash-command", true))
        case .pi:
            return Rule(user: [".pi/agent/skills", ".agents/skills"], project: [".pi/skills", ".agents/skills"],
                        name: .field, reach: .repositoryOrTop, above: [".agents/skills"], depth: .max, description: .filled)
        case .gemini:
            return Rule(user: [".gemini/skills", ".agents/skills"], project: [".gemini/skills", ".agents/skills"],
                        name: .requiredField, description: .present)
        case .copilot:
            return Rule(user: [".copilot/skills", ".agents/skills"], project: [".github/skills", ".agents/skills", ".claude/skills"],
                        name: .requiredField, reach: .repository, hidden: ("user-invocable", false))
        case .kiro: return Rule(user: [".kiro/skills", ".agents/skills"], project: [".kiro/skills", ".agents/skills"], name: .field)
        // 作業フォルダのスキルは、利用者が信頼したものだけが働くので入れない
        case .hermes:
            return Rule(user: [".hermes/skills"], project: [], name: .field, depth: .max, insideSkills: true, hiddenFolders: true,
                        ignored: ["node_modules", ".git", ".github", ".hub", ".archive", ".curator_backups", ".locks", ".venv", "venv",
                                  ".hermes-dist", "site-packages", "__pycache__", ".tox", ".nox", ".pytest_cache", ".mypy_cache", ".ruff_cache"],
                        ignoredInSkills: ["references", "templates", "assets", "scripts"])
        // Muse Code がスキルを探す場所は、公式の文書で確かめられていない
        case .muse, .t3Code: return nil
        }
    }

    /// そのエージェントがスキルを探すフォルダ。
    /// inT3Code は、T3 Code のスレッドで使えるものだけにするとき
    static func folders(for agent: CodingAgent, home: String, directory: String?, inT3Code: Bool = false) -> [String] {
        guard let rule = rule(for: agent, inT3Code: inT3Code) else { return [] }
        return rule.user.map { "\(home)/\($0)" } + (directory.map { directory in rule.project.map { "\(directory)/\($0)" } } ?? [])
    }

    /// そのエージェントが読むフォルダにあって、利用者が呼べるスキルの名前
    static func names(for agent: CodingAgent, directory: String?, in files: any CommandFiles, inT3Code: Bool = false) -> [String] {
        switch agent {
        case .claudeCode:
            let found = claude(directory: directory, in: files)
            return found.skills + found.commands
        case .codex: return codex(directory: directory, in: files)
        default: break
        }
        guard let rule = rule(for: agent, inT3Code: inT3Code) else { return [] }
        var folders = folders(for: agent, home: files.home, directory: directory, inT3Code: inT3Code)
        if let directory {
            let all = T3ThreadLocator.ancestors(of: directory)
            let above = switch rule.reach {
            case .directory: [String]()
            case .repository: repositoryFolders(directory, files) ?? []
            case .repositoryOrTop: repositoryFolders(directory, files) ?? all
            case .belowHome: Array(all.prefix { $0 != files.home })
            }
            folders += above.dropFirst().flatMap { folder in (rule.above ?? rule.project).map { "\(folder)/\($0)" } }
        }
        // ~/.claude/skills が ~/.agents/skills へのリンクになっているときなどに、同じフォルダを 2 度探さない
        var seen = Set<String>()
        let found = folders.filter { seen.insert(files.resolved($0)).inserted }.flatMap { skills(in: $0, rule, files) }
        let names = found.map { skill -> String? in
            let fields = frontmatter(skill.data) ?? [:]
            if let hidden = rule.hidden, let value = fields[hidden.field], isTrue(value) == hidden.value { return nil }
            switch rule.description {
            case .optional: break
            case .present: if fields["description"] == nil { return nil }
            case .filled: if fields["description"]?.isEmpty ?? true { return nil }
            }
            if agent == .cursor, isOnlyForCursorEditor(skill.data) { return nil }
            if agent == .cursor || agent == .pi, hasBrokenHeader(skill.data) { return nil }
            if agent == .fx, !fxCanRead(skill.data) { return nil }
            let field = fields["name"].flatMap { $0.isEmpty ? nil : $0 }
            switch rule.name {
            case .folder: return skill.folder
            case .field: return agent == .hermes ? hermesCommand(field ?? skill.folder) : field ?? skill.folder
            case .requiredField: return field
            }
        }
        // 大文字と小文字だけが違う名前（research と、スキルの中にある Research）は声では区別できないので、浅いフォルダのほうを使う
        var chosen: [String: (name: String, depth: Int)] = [:]
        for case (let name?, let depth) in zip(names, found.map(\.depth)) where isCallable(name) && depth < chosen[name.lowercased()]?.depth ?? .max {
            chosen[name.lowercased()] = (name, depth)
        }
        return chosen.values.map(\.name).sorted()
    }

    /// フォルダの下のスキル。リンクが輪になっていても止まるように、同じ実体のフォルダは 1 度だけ見る
    private static func skills(in root: String, _ rule: Rule, _ files: any CommandFiles) -> [(folder: String, data: Data, depth: Int)] {
        let start = files.resolved(root), inside = start + "/"
        var found: [(folder: String, data: Data, depth: Int)] = [], visited: Set = [start]
        func search(_ folder: String, depth: Int, inSkill: Bool) {
            for entry in files.list(folder).sorted() where entry.hasSuffix("/") {
                let name = String(entry.dropLast()), path = "\(folder)/\(name)"
                // T3 Code と同じく、1 万フォルダでやめる
                guard visited.count <= 10_000, rule.hiddenFolders || !name.hasPrefix("."), !rule.ignored.contains(name),
                      !(inSkill && rule.ignoredInSkills.contains(name)) else { continue }
                let real = files.resolved(path)
                guard visited.insert(real).inserted else { continue }
                let data = files.read(path + "/SKILL.md")
                if let data { found.append((name, data, depth)) }
                guard depth < rule.depth, data == nil || rule.insideSkills, rule.entersOutsideLinks || real.hasPrefix(inside) else { continue }
                search(path, depth: depth + 1, inSkill: data != nil)
            }
        }
        search(root, depth: 1, inSkill: false)
        return found
    }

    /// Cursor のスキルのうち、metadata の surfaces に cli がないもの（エディタでだけ働く）
    private static func isOnlyForCursorEditor(_ data: Data) -> Bool {
        guard let lines = header(data)?.lines, lines.contains(where: { $0.contains("surfaces:") }) else { return false }
        let text = "\n" + lines.joined(separator: "\n")
        guard let surfaces = text.range(of: #"\n[ \t]+surfaces:.*[A-Za-z].*(\n[ \t]+-.*)*|\n[ \t]+surfaces:[ \t]*(\n[ \t]+-.*)+"#, options: .regularExpression)
        else { return false }
        return text[surfaces].range(of: #"\bcli\b"#, options: [.regularExpression, .caseInsensitive]) == nil
    }

    /// Hermes は、名前を小文字にして、空白と「_」を「-」に変え、ほかの記号を除いたものをコマンドにする（日本語の文字は残る）
    private static func hermesCommand(_ name: String) -> String {
        name.lowercased().replacingOccurrences(of: #"[ _]"#, with: "-", options: .regularExpression)
            .replacingOccurrences(of: #"[^\w-]"#, with: "", options: .regularExpression)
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

    /// Codex に最初から入っているスキルのフォルダ
    static let bundledCodexFolder = ".codex/skills/.system"
    /// プラグインの形のフォルダで、plugin.json を置く場所（先のものを使う）
    static let pluginFolders = [".codex-plugin", ".claude-plugin", ".cursor-plugin"]

    /// 最初から入っているスキルのうち、Codex 0.179.0 の app-server の一覧に出るもの。~/.codex/skills/.system には、
    /// ほかの版の Codex が置いた、ここでは使えないものもある
    private static let bundledCodexSkills: Set = ["create-statusline", "imagegen", "openai-docs", "review-agent", "skill-creator", "skill-installer"]

    /// ~/.codex/skills・~/.agents/skills と、作業フォルダからリポジトリのいちばん上までの .agents/skills。
    /// 名前は SKILL.md の name。プラグインの形をしたフォルダの中なら「プラグイン名:名前」になる。
    /// 同じ名前が 2 つあると Codex はどちらも使わないので除く。Codex の設定で入れたプラグインのスキルは入れない
    static func codex(directory: String?, in files: any CommandFiles) -> [String] {
        let system = files.home + "/" + bundledCodexFolder
        let user = [files.home + "/.codex/skills", files.home + "/.agents/skills", system]
        let disabled = disabledCodexSkills(files.read(files.home + "/.codex/config.toml"))
        let repository = directory.map { repositoryFolders($0, files) ?? [$0] } ?? []
        var paths: [String: Set<String>] = [:], plugins: [String: String?] = [:]
        /// いちばん近い、読める plugin.json の名前（Codex の namespace.rs と同じ決まり）
        func plugin(above folder: String) -> String? {
            for folder in T3ThreadLocator.ancestors(of: folder) {
                let name = plugins[folder] ?? pluginName(folder, files)
                plugins[folder] = .some(name)
                if let name { return name }
            }
            return nil
        }
        for folder in AgentWorkspace.unique(user + repository.map { $0 + "/.agents/skills" }) {
            for entry in files.folders(in: folder) where folder != system || bundledCodexSkills.contains(entry) {
                let skill = "\(folder)/\(entry)"
                guard let fields = frontmatter(files.read(skill + "/SKILL.md")) else { continue }
                let path = files.resolved(skill + "/SKILL.md")
                let base = fields["name"].flatMap { $0.isEmpty ? nil : $0 } ?? entry
                let name = plugin(above: (path as NSString).deletingLastPathComponent).map { "\($0):\(base)" } ?? base
                guard !disabled.contains(name), !disabled.contains(skill + "/SKILL.md"), !disabled.contains(path) else { continue }
                paths[name, default: []].insert(path)
            }
        }
        // 環境変数の名前（$HOME など）は、Codex がスキルとして扱わない
        let variables: Set = ["PATH", "HOME", "USER", "SHELL", "PWD", "TMPDIR", "TEMP", "TMP", "LANG", "TERM", "XDG_CONFIG_HOME"]
        return paths.filter { $0.value.count == 1 && isCallable($0.key) && !variables.contains($0.key.uppercased()) }.keys.sorted()
    }

    /// 作業フォルダからリポジトリのいちばん上まで。リポジトリでなければ nil
    private static func repositoryFolders(_ directory: String, _ files: any CommandFiles) -> [String]? {
        let all = T3ThreadLocator.ancestors(of: directory)
        return all.firstIndex { files.list($0).contains { $0 == ".git" || $0 == ".git/" } }.map { Array(all[...$0]) }
    }

    /// フォルダの plugin.json にある名前。空ならフォルダの名前。plugin.json がないか読めなければ nil
    private static func pluginName(_ folder: String, _ files: any CommandFiles) -> String? {
        struct Manifest: Decodable { var name: String? }
        guard let data = pluginFolders.lazy.compactMap({ files.read("\(folder)/\($0)/plugin.json") }).first,
              let manifest = try? JSONDecoder().decode(Manifest.self, from: data) else { return nil }
        let name = manifest.name ?? ""
        return name.allSatisfy(\.isWhitespace) ? (folder as NSString).lastPathComponent : name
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

    /// SKILL.md の先頭の「---」で挟んだ行。「---」で始まらなければ nil。閉じる「---」がなければ closed は false
    private static func header(_ data: Data) -> (lines: ArraySlice<Substring>, closed: Bool)? {
        // 本文は長いので、閉じる「---」の行までで切ってから行に分ける
        guard data.starts(with: Data("---".utf8)) else { return nil }
        var head = data, start = data.startIndex
        while let mark = data.range(of: Data("\n---".utf8), in: start..<data.endIndex) {
            start = mark.upperBound
            guard start == data.endIndex || data[start] == 10 || data[start] == 13 else { continue }  // 「-----」は閉じる行ではない
            head = data[..<start]
            break
        }
        let lines = String(decoding: head, as: UTF8.self).split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        guard lines.first == "---" else { return nil }
        let close = lines.dropFirst().firstIndex(of: "---")
        return (lines[1..<(close ?? lines.count)], close != nil)
    }

    /// SKILL.md の先頭の項目。値が次の行から始まるものは、最初の 1 行だけを読む。ファイルがなければ nil、項目がなければ空
    private static func frontmatter(_ data: Data?) -> [String: String]? {
        guard let data else { return nil }
        guard let header = header(data), header.closed else { return [:] }
        var fields: [String: String] = [:], open: String?
        for line in header.lines {
            guard line.first?.isWhitespace == false else {
                let text = line.trimmingCharacters(in: .whitespaces)
                if let key = open, !text.isEmpty, !text.hasPrefix("#") {
                    fields[key] = scalar(text[...])
                    open = nil
                }
                continue
            }
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = String(line[..<colon]), value = scalar(line[line.index(after: colon)...])
            let isBlock = value.range(of: #"^[|>][-+0-9]*$"#, options: .regularExpression) != nil
            fields[key] = isBlock ? "" : value
            open = isBlock || value.isEmpty ? key : nil
        }
        return fields
    }

    /// Cursor が YAML として読めない先頭の項目か。YAML 全体は調べず、よくある壊れ方だけを見る
    private static func hasBrokenHeader(_ data: Data) -> Bool {
        guard let header = header(data), header.closed else { return false }
        func matches(_ text: String, _ pattern: String) -> Bool { text.range(of: pattern, options: .regularExpression) != nil }
        let comment = #"([ \t]+#.*)?$"#
        var keys = Set<Substring>(), isPlain = false
        for line in header.lines {
            let text = line.trimmingCharacters(in: .whitespaces)
            if text.isEmpty || text.hasPrefix("#") { continue }
            // 引用符のない値の途中に「: 」があると、別の項目が始まったように見えて読めない
            func hasColon(_ text: String) -> Bool { matches(text.replacingOccurrences(of: #"[ \t]#.*"#, with: "", options: .regularExpression), #":([ \t]|$)"#) }
            if line.first?.isWhitespace == true {
                if isPlain, hasColon(text) { return true }
                continue
            }
            isPlain = false
            if matches(text, #"^-([ \t]|$)"#) { continue }
            guard let colon = line.range(of: #":([ \t]|$)"#, options: .regularExpression), keys.insert(line[..<colon.lowerBound]).inserted else { return true }
            let value = line[colon.upperBound...].trimmingCharacters(in: .whitespaces)
            switch value.first {
            case nil, "#", "|", ">", "&", "!": continue
            case "\"": if matches(value, #"^"([^"\\]|\\.)*""#), !matches(value, #"^"([^"\\]|\\.)*""# + comment) { return true }
            case "'": if matches(value, "^'([^']|'')*'"), !matches(value, "^'([^']|'')*'" + comment) { return true }
            case "[", "{":
                if let rest = afterFlow(value), !matches(String(rest), "^" + comment) { return true }
            case "@", "`", "%", "*", ",", "]", "}": return true
            default:
                if hasColon(value) || matches(value, #"^[-?]([ \t]|$)"#) { return true }
                isPlain = true
            }
        }
        return false
    }

    /// 「[…]」か「{…}」が閉じた後の文字。その行で閉じなければ nil
    private static func afterFlow(_ value: String) -> Substring? {
        var depth = 0, quote: Character?
        for i in value.indices {
            let c = value[i]
            if quote != nil {
                if c == quote { quote = nil }
            } else if c == "\"" || c == "'" {
                quote = c
            } else if "[{".contains(c) {
                depth += 1
            } else if "]}".contains(c) {
                depth -= 1
                if depth == 0 { return value[value.index(after: i)...] }
            }
        }
        return nil
    }

    /// fx が読める先頭の項目か。fx は YAML ではなく 1 行ずつ読み、name がないか空のものや、name と description を続きの行に書いたもの、
    /// 説明に制御文字があるもの、「|」の中で字下げが減るものを使わない
    private static func fxCanRead(_ data: Data) -> Bool {
        guard let header = header(data) else { return true }
        var seen = Set<String>(), isContinued = false, inBlock = false, indent: Int?
        func hasControl(_ text: String) -> Bool { text.unicodeScalars.contains { $0.value < 32 || $0.value == 127 } }
        guard header.closed else { return false }
        for line in header.lines {
            let text = line.trimmingCharacters(in: CharacterSet(charactersIn: " \t")), isIndented = line.first == " " || line.first == "\t"
            if text.isEmpty { continue }
            if inBlock, isIndented {
                let spaces = line.prefix { $0 == " " }.count
                guard spaces >= indent ?? 0, !hasControl(String(line)) else { return false }
                indent = indent ?? spaces
                continue
            }
            inBlock = false
            if text.hasPrefix("#") { continue }
            if isContinued, isIndented { return false }
            isContinued = false
            guard let colon = text.firstIndex(of: ":") else { continue }
            let key = text[..<colon].trimmingCharacters(in: .whitespaces), value = text[text.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            guard key == "name" || key == "description" else { continue }
            guard seen.insert(key).inserted else { return false }
            if key == "description", [">", ">-", "|"].contains(value) {
                (inBlock, indent) = (true, nil)
                continue
            }
            let quotes: [Character?] = ["\"", "'"]
            if value.hasPrefix("|") || value.hasPrefix(">") { return false }
            if quotes.contains(value.first) || quotes.contains(value.last), value.count < 2 || value.first != value.last { return false }
            if hasControl(value) || key == "name" && ["", "\"\"", "''"].contains(value) { return false }
            isContinued = true
        }
        return seen.contains("name")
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
