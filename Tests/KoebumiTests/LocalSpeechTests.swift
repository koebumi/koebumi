import AudioCommon
import Combine
import Foundation
import Testing
@testable import Koebumi

@Suite struct LocalSpeechModelTests {
    @Test func qwenGetsEnglishLanguageNameOnlyForASingleLanguage() {
        #expect(LocalSpeechModel.qwen3Small.languageHint(for: ["ja-JP"]) == "Japanese")
        #expect(LocalSpeechModel.qwen3Large.languageHint(for: ["zh-CN"]) == "Chinese")
        // 話す言語が複数なら渡さず、自動判定に任せる
        #expect(LocalSpeechModel.qwen3Small.languageHint(for: ["ja-JP", "en-US"]) == nil)
    }

    @Test func whisperAndCohereGetIsoCodes() {
        #expect(LocalSpeechModel.whisperTurbo.languageHint(for: ["en-GB"]) == "en")
        // Cohere は言語を判定しないので、先頭の言語を必ず渡す
        #expect(LocalSpeechModel.cohere.languageHint(for: ["ja-JP", "en-US"]) == "ja")
    }

    @Test func mossNeverGetsALanguage() {
        #expect(LocalSpeechModel.moss.languageHint(for: ["ja-JP"]) == nil)
    }

    @Test func cohereRejectsUnsupportedLanguages() {
        #expect(LocalSpeechModel.cohere.supports("ko-KR"))
        #expect(!LocalSpeechModel.cohere.supports("th-TH"))
        #expect(LocalSpeechModel.qwen3Small.supports("th-TH"))
    }

    @Test func nemotronGetsTheLocaleTagOnlyForASingleLanguage() {
        #expect(LocalSpeechModel.nemotron.languageHint(for: ["ja-JP"]) == "ja-JP")
        #expect(LocalSpeechModel.nemotron.languageHint(for: ["ja-JP", "en-US"]) == nil)
    }

    @Test func haasAndGraniteNeverGetALanguage() {
        #expect(LocalSpeechModel.haas.languageHint(for: ["ja-JP"]) == nil)
        #expect(LocalSpeechModel.granite.languageHint(for: ["en-US"]) == nil)
    }

    @Test func haasOnlyTakesJapaneseAndGraniteItsSevenLanguages() {
        #expect(LocalSpeechModel.haas.supports("ja-JP"))
        #expect(!LocalSpeechModel.haas.supports("en-US"))
        // Haas は言語を判定しないので、音声バーで選んだ 1 つの言語（日本語）で認識する
        #expect(!LocalSpeechModel.haas.detectsLanguage)
        #expect(LocalSpeechModel.granite.supports("it-IT"))
        #expect(!LocalSpeechModel.granite.supports("zh-CN"))
        #expect(LocalSpeechModel.nemotron.supports("th-TH"))
    }

    @Test func onlyModelsThatRetranscribeQuicklyUseTheRetranscribingSession() {
        #expect(LocalSpeechModel.haas.transcribesWhileRecording)
        #expect(LocalSpeechModel.granite.transcribesWhileRecording)
        // Nemotron は書き起こし直さず、ストリーミングのセッションを使う
        #expect(!LocalSpeechModel.nemotron.transcribesWhileRecording)
        #expect(!LocalSpeechModel.whisperTurbo.transcribesWhileRecording)
    }

    @Test func spacesNextToJapaneseAreRemoved() {
        #expect(LocalSpeechRuntime.tidySpaces("勉強会があります。  参加者は二十人") == "勉強会があります。参加者は二十人")
        #expect(LocalSpeechRuntime.tidySpaces(" Claude  Code を使う ") == "Claude Codeを使う")
        #expect(LocalSpeechRuntime.tidySpaces("Hello  world.  Bye.") == "Hello world. Bye.")
    }

