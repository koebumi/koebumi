import Foundation
import Testing
@testable import Koebumi

@Suite struct T3CodeTests {
    private let id = "com.t3tools.t3code"

    @Test func classifiesAsAIChat() {
        #expect(AppContext.classify(bundleID: id, windowTitle: "T3 Code (Nightly)") == .ai)
        #expect(AppContext.classify(bundleID: "com.t3tools.t3code.dev.local", windowTitle: nil) == .ai)
        #expect(AppContext.classify(bundleID: "com.t3tools.other", windowTitle: nil) == .other)
    }

    @Test func recognizesTheAppWithoutTreatingItAsATerminal() {
        #expect(CodingAgent.app(id) == .t3Code)
        #expect(CodingAgent.app("com.mitchellh.ghostty") == nil)
        #expect(CodingAgent.app(nil) == nil)
        #expect(!CodingAgent.isTerminal(id))
        // 端末の画面に名前が出ていても、T3 Code とはみなさない
        #expect(CodingAgent.detect(in: "T3 Code\n❯ ls\n").isEmpty)
        #expect(!AgentWorkspace.isInteractive(.t3Code, arguments: ["t3"]))
    }

    /// 「アプリの種類」で指定したアプリは、端末も T3 Code も指定した種類のままにする
    @Test func respectsCategoryOverrides() {
        #expect(CodingAgent.shouldLocate(id, overrides: [:]))
        #expect(!CodingAgent.shouldLocate(id, overrides: [id: .document]))
        #expect(!CodingAgent.shouldLocate(id, overrides: [id: .ai]))
        #expect(CodingAgent.shouldLocate(id, overrides: ["com.mitchellh.ghostty": .code]))
        #expect(CodingAgent.shouldLocate("com.mitchellh.ghostty", overrides: [:]))
        #expect(!CodingAgent.shouldLocate("com.mitchellh.ghostty", overrides: ["com.mitchellh.ghostty": .code]))
        #expect(!CodingAgent.shouldLocate("com.tinyspeck.slackmacgap", overrides: [:]))
        #expect(!CodingAgent.shouldLocate(nil, overrides: [:]))
    }

    /// 履歴のアプリ名は「T3 Code」になり、再処理でもエージェントへの指示として整形する
    @Test func labelsTheHistory() {
        let app = AppContextInfo(bundleID: id, appName: "T3 Code (Nightly)", windowTitle: "T3 Code (Nightly)", category: .ai, pid: 1)
        let info = app.addressing([.t3Code])
        #expect(info.appName == "T3 Code")
        #expect(info.category == .ai)
        #expect(info.bundleID == id)
        #expect(CodingAgent.isLabel(info.appName))
    }

    @Test func offersOnlyCommandsTheComposerAccepts() {
        let commands = AgentWorkspace.commands(for: .t3Code, directory: "/tmp")
        #expect(commands == T3Code.commands)
        #expect(AgentInput.slashCommand("スラッシュ コンパクト", commands: commands) == "/compact")
        #expect(AgentInput.slashCommand("スラッシュ クリア", commands: commands) == "/clear")
        #expect(AgentInput.slashCommand("スラッシュ モデル", commands: commands) == "/model")
        #expect(AgentInput.slashCommand("スラッシュ フォーク", commands: commands) == "/fork")
        #expect(AgentInput.slashCommand("スラッシュ サイド", commands: commands) == "/side")
        #expect(AgentInput.slashCommand("スラッシュ ゴール", commands: commands) == "/goal")
        #expect(AgentInput.slashCommand("slash usage limits", commands: commands) == "/usage-limits")
        // 端末の Claude Code にだけあるものは、ふつうの文として扱う
        for spoken in ["スラッシュ コンテキスト", "スラッシュ ドクター", "スラッシュ エージェント", "スラッシュ コードレビュー"] {
            #expect(AgentInput.slashCommand(spoken, commands: commands) == nil, "\(spoken)")
        }
    }

    /// スキルが増えても、どのスレッドでも使えるコマンドは同じ言い方で呼べる。スキルの名前を話したときは、そのスキルにする
    @Test func skillsDoNotHideTheCommonCommands() {
        // said は、side より「サイド」に母音が近い。folk・modal・gaol も、共通のコマンドと子音が同じ
        let skills = ["wizard", "said", "folk", "modal", "gaol", "color", "compact-notes", "usage", "yomiyasu"]
        let target = AgentTarget(agents: [.t3Code], commands: T3Code.commands + skills)
        for spoken in ["コンパクト", "クリア", "クリアー", "フォーク", "フォク", "ゴール", "モデル", "もでる", "サイド", "ユーセージリミッツ", "使用リミット",
                       "side", "fork", "usage limits"] {
            let before = AgentInput.slashCommand("スラッシュ " + spoken, commands: T3Code.commands)
            #expect(before != nil && target.slashCommand("スラッシュ " + spoken) == before, "\(spoken)")
        }
        for (spoken, command) in [("ウィザード", "/wizard"), ("wizard", "/wizard"), ("said", "/said"), ("よみやす", "/yomiyasu"), ("ユーセージ", "/usage")] {
            #expect(target.slashCommand("スラッシュ " + spoken) == command, "\(spoken)")
        }
        // 端末では、今までと同じ照合にする
        var terminal = target
        terminal.agents = [.claudeCode]
        #expect(terminal.slashCommand("スラッシュ サイド") == AgentInput.slashCommand("スラッシュ サイド", commands: target.commands))
    }

    /// 候補の一覧が開いたままだと、利用者が押した Enter は送信ではなく候補の選択になる
    @Test func closesTheMenuAfterCommands() {
        #expect(T3Code.textToInsert("/compact") == "/compact ")
        // モデルの選択は、一覧から選んだときだけ開く
        #expect(T3Code.textToInsert("/model") == "/model")
    }
}
