import Foundation
import ApplicationServices

/// 話しかける相手のコーディングエージェント。見つかったら、話した内容をエージェントへの指示として整形する。
/// 端末のエージェントは画面から、T3 Code（Claude Code や Codex を動かすデスクトップアプリ）は bundle ID で見分ける。
/// herdr や tmux の中、SSH 先で動いていると端末アプリの子プロセスからは見つからないので、画面に出る入力欄や表示で見分ける。
enum CodingAgent: String, CaseIterable {
    case claudeCode, codex, gemini, openCode, cursor, copilot, pi, antigravity, kiro, muse, fx, hermes, t3Code

    var name: String {
        switch self {
        case .claudeCode: return "Claude Code"
        case .codex: return "Codex"
        case .gemini: return "Gemini CLI"
        case .openCode: return "OpenCode"
        case .cursor: return "Cursor CLI"
        case .copilot: return "GitHub Copilot CLI"
        case .pi: return "Pi"
        case .antigravity: return "Antigravity CLI"
        case .kiro: return "Kiro CLI"
        case .muse: return "Muse Code"
        case .fx: return "fx"
        case .hermes: return "Hermes Agent"
        case .t3Code: return "T3 Code"
        }
    }

    /// 画面の文字を読んでエージェントを探す端末アプリ（bundle ID の先頭）
    private static let terminalBundleIDs = [
        "com.mitchellh.ghostty", "com.apple.Terminal", "com.googlecode.iterm2", "dev.warp",
        "com.github.wez.wezterm", "net.kovidgoyal.kitty", "org.alacritty",
    ]

    static func isTerminal(_ bundleID: String?) -> Bool {
        guard let bundleID else { return false }
        return terminalBundleIDs.contains { bundleID.hasPrefix($0) }
    }

    /// 画面を読まなくても、アプリだけでエージェントへの入力とわかるもの（T3 Code。T3Code.swift）
    static func app(_ bundleID: String?) -> CodingAgent? {
        bundleID?.hasPrefix(T3Code.bundleID) == true ? .t3Code : nil
    }

    /// エージェントへの入力かを調べるアプリか。アプリの種類を指定していれば、指定した種類のままにする
    static func shouldLocate(_ bundleID: String?, overrides: [String: AppCategory]) -> Bool {
        guard let bundleID, overrides[bundleID] == nil else { return false }
        return isTerminal(bundleID) || app(bundleID) != nil
    }

    /// 履歴やプロンプトに出すアプリ名。左右に並べた画面で両方動いていれば「Claude Code / Codex」
    static func label(_ agents: [CodingAgent]) -> String {
        agents.map(\.name).joined(separator: " / ")
    }

    /// アプリ名がエージェントの名前か（履歴から再処理するときも、エージェントへの指示として整形するため）
    static func isLabel(_ appName: String) -> Bool {
        let names = appName.components(separatedBy: " / ")
        return names.allSatisfy { name in allCases.contains { $0.name == name } }
    }

    // MARK: - 画面から見分ける

    /// 端末の画面から、動いているエージェントを探す。左右に並べた画面のどれに入力するかは画面の文字からはわからないので、
    /// 見つかったものをすべて返す
    static func detect(in screen: String) -> [CodingAgent] {
        let found = Set(panes(of: screen).flatMap(agents(in:)))
        return allCases.filter(found.contains)
    }

    /// 1 つの区画に出ているエージェント。会話の中に別のエージェントの枠の絵があると、その形も見つかるので、
    /// Claude Code か Codex とほかのエージェントが同じ区画に見つかったら、画面のいちばん下にある入力欄だけを使う
    private static func agents(in rows: [String]) -> [CodingAgent] {
        let shown = allCases.compactMap { agent in agent.inputRow(in: rows).map { (agent: agent, row: $0) } }
        let others = shown.filter { $0.agent != .claudeCode && $0.agent != .codex }
        guard !others.isEmpty, others.count < shown.count, let last = shown.max(by: { $0.row < $1.row }) else { return shown.map(\.agent) }
        return [last.agent]
    }