    @Test func contextEchoIsDetectedOnlyWhenTheTermListIsWrittenOut() {
        let terms = ["Dark Mode Bird App Icon", "Soyomi", "アプリ", "Claude"]
        // 実際に Qwen3-ASR 0.6B が返したもの
        #expect(LocalSpeechRuntime.echoesContext("Dark Mode Bird App Icon, Soyomi, アプリ, Claude, PHPに G クレースが発見された。", terms: terms))
        #expect(LocalSpeechRuntime.echoesContext("Dark Mode Bird App Icon, Soyomi, アプリ, Claude", terms: terms))
        #expect(LocalSpeechRuntime.echoesContext("FGD-PINNs, Claude。 PHPに脆弱性が発見された", terms: ["FGD-PINNs", "Claude"]))
        #expect(LocalSpeechRuntime.echoesContext("Claude.", terms: ["Claude"]))
        // 先頭の画面の語を飛ばして、辞書の語から書き出した（実際に返したもの）
        let withScreen = ["Dark Mode Bird App Icon", "Soyomi", "新版", "音声入力時", "起動", "Ghostty", "zhaoくん", "ClaudeCode"]
        #expect(LocalSpeechRuntime.echoesContext("新版, 音声入力時, 起動, Ghostty, zhaoくん, ClaudeCode, ClaudeCode", terms: withScreen))
        #expect(!LocalSpeechRuntime.echoesContext("Ghostty, これ見て", terms: withScreen))
        // 書き出すときに語を崩した（Codex → Code。実際に返したもの）
        let dictionary = ["渡邊", "マージ", "最優秀賞", "矢野", "Codex", "奨学金", "部屋", "新版", "ClaudeEngine", "CodexEngine"]
        #expect(LocalSpeechRuntime.echoesContext("矢野, Code, 奨学金, 部屋, 新版, ClaudeEngine, CodexEngine,", terms: dictionary))
        #expect(!LocalSpeechRuntime.echoesContext("りんご, 矢野, みかん", terms: dictionary))
        // 語から話し始めた文や、文脈を書き出していない結果は認識し直さない
        #expect(!LocalSpeechRuntime.echoesContext("Claudeに聞いてみて。", terms: ["Claude"]))
        #expect(!LocalSpeechRuntime.echoesContext("今日は夜ご飯うどん食べたよ。", terms: terms))
        #expect(!LocalSpeechRuntime.echoesContext("", terms: terms))
        #expect(!LocalSpeechRuntime.echoesContext("Claude.", terms: []))
    }

    @Test func contextNameWrittenInPlaceOfTheSpokenNameIsDetected() {
        // 「わたなべさん」の録音を、文脈の先頭の「矢野」で書いた（Qwen3-ASR 0.6B が実際に返したもの）
        let terms = ["矢野", "渡邊", "ワタベ", "Koebumi", "マージ", "zhaoくん"]
        #expect(LocalSpeechRuntime.namesFromContext(in: "矢野さん。", terms: terms) == ["矢野"])
        #expect(!LocalSpeechRuntime.heard("矢野", in: "ワタナベさん。"))
        #expect(!LocalSpeechRuntime.heard("田中", in: "やのさん。"))
        // 文脈の名前で正しく書けたときは、文脈なしの結果が少し崩れていても文脈ありの結果を使う
        #expect(LocalSpeechRuntime.heard("矢野", in: "やのさん。"))
        #expect(LocalSpeechRuntime.heard("渡邊", in: "ワタベさん。"))
        #expect(LocalSpeechRuntime.heard("渡邊", in: "またなべさん。"))
        // 敬称が続かない語や、敬称まで含む語は確かめない
        #expect(LocalSpeechRuntime.namesFromContext(in: "Koebumiにマージして、zhaoくんに送って。", terms: terms).isEmpty)
        #expect(LocalSpeechRuntime.namesFromContext(in: "矢野です。渡邊さんに聞いて。", terms: terms) == ["渡邊"])
    }

    @Test func longAudioIsSplitAtTheQuietestPause() {
        // 1 秒の音 → 0.5 秒の無音 → 1 秒の音 → 0.5 秒の無音 → 1 秒の音（16 kHz で 4 秒）
        let tone = (0..<16000).map { Float(sin(Double($0) * 0.3)) * 0.5 }
        let pause = [Float](repeating: 0, count: 8000)
        let audio = RecordedAudio(samples: tone + pause + tone + pause + tone)
        let parts = audio.split(maxDuration: 2)
        #expect(parts.allSatisfy { $0.duration <= 2 })
        #expect(parts.flatMap(\.samples) == audio.samples)
        // 区切りは無音の中に置く
        var cut = 0
        for part in parts.dropLast() {
            cut += part.samples.count
            #expect(audio.samples[cut] == 0, "\(cut)")
        }
        #expect(RecordedAudio(samples: tone).split(maxDuration: 15).count == 1)
    }

    @Test func tokenLimitFollowsTheAudioLength() {
        #expect(LocalSpeechRuntime.maxTokens(for: 6) == 114)
        #expect(LocalSpeechRuntime.maxTokens(for: 30) == 474)
    }

    @Test func splitTranscriptsAreJoinedWithSpacesOnlyBetweenLatinText() {
        #expect(LocalSpeechRuntime.joinTranscripts(["今日は晴れ。", "明日は雨。"]) == "今日は晴れ。明日は雨。")
        #expect(LocalSpeechRuntime.joinTranscripts(["My name is Kosuke.", "Today's meeting is at 3."]) == "My name is Kosuke. Today's meeting is at 3.")
        #expect(LocalSpeechRuntime.joinTranscripts(["", " Claude ", "に聞いて。"]) == "Claudeに聞いて。")
    }

    @Test func ratingsStayInRange() {
        for m in LocalSpeechModel.allCases {
            #expect((1...5).contains(m.speed) && (1...5).contains(m.accuracy), "\(m)")
        }
    }

