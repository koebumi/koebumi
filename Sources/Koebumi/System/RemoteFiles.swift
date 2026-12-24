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
    /// 読んだファイル（SKILL.md は先頭の項目だけ、config.toml はスキルを切る項目だけ）
    var contents: [String: String] = [:]
    /// SSH 先のリンクと、その実体。スキルのフォルダの中身と SKILL.md は、実体のパスで 1 度だけ入っている
    var links: [String: String] = [:]

    func list(_ path: String) -> [String] {
        let real = resolved(path)
        return (folders[path] ?? []) + (real == path ? [] : folders[real] ?? [])
    }

    func read(_ path: String) -> Data? {
        if path == home + "/.claude/plugins/installed_plugins.json" { return plugins }
        let folder = resolved((path as NSString).deletingLastPathComponent)
        return (contents[path] ?? contents[folder + "/" + (path as NSString).lastPathComponent]).map { Data($0.utf8) }
    }

    /// 書き出したリンクだけをたどる（この Mac のリンクは、SSH 先のパスには当てはまらない）
    func resolved(_ path: String) -> String {
        guard !links.isEmpty else { return path }
        return path.split(separator: "/").reduce("") { folder, name in
            let next = "\(folder)/\(name)"
            return links[next] ?? next
        }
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
    /// /proc/番号/stat の、名前を閉じる「)」から 5 つ目は制御端末の番号で、なければ 0。
    /// 「/」で始まらない作業フォルダは、どこから見たものか分からないので使わない（「~」はホームに直す）。
    /// 作業フォルダの中は、よそから取ってきたリポジトリのこともあるので、出力の区切りを偽れる、制御文字の入ったパスは使わない。
    /// 最初の改行は、ログインの設定が改行なしで出した文字と、ホームの行を分けるため
    static func script(for agent: CodingAgent, directory: String?) -> String {
        func quoted(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: #"'\''"#) + "'" }
        let patterns = AgentWorkspace.remotePatterns(for: agent) ?? ("^$", "", false)
        return #"""
        printf '\n'
        list() { printf '\001%s\n' "$1"; ls -1pL "$1" 2>/dev/null; }
        pids() { pgrep -u "$(id -u)" -f "$1" 2>/dev/null; }
        folders() {
          close=')'
          other=\#(quoted(patterns.other))
          [ -z "$other" ] || other=" $(pids "$other" | tr '\n' ' ')"
          for p in $(pids \#(quoted(patterns.conversation))); do
            case "$other" in *" $p "*) continue ;; esac
            \#(patterns.needsTerminal ? #"s=$(cat "/proc/$p/stat" 2>/dev/null); s=${s##*"$close" }; set -- $s; [ "${5:-0}" != 0 ] || continue"# : ":")
            readlink "/proc/$p/cwd"
          done | sort -u
        }
        d=\#(quoted(directory ?? ""))
        if [ -z "$d" ]; then
          d=$(folders)
          case "$d" in *'
        '*) d= ;; esac
        fi
        case "$d" in "~") d=$HOME ;; "~/"*) d=$HOME/${d#??} ;; esac
        case "$d" in *[[:cntrl:]]*) d= ;; /*) p=$(cd "$d" 2>/dev/null && pwd) && d=$p ;; *) d= ;; esac
        printf '\002%s\n' "$HOME" "$d"
        \#(agent == .claudeCode ? claudeCommands : skills(for: agent))
        if [ -n "$d" ] && command -v git >/dev/null 2>&1; then
          printf '\001%s\n' ':git-files'; git -c core.quotepath=false -C "$d" ls-files --cached --others --exclude-standard 2>/dev/null | head -n \#(ProjectFiles.limit)
          printf '\001%s\n' ':git-status'; GIT_OPTIONAL_LOCKS=0 git -c core.quotepath=false -C "$d" status --porcelain 2>/dev/null | head -n 200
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

    /// SSH 先で探す深さの上限。決まりではもっと深くまで探すエージェント（Hermes・Pi）も、ここまでにする
    private static let depthLimit = 10

    /// AgentSkills が一覧を作るのに使うファイルを書き出す。どこを何段まで探すかは AgentSkills の決まりから取り、
    /// ここでは候補を広めに書き出すだけで、どれを使うかは AgentSkills が決める。
    /// スキルの数だけプロセスを起動しないよう、フォルダはシェルだけでたどり（リンクの実体は cd -P で分かる）、中身は awk 1 つで読む。
    /// 浅いフォルダから順に見て、リンクの先は 1 度だけたどる。上限で切れるのは、深いものからになる。
    /// 上限は、調べるフォルダが 3000、ファイルが 500、SKILL.md は先頭の「---」で挟んだ所の 60 行、全部で約 350 KB。
    /// 遅いディスクでも時間切れで全部を失わないよう、調べ始めて 2 秒たったら、そこまでに見つけたものにする
    private static func skills(for agent: CodingAgent) -> String {
        guard let rule = AgentSkills.rule(for: agent) else { return ":" }
        let isCodex = agent == .codex
        func words(_ folders: [String], in base: String) -> String { folders.map { "\"\(base)/\($0)\"" }.joined(separator: " ") }
        func pattern(_ names: Set<String>) -> String { names.sorted().map { "'\($0)'" }.joined(separator: "|") }
        // 上のフォルダは、どこまで見るか（a から始めて、t まで）
        let top = switch rule.reach {
        case .directory: "t=$d"
        case .repository: "t=${r:-$d}"
        case .repositoryOrTop: "t=$r"
        case .belowHome: "t=$HOME"
        }
        return #"""
        \#(isCodex ? codexSettings : ":")
        set -- \#(words(rule.user + (isCodex ? [AgentSkills.bundledCodexFolder] : []), in: "$HOME"))
        \#(rule.project.isEmpty ? ":" : #"[ -z "$d" ] || set -- "$@" "# + words(rule.project, in: "$d"))
        r=; a=$d
        while [ -n "$a" ]; do
          if [ -e "$a/.git" ]; then r=$a; printf '\001%s\n.git\n' "$a"; break; fi
          a=${a%/*}
        done
        a=$d; \#(top)
        while [ -n "$a" ] && [ "$a" != "$t" ]; do
          a=${a%/*}
          [ -z "$a" ] || set -- "$@" \#(words(rule.above ?? rule.project, in: "$a"))
        done
        nl='
        '
        # 改行で区切った文字列を、引数に分ける
        split='IFS=$nl; set -f; set -- $list; set +f; unset IFS'
        # $1 のフォルダと、その上のフォルダの plugin.json
        plugins() {
          a=$1
          while [ -n "$a" ]; do
            for m in \#(AgentSkills.pluginFolders.joined(separator: " ")); do
              if [ -f "$a/$m/plugin.json" ] && [ -r "$a/$m/plugin.json" ]; then printf '\004%s\n' "$a/$m/plugin.json"; fi
            done
            a=${a%/*}
            if [ "$a" = "$above" ]; then break; fi
          done
          above=${1%/*}
        }
        # 調べるフォルダのどれかの中に、$1 があるか
        inside() {
          o=$roots
          while [ -n "$o" ]; do
            q=${o%%"$nl"*}; o=${o#*"$nl"}
            case "$1" in "$q"/*) return 0 ;; esac
          done
          return 1
        }
        walk() {
          queue=; seen=$nl; depth=1; count=0; above=; began=$(date +%s)
          for x; do
            cd -P "$x" 2>/dev/null || continue
            case "$x$PWD" in *[[:cntrl:]]*) continue ;; esac
            [ "$PWD" = "$x" ] || printf '\005%s\006%s\n' "$x" "$PWD"
            case "$seen" in *"$nl$PWD$nl"*) continue ;; esac
            seen=$seen$PWD$nl; queue=$queue$PWD$nl
          done
          roots=$queue
          while [ -n "$queue" ] && [ "$depth" -le \#(min(rule.depth, depthLimit)) ] && [ "$count" -lt 3000 ]; do
            list=$queue; eval "$split"
            queue=; found=; linked=
            for x; do
              skill=
              if [ "$depth" -gt 1 ] && [ -f "$x/SKILL.md" ] && [ -r "$x/SKILL.md" ]; then skill=1; fi
              printf '\001%s\n' "$x"
              for y in "$x"/*/\#(rule.hiddenFolders ? #" "$x"/.*/"# : ""); do
                y=${y%/}; name=${y##*/}
                case "$name" in '*'|.|..|'.*'|*[[:cntrl:]]*\#(rule.ignored.isEmpty ? "" : "|" + pattern(rule.ignored))) continue ;; esac
                \#(rule.ignoredInSkills.isEmpty ? ":" : #"case "$skill/$name" in "# + pattern(Set(rule.ignoredInSkills.map { "1/" + $0 })) + ") continue ;; esac")
                count=$((count + 1)); [ "$count" -le 3000 ] || break 2
                if [ $((count % 50)) = 0 ] && [ $(($(date +%s) - began)) -ge 2 ]; then count=3000; break 2; fi
                printf '%s/\n' "$name"
                real=$y; enter=1
                if [ -h "$y" ]; then
                  cd -P "$y" 2>/dev/null || continue
                  real=$PWD
                  case "$real" in *[[:cntrl:]]*) continue ;; esac
                  printf '\005%s\006%s\n' "$y" "$real"
                  case "$seen" in *"$nl$real$nl"*) enter= ;; esac
                  \#(rule.entersOutsideLinks ? ":" : #"inside "$real" || enter="#)
                fi
                if [ -f "$real/SKILL.md" ] && [ -r "$real/SKILL.md" ]; then
                  found=$found$real$nl
                  [ ! -h "$real/SKILL.md" ] || linked=$linked$real/SKILL.md$nl
                  \#(rule.insideSkills ? ":" : "enter=")
                fi
                if [ -n "$enter" ]; then
                  queue=$queue$real$nl
                  [ "$real" = "$y" ] || seen=$seen$real$nl
                fi
              done
            done
            \#(isCodex ? codexPlugins : ":")
            list=$found; eval "$split"
            for x; do printf '\004%s/SKILL.md\n' "$x"; done
            depth=$((depth + 1))
          done
        }
        { LC_ALL=C; walk "$@"; } 2>/dev/null | LC_ALL=C awk '
          function put(line) { size += length(line) + 1; print line }
          # 長い行の先頭。引用符で終わる行は、途中で切っても引用符を閉じておく（閉じていないと、読めないスキルとみなされる）
          function cut(line, width,   end) {
            if (length(line) <= width) return line
            end = line; sub(/[ \t]+$/, "", end); end = substr(end, length(end))
            line = substr(line, 1, width)
            if (end != "\"" && end != "\047") return line
            sub(/\\+$/, "", line)
            return line end
          }
          # plugin.json のうち、いちばん外側の name だけ。ほかの設定へのリンクかもしれないので、中身は書き出さない
          function manifest(f,   line, t, lines, started, depth, key, isValue, name) {
            while ((getline line < f) > 0) {
              if (++lines > 1000 || length(line) > 20000) return ""
              while (match(line, /"([^"\\]|\\.)*"|[][{}:,]|[^][{}:," \t\r]+/)) {
                t = substr(line, RSTART, RLENGTH); line = substr(line, RSTART + RLENGTH)
                if (!depth && (started || t != "{")) return ""
                started = 1
                if (t == "}" || t == "]") { depth--; continue }
                if (depth == 1) {
                  if (t == ",") { key = ""; isValue = 0 }
                  else if (t == ":") isValue = 1
                  else if (!isValue) key = t
                  else if (key == "\"name\"") name = t
                }
                if (t == "{" || t == "[") depth++
              }
            }
            if (!started || depth) return ""
            if (name == "" || name == "null") return "{}"
            return name ~ /^"/ ? "{\"name\":" name "}" : ""
          }
          { mark = substr($0, 1, 1) }
          size > 350000 || files >= 500 { exit }
          mark == "\001" { on = !known[$0]++; if (on) put($0); next }
          mark == "\005" { if (!known[$0]++) put($0); next }
          mark != "\004" { if (on) put($0); next }
          known[$0]++ { next }
          {
            files++; put($0); f = substr($0, 2)
            if (f !~ /\/SKILL\.md$/) { put(manifest(f)); close(f); next }
            # 長い説明の書き間違いまで見分けられるよう、多すぎないうちは 1 行を長めに読む
            width = size < 200000 ? 1500 : 400
            for (i = 0; (getline line < f) > 0; i++) {
              # 区切りに使う文字は、ほかの制御文字に変える（消すと、制御文字のあるスキルを使わない fx で結果が変わる）
              sub(/\r$/, "", line); gsub("[\001-\006]", "\007", line)
              if (i == 0 && line != "---" || i > 20000) break
              if (i < 60 || line == "---") put(cut(line, width))
              if (i > 0 && line == "---") break
            }
            close(f)
          }'
        """#
    }

    /// Codex のプロンプトのフォルダの中身と、config.toml のスキルを切る項目（ほかの項目は、鍵を含むことがあるので読まない）
    private static let codexSettings = #"""
        list "$HOME/.codex/prompts"
        printf '\004%s\n' "$HOME/.codex/config.toml"
        awk '/^[ \t]*\[/ { on = /^[ \t]*\[\[skills\.config\]\]/ } on' "$HOME/.codex/config.toml" 2>/dev/null | tr -d '\001-\006\r' | head -n 1000
        """#

    /// Codex のスキルの名前を決めるもの。SKILL.md がリンクのときの実体と、実体より上にある plugin.json
    private static let codexPlugins = #"""
        list=$linked; eval "$split"
            if [ $# -gt 0 ]; then
              targets=$(realpath "$@")$nl
              for x; do
                real=${targets%%"$nl"*}; targets=${targets#*"$nl"}
                case "$real" in *[[:cntrl:]]*) continue ;; esac
                [ -z "$real" ] || { printf '\005%s\006%s\n' "$x" "$real"; plugins "${real%/*}"; }
              done
            fi
            list=$found; eval "$split"
            for x; do plugins "$x"; done
        """#

    /// script の出力を読む。\u{2} の行はホームと作業フォルダ、\u{1} の行はフォルダのパス（続く行がその中身）、
    /// \u{4} の行はファイルのパス（続く行がその中身）、\u{5} の行はリンクと実体（間に \u{6}）、\u{3} の後はプラグインの一覧
    static func parse(_ output: Data) -> RemoteFiles? {
        // 最後まで書き出せなかったものは使わない
        guard let end = output.range(of: Data("\u{3}\n".utf8)) else { return nil }
        var files = RemoteFiles()
        var header: [String] = []
        var folder: String?, file: String?
        // Swift の文字では「\r\n」が 1 文字になるので、バイトのまま行に分ける
        for bytes in output[..<end.lowerBound].split(separator: 10) {
            let line = String(decoding: bytes, as: UTF8.self), rest = String(line.dropFirst())
            switch bytes.first {
            case 1: (folder, file) = (rest, nil)
            case 2: header.append(rest)
            case 4:
                (folder, file) = (nil, rest)
                files.contents[rest] = ""
            case 5:
                let parts = rest.split(separator: "\u{6}")
                // ホームの最後に「/」があると「//」が混じるので、resolved でたどる形にそろえる
                if parts.count == 2 { files.links["/" + parts[0].split(separator: "/").joined(separator: "/")] = String(parts[1]) }
            default:
                if let file {
                    files.contents[file, default: ""] += line + "\n"
                } else if let folder {
                    files.folders[folder, default: []].append(line)
                }
            }
        }
        guard let home = header.first, !home.isEmpty else { return nil }
        files.home = home
        files.directory = header.dropFirst().first.flatMap { $0.isEmpty ? nil : $0 }
        let json = output[end.upperBound...]
        files.plugins = json.isEmpty ? nil : Data(json)
        return files
    }
}
