import Foundation
import Testing
@testable import Koebumi

@Suite struct ModelDefaultsTests {
    private func decode(_ json: String) throws -> AppSettings {
        try JSONDecoder().decode(AppSettings.self, from: Data(json.utf8))
    }

    @Test func savedOldDefaultsMoveToTheNewDefaults() throws {
        let s = try decode(#"""
        {"claudeModel": "claude-sonnet-5-5", "sttModels": {"openai": "gpt-4o-transcribe", "local": "haas-ja-v1.0"},
         "compatModels": {"openai": "gpt-5-mini", "openrouter": "openai/gpt-5-mini", "gemini": "gemini-2.5-flash"}}
        """#)
        #expect(s.claudeModel == "claude-sonnet-5-6")
        #expect(s.sttModel(.openai) == "gpt-transcribe")
        #expect(s.compatModel(.openai) == "gpt-6-luna")
        #expect(s.compatModel(.openrouter) == "openai/gpt-6-luna")
        #expect(s.compatModel(.gemini) == "gemini-3.5-flash-lite")
        // この Mac のモデルは v1.0 を選んだまま使える
        #expect(s.localSpeechModel == .haas)
    }

    @Test func claudeModelsMoveToTheSameTier() throws {
        #expect(try decode(#"{"claudeModel": "claude-opus-5-5"}"#).claudeModel == ClaudeModel.opus.rawValue)
        #expect(try decode(#"{"claudeModel": "claude-haiku-5-5"}"#).claudeModel == ClaudeModel.haiku.rawValue)
        #expect(try decode("{}").claudeModel == "claude-opus-5-6")
    }

    @Test func namesTheUserWroteAreKept() throws {
        let s = try decode(#"""
        {"claudeModel": "claude-opus-4-8", "sttModels": {"openai": "gpt-4o-mini-transcribe", "custom": "gpt-4o-transcribe"},
         "compatModels": {"openai": "gpt-5", "custom": "gpt-5-mini"}}
        """#)
        #expect(s.claudeModel == "claude-opus-4-8")
        #expect(s.sttModel(.openai) == "gpt-4o-mini-transcribe")
        #expect(s.sttModel(.custom) == "gpt-4o-transcribe")
        #expect(s.compatModel(.openai) == "gpt-5")
        #expect(s.compatModel(.custom) == "gpt-5-mini")
    }

    @Test func modelsOnAnotherServerAreKept() throws {
        // 接続先を自分のサーバーに変えているなら、新しいモデルがあるとは限らない
        let s = try decode(#"""
        {"sttModels": {"openai": "gpt-4o-transcribe"}, "sttBaseURLs": {"openai": "https://proxy.example/v1"}}
        """#)
        #expect(s.sttModel(.openai) == "gpt-4o-transcribe")
    }

    @Test func anEmptyNameOnAnotherServerKeepsTheOldDefault() throws {
        // 名前を空のまま接続先だけを変えていた人は、前の既定値で動いていた
        let s = try decode(#"""
        {"sttModels": {"openai": ""}, "sttBaseURLs": {"openai": "https://proxy.example/v1", "custom": "http://localhost:8080/v1"},
         "compatBaseURLs": {"openai": "https://proxy.example/v1", "openrouter": "https://openrouter.ai/api/v1/", "gemini": "https://proxy.example/gemini"}}
        """#)
        #expect(s.sttModels == ["openai": "gpt-4o-transcribe"])
        // 末尾に「/」があるだけなら既定の接続先とみなす
        #expect(s.compatModels == ["openai": "gpt-5-mini", "gemini": "gemini-2.5-flash"])
        // 移した後に接続先を変えて名前を空にした人は、今の既定値に従う
        var later = try decode("{}")
        later.sttBaseURLs["openai"] = "https://proxy.example/v1"
        let again = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(later))
        #expect(again.sttModel(.openai) == "gpt-transcribe")
    }

    @Test func anOldModelChosenAfterTheMoveIsKept() throws {
        var s = try decode("{}")
        s.sttModels["openai"] = "gpt-4o-transcribe"
        let again = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(s))
        #expect(again.sttModel(.openai) == "gpt-4o-transcribe")
        #expect(again == s)
    }
}