    @Test func recommendationFollowsTheSpokenLanguages() {
        #expect(LocalSpeechModel.recommended(for: ["ja-JP"]) == .haas15)
        #expect(LocalSpeechModel.recommended(for: ["ja-JP", "en-US"]) == .qwen3Small)
        #expect(LocalSpeechModel.recommended(for: ["en-US"]) == .qwen3Small)
        #expect(LocalSpeechModel.recommended(for: []) == .qwen3Small)
    }

    @Test func japaneseOnlyModelsBehaveAlike() {
        for m in [LocalSpeechModel.haas, .haas15, .kanaria] {
            #expect(m.supports("ja-JP") && !m.supports("en-US"))
            #expect(!m.detectsLanguage && m.isJapaneseOnly && m.transcribesWhileRecording)
            #expect(m.languageHint(for: ["ja-JP"]) == nil)
            #expect(m.speechCppFile?.hasSuffix(".gguf") == true)
        }
    }

    @Test func oldHaasIsListedOnlyForThoseWhoUseIt() {
        func sections(_ selected: SpeechEngineChoice, _ downloaded: Set<LocalSpeechModel>) -> SpeechEngineSections {
            SpeechEngineSections(languages: ["ja-JP"], selected: selected, downloaded: downloaded)
        }
        #expect(sections(.apple, []).japaneseOnly == [.local(.kanaria)])
        #expect(sections(.apple, [.haas]).japaneseOnly == [.local(.kanaria), .local(.haas)])
        #expect(sections(.local(.haas), []).japaneseOnly == [.local(.kanaria), .local(.haas)])
    }

    @Test(arguments: [["ja-JP"], ["ja-JP", "en-US"]]) func everyEngineIsListedOnce(languages: [String]) {
        let s = SpeechEngineSections(languages: languages, selected: .apple, downloaded: Set(LocalSpeechModel.allCases))
        #expect(s.recommended == .local(LocalSpeechModel.recommended(for: languages)))
        #expect(s.all.count == Set(s.all).count)
        #expect(Set(s.all) == Set([.apple] + LocalSpeechModel.allCases.map { .local($0) } + SpeechEngineChoice.cloud))
    }
}

@Suite struct SpeechEngineChoiceTests {
    @Test func localChoiceRoundTripsThroughSettings() {
        var s = AppSettings()
        SpeechEngineChoice.local(.moss).apply(to: &s)
        #expect(s.sttProvider == .local)
        #expect(s.localSpeechModel == .moss)
        #expect(SpeechEngineChoice(s) == .local(.moss))
    }

    @Test func switchingToCloudKeepsTheChosenLocalModel() {
        var s = AppSettings()
        SpeechEngineChoice.local(.whisperTurbo).apply(to: &s)
        SpeechEngineChoice.cloud(.groq).apply(to: &s)
        #expect(SpeechEngineChoice(s) == .cloud(.groq))
        #expect(s.localSpeechModel == .whisperTurbo)
    }

    @Test func unknownLocalModelFallsBackToTheRecommendedOne() {
        var s = AppSettings()
        s.sttProvider = .local
        s.sttModels[STTProvider.local.rawValue] = "removed-model"
        #expect(s.localSpeechModel == .qwen3Small)
    }

    @Test func onlyEnginesWithoutDetectionGetASingleLanguage() {
        var s = AppSettings()
        s.dictationLanguages = ["ja-JP", "en-US"]
        s.sttProvider = .apple
        #expect(s.sttLanguages(current: "en-US") == ["en-US"])
        SpeechEngineChoice.local(.qwen3Small).apply(to: &s)
        #expect(s.sttLanguages(current: "en-US") == ["ja-JP", "en-US"])
        SpeechEngineChoice.local(.cohere).apply(to: &s)
        #expect(s.sttNeedsFixedLanguage)
        #expect(s.sttLanguages(current: "en-US") == ["en-US"])
    }

    @Test func voiceBarOffersOnlyLanguagesTheModelRecognizes() {
        var s = AppSettings()
        s.dictationLanguages = ["ja-JP", "en-US"]
        s.activeDictationLanguage = "en-US"
        // Haas は日本語だけ。英語を選んでいても日本語で認識し、切り替えるものがないので選べる言語は 1 つ
        SpeechEngineChoice.local(.haas).apply(to: &s)
        #expect(s.selectableDictationLanguages == ["ja-JP"])
        #expect(s.currentDictationLanguage == "ja-JP")
        // Cohere は両方とも認識できる
        SpeechEngineChoice.local(.cohere).apply(to: &s)
        #expect(s.selectableDictationLanguages == ["ja-JP", "en-US"])
        #expect(s.currentDictationLanguage == "en-US")
        // Apple の音声認識は言語を絞らない
        s.sttProvider = .apple
        #expect(s.selectableDictationLanguages == ["ja-JP", "en-US"])
    }

