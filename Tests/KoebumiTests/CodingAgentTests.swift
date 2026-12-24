import Foundation
import Testing
@testable import Koebumi

@Suite struct CodingAgentTests {
    private func pad(_ s: String, _ width: Int) -> String {
        s + String(repeating: " ", count: max(0, width - TerminalView.displayWidth(s)))
    }

    /// herdr と同じ並び: 左に一覧（31 桁）、境目の線、右に画面を並べる。一覧にはエージェントの名前と状態が出る
    private func screen(_ panes: [[String]]) -> String {
        let sidebar = [" machines", " ▾ Local", "   ● speak", "     main", " agents", "   ● claude · working", "   Claude Code",
                       "   ○ codex · idle"]
        let columns = [sidebar] + panes
        let widths = [31] + panes.map { _ in 60 }
        return (0..<16).map { i in
            zip(columns, widths).map { pad($0[safe: i] ?? "", $1) }.joined(separator: "│")
        }.joined(separator: "\n")
    }

    private let rule = String(repeating: "─", count: 60)

    /// Claude Code 2.1 の画面の下のほう: 会話、横線に挟まれた入力欄、その下のモード表示
    private func claude(_ input: [String] = ["❯ "], footer: String = "  ? for shortcuts",
                        transcript: [String] = ["● 直しました。テストも通っています。"]) -> [String] {
        transcript + ["", "✻ Churned for 12s", ""] + [rule] + input + [rule, footer]
    }

    /// Codex 0.163 の画面の下のほう: 入力欄、状態、操作の案内
    private func codex(_ input: String = "› Ask Codex to do anything",
                       status: String = "  ~ · GPT-6.1-Sol · medium · Ready · Context 0% used") -> [String] {
        ["• 変更をまとめました。", "", input, "", status, "  ← for agents · ? for shortcuts"]
    }

    /// シェル。starship のプロンプトも「❯」で始まり、コマンドの出力に横線が出ることもある
    private let shell = ["󰕈 kyano @mercury  ~/workspace/speak", "❯ git log --oneline", "81f9496 fix/mic-selection をマージ",
                         String(repeating: "─", count: 30), "❯ "]

    @Test func findsClaudeCodeNextToShell() {
        #expect(CodingAgent.detect(in: screen([claude(footer: "  ⏵⏵ auto mode on (shift+tab to cycle)"), shell])) == [.claudeCode])
    }

    @Test func findsClaudeCodeByItsInputBox() {
        // 既定のモードでは、下の行に「? for shortcuts」しか出ない
        #expect(CodingAgent.detect(in: screen([claude(), shell])) == [.claudeCode])
        #expect(CodingAgent.detect(in: screen([shell, claude(["❯ README を直して、", "  テストも足して"])])) == [.claudeCode])
    }

    @Test func ignoresShellsAndTheSidebar() {
        // 一覧に「claude · working」「Claude Code」と出ていても、画面にエージェントがいなければ見分けない
        #expect(CodingAgent.detect(in: screen([shell, shell])).isEmpty)
        #expect(!CodingAgent.hasClaudeInputBox([rule, "❯ ls", "README.md  Sources", rule]))
    }

    @Test func ignoresAgentWordsInsideTheConversation() {
        // Claude Code で Codex の話をすると、会話や差分に Codex の画面の文字が出る（字下げされている）
        let talk = ["● Codex は次の表示で見分けます。", "  ⎿  + 「Ask Codex to do anything」で見分けます",
                    "  › Ask Codex to do anything", "  ~ · GPT-6.1-Sol · Context 0% used"]
        #expect(CodingAgent.detect(in: screen([claude(transcript: talk), shell])) == [.claudeCode])
        // シェルで Codex のログを表示しても、入力欄の形になっていなければ見分けない
        #expect(CodingAgent.detect(in: screen([shell + ["Context 12% used", "? for shortcuts"]])).isEmpty)
    }

    @Test func findsCodex() {
        #expect(CodingAgent.detect(in: screen([codex(), shell])) == [.codex])
        // 入力欄に文字があると案内は消えるが、状態の行に文脈の使用量が出る（古い版は残りの量）
        #expect(CodingAgent.detect(in: screen([codex("› README を直して"), shell])) == [.codex])
        #expect(CodingAgent.detect(in: screen([codex("› README を直して", status: "  58% context left · ? for shortcuts")])) == [.codex])
    }

