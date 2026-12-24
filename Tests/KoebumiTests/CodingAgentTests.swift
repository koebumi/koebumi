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

    /// Claude Code 2.1.357 の実際の画面（会話より下）。案内の行が「tab to amend · esc to cancel」になり、幅が狭いと問いの文を折り返す
    private static let write100 = """
        ────────────────────────────────────────────────────────────────────────────────────────────────────
         Create file
         DictationControllerSampleTests.swift

        ╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌
          1 let a = 1
        ╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌

         Do you want to create DictationControllerSampleTests.swift?
         ❯ 1. Yes
           2. Yes, and switch to accept edits (auto-approve file edits and common file commands) for this
              session (shift+tab)
           3. No

         tab to amend · esc to cancel
        """
    private static let write56 = """
        ────────────────────────────────────────────────────────
         Create file
         DictationControllerSampleTests.swift

        ╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌
          1 let a = 1
        ╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌

         Do you want to create
         DictationControllerSampleTests.swift?
         ❯ 1. Yes
           2. Yes, and switch to accept edits (auto-approve
              file edits and common file commands) for this
              session (shift+tab)
           3. No

         tab to amend · esc to cancel
        """
    private static let bash50 = """
        ──────────────────────────────────────────────────
         Bash command
         Create sample-dir

        ╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌
         mkdir sample-dir
        ╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌

         Do you want to proceed?
         ❯ 1. Yes
           2. Yes, and always allow access to
              /private/tmp/kyreview-claude/proj from this
              project
           3. Yes, and switch to auto mode · auto mode
              handles these prompts for you
           4. No

         tab to amend · esc to cancel
        """

    @Test func readsPromptsOfNewerClaudeCode() {
        let screens = [Self.write100, Self.write56, Self.bash50]
        // 狭い幅では、古い版も問いの文を折り返す
        for screen in screens + screens.map({ $0.replacingOccurrences(of: "tab to amend · esc to cancel", with: "Esc to cancel · Tab to amend") }) {
            #expect(CodingAgent.showsPermissionPrompt(in: screen))
            #expect(CodingAgent.detect(in: screen) == [.claudeCode])
            // herdr から読んだ区画
            #expect(CodingAgent.showsPermissionPrompt(in: screen.components(separatedBy: "\n"), atBottom: false))
        }
    }

    /// プランモードを抜ける確認と質問も「esc to cancel」と出すが、許可の確認ではない
    @Test func otherDialogsAreNotPermissionPrompts() {
        let plan = """
        ▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔
           Exit plan mode?

           Claude wants to exit plan mode

           ❯ 1. Yes, and switch to default (ask each time) for this session
             2. No

           enter to confirm · esc to cancel
        """
        let ask = """
        ────────────────────────────────────────────────────────────────────────────────────────────────────
          Ask · Color

          Which color?
          ❯ 1. Blue
               blue
            2. Red
               red
            3. Type something else

          ↑/↓ to navigate · enter to select · esc to cancel
        """
        for screen in [plan, ask] {
            #expect(!CodingAgent.showsPermissionPrompt(in: screen))
            #expect(!CodingAgent.showsPermissionPrompt(in: screen.components(separatedBy: "\n"), atBottom: false))
        }
        // 折り返した問いは、選択肢のすぐ上まで続くものだけ
        let broken = Self.write56.replacingOccurrences(of: " DictationControllerSampleTests.swift?\n", with: " DictationControllerSampleTests.swift?\n\n 別の文\n")
        #expect(!CodingAgent.showsPermissionPrompt(in: broken))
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