    @Test func modelThatRecognizesNoneOfTheLanguagesKeepsTheList() {
        var s = AppSettings()
        s.dictationLanguages = ["en-US", "fr-FR"]
        // 絞ると空になるときは絞らない。認識するときに「この言語には対応していない」と伝える
        SpeechEngineChoice.local(.haas).apply(to: &s)
        #expect(s.selectableDictationLanguages == ["en-US", "fr-FR"])
        #expect(s.currentDictationLanguage == "en-US")
    }

    @Test func localModelsCountAsOnDevice() {
        var s = AppSettings()
        SpeechEngineChoice.local(.qwen3Small).apply(to: &s)
        #expect(s.sttRunsLocally)
    }
}

@Suite struct LocalSpeechRuntimeTests {
    @Test func downloadingAnotherModelKeepsTheModelInUse() async throws {
        let fake = FakeModelFiles(downloaded: [.qwen3Small])
        let runtime = LocalSpeechRuntime(files: fake.files)
        await runtime.retain(.qwen3Small)
        let download = Task { try await runtime.download(.qwen3Large) { _ in } }
        await fake.waitForDownload()

        _ = try await runtime.model(.qwen3Small)
        fake.finishDownload()
        try await download.value
        _ = try await runtime.model(.qwen3Small)
        // ダウンロードの前後で読み込み直していない
        #expect(fake.loads(.qwen3Small) == 1)
        // 選んでいないモデルは、読み込めることを確かめたら手放す
        #expect(fake.unloaded == [.qwen3Large])
    }

    @Test func modelStaysDownloadingWhileAnotherModelLoads() async throws {
        let fake = FakeModelFiles(downloaded: [.qwen3Small])
        let runtime = LocalSpeechRuntime(files: fake.files)
        let download = Task { try await runtime.download(.qwen3Large) { _ in } }
        await fake.waitForDownload()

        _ = try await runtime.model(.qwen3Small)
        #expect(await thrownError { try await runtime.model(.qwen3Large) } == .modelDownloading)
        fake.finishDownload()
        try await download.value
    }

    @Test func downloadedSelectedModelIsUsedWithoutLoadingAgain() async throws {
        let fake = FakeModelFiles(downloaded: [])
        let runtime = LocalSpeechRuntime(files: fake.files)
        await runtime.retain(.qwen3Large)
        let download = Task { try await runtime.download(.qwen3Large) { _ in } }
        await fake.waitForDownload()
        fake.finishDownload()
        try await download.value

        _ = try await runtime.model(.qwen3Large)
        #expect(fake.loads(.qwen3Large) == 0)
        #expect(fake.unloaded.isEmpty)
    }

    @Test func selectingAModelThatIsNotDownloadedReleasesThePreviousOne() async throws {
        let fake = FakeModelFiles(downloaded: [.qwen3Small])
        let runtime = LocalSpeechRuntime(files: fake.files)
        await runtime.retain(.qwen3Small)
        await runtime.retain(.qwen3Large)
        #expect(await thrownError { try await runtime.model(.qwen3Large) } == .modelNotDownloaded)
        #expect(fake.unloaded == [.qwen3Small])

        // 手放したので、もう一度使うときは読み込み直す
        _ = try await runtime.model(.qwen3Small)
        #expect(fake.loads(.qwen3Small) == 2)
    }

    @Test func selectingAnotherEngineUnloadsTheModel() async {
        let fake = FakeModelFiles(downloaded: [.qwen3Small])
        let runtime = LocalSpeechRuntime(files: fake.files)
        await runtime.retain(.qwen3Small)
        await runtime.retain(nil)
        #expect(fake.unloaded == [.qwen3Small])
    }

    @Test func deletingTheModelUnloadsIt() async {
        let fake = FakeModelFiles(downloaded: [.qwen3Small])
        let runtime = LocalSpeechRuntime(files: fake.files)
        await runtime.retain(.qwen3Small)
        await runtime.release(.qwen3Small)
        #expect(fake.unloaded == [.qwen3Small])
    }

    /// ファイルの書き起こしの途中でモデルを消しても、読み込み直さずにエラーで止まる
    @Test func aDeletedModelIsNotLoadedAgain() async throws {
        let fake = FakeModelFiles(downloaded: [.qwen3Small])
        let runtime = LocalSpeechRuntime(files: fake.files)
        _ = try await runtime.model(.qwen3Small)
        try await runtime.delete(.qwen3Small)
        #expect(fake.unloaded == [.qwen3Small] && fake.deleted == [.qwen3Small])
        #expect(await thrownError { try await runtime.model(.qwen3Small) } == .modelNotDownloaded)
        #expect(fake.loads(.qwen3Small) == 1)
    }
}

@MainActor @Suite struct LocalModelStoreTests {
    private func store(_ fake: FakeModelFiles) -> LocalModelStore {
        LocalModelStore(files: fake.files, runtime: LocalSpeechRuntime(files: fake.files))
    }

    private func wait(until condition: () -> Bool) async {
        for _ in 0..<400 where !condition() { try? await Task.sleep(for: .milliseconds(5)) }
    }