    /// 左右に並べた画面を、区画ごとの行に分ける
    private static func panes(of screen: String) -> [[String]] {
        // 行末の空白を削って渡す端末もあるので、いちばん長い行に幅をそろえてから画面を分ける
        var rows = screen.components(separatedBy: "\n")
        while rows.last?.isEmpty == true { rows.removeLast() }
        let width = rows.map(TerminalView.displayWidth).max() ?? 0
        let grid = rows.map { $0 + String(repeating: " ", count: width - TerminalView.displayWidth($0)) }.joined(separator: "\n")
        return TerminalView.panes(in: grid)?.map { $0.rows(grid) } ?? [rows]
    }

    /// 入力欄の形で見分ける。エージェントの会話に出てくる語（「Ask Codex to do anything」の説明など）は字下げされているので、
    /// 行の先頭から始まる入力欄だけを見る。Claude Code は許可の確認を出している間は入力欄を消すので、確認の形でも見分ける。
    /// 返すのは、いちばん下の入力欄がある行の番号（なければ nil）
    private func inputRow(in rows: [String]) -> Int? {
        switch self {
        case .claudeCode: return [Self.claudeInputBox(rows), Self.permissionPrompt(rows, atBottom: true)].compactMap { $0 }.max()
        case .codex: return Self.codexComposer(rows)
        case .copilot: return Self.copilotInputBox(rows)
        case .pi: return Self.piInputBox(rows)
        case .hermes: return Self.hermesInputBox(rows)
        case .openCode: return Self.openCodeInputBox(rows)
        case .gemini: return Self.geminiInputBox(rows)
        case .cursor: return Self.cursorInputBox(rows)
        case .kiro: return Self.kiroPrompt(rows)
        // 入力欄の形を確かめられていないので、herdr に聞くか、プロセスで確かめたとき（AgentWorkspace.checked）だけ見分ける
        case .antigravity, .muse, .fx: return nil
        case .t3Code: return nil  // 端末では動かない
        }
    }

    // MARK: - 許可の確認

    /// Claude Code の許可の確認が出ていて、画像を受け取る入力欄がないか。画面を左右に分けていれば、どの区画に入力するかわからないので false
    static func showsPermissionPrompt(in screen: String) -> Bool {
        let panes = panes(of: screen)
        return panes.count == 1 && showsPermissionPrompt(in: panes[0])
    }

    /// Claude Code 2.1 の許可の確認。1 桁下げた問い（Do you want to proceed?・Do you want to create notes.txt?。幅が狭いと折り返す）の下に、
    /// 「 ❯ 1. Yes」「   2. …」の選択肢が並び（長い選択肢は 6 桁下げて折り返す）、すぐ下に「Esc to cancel」
    /// （2.1.357 では「tab to amend · esc to cancel」。幅が狭いと折り返す）の行がある。
    /// Tab で選択肢に文を書く欄を開くと、選択肢の文が変わり、案内の行は「esc to cancel」だけになる。
    /// 確認が出ているときに文を貼り付けると、案内の行が消えて下に入力欄が開くので、確認とはみなさない（hasClaudeInputBox で見分ける）。
    /// 会話の中に同じ文が出ても、2 桁以上下げてあるので拾わない。atBottom なら、確認は画面のいちばん下に出るので、
    /// その下に 2 行以上続いていれば（上下に分けた画面の別の区画）数えない。1 行までは tmux の状態の行とみなす。
    /// herdr から読んだ区画は、選んでいる区画だけなので atBottom にしない
    static func showsPermissionPrompt(in rows: [String], atBottom: Bool = true) -> Bool { permissionPrompt(rows, atBottom: atBottom) != nil }

