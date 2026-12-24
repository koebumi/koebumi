import Foundation
@testable import Koebumi

/// 端末のエージェントの、実物の画面（AgentScreens フォルダ。撮り方は SOURCE.md）
enum AgentScreens {
    static let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("AgentScreens")

    /// name は「claude/w100」のように、拡張子を除いたもの
    static func text(_ name: String) throws -> String {
        try String(contentsOf: folder.appendingPathComponent(name + ".txt"), encoding: .utf8)
    }

    static func names() throws -> Set<String> {
        try Set(["claude", "codex", "copilot", "opencode", "pi", "login"].flatMap { agent in
            try FileManager.default.contentsOfDirectory(atPath: folder.appendingPathComponent(agent).path)
                .filter { $0.hasSuffix(".txt") }.map { agent + "/" + $0.dropLast(4) }
        })
    }

    /// 端末の画面がこの内容のときに、AgentWorkspace.look が返すもの
    static func look(_ name: String) throws -> AgentOnScreen {
        let screen = try text(name)
        return AgentOnScreen(agents: CodingAgent.detect(in: screen), asksPermission: CodingAgent.showsPermissionPrompt(in: screen))
    }
}