    @Test func cancellingReturnsTheModelToNotDownloaded() async {
        let fake = FakeModelFiles(downloaded: [])
        let store = store(fake)
        store.download(.kanaria)
        await fake.waitForDownload()
        store.cancelDownload(.kanaria)
        #expect(store.state(.kanaria) == .notDownloaded)
        // 取り消しに気付かず読み込みまで終わっても、ダウンロード済みにしない
        fake.finishDownload()
        await wait { fake.unloaded == [.kanaria] }
        #expect(fake.unloaded == [.kanaria])
        #expect(!fake.files.isDownloaded(.kanaria))
        #expect(store.state(.kanaria) == .notDownloaded)
    }

    @Test func downloadingAgainRightAfterCancellingWorks() async {
        let fake = FakeModelFiles(downloaded: [])
        let store = store(fake)
        store.download(.kanaria)
        await fake.waitForDownload()
        store.cancelDownload(.kanaria)
        // 前のダウンロードが片付く前に押し直しても、エラーにせず、終わるのを待って始める
        store.download(.kanaria)
        #expect(store.state(.kanaria) == .downloading(0))
        fake.finishDownload()
        await fake.waitForDownload()
        #expect(store.state(.kanaria) == .downloading(0))
        fake.finishDownload()
        await wait { store.state(.kanaria) == .ready }
        #expect(store.state(.kanaria) == .ready)
    }

    @Test func aDownloadThatThrowsWhenCancelledIsNotAFailure() async {
        // 通信の途中で取り消すと、CancellationError か URLError.cancelled が届く
        for error in [CancellationError(), URLError(.cancelled)] as [any Error] {
            let fake = FakeModelFiles(downloaded: [])
            let store = store(fake)
            store.download(.kanaria)
            await fake.waitForDownload()
            store.cancelDownload(.kanaria)
            fake.finishDownload(throwing: error)
            await store.finishJobs()
            #expect(store.state(.kanaria) == .notDownloaded)
            #expect(store.partial == [.kanaria])
            #expect(fake.unloaded.isEmpty)
        }
    }

    // MARK: 途中のファイル

    @Test func partialFilesCanBeDeletedAfterCancelling() async {
        let fake = FakeModelFiles(downloaded: [])
        let store = store(fake)
        store.download(.kanaria)
        await fake.waitForDownload()
        store.cancelDownload(.kanaria)
        #expect(store.partial == [.kanaria])
        #expect(store.present == [.kanaria])
        // 前のダウンロードが書き終わる前に消し始めても、終わるのを待ってから消す
        store.delete(.kanaria)
        #expect(fake.deleted.isEmpty)
        fake.finishDownload(throwing: CancellationError())
        await store.finishJobs()
        #expect(fake.deleted == [.kanaria])
        #expect(store.partial.isEmpty)
        #expect(store.state(.kanaria) == .notDownloaded)
    }

    @Test func partialFilesStayForResuming() async {
        let fake = FakeModelFiles(downloaded: [], partial: [.kanaria])
        let store = store(fake)
        #expect(store.partial == [.kanaria])
        store.download(.kanaria)
        await fake.waitForDownload()
        fake.finishDownload()
        await store.finishJobs()
        #expect(store.state(.kanaria) == .ready)
        #expect(store.partial.isEmpty)
        #expect(fake.deleted.isEmpty)
    }

    @Test func emptyFoldersAreNotPartialFiles() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("koebumi-partial-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(!LocalSpeechModel.containsFile(dir))
        let staging = dir.appendingPathComponent(".incomplete")
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        #expect(!LocalSpeechModel.containsFile(dir))
        try Data("x".utf8).write(to: staging.appendingPathComponent("weights"))
        #expect(LocalSpeechModel.containsFile(dir))
    }

    /// 失敗した理由と「再試行」は、画面を開き直しても残る
    @Test func aFailureStaysAfterReopeningTheList() async {
        let fake = FakeModelFiles(downloaded: [])
        let store = store(fake)
        store.download(.kanaria)
        await fake.waitForDownload()
        fake.finishDownload(throwing: URLError(.notConnectedToInternet))
        await store.finishJobs()
        store.refresh()
        guard case .failed = store.state(.kanaria) else { Issue.record("失敗が消えた"); return }
        #expect(store.partial == [.kanaria])
    }

    // MARK: 使っているモデルを消す

    @Test func deletingTheModelInUseSwitchesToApple() async {
        let fake = FakeModelFiles(downloaded: [.haas15, .kanaria])
        let store = store(fake), settings = SettingsStore(preview: AppSettings())
        store.select(.local(.haas15), in: settings)
        // 使っていないモデルを消しても、エンジンは変わらない
        store.delete(.kanaria, in: settings)
        #expect(engine(settings) == .local(.haas15))
        store.delete(.haas15, in: settings)
        #expect(engine(settings) == .apple)
        await store.finishJobs()
        #expect(fake.deleted.count == 2 && store.state(.haas15) == .notDownloaded)
    }