    /// 許可の確認の、案内の行の番号
    private static func permissionPrompt(_ rows: [String], atBottom: Bool) -> Int? {
        let rows = rows.map(droppingLeftovers)
        return rows.indices.compactMap { i -> Int? in
            guard rows[i].hasPrefix(" Do you want "), let end = rows[i...].prefix(4).firstIndex(where: { $0.hasSuffix("?") }),
                  rows[i...end].allSatisfy({ indent($0) == 1 }) else { return nil }
            let options = rows[(end + 1)...].prefix { isOption($0) || indent($0) == 6 }
            guard let first = options.first, first.contains(" 1. Yes"), options.filter(isOption).count >= 2,
                  let footer = rows[options.endIndex...].prefix(3).indices.first(where: { cancelHint(rows, at: $0) })
            else { return nil }
            // 折り返した案内の続き（1 桁下げ）は、下に続く行に数えない
            return !atBottom || rows[(footer + 1)...].drop { indent($0) == 1 }.filter { !$0.isEmpty }.count <= 1 ? footer : nil
        }.last
    }

    /// 案内の「esc to cancel」が、この行か、次の行に折り返した所までにあるか
    private static func cancelHint(_ rows: [String], at i: Int) -> Bool {
        let next = rows[safe: i + 1].flatMap { indent($0) == 1 ? $0 : nil } ?? ""
        return (rows[i] + next).lowercased().contains("esc to cancel")
    }

