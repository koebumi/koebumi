import Foundation

/// SSH 先のマシン
struct RemoteHost: Hashable {
    /// ssh に渡す接続先（-p・-l などの引数を含む）
    var arguments: [String]
    /// SSH 先の作業フォルダ。分からなければ、SSH 先で話している相手のエージェントが動いているフォルダを探す
    var directory: String?
}

enum SSH {
    /// 対話で使っている ssh（ssh mercury、ssh -p 2222 me@host、ssh -t host tmux attach）の、接続に要る引数と接続先。
    /// コマンドを実行するもの（herdr が裏で使う ssh など）や、転送だけのもの（-N）は nil
    static func connection(_ arguments: [String]) -> [String]? {
        guard let first = arguments.first, (first as NSString).lastPathComponent == "ssh" else { return nil }
        var kept: [String] = []
        var tty = false
        var i = 1
        while i < arguments.count, arguments[i].hasPrefix("-"), arguments[i] != "-" {
            let option = arguments[i]
            i += 1
            if option == "--" { break }
            var flags = option.dropFirst()
            while let flag = flags.popFirst() {
                if "bceilmopBDEFIJLOPQRSwW".contains(flag) {
                    // 値を取るオプション（-p2222 と続けて書いても、-p 2222 と分けてもよい）
                    let value = flags.isEmpty ? arguments[safe: i] ?? "" : String(flags)
                    if flags.isEmpty { i += 1 }
                    flags = ""
                    // 接続の操作（-O exit）、問い合わせ（-Q cipher）、標準入出力の転送（-W）
                    if "OQW".contains(flag) { return nil }
                    if "FiJlop".contains(flag) { kept += ["-\(flag)", value] }
                } else if "NfGV".contains(flag) {
                    // 転送だけ（-N）、裏で動かす（-f）、設定や版の表示（-G・-V）
                    return nil
                } else if flag == "t" {
                    tty = true
                } else if "46".contains(flag) {
                    kept.append("-\(flag)")
                }
            }
        }
        guard let destination = arguments[safe: i] else { return nil }
        // 「ssh host ls」のようにコマンドを付けたものは対話で使っていない（-t を付けた「ssh -t host tmux attach」は対話）
        guard i + 1 == arguments.count || tty else { return nil }
        return kept + [destination]
    }
}

/// ssh で読んだ SSH 先のファイル（スラッシュコマンドとスキルを探すフォルダの中身、SKILL.md の先頭、プラグインの一覧）
struct RemoteFiles: CommandFiles, Equatable {
    var home = ""
    /// SSH 先の作業フォルダ（分からなければ nil）
    var directory: String?
    var folders: [String: [String]] = [:]
    var plugins: Data?
    /// 読んだファイル（SKILL.md は先頭の項目だけ、プラグインの plugin.json は、あることだけが分かる空の中身）
    var contents: [String: String] = [:]

    func list(_ path: String) -> [String] { folders[path] ?? [] }
    func read(_ path: String) -> Data? {
        path == home + "/.claude/plugins/installed_plugins.json" ? plugins : contents[path].map { Data($0.utf8) }
    }

    /// 読むものはエージェントで違うので、組ごとに覚える
    private struct Key: Hashable { var host: RemoteHost, agent: CodingAgent }
    private static let lock = NSLock()
    private static var cache: [Key: (date: Date, files: RemoteFiles)] = [:]

    /// SSH 先のファイルを ssh で読む。1 分のあいだ覚えておき、つなげなかったときは前に読んだものを使う
    static func read(_ host: RemoteHost, for agent: CodingAgent) -> RemoteFiles? {
        let key = Key(host: host, agent: agent)
        let cached = lock.withLock { cache[key] }
        if let cached, Date().timeIntervalSince(cached.date) < 60 { return cached.files }
        // パスワードを聞かない（BatchMode）。ssh の設定にある転送や RemoteCommand は使わない
        let options = ["-o", "BatchMode=yes", "-o", "ConnectTimeout=2", "-o", "ControlMaster=no", "-o", "RemoteCommand=none",
                       "-o", "ClearAllForwardings=yes", "-T"]
        guard let data = Subprocess.run("/usr/bin/ssh", options + host.arguments + ["sh", "-s"],
                                        input: Data(script(for: agent, directory: host.directory).utf8), timeout: 3),
              let files = parse(data)
        else { return cached?.files }
        lock.withLock { cache[key] = (Date(), files) }
        return files
    }