    /// 別のモデルのダウンロードを待つ間に、使っているモデルを消しても、切り替えの予約は残る
    @Test(arguments: [false, true]) func deletingTheModelInUseKeepsTheSwitch(choosesAnother: Bool) async {
        let fake = FakeModelFiles(downloaded: [.haas15])
        let store = store(fake), settings = SettingsStore(preview: AppSettings())
        store.select(.local(.haas15), in: settings)
        store.select(.local(.kanaria), in: settings)
        await fake.waitForDownload()
        store.delete(.haas15, in: settings)
        #expect(engine(settings) == .apple)
        #expect(store.waiting == .kanaria)
        // 消した後に別のエンジンを選んだら、今までどおり予約をやめる
        if choosesAnother { SpeechEngineChoice.cloud(.openai).apply(to: &settings.settings) }
        #expect(store.waiting == (choosesAnother ? nil : .kanaria))
        fake.finishDownload()
        await store.finishJobs()
        #expect(engine(settings) == (choosesAnother ? .cloud(.openai) : .local(.kanaria)))
    }

    /// 空きがないなどで印や重みがそろわなければ、「ある」とせず失敗にする
    @Test func aDownloadThatLeavesNoFilesFails() async {
        let fake = FakeModelFiles(downloaded: [], marksReady: false)
        let store = store(fake), settings = openAISettings()
        store.select(.local(.haas15), in: settings)
        await fake.waitForDownload()
        fake.finishDownload()
        await store.finishJobs()
        guard case .failed = store.state(.haas15) else { Issue.record("失敗にならなかった"); return }
        #expect(engine(settings) == .cloud(.openai))
    }

    // MARK: ダウンロードしてからの切り替え

    private func openAISettings() -> SettingsStore {
        var s = AppSettings()
        SpeechEngineChoice.cloud(.openai).apply(to: &s)
        return SettingsStore(preview: s)
    }

    private func engine(_ settings: SettingsStore) -> SpeechEngineChoice { SpeechEngineChoice(settings.settings) }

    @Test func theEngineChangesOnlyAfterTheDownload() async {
        let fake = FakeModelFiles(downloaded: [])
        let store = store(fake), settings = openAISettings()
        store.select(.local(.haas15), in: settings)
        await fake.waitForDownload()
        #expect(store.waiting == .haas15)
        #expect(engine(settings) == .cloud(.openai))
        fake.finishDownload()
        await store.finishJobs()
        #expect(engine(settings) == .local(.haas15))
        #expect(store.waiting == nil)
    }

    @Test func aDownloadedModelIsUsedRightAway() {
        let store = store(FakeModelFiles(downloaded: [.haas15])), settings = openAISettings()
        store.select(.local(.haas15), in: settings)
        #expect(engine(settings) == .local(.haas15))
        #expect(store.waiting == nil)
    }

    @Test func downloadingWithoutSelectingDoesNotChangeTheEngine() async {
        let fake = FakeModelFiles(downloaded: [])
        let store = store(fake), settings = openAISettings()
        store.download(.haas15)
        await fake.waitForDownload()
        fake.finishDownload()
        await store.finishJobs()
        #expect(engine(settings) == .cloud(.openai))
    }

    @Test func choosingAnotherEngineWhileWaitingWins() async {
        // 別のエンジン、今のエンジンの選び直し、一覧の外での変更
        let changes: [(LocalModelStore, SettingsStore) -> SpeechEngineChoice] = [
            { $0.select(.apple, in: $1); return .apple },
            { $0.select(.cloud(.openai), in: $1); return .cloud(.openai) },
            { $1.settings.sttProvider = .groq; $1.settings.sttProvider = .openai; return .cloud(.openai) },
        ]
        for change in changes {
            let fake = FakeModelFiles(downloaded: [])
            let store = store(fake), settings = openAISettings()
            store.select(.local(.haas15), in: settings)
            await fake.waitForDownload()
            // 関係のない設定を変えても、待つのはやめない
            settings.settings.webSearch.toggle()
            #expect(store.waiting == .haas15)
            let expected = change(store, settings)
            #expect(store.waiting == nil)
            fake.finishDownload()
            await store.finishJobs()
            // ダウンロードは最後まで行い、切り替えない
            #expect(store.state(.haas15) == .ready)
            #expect(engine(settings) == expected)
        }
    }