    @Test func findsBothAgentsSideBySide() {
        let agents = CodingAgent.detect(in: screen([claude(), codex()]))
        #expect(agents == [.claudeCode, .codex])
        #expect(CodingAgent.label(agents) == "Claude Code / Codex")
    }

    @Test func readsTerminalsWithoutPaddedRows() {
        // 行の幅がそろっていない端末は、区画に分けずに全体を見る
        #expect(CodingAgent.detect(in: (["% claude"] + claude()).joined(separator: "\n")) == [.claudeCode])
        #expect(CodingAgent.detect(in: shell.joined(separator: "\n")).isEmpty)
    }

    @Test func addressesTheAgent() {
        let ghostty = AppContextInfo(bundleID: "com.mitchellh.ghostty", appName: "Ghostty", windowTitle: nil, category: .code, pid: 1)
        let info = ghostty.addressing([.claudeCode])
        #expect(info.appName == "Claude Code")
        #expect(info.category == .ai)
        #expect(info.bundleID == "com.mitchellh.ghostty")
        #expect(ghostty.addressing([]) == ghostty)
    }

    @Test func recognizesAgentNamesAndTerminals() {
        #expect(CodingAgent.isLabel("Claude Code"))
        #expect(CodingAgent.isLabel("Claude Code / Codex"))
        #expect(!CodingAgent.isLabel("ChatGPT"))
        #expect(!CodingAgent.isLabel("Ghostty"))
        #expect(CodingAgent.isTerminal("com.mitchellh.ghostty"))
        #expect(CodingAgent.isTerminal("dev.warp.Warp-Stable"))
        #expect(!CodingAgent.isTerminal("com.tinyspeck.slackmacgap"))
        #expect(!CodingAgent.isTerminal(nil))
        // ChatGPT のデスクトップアプリ（Codex と同じアプリ）は AI チャット
        #expect(AppContext.classify(bundleID: "com.openai.codex", windowTitle: nil) == .ai)
        #expect(AppContext.classify(bundleID: "net.kovidgoyal.kitty", windowTitle: nil) == .code)
    }

    @Test func promptTellsTheModelAboutTheAgent() {
        var r = PolishRequest(transcript: "えーと、アップデリゲートを直して", mode: .dictate, sourceLanguages: ["ja-JP"], targetLanguage: nil,
                              appName: "Claude Code", category: .ai, styleDescription: AppCategory.ai.defaultStyleDescription,
                              personalStyle: nil, vocabulary: [], corrections: [], codingAgent: true)
        #expect(Prompts.polishUser(r).contains("Claude Code is an AI coding agent in the terminal"))
        r.appName = "T3 Code"
        #expect(Prompts.polishUser(r).contains("T3 Code is a desktop app for AI coding agents"))
        #expect(Prompts.polishUser(r).contains("Keep file names"))
        r.codingAgent = false
        #expect(!Prompts.polishUser(r).contains("coding agent"))
    }

    /// Claude Code 2.1.308 が Bash の実行の前に出した許可の確認（実際の画面を 60 桁に縮めたもの。この間は入力欄が消える）
    private func bashPrompt(selected: Int = 0) -> [String] {
        let dashes = String(repeating: "╌", count: 60)
        let options = ["1. Yes", "2. Yes, and always allow access to ~/workspace/sp", "      eak from this project",
                       "3. Yes, and switch to auto mode · auto mode handles the", "4. No"]
        var number = 0
        let marked = options.map { row -> String in
            guard !row.hasPrefix(" ") else { return row }
            number += 1
            return (number - 1 == selected ? " ❯ " : "   ") + row
        }
        return [rule, " Bash command", " Create directory speak-dir-b", dashes, " mkdir speak-dir-b", dashes, " Do you want to proceed?"]
            + marked + ["", " Esc to cancel · Tab to amend"]
    }