    /// SSH 先の作業フォルダのファイル（git のリポジトリでなければ空）
    var projectFiles: ProjectFiles {
        ProjectFiles(lsFiles: (folders[":git-files"] ?? []).joined(separator: "\n"),
                     status: (folders[":git-status"] ?? []).joined(separator: "\n"))
    }

    /// SSH 先で、そのエージェントのコマンドとスキルを探すフォルダの中身と、作業フォルダのファイルをまとめて書き出す（1 回の接続で済ませる）。
    /// 作業フォルダが分からなければ、自分のそのエージェントのプロセスがみな同じフォルダにいるときだけ、そのフォルダを使う（Linux の /proc で読む）。
    /// /proc/番号/stat の、名前を閉じる「)」から 5 つ目は制御端末の番号で、なければ 0
    static func script(for agent: CodingAgent, directory: String?) -> String {
        func quoted(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: #"'\''"#) + "'" }
        let patterns = AgentWorkspace.remotePatterns(for: agent) ?? ("^$", "", false)
        return #"""
        list() { printf '\001%s\n' "$1"; ls -1pL "$1" 2>/dev/null; }
        pids() { pgrep -u "$(id -u)" -f "$1" 2>/dev/null; }
        folders() {
          other=\#(quoted(patterns.other))
          [ -z "$other" ] || other=" $(pids "$other" | tr '\n' ' ')"
          for p in $(pids \#(quoted(patterns.conversation))); do
            case "$other" in *" $p "*) continue ;; esac
            \#(patterns.needsTerminal ? #"s=$(cat "/proc/$p/stat" 2>/dev/null); set -- ${s##*) }; [ "${5:-0}" != 0 ] || continue"# : ":")
            readlink "/proc/$p/cwd"
          done | sort -u
        }
        d=\#(quoted(directory ?? ""))
        if [ -z "$d" ]; then
          d=$(folders)
          case "$d" in *'
        '*) d= ;; esac
        fi
        printf '\002%s\n' "$HOME" "$d"
        \#(agent == .claudeCode ? claudeCommands : skills(for: agent))
        if [ -n "$d" ] && command -v git >/dev/null 2>&1; then
          printf '\001%s\n' ':git-files'; git -c core.quotepath=false -C "$d" ls-files --cached --others --exclude-standard 2>/dev/null | head -n \#(ProjectFiles.limit)
          printf '\001%s\n' ':git-status'; git -c core.quotepath=false -C "$d" status --porcelain 2>/dev/null | head -n 200
        fi
        \#(agent == .claudeCode ? claudePlugins : #"printf '\003\n'"#)
        exit 0
        """#
    }

    /// Claude Code のスキルとコマンドのフォルダの中身
    private static let claudeCommands = #"""
        list "$HOME/.claude/skills"; list "$HOME/.claude/commands"
        if [ -n "$d" ]; then list "$d/.claude/skills"; list "$d/.claude/commands"; fi
        """#
    private static let claudePlugins = #"""
        f="$HOME/.claude/plugins/installed_plugins.json"
        grep -o '"installPath" *: *"[^"]*"' "$f" 2>/dev/null | sed 's/.*"\([^"]*\)"$/\1/' | while IFS= read -r p; do list "$p/skills"; list "$p/commands"; done
        printf '\003\n'; cat "$f" 2>/dev/null
        """#

    /// AgentSkills が一覧を作るのに使うファイルを書き出す。探すのは、ホームと、作業フォルダからリポジトリのいちばん上までにある、
    /// そのエージェントのフォルダ。スキルの数だけプロセスを起動しないよう、find と awk を 1 回ずつ使う。
    /// 読むのは SKILL.md の先頭の「---」で挟んだ所だけで、500 個、1 個 60 行、1 行 400 バイト、全部で 200 KB まで。
    /// 同じファイルへのリンク（番号と名前が同じもの）は 1 つにまとめる
    private static func skills(for agent: CodingAgent) -> String {
        let home = AgentSkills.folders(for: agent, home: "$HOME", directory: nil)
        let project = AgentSkills.folders(for: agent, home: "$HOME", directory: "$a").dropFirst(home.count)
        func words(_ folders: some Sequence<String>) -> String { folders.map { "\"\($0)\"" }.joined(separator: " ") }
        return #"""
        set -- \#(words(home))
        r=; a=$d
        while [ -n "$a" ]; do
          if [ -e "$a/.git" ]; then r=$a; printf '\001%s\n.git\n' "$a"; break; fi
          a=${a%/*}
        done
        a=$d
        while [ -n "$a" ]; do
          set -- "$@" \#(words(project))
          if [ -z "$r" ] || [ "$a" = "$r" ]; then break; fi
          a=${a%/*}
        done
        \#(agent == .codex ? codexSettings : ":")
        [ $# = 0 ] || find -L "$@" -maxdepth 4 \( -name node_modules -o -name '.?*' ! -name .system ! -name .codex-plugin ! -name .claude-plugin \) -prune \
          -o -type f \( -name SKILL.md -o -name plugin.json \) -exec ls -1Li {} + 2>/dev/null | LC_ALL=C awk '
          {
            id = $1; f = $0; sub(/^ *[0-9]+ /, "", f); n = split(f, part, "/")
            if (part[n] == "SKILL.md" && seen[id "/" part[n - 1]]++) next
            if (++count > 500 || size > 200000) exit
            printf "\004%s\n", f
            if (part[n] != "SKILL.md") next
            for (i = 0; i < 60 && (getline line < f) > 0; i++) {
              sub(/\r$/, "", line); gsub("[\001-\004]", "", line)
              if (i == 0 && line != "---") break
              line = substr(line, 1, 400); size += length(line) + 1; print line
              if (i > 0 && line == "---") break
            }
            if (i == 60) print "---"
            close(f)
          }'
        """#
    }

    /// Codex のプロンプトのフォルダの中身、プラグインのフォルダか、config.toml のスキルを切る項目（ほかの項目は、鍵を含むことがあるので読まない）
    private static let codexSettings = #"""
        list "$HOME/.codex/prompts"
        a=$d
        while [ -n "$a" ]; do
          for m in .codex-plugin .claude-plugin; do [ ! -f "$a/$m/plugin.json" ] || printf '\004%s\n' "$a/$m/plugin.json"; done
          a=${a%/*}
        done
        printf '\004%s\n' "$HOME/.codex/config.toml"
        awk '/^[ \t]*\[/ { on = /^[ \t]*\[\[skills\.config\]\]/ } on' "$HOME/.codex/config.toml" 2>/dev/null | tr -d '\001-\004' | head -n 1000
        """#

    /// script の出力を読む。\u{2} の行はホームと作業フォルダ、\u{1} の行はフォルダのパス（続く行がその中身）、
    /// \u{4} の行はファイルのパス（続く行がその中身）、\u{3} の後はプラグインの一覧
    static func parse(_ output: Data) -> RemoteFiles? {
        let text = String(decoding: output, as: UTF8.self)
        // 最後まで書き出せなかったものは使わない
        guard let end = text.range(of: "\u{3}\n") else { return nil }
        var files = RemoteFiles()
        var header: [String] = []
        var folder: String?, file: String?
        for line in text[..<end.lowerBound].split(separator: "\n") {
            if line.hasPrefix("\u{2}") {
                header.append(String(line.dropFirst()))
            } else if line.hasPrefix("\u{1}") {
                (folder, file) = (String(line.dropFirst()), nil)
            } else if line.hasPrefix("\u{4}") {
                (folder, file) = (nil, String(line.dropFirst()))
                files.contents[file!] = ""
                files.addFolders(of: file!)
            } else if let file {
                files.contents[file, default: ""] += line + "\n"
            } else if let folder {
                files.folders[folder, default: []].append(String(line))
            }
        }
        guard let home = header.first, !home.isEmpty else { return nil }
        files.home = home
        files.directory = header.dropFirst().first.flatMap { $0.isEmpty ? nil : $0 }
        let json = text[end.upperBound...]
        files.plugins = json.isEmpty ? nil : Data(json.utf8)
        return files
    }

    /// 見つけた SKILL.md までのフォルダを、上のフォルダの中身に足す（分類のフォルダは 2 つまで重なる）
    private mutating func addFolders(of file: String) {
        guard file.hasSuffix("/SKILL.md") else { return }
        var path = (file as NSString).deletingLastPathComponent
        for _ in 0..<3 {
            let parent = (path as NSString).deletingLastPathComponent, entry = (path as NSString).lastPathComponent + "/"
            if folders[parent]?.contains(entry) != true { folders[parent, default: []].append(entry) }
            path = parent
        }
    }
}