    @Test func cancellingOrFailingKeepsTheEngine() async {
        for cancels in [true, false] {
            let fake = FakeModelFiles(downloaded: [])
            let store = store(fake), settings = openAISettings()
            store.select(.local(.haas15), in: settings)
            await fake.waitForDownload()
            if cancels { store.cancelDownload(.haas15) }
            fake.finishDownload(throwing: URLError(cancels ? .cancelled : .notConnectedToInternet))
            await store.finishJobs()
            #expect(engine(settings) == .cloud(.openai))
            if case .failed = store.state(.haas15) { #expect(!cancels) } else { #expect(cancels) }
        }
    }

    @Test(arguments: [true, false]) func retryingAfterAFailureSwitchesUnlessAnotherEngineWasChosen(choosesAnother: Bool) async {
        let fake = FakeModelFiles(downloaded: [])
        let store = store(fake), settings = openAISettings()
        store.select(.local(.haas15), in: settings)
        await fake.waitForDownload()
        fake.finishDownload(throwing: URLError(.notConnectedToInternet))
        await store.finishJobs()
        if choosesAnother { store.select(.apple, in: settings) }
        store.download(.haas15)
        await fake.waitForDownload()
        fake.finishDownload()
        await store.finishJobs()
        #expect(engine(settings) == (choosesAnother ? .apple : .local(.haas15)))
        #expect(store.waiting == nil)
    }

    @Test func aModelDeletedInFinderIsDownloadedAgainBeforeSwitching() async {
        let fake = FakeModelFiles(downloaded: [.haas15])
        let store = store(fake), settings = openAISettings()
        fake.removeOutsideTheApp(.haas15)
        #expect(store.state(.haas15) == .ready)
        store.select(.local(.haas15), in: settings)
        #expect(engine(settings) == .cloud(.openai))
        #expect(store.waiting == .haas15)
        await fake.waitForDownload()
        fake.finishDownload()
        await store.finishJobs()
        #expect(engine(settings) == .local(.haas15))
    }

    @Test func aModelDeletedInFinderWhileWaitingForDictationIsNotUsed() async {
        let fake = FakeModelFiles(downloaded: [])
        let store = store(fake), settings = openAISettings(), dictation = FakeDictation()
        store.follow(dictation.$phase)
        store.select(.local(.haas15), in: settings)
        await fake.waitForDownload()
        dictation.phase = .recording
        fake.finishDownload()
        await store.finishJobs()
        fake.removeOutsideTheApp(.haas15)
        dictation.phase = .idle
        #expect(engine(settings) == .cloud(.openai))
        #expect(store.state(.haas15) == .notDownloaded)
        #expect(store.waiting == nil)
    }

    @Test func theEngineDoesNotChangeInTheMiddleOfDictation() async {
        let fake = FakeModelFiles(downloaded: [])
        let store = store(fake), settings = openAISettings(), dictation = FakeDictation()
        store.follow(dictation.$phase)
        store.select(.local(.haas15), in: settings)
        await fake.waitForDownload()
        // 実行ループを回さなくても、録音が始まったその場で伝わる
        dictation.phase = .recording
        #expect(store.isDictating)
        fake.finishDownload()
        await store.finishJobs()
        #expect(store.waiting == .haas15)
        #expect(engine(settings) == .cloud(.openai))
        dictation.phase = .processing
        #expect(engine(settings) == .cloud(.openai))
        dictation.phase = .message("", isError: false)
        #expect(engine(settings) == .local(.haas15))
    }
}

@MainActor private final class FakeDictation {
    @Published var phase = DictationController.Phase.idle
}

/// 読み込んでいる間にファイルが消えたとき。録音の開始時に始めた読み込みと、それに相乗りした認識の両方に「ない」と伝える
@Suite struct ModelLostWhileLoadingTests {
    @Test(arguments: [true, false]) func bothCallersLearnThatTheModelIsMissing(loadFails: Bool) async {
        let fake = FakeModelFiles(downloaded: [.haas15], holdsLoads: true)
        let runtime = LocalSpeechRuntime(files: fake.files)
        let first = Task { await thrownError { try await runtime.model(.haas15) } }
        await fake.waitForLoad()
        let second = Task { await thrownError { try await runtime.model(.haas15) } }
        try? await Task.sleep(for: .milliseconds(100))
        fake.removeOutsideTheApp(.haas15)
        fake.finishLoad(throwing: loadFails ? CocoaError(.fileReadNoSuchFile) : nil)
        #expect(await first.value == .modelNotDownloaded)
        #expect(await second.value == .modelNotDownloaded)
        #expect(fake.loads(.haas15) == 1)
        // 読み込めていたら、使わずに 1 回だけ手放す
        #expect(fake.unloaded == (loadFails ? [] : [.haas15]))
    }