    @Test func findsClaudeCodeWhileItAsksForPermission() {
        #expect(CodingAgent.detect(in: screen([bashPrompt(), shell])) == [.claudeCode])
        #expect(CodingAgent.showsPermissionPrompt(in: (["% claude"] + bashPrompt()).joined(separator: "\n")))
        // 矢印で選択肢を動かしている
        #expect(CodingAgent.showsPermissionPrompt(in: bashPrompt(selected: 3)))
        // ファイルの作成は 3 つ
        let write = [rule, " Create file", " notes.txt", " Do you want to create notes.txt?", " ❯ 1. Yes",
                     "   2. Yes, and switch to accept edits (auto-approve file edits and common file commands) for this",
                     "      session (shift+tab)", "   3. No", "", " Esc to cancel · Tab to amend"]
        #expect(CodingAgent.showsPermissionPrompt(in: write))
    }

    @Test func readsPromptsWithLeftoverTextFromHerdr() {
        // herdr から読んだ区画では、日本語の多い会話のあと、短くなった行の右に前の文字が残る（実際に読んだもの）
        let leftover = "      」だけを話すと、入力欄にある文を送ります。「"
        let rows = [" Bash command" + leftover, " Create test-dir in the repo", "",
                    " Do you want to proceed?" + leftover, " ❯ 1. Yes" + leftover,
                    "   2. Yes, and always allow access to speak/ from this project", "   3. No" + leftover,
                    String(repeating: " ", count: 40) + "+、確認の形（1 桁下げた", " Esc to cancel · Tab to amend" + leftover,
                    String(repeating: " ", count: 50) + "claude` にある自作のコマンドを探すのに使います"]
        #expect(CodingAgent.showsPermissionPrompt(in: rows, atBottom: false))
    }

    /// 保存した実物の画面すべてで、見つかるエージェントと、許可の確認が出ているかを確かめる。
    /// 選択肢だけが出ている画面（Codex の承認、Claude Code のプランと質問）は、入力欄がないので見つけない
    @Test func everySavedScreenShowsItsAgent() throws {
        let asking = ["w100", "w56", "bash50", "p_before", "p_write28", "amend_yes_empty", "amend_yes_paste", "amend_no_empty", "amend_no_paste"]
        let typing = ["typed-w100", "typed-w56", "p_pasted", "paste_one", "paste_two", "paste_y", "paste_yes", "paste_lines", "paste_list"]
        let codex = ["empty", "typed", "queued", "working"].flatMap { state in ["def", "usr", "nar", "low"].map { state + "-" + $0 } }
            + ["ty-h5", "ty-h6", "ty-w28", "ty-w36", "ty-w44"]
        let approvals = ["def", "usr", "h5", "h6", "w28", "w36", "w44"].map { "codex/appr-" + $0 }
        var expected: [String: AgentOnScreen] = [:]
        for name in asking { expected["claude/" + name] = AgentOnScreen(agents: [.claudeCode], asksPermission: true) }
        for name in typing { expected["claude/" + name] = AgentOnScreen(agents: [.claudeCode], asksPermission: false) }
        for name in codex { expected["codex/" + name] = AgentOnScreen(agents: [.codex], asksPermission: false) }
        for name in approvals + ["claude/plan", "claude/ask"] { expected[name] = AgentOnScreen(asksPermission: false) }
        // 低い画面では、OpenCode の枠の下が画面の外に出る。ログインの画面には入力欄がない
        let others: [(CodingAgent, String, [String])] = [
            (.copilot, "copilot", ["empty", "typed", "typed-w56", "typed-w28", "empty-w28", "empty-h8", "slash", "skill", "help"]),
            (.openCode, "opencode", ["empty", "typed", "typed-w56", "typed-w28", "slash"]),
            (.pi, "pi", ["empty", "typed", "typed-w56", "typed-w28", "typed-h6", "slash", "skill"]),
        ]
        for (agent, folder, names) in others {
            for name in names { expected[folder + "/" + name] = AgentOnScreen(agents: [agent], asksPermission: false) }
        }
        for name in ["opencode/typed-h10", "login/gemini", "login/cursor", "login/antigravity"] { expected[name] = AgentOnScreen(asksPermission: false) }
        #expect(try AgentScreens.names() == Set(expected.keys))
        for (name, wanted) in expected.sorted(by: { $0.key < $1.key }) {
            #expect(try AgentScreens.look(name) == wanted, "\(name)")
            // herdr から読んだ区画
            let rows = try AgentScreens.text(name).components(separatedBy: "\n")
            #expect(CodingAgent.showsPermissionPrompt(in: rows, atBottom: false) == wanted.asksPermission, "\(name)")
        }
    }