    private static func isOption(_ row: String) -> Bool { row.range(of: #"^ [❯ ] \d\. "#, options: .regularExpression) != nil }
    private static func indent(_ row: String) -> Int { row.prefix(while: { $0 == " " }).count }

    /// 行の右に残った、前に表示していた文字を除く。herdr から読んだ区画では、日本語の多い会話のあとに短くなった行の右に
    /// 前の文字が残る（「 Do you want to proceed?      」だけを話すと…」）。確認の文と選択肢には空白が 2 つ続かないので、そこで切る
    private static func droppingLeftovers(_ row: String) -> String {
        let indent = row.prefix(while: { $0 == " " })
        let body = row.dropFirst(indent.count)
        guard let gap = body.range(of: "  ") else { return String(row.reversed().drop(while: \.isWhitespace).reversed()) }
        return String(indent + body[..<gap.lowerBound])
    }

    /// Claude Code の入力欄。シェルのプロンプト（starship の「❯」など）は横線に挟まれない
    static func hasClaudeInputBox(_ rows: [String]) -> Bool { claudeInputBox(rows) != nil }

    private static func claudeInputBox(_ rows: [String]) -> Int? {
        inputBox(rows) { $0.hasPrefix("❯") || $0.hasPrefix(">") }
    }

    /// 上下を横線で挟んだ入力欄。横線の下に印で始まる行があり、2 桁下げた続きの行の後にまた横線がある。
    /// Copilot・Pi・Hermes の入力欄も横線で挟み、「❯」や「>」で始まることがあるので、それぞれの状態の行があれば除く
    private static func inputBox(_ rows: [String], isPrompt: (String) -> Bool) -> Int? {
        var last: Int?
        for (i, row) in rows.enumerated() where isRule(row) {
            guard let prompt = rows[safe: i + 1], isPrompt(prompt) else { continue }
            for (j, next) in rows.enumerated().dropFirst(i + 2).prefix(40) {
                if isRule(next) {
                    let box = InputBox(top: i, bottom: j)
                    if !isCopilot(box, rows), piStatus(below: box, rows) == nil, hermesStatus(of: box, rows) == nil { last = j }
                    break
                }
                guard next.isEmpty || next.hasPrefix("  ") else { break }
            }
        }
        return last
    }

    private static func isRule(_ row: String) -> Bool {
        let s = row.trimmingCharacters(in: .whitespaces)
        return s.count >= 20 && s.allSatisfy { $0 == "─" }
    }

    /// Codex の入力欄。0.179 は「›」の欄を横線で上下から挟む（既定の状態行では、文字を入れると案内も使用量も消える）。
    /// 横線のない古い版では、「›」で始まる行（空なら「› Ask Codex to do anything」）の少し下に、
    /// 文脈の使用量（さらに古い版は残りの量）か操作の案内の行がある
    static func hasCodexComposer(_ rows: [String]) -> Bool { codexComposer(rows) != nil }

    private static func codexComposer(_ rows: [String]) -> Int? {
        let isPrompt = { (row: String) in row.hasPrefix("› ") || row == "›" }
        // 下書きに枠の絵を貼っても、入力欄のほうが下になるように、案内の行の番号を返す
        let old = rows.indices.reversed().lazy.compactMap { i -> Int? in
            guard isPrompt(rows[i]) else { return nil }
            if let footer = rows.dropFirst(i + 1).prefix(8).firstIndex(where: isCodexFooter) { return footer }
            // 長い文を入力していると案内の行は離れるが、間は続きの行（2 桁下げ）だけになる
            let input = rows.dropFirst(i + 1).prefix(40).prefix { ($0.isEmpty || $0.hasPrefix("  ")) }
            return input.firstIndex(where: isCodexFooter) ?? (rows[i] == "› Ask Codex to do anything" ? i : nil)
        }.first
        return [inputBox(rows, isPrompt: isPrompt), old].compactMap { $0 }.max()
    }

    private static func isCodexFooter(_ row: String) -> Bool {
        row.range(of: #"Context \d+% used|\d+% context left"#, options: .regularExpression) != nil
            || row.contains("? for shortcuts") || row.contains("esc to interrupt")
    }

    // MARK: - ほかのエージェントの入力欄

    /// 横線で上下を挟んだ範囲（横線の行の番号）
    private struct InputBox { var top, bottom: Int }

    /// 横線で上下を挟んだ範囲。動作中の状態や題名が入った上の横線（── ⠋ Working ───）も数える
    private static func inputBoxes(_ rows: [String]) -> [InputBox] {
        rows.indices.filter { isRule(rows[$0]) }.compactMap { bottom in
            rows[..<bottom].suffix(41).lastIndex(where: isTitledRule).map { InputBox(top: $0, bottom: bottom) }
        }.filter { $0.bottom - $0.top > 1 }
    }

    private static func isTitledRule(_ row: String) -> Bool {
        isRule(row) || row.count >= 20 && row.hasPrefix("──") && row.hasSuffix("─")
    }

    /// この行が、画面のいちばん下の入力欄のものか。下に続く行が多ければ、終わった後にシェルに残った画面や、
    /// 画面を書き出したログとみなす。1 行は tmux の状態の行、ほかは拡張機能などが足す行
    private static func isLast(_ i: Int, _ rows: [String], allowing count: Int = 3) -> Bool {
        rows.dropFirst(i + 1).filter { !$0.isEmpty }.count <= count
    }

    private static func matches(_ row: String?, _ pattern: String) -> Bool {
        row?.range(of: pattern, options: .regularExpression) != nil
    }

    /// GitHub Copilot CLI（1.0.32）。横線で挟んだ「❯」（シェルモードでは「!」）の欄のすぐ下に、1 桁下げた案内（ / commands · ? help、
    /// plan、 esc clear input など。右端にモデルの名前が付く）があるか、すぐ上に作業フォルダとブランチ（ ~/proj [⎇ main]）か
    /// 残りの回数（Remaining reqs.: 95%）がある。Claude Code の案内は 2 桁下げで、文も違う
    private static func isCopilot(_ box: InputBox, _ rows: [String]) -> Bool {
        matches(rows[safe: box.bottom + 1], copilotHints) || matches(rows[safe: box.top - 1], copilotProject)
    }

    private static let copilotHints = #"^ (\S.* · )?(esc (clear input|rewind|undo)|copied to clipboard|(ctrl|cmd)\+c / right-click copy"#
        + #"|ctrl\+c again to exit|\d+ background /(tasks|sessions)|plan|(⚠\S* +)?autopilot|shell|/ commands|\? help|/help show help"#
        + #"|@ files|# issues|& send to github.*|ctrl\+y view.*|ctrl\+(q|enter) enqueue)( |$)"#
    private static let copilotProject = #"^ \S.*\[⎇ [^\]]+\]( |$)|^ (\S.* )?(Remaining reqs\.: \d+(\.\d+)?%|Unlimited reqs\.|Free plan)$"#

    private static func copilotInputBox(_ rows: [String]) -> Int? {
        inputBoxes(rows).last {
            (rows[$0.top + 1].hasPrefix("❯") || rows[$0.top + 1].hasPrefix("!")) && isCopilot($0, rows) && isLast($0.bottom, rows, allowing: 4)
        }?.bottom
    }

    /// Pi の使用量の行。横線で挟んだ欄の下に（候補の一覧を挟んで）、作業フォルダの行、使用量とモデルの行（12.3%/200k (auto)   model。
    /// 試験機能を使っていると「• xp」が付く）が続く。
    /// 入力欄に印がないので、この行で見分ける
    private static func piStatus(below box: InputBox, _ rows: [String]) -> Int? {
        rows.indices.dropFirst(box.bottom + 2).prefix(14).first {
            matches(rows[$0], #"^(\S.* )?(\d+\.\d%|\?)/\d+(\.\d+)?[kKM]?( \(auto\))?( • xp)?(\s{2,}\S.*)?$"#) && matches(rows[$0 - 1], "^[/~]")
        }
    }

    private static func piInputBox(_ rows: [String]) -> Int? {
        inputBoxes(rows).last { box in piStatus(below: box, rows).map { isLast($0, rows) } ?? false }?.bottom
    }

    /// Hermes Agent の状態の行（ ☤ model · …。電池を先に出す設定もある）。既定の表示では横線で挟んだ欄の下、
    /// 前からある表示（classic）では上の横線のすぐ上に出る。動作中は、上の横線に状態が入る
    private static func hermesStatus(of box: InputBox, _ rows: [String]) -> Int? {
        [box.top - 1, box.bottom + 1, box.bottom + 2].first { rows[safe: $0].map(isHermesStatus) ?? false }
            ?? (!isRule(rows[box.top]) && matches(rows[safe: box.bottom + 1], #"(^|  )enter \S.* · ctrl\+c \S"#) ? box.bottom + 1 : nil)
    }

    /// 出す項目は設定で選べて、モデルの名前（☤）を外せるので、使用量の棒（[██░░░░░░░░] 20%）と、右端の操作の案内
    /// （/ commands · @ files · ! shell。言葉は表示言語で変わる）でも見分ける。Claude Code の状態の行は 2 桁下げる
    private static func isHermesStatus(_ row: String) -> Bool {
        matches(row, #"^ (\S.{0,12} [│·] ?)?☤ \S|^ ?(\S.* )?\[[█░]{10}\] ~?(\d+%|--)|(^| )/ \S.* · @ \S.* · ! \S"#)
    }

    private static func hermesInputBox(_ rows: [String]) -> Int? {
        if let box = inputBoxes(rows).last(where: { hermesStatus(of: $0, rows) != nil && isLast($0.bottom, rows, allowing: 4) }) { return box.bottom }
        // 幅が狭いと下の横線を出さず、欄のすぐ下に状態の行が続く
        return rows.indices.last { i in
            guard isHermesStatus(rows[i]), isLast(i, rows), let top = rows[..<i].suffix(41).lastIndex(where: isTitledRule) else { return false }
            return matches(rows[top + 1], #"^(\S+ )?❯"#)
        }
    }

    /// OpenCode。左に太い線（┃）を引いた欄の最後の行がエージェントとモデルの名前で、下を「╹▀▀▀」で閉じる
    private static func openCodeInputBox(_ rows: [String]) -> Int? {
        rows.indices.last { i in
            let left = String(rows[i].prefix { $0 == " " })
            return rows[i].hasPrefix(left + "╹▀▀▀▀▀▀▀▀▀▀") && matches(rows[safe: i - 1], #"^\#(left)┃  \S"#)
                && [2, 3].allSatisfy { rows[safe: i - $0]?.hasPrefix(left + "┃") ?? false } && isLast(i, rows, allowing: 8)
        }
    }

    /// Gemini CLI。1 桁下げた印（> か、シェルの !、すべて許可の *）の欄の下に、見出しの行「workspace (/directory) … /model」がある。
    /// 見出しを消す設定でも、空の欄なら案内の文で見分ける
    private static func geminiInputBox(_ rows: [String]) -> Int? {
        rows.indices.last { i in
            guard matches(rows[i], #"^ ([>!*]|\(r:\)) "#) else { return false }
            if rows[i].hasSuffix(" Type your message or @path/to/file") { return isLast(i, rows, allowing: 8) }
            return rows.indices.dropFirst(i + 1).prefix(50).contains { j in
                rows[j].trimmingCharacters(in: .whitespaces).hasPrefix("workspace (/directory)") && isLast(j, rows, allowing: 4)
            }
        }
    }

    /// Cursor CLI。「→」で始まる欄を、上は「▄」、下は「▀」の線で挟む
    private static func cursorInputBox(_ rows: [String]) -> Int? {
        rows.indices.last { i in
            guard isBar(rows[i], "▄"), matches(rows[safe: i + 1], "^ {0,3}→ "),
                  let bottom = rows.indices.dropFirst(i + 2).prefix(40).first(where: { isBar(rows[$0], "▀") }) else { return false }
            return isLast(bottom, rows, allowing: 8)
        }
    }

    private static func isBar(_ row: String, _ character: Character) -> Bool {
        let s = row.trimmingCharacters(in: .whitespaces)
        return s.count >= 20 && s.allSatisfy { $0 == character }
    }

    /// Kiro CLI。空の入力欄に出る案内の文で見分ける。文字を入れると消えるので、書きかけの文があるときは見分けられない
    private static func kiroPrompt(_ rows: [String]) -> Int? {
        rows.indices.filter { !rows[$0].isEmpty }.suffix(4).last { matches(rows[$0], #"(?i)^ {0,2}[>›] ?ask a question or describe a task( +(enter|↵))?$"#) }
    }

    // MARK: - 画面を読む

    /// 前面の端末の、表示している範囲の文字列（Terminal.app などはスクロールして見えない行まで渡してくるため）。
    /// 応答の遅いアプリでもメインスレッドを止めないよう、録音と並行して呼ぶ
    static func readScreen(pid: pid_t) -> String? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.15)
        var focused: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &focused) == .success,
              let focused, CFGetTypeID(focused) == AXUIElementGetTypeID()
        else { return nil }
        let element = focused as! AXUIElement
        AXUIElementSetMessagingTimeout(element, 0.15)
        var visible: CFTypeRef?
        var range = CFRange()
        if AXUIElementCopyAttributeValue(element, kAXVisibleCharacterRangeAttribute as CFString, &visible) == .success,
           let visible, CFGetTypeID(visible) == AXValueGetTypeID(), AXValueGetValue(visible as! AXValue, .cfRange, &range),
           let param = AXValueCreate(.cfRange, &range) {
            var text: CFTypeRef?
            if AXUIElementCopyParameterizedAttributeValue(element, kAXStringForRangeParameterizedAttribute as CFString, param, &text) == .success,
               let text = text as? String {
                return text
            }
        }
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXValueAttribute as CFString, &value) == .success, let value = value as? String else { return nil }
        // 見えている範囲を取れないときは、最後のほう（今の画面）だけを見る
        return String(value.suffix(40_000))
    }
}