    /// ファイルが残っていれば、読み込みの失敗としてそのまま伝える
    @Test func anotherLoadingErrorIsPassedOn() async {
        let fake = FakeModelFiles(downloaded: [.haas15], holdsLoads: true)
        let runtime = LocalSpeechRuntime(files: fake.files)
        let first = Task { await thrownError { try await runtime.model(.haas15) } }
        await fake.waitForLoad()
        let second = Task { await thrownError { try await runtime.model(.haas15) } }
        try? await Task.sleep(for: .milliseconds(100))
        fake.finishLoad(throwing: CocoaError(.fileReadCorruptFile))
        #expect(await first.value == .other)
        #expect(await second.value == .other)
    }
}

private enum RuntimeError { case modelDownloading, modelNotDownloaded, other }

private func thrownError(_ body: () async throws -> Any) async -> RuntimeError? {
    do {
        _ = try await body()
        return nil
    } catch TranscriptionError.modelDownloading {
        return .modelDownloading
    } catch TranscriptionError.modelNotDownloaded {
        return .modelNotDownloaded
    } catch {
        return .other
    }
}

private final class FakeModel: SpeechRecognitionModel {
    let id: LocalSpeechModel
    init(_ id: LocalSpeechModel) { self.id = id }
    var inputSampleRate: Int { 16_000 }
    func transcribe(audio: [Float], sampleRate: Int, language: String?) -> String { "" }
}

/// 本物のファイルに触らないモデルの置き場。ダウンロードは finishDownload() を呼ぶまで終わらない。
final class FakeModelFiles: @unchecked Sendable {
    private let lock = NSLock()
    private var downloaded: Set<LocalSpeechModel>
    private var loadCounts: [LocalSpeechModel: Int] = [:]
    private var unloadedModels: [LocalSpeechModel] = []
    private var partial: Set<LocalSpeechModel>
    private var deletedModels: [LocalSpeechModel] = []
    private var pendingDownload: CheckedContinuation<Void, any Error>?
    private var pendingLoad: CheckedContinuation<Void, any Error>?
    /// true なら、読み込み（ダウンロードを除く）は finishLoad() を呼ぶまで終わらない
    private let holdsLoads: Bool
    /// false なら、空きがないなどで、ダウンロードが終わってもファイルがそろわない
    private let marksReady: Bool
    private let started: AsyncStream<Void>
    private let startedContinuation: AsyncStream<Void>.Continuation

    init(downloaded: Set<LocalSpeechModel>, partial: Set<LocalSpeechModel> = [], holdsLoads: Bool = false, marksReady: Bool = true) {
        self.downloaded = downloaded
        self.holdsLoads = holdsLoads
        self.marksReady = marksReady
        self.partial = partial
        (started, startedContinuation) = AsyncStream.makeStream()
    }

    var files: LocalModelFiles {
        LocalModelFiles(
            isDownloaded: { [self] id in lock.withLock { downloaded.contains(id) } },
            hasPartialFiles: { [self] id in lock.withLock { partial.contains(id) } },
            load: { [self] id, offline, _ in
                if offline {
                    lock.withLock { loadCounts[id, default: 0] += 1 }
                    if holdsLoads {
                        try await withCheckedThrowingContinuation { continuation in
                            lock.withLock { pendingLoad = continuation }
                            startedContinuation.yield()
                        }
                    }
                } else {
                    try await withCheckedThrowingContinuation { continuation in
                        lock.withLock {
                            partial.insert(id)
                            pendingDownload = continuation
                        }
                        startedContinuation.yield()
                    }
                }
                return FakeModel(id)
            },
            markReady: { [self] id in
                guard marksReady else { return }
                lock.withLock {
                    partial.remove(id)
                    downloaded.insert(id)
                }
            },
            delete: { [self] id in
                lock.withLock {
                    partial.remove(id)
                    downloaded.remove(id)
                    deletedModels.append(id)
                }
            },
            unload: { [self] model in lock.withLock { unloadedModels.append((model as! FakeModel).id) } }
        )
    }

    /// Finder などで消したとき。アプリには知らせが来ない
    func removeOutsideTheApp(_ id: LocalSpeechModel) { lock.withLock { _ = downloaded.remove(id) } }

    /// Finder などでファイルを戻したとき
    func putBack(_ id: LocalSpeechModel) { lock.withLock { _ = downloaded.insert(id) } }

    /// 読み込み（ダウンロードを除く）の回数
    func loads(_ id: LocalSpeechModel) -> Int {
        lock.withLock { loadCounts[id, default: 0] }
    }

    /// 手放したモデル（手放した順）
    var unloaded: [LocalSpeechModel] {
        lock.withLock { unloadedModels }
    }

    /// ファイルを消したモデル
    var deleted: [LocalSpeechModel] {
        lock.withLock { deletedModels }
    }

    func waitForDownload() async {
        var iterator = started.makeAsyncIterator()
        _ = await iterator.next()
    }

    func waitForLoad() async { await waitForDownload() }

    func finishLoad(throwing error: (any Error)? = nil) {
        let continuation = lock.withLock {
            defer { pendingLoad = nil }
            return pendingLoad
        }
        if let error { continuation?.resume(throwing: error) } else { continuation?.resume() }
    }

    func finishDownload(throwing error: (any Error)? = nil) {
        let continuation = lock.withLock {
            defer { pendingDownload = nil }
            return pendingDownload
        }
        if let error { continuation?.resume(throwing: error) } else { continuation?.resume() }
    }
}
