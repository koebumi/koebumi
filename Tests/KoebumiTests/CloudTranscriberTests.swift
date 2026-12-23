import Foundation
import Testing
@testable import Koebumi

@Suite struct CloudTranscriberTests {
    private let request = TranscriptionRequest(
        languages: ["ja-JP", "en-US", "en-GB"], vocabulary: ["画面の語", "Koebumi"],
        dictionary: [DictionaryTerm(term: "Koebumi", heard: ["コエブミ"]), DictionaryTerm(term: "a<b"), DictionaryTerm(term: "改\n行")])

    @Test func gptTranscribeGetsKeywordsAndLanguages() {
        let form = OpenAICompatibleTranscriber.form(model: "gpt-transcribe", request: request)
        // 「<」と改行を含む語は送らない。辞書の語を画面の語より先に送る
        #expect(form.values("keywords[]") == ["Koebumi", "画面の語"])
        #expect(form.values("languages[]") == ["ja", "en"])
        #expect(form.values("language").isEmpty)
        #expect(form.values("prompt").isEmpty)
    }

    @Test func gptTranscribeGetsLanguagesEvenForOneLanguage() {
        let form = OpenAICompatibleTranscriber.form(model: "gpt-transcribe", request: TranscriptionRequest(languages: ["ja-JP"], vocabulary: []))
        #expect(form.values("languages[]") == ["ja"])
        #expect(form.values("language").isEmpty)
        #expect(form.values("keywords[]").isEmpty)
    }

    @Test(arguments: ["gpt-4o-transcribe", "whisper-large-v3-turbo", "whisper-1"]) func otherModelsKeepPromptAndLanguage(model: String) {
        let one = OpenAICompatibleTranscriber.form(model: model, request: TranscriptionRequest(languages: ["ja-JP"], vocabulary: ["Koebumi", "Haas"]))
        #expect(one.fields == [.init("model", model), .init("response_format", "json"), .init("temperature", "0"),
                               .init("language", "ja"), .init("prompt", "Koebumi, Haas")])
        // 話す言語が複数なら指定しない
        #expect(OpenAICompatibleTranscriber.form(model: model, request: request).values("language").isEmpty)
    }

    @Test func scribeGetsLanguagesTermsAndTheFillerSetting() {
        let form = ElevenLabsTranscriber.form(model: "scribe_v3", request: request, removeFillers: true)
        #expect(form.values("model_id") == ["scribe_v3"])
        #expect(form.values("language_code") == ["ja"])
        #expect(form.values("secondary_language_codes") == ["en"])
        #expect(form.values("keyterms") == ["Koebumi", "画面の語"])
        #expect(form.values("no_verbatim") == ["true"])
        let verbatim = ElevenLabsTranscriber.form(model: "scribe_v2", request: request, removeFillers: false)
        #expect(verbatim.values("no_verbatim") == ["false"])
        // 2 つ目からの言語は v3 だけが受け取る
        #expect(verbatim.values("secondary_language_codes").isEmpty)
    }

    @Test func scribeTermsStayWithinTheLimits() {
        let terms = ["one two three four five six", String(repeating: "あ", count: 51), "a{b", #"a\b"#, "[x]", "one two three four five"]
            + (0..<150).map { "語\($0)" }
        let form = ElevenLabsTranscriber.form(model: "scribe_v3", request: TranscriptionRequest(languages: [], vocabulary: terms), removeFillers: true)
        #expect(form.values("keyterms").count == 100)
        #expect(form.values("keyterms").first == "one two three four five")
        #expect(form.values("language_code").isEmpty)
    }

    @Test func bodyHoldsEveryFieldAndTheAudio() {
        let form = MultipartForm(fields: [.init("keyterms", "一"), .init("keyterms", "二")])
        #expect(String(decoding: form.body(boundary: "B", wav: Data("WAV".utf8)), as: UTF8.self) == """
        --B\r\nContent-Disposition: form-data; name="keyterms"\r\n\r\n一\r
        --B\r\nContent-Disposition: form-data; name="keyterms"\r\n\r\n二\r
        --B\r\nContent-Disposition: form-data; name="file"; filename="audio.wav"\r\nContent-Type: audio/wav\r\n\r\nWAV\r
        --B--\r\n
        """)
    }

    @Test func responsesAreReadAsTextOrAnError() throws {
        let ok = Data(#"{"language_code": "ja", "text": " 明日は晴れです。 ", "words": []}"#.utf8)
        #expect(try MultipartForm.transcript(status: 200, data: ok) == "明日は晴れです。")
        #expect(throws: TranscriptionError.self) { try MultipartForm.transcript(status: 401, data: Data(#"{"detail": "bad key"}"#.utf8)) }
        // 文がない応答を、無音とみなさない
        #expect(throws: TranscriptionError.self) { try MultipartForm.transcript(status: 200, data: Data("<html>".utf8)) }
    }

    @Test func onlyKanaIsUsedAsAReading() {
        let term = DictionaryTerm(term: "Claude Code", heard: ["クロード・コード", "蔵人コード", "くろーど こーど", "claude", "クロードコード"])
        #expect(term.readings == ["クロードコード", "くろーどこーど"])
    }
}