    /// 古い版の案内の行と、幅が狭くて折り返した案内の行
    @Test func readsOtherFootersOfThePrompt() throws {
        let screen = try AgentScreens.text("claude/w56")
        for footer in ["Esc to cancel · Tab to amend", "Esc to cancel · Tab\n to amend", "tab to amend · esc\n to cancel", "tab to amend ·\n esc to cancel"] {
            let narrow = screen.replacingOccurrences(of: "tab to amend · esc to cancel", with: footer)
            #expect(narrow.contains(footer) && CodingAgent.showsPermissionPrompt(in: narrow), "\(footer)")
        }
        // 折り返した問いは、選択肢のすぐ上まで続くものだけ
        let question = " DictationControllerSampleTests.swift?\n"
        #expect(screen.contains(question))
        #expect(!CodingAgent.showsPermissionPrompt(in: screen.replacingOccurrences(of: question, with: question + "\n 別の文\n")))
    }

    /// Codex 0.179 の入力欄は、書きかけの文が何行あっても、横線で上下から挟んだ形で見分ける
    @Test func findsCodexWithADraft() {
        let status = "  gpt-5 default · ~/proj"
        #expect(CodingAgent.detect(in: screen([[rule, "› README を直して、", "  テストも", "", "  足して", rule, status], shell])) == [.codex])
        #expect(CodingAgent.detect(in: [rule, "› /compact", rule, "  /compact  summarize conversation"].joined(separator: "\n")) == [.codex])
        // 横線がないか、間に字下げしていない行があれば、入力欄ではない
        #expect(CodingAgent.detect(in: ["› README を直して", "", status].joined(separator: "\n")).isEmpty)
        #expect(CodingAgent.detect(in: [rule, "› README を直して", "• 直しました", rule, status].joined(separator: "\n")).isEmpty)
    }

    @Test func ignoresPromptsThatWouldNotGetTheText() {
        // 会話の中に出てきた確認の文は字下げされている
        let quoted = ["⏺ 次のように聞かれます。", "  Do you want to proceed?", "  ❯ 1. Yes", "    2. No", "", "  Esc to cancel"]
        #expect(!CodingAgent.showsPermissionPrompt(in: claude(transcript: quoted)))
        // 「Esc to cancel」の案内がなければ確認ではない
        #expect(!CodingAgent.showsPermissionPrompt(in: Array(bashPrompt().dropLast())))
        // 左右に分けた画面では、どの区画に入力するかわからない
        #expect(!CodingAgent.showsPermissionPrompt(in: screen([bashPrompt(), shell])))
        // 上下に分けた画面で、確認の下に別の区画が続いている。tmux の状態の行 1 行だけなら、確認に入力することになる
        #expect(!CodingAgent.showsPermissionPrompt(in: (bashPrompt() + ["─────", "❯ git status", "On branch main"]).joined(separator: "\n")))
        #expect(CodingAgent.showsPermissionPrompt(in: (bashPrompt() + ["", "[0] 0:claude*"]).joined(separator: "\n")))
    }

    /// 長い文を入力して入力欄が高くなっても、エージェントを見失わない
    @Test func longInputStillShowsTheAgent() {
        let rule = String(repeating: "─", count: 80), lines = Array(repeating: "  続きの行", count: 20)
        #expect(CodingAgent.hasClaudeInputBox([rule, "❯ 長い文"] + lines + [rule]))
        #expect(CodingAgent.hasCodexComposer(["› 長い文"] + lines + ["", "  gpt-5 · Context 12% used"]))
        // 字下げしていない行（会話）を挟んだら、入力欄とみなさない
        #expect(!CodingAgent.hasCodexComposer(["› 前の指示", "", "• 返事"] + lines + ["  Context 12% used"]))
    }

    @Test func detectionIsOnByDefault() throws {
        let s = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"llmProvider": "claude"}"#.utf8))
        #expect(s.detectCodingAgents)
    }
}
