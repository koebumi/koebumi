import Foundation
import Testing
@testable import Koebumi

@Suite struct SpeechCppTests {
    @Test func samplesAreSentAsLittleEndian16BitBase64() {
        let data = Data(base64Encoded: SpeechCppModel.pcm16Base64([0, 1, -1, 2][...]))!
        let values = data.withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }.map { Int16(littleEndian: $0) }
        // 範囲の外の値は -1〜1 に収める
        #expect(values == [0, 32767, -32767, 32767])
    }

    @Test func dictionaryWordsBecomeLinesWithTheirReadings() {
        let lines = SpeechCppModel.keywordLines([
            DictionaryTerm(term: " ChatGPT ", heard: ["チャットジーピーティー", "ちゃっとじーぴーてぃー", "茶トGPT"]),
            // 読みになる聞き取られ方がなければ、表記だけを渡す
            DictionaryTerm(term: "渡邊", heard: ["渡辺"]),
            // 区切りの文字を含む語・空の語・同じ語は渡さない
            DictionaryTerm(term: "a=b"), DictionaryTerm(term: "x,y"), DictionaryTerm(term: "一、二"), DictionaryTerm(term: "改\n行"),
            DictionaryTerm(term: ""), DictionaryTerm(term: "渡邊"),
        ])
        #expect(lines == ["ChatGPT=チャットジーピーティー,ちゃっとじーぴーてぃー", "渡邊"])
    }

    @MainActor @Test func onlyTheNewestTwentyWordsAreGiven() {
        let store = DictionaryStore(file: nil)
        for i in 0..<30 { store.register("語\(i)", heard: []) }
        let request = TranscriptionRequest(languages: ["ja-JP"], vocabulary: store.terms, dictionary: store.entries.map(DictionaryTerm.init))
        // 最後に足した語から 20 語
        #expect(LocalSpeechModel.haas15.speechCppKeywords(request) == (10..<30).reversed().map { "語\($0)" })
    }

    @Test func reasonsForRefusalLeaveOutTheWords() {
        // speech.cpp 0.20.0 の返事。message には渡した語がそのまま入る
        let reply: [String: Any] = ["type": "error", "id": "4", "error": [
            "code": "invalid_argument", "option": "keywords", "message": "the vocabulary entry \"=ひみつ\" has no written form"]]
        #expect(SpeechCppModel.reason(of: reply, sentKeywords: true) == "invalid_argument (keywords)")
        #expect(SpeechCppModel.reason(of: ["type": "error", "text": "ひみつ"], sentKeywords: true) == "error")
        // 辞書の語を渡していなければ、原因が分かるように文をそのまま使う
        #expect(SpeechCppModel.reason(of: ["type": "error", "error": ["code": "internal", "message": "out of memory"]], sentKeywords: false) == "out of memory")
    }

    @Test func eachModelGetsOnlyTheOptionsItTakes() {
        let request = TranscriptionRequest(languages: ["ja-JP"], vocabulary: ["画面の語", "GitHub"],
                                           dictionary: [DictionaryTerm(term: "GitHub", heard: ["ギットハブ"])])
        #expect(LocalSpeechModel.haas15.speechCppOptions(removeFillers: true) == ["transcript_mode": "intended"])
        #expect(LocalSpeechModel.haas15.speechCppOptions(removeFillers: false) == ["transcript_mode": "verbatim"])
        // 画面から拾った語は渡さない
        #expect(LocalSpeechModel.haas15.speechCppKeywords(request) == ["GitHub=ギットハブ"])
        for model in [LocalSpeechModel.haas, .kanaria] {
            #expect(model.speechCppOptions(removeFillers: true).isEmpty)
            #expect(model.speechCppKeywords(request).isEmpty)
        }
    }

    @Test func optionsAreSentWithTheRequest() throws {
        let model = try SpeechCppModel(executable: try FakeWorker.make(), modelFile: URL(fileURLWithPath: "/tmp/fake.gguf"))
        #expect(try model.transcribeAudio([0.1], sampleRate: 16_000, options: ["transcript_mode": "intended"]) == "chunks=1 keywords=no intended")
        // 語彙を断られたら、語彙だけを外して送り直す
        #expect(try model.transcribeAudio([0.1], sampleRate: 16_000, keywords: ["拒否"], options: ["transcript_mode": "intended"])
                == "chunks=1 keywords=no intended")
        model.unload()
    }

    @Test func audioIsSentInChunksAndTheTextComesBack() throws {
        let model = try SpeechCppModel(executable: try FakeWorker.make(), modelFile: URL(fileURLWithPath: "/tmp/fake.gguf"))
        // 25 秒の音声は 10 秒ずつ 3 回に分けて送る
        let text = try model.transcribeAudio([Float](repeating: 0.1, count: 400_000), sampleRate: 16_000, keywords: ["Koebumi"])
        #expect(text == "chunks=3 keywords=yes")
        // 2 回目の依頼も同じワーカーが受ける
        #expect(try model.transcribeAudio([0.1, 0.2], sampleRate: 16_000) == "chunks=1 keywords=no")
        model.unload()
        #expect(!model.isLoaded)
        #expect(throws: SpeechCppError.self) { try model.transcribeAudio([0.1], sampleRate: 16_000) }
    }

    @Test func aWorkerThatCannotStartReportsItsReason() throws {
        #expect {
            _ = try SpeechCppModel(executable: try FakeWorker.make(fatal: true), modelFile: URL(fileURLWithPath: "/tmp/missing.gguf"))
        } throws: { error in
            guard case SpeechCppError.workerFailed(let message) = error else { return false }
            return message.contains("no such model file")
        }
    }

    @Test func emptyAudioIsNotSent() throws {
        let model = try SpeechCppModel(executable: try FakeWorker.make(), modelFile: URL(fileURLWithPath: "/tmp/fake.gguf"))
        #expect(try model.transcribeAudio([], sampleRate: 16_000) == "")
    }
}

/// speech worker の代わりに、ready を返し、届いた chunk の数と語彙の有無を文として返すスクリプト
private enum FakeWorker {
    static func make(fatal: Bool = false) throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("koebumi-fake-speech-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("speech")
        let script = fatal ? """
        #!/bin/sh
        echo '{"type":"fatal","error":{"code":"model_file","option":null,"message":"no such model file"}}'
        exit 1
        """ : """
        #!/bin/sh
        echo '{"type":"ready","protocol":4,"version":"0.20.0","defaults":{},"model":{}}'
        chunks=0
        while IFS= read -r line; do
          case "$line" in
            *'"type":"chunk"'*) chunks=$((chunks + 1)) ;;
            *'"type":"transcribe"'*)
              id=$(printf '%s' "$line" | sed -E 's/.*"id":"([^"]*)".*/\\1/')
              case "$line" in *'"keywords":"拒否"'*)
                echo "{\\"type\\":\\"error\\",\\"id\\":\\"$id\\",\\"error\\":{\\"code\\":\\"bad\\",\\"option\\":\\"keywords\\",\\"message\\":\\"refused\\"}}"
                chunks=0; continue ;; esac
              case "$line" in *'"keywords"'*) kw=yes ;; *) kw=no ;; esac
              case "$line" in *'"transcript_mode":"intended"'*) kw="$kw intended" ;; esac
              echo "{\\"type\\":\\"end\\",\\"id\\":\\"$id\\",\\"text\\":\\"chunks=$chunks keywords=$kw\\",\\"stop\\":\\"complete\\"}"
              chunks=0 ;;
          esac
        done
        """
        try script.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url
    }
}
