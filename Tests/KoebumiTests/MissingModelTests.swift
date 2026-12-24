import AVFoundation
import Combine
import Foundation
import Testing
@testable import Koebumi

/// 選んだモデルがないときに、使うエンジン・取り直すか・知らせるかを決める
@Suite struct MissingModelPlanTests {
    typealias Plan = MissingModelPlan

    private func plan(isMissing: Bool = true, _ download: LocalModelStore.State = .notDownloaded, _ refetch: Plan.Refetch = .none,
                      another: Bool = false, announced: Bool = false) -> Plan {
        .make(isMissing: isMissing, download: download, refetch: refetch, isAnotherRefetching: another, announced: announced)
    }

    @Test func aModelInPlaceIsUsed() {
        // 前に失敗していても、ファイルがあれば使う
        #expect(plan(isMissing: false) == Plan())
        #expect(plan(isMissing: false, .failed("x"), .stopped(failed: true)) == Plan())
    }

    @Test func aMissingModelIsReplacedByAppleAndDownloadedAgain() {
        #expect(plan() == Plan(usesApple: true, startsRefetch: true, announces: true))
        // 起動したときに調べた状態が「ある」のままでも、今ファイルがなければ取り直す
        #expect(plan(.ready).startsRefetch)
        #expect(plan(.notDownloaded, announced: true) == Plan(usesApple: true, startsRefetch: true, announces: false))
    }

    @Test func onlyOneDownloadRunsAtATime() {
        #expect(plan(.downloading(0.3)) == Plan(usesApple: true, startsRefetch: false, announces: true))
        #expect(!plan(.downloading(0.3), .running).startsRefetch)
        #expect(plan(another: true) == Plan(usesApple: true, startsRefetch: false, announces: true))
    }

    @Test(arguments: [true, false]) func aStoppedDownloadIsNotRepeated(failed: Bool) {
        #expect(plan(.notDownloaded, .stopped(failed: failed), announced: true) == Plan(usesApple: true))
        #expect(!plan(.failed("x")).startsRefetch)
    }
}

/// 決めた文を返すエンジン。録音中の書き起こしも届ける
private final class StubTranscriber: Transcriber, TranscriptionSession, @unchecked Sendable {
    let result: @Sendable () throws -> String
    let streams: Bool
    /// 録音中の書き起こしを頼まれたかを受け取る
    let onRequest: @Sendable (Bool) -> Void

    init(streams: Bool = false, onRequest: @escaping @Sendable (Bool) -> Void = { _ in }, _ result: @escaping @Sendable () throws -> String) {
        self.result = result
        self.streams = streams
        self.onRequest = onRequest
    }

    func makeSession(_ request: TranscriptionRequest) async throws -> TranscriptionSession? {
        onRequest(request.onLive != nil)
        guard streams else { return nil }
        request.onLive?(.partial("途中"))
        return self
    }
    func transcribe(_ audio: RecordedAudio, _ request: TranscriptionRequest) async throws -> String { try result() }
    func append(_ buffer: AVAudioPCMBuffer) {}
    func finish() async throws -> String { try result() }
    func cancel() {}
}

private final class Recorded<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var list: [Value] = []
    var values: [Value] { lock.withLock { list } }
    func append(_ value: Value) { lock.withLock { list.append(value) } }
}

/// 選んだモデルのファイルがないときの、録音から入力まで
@MainActor @Suite(.serialized) struct MissingModelFlowTests {
    private let fake: FakeModelFiles
    private let store: LocalModelStore
    private let settings: SettingsStore
    private let c: DictationController
    private let log = Log()

    /// 入力した文と、音声バーに出した知らせ
    @MainActor private final class Log {
        var inserted: [String] = []
        var messages: [String] = []
        var phases: AnyCancellable?
    }

    init() {
        TestHome.use()
        Sounds.isMuted = true
        var s = AppSettings()
        SpeechEngineChoice.local(.haas15).apply(to: &s)
        s.llmProvider = .none
        s.muteWhileDictating = false
        s.keepAudio = false
        s.contextAwareness = .off
        s.personalizationEnabled = false
        s.autoAddDictionary = false
        settings = SettingsStore(preview: s)
        fake = FakeModelFiles(downloaded: [.haas15])
        store = LocalModelStore(files: fake.files, runtime: LocalSpeechRuntime(files: fake.files))
        c = DictationController(settingsStore: settings)
        c.microphoneGranted = { true }
        c.currentContext = { _ in .unknown }
        c.startRecorder = { _ in }
        c.stopRecorder = { RecordedAudio(samples: Array(repeating: 0.1, count: 16_000)) }
        c.modifierFlags = { [] }
        c.history = HistoryStore(preview: [])
        c.stats = StatsStore(preview: UsageStats())
        c.insertText = { [log] text, _ in log.inserted.append(text); return true }
        c.makeTranscriber = { _ in StubTranscriber { "モデル" } }
        c.makeAppleTranscriber = { _ in StubTranscriber(streams: true) { "アップル" } }
        c.missingModels = MissingModelRecovery(models: store, settings: settings)
        log.phases = c.$phase.sink { [log] in if case .message(let text, _) = $0 { log.messages.append(text) } }
    }

    private func wait(until condition: () -> Bool) async -> Bool {
        for _ in 0..<3000 {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return false
    }

    /// 録音して、入力が終わるまで待つ（知らせが消えるのは待たない）
    private func dictate() async {
        let count = c.history.items.count
        c.begin(.dictate)
        c.finish()
        #expect(await wait { c.history.items.count > count })
    }

    /// 待機中に戻り、後から出す知らせも残っていないところまで待つ。知らせは待機中に戻った後の別の Task で出るので、phase だけでは出る前に数えてしまう
    private func settle() async {
        #expect(await wait { c.phase == .idle && !c.hasWaitingNotices })
    }

    private var title: String { LocalSpeechModel.haas15.title }
    private func notice(_ state: LocalModelStore.State) -> String { MissingModelRecovery.notice(title, download: state) }

    @Test func theSelectedModelIsUsedWhenItIsThere() async {
        await dictate()
        #expect(log.inserted.count == 1 && log.inserted[0].hasPrefix("モデル"))
        #expect(c.missingModel == nil && store.state(.haas15) == .ready)
        await settle()
        #expect(log.messages.isEmpty)
    }

    @Test func aModelMissingAtTheStartIsReplacedByAppleUntilItIsBack() async {
        fake.removeOutsideTheApp(.haas15)
        c.begin(.dictate)
        #expect(c.missingModel == .haas15 && store.state(.haas15) == .downloading(0))
        // 録音中の書き起こしも、Apple を選んでいるときと同じに出る
        #expect(await wait { c.live.text == "途中" })
        c.finish()
        #expect(await wait { log.inserted.count == 1 })
        #expect(log.inserted[0].hasPrefix("アップル"))
        #expect(SpeechEngineChoice(settings.settings) == .local(.haas15))
        // 入力が終わったチェックの後に、1 回だけ知らせる
        #expect(await wait { !log.messages.isEmpty })
        #expect(log.messages == [notice(.downloading(0))])
        await settle()

        // 取り直している間の録音。もう知らせず、2 つ目のダウンロードも始めない
        await fake.waitForDownload()
        await dictate()
        #expect(log.inserted.last?.hasPrefix("アップル") == true)
        await settle()
        #expect(log.messages.count == 1)

        // 録音の途中で取り直しが終わっても、その録音は Apple のまま。次の録音からモデルに戻る
        c.begin(.dictate)
        fake.finishDownload()
        await store.finishJobs()
        #expect(store.state(.haas15) == .ready && c.missingModel == .haas15)
        c.finish()
        #expect(await wait { log.inserted.count == 3 })
        #expect(log.inserted[2].hasPrefix("アップル"))
        await dictate()
        #expect(log.inserted.last?.hasPrefix("モデル") == true)
        await settle()
        #expect(log.messages.count == 1)

        // もう一度消えたら、また知らせて取り直す
        fake.removeOutsideTheApp(.haas15)
        await dictate()
        #expect(await wait { log.messages.count == 2 })
        await fake.waitForDownload()
        fake.finishDownload()
    }

    @Test func aModelThatDisappearsWhileRecordingIsReplacedByApple() async {
        let title = title, fake = fake
        c.makeTranscriber = { _ in
            StubTranscriber(streams: true) {
                fake.removeOutsideTheApp(.haas15)
                throw TranscriptionError.modelNotDownloaded(title)
            }
        }
        await dictate()
        #expect(log.inserted.count == 1 && log.inserted[0].hasPrefix("アップル"))
        #expect(c.history.items[0].status == .success)
        #expect(await wait { !log.messages.isEmpty })
        #expect(log.messages == [notice(.downloading(0))])
        await fake.waitForDownload()
        fake.finishDownload()
    }

    @Test func aFailedDownloadIsAnnouncedOnceAndNotRepeated() async {
        fake.removeOutsideTheApp(.haas15)
        await dictate()
        #expect(await wait { log.messages.count == 1 })
        await fake.waitForDownload()
        fake.finishDownload(throwing: URLError(.notConnectedToInternet))
        #expect(await wait { log.messages.count == 2 })
        #expect(log.messages[1] == MissingModelRecovery.failureNotice(title))
        await settle()
        store.refresh()
        await dictate()
        #expect(log.inserted.last?.hasPrefix("アップル") == true)
        await settle()
        #expect(log.messages.count == 2)
        guard case .failed = store.state(.haas15) else { Issue.record("取り直しを繰り返した"); return }

        // 利用者が「再試行」を押して取り終えたら、モデルに戻る
        store.download(.haas15)
        await fake.waitForDownload()
        fake.finishDownload()
        await store.finishJobs()
        await dictate()
        #expect(log.inserted.last?.hasPrefix("モデル") == true)
    }

    /// オフラインのときなど、録音が終わる前に取り直しが失敗したら、1 つの知らせにまとめる。長い録音の後でも出す
    @Test func aDownloadThatFailsDuringTheRecordingIsAnnouncedTogether() async {
        c.noticeLifetime = .zero
        fake.removeOutsideTheApp(.haas15)
        c.begin(.dictate)
        await fake.waitForDownload()
        fake.finishDownload(throwing: URLError(.notConnectedToInternet))
        await store.finishJobs()
        c.finish()
        #expect(await wait { !log.messages.isEmpty })
        await settle()
        #expect(log.messages == [notice(.failed(""))])
    }

    @Test func aCancelledDownloadIsNotStartedAgain() async {
        fake.removeOutsideTheApp(.haas15)
        await dictate()
        await fake.waitForDownload()
        store.cancelDownload(.haas15)
        fake.finishDownload(throwing: CancellationError())
        await store.finishJobs()
        await settle()
        #expect(log.messages.count == 1)
        await dictate()
        #expect(store.state(.haas15) == .notDownloaded)
        await settle()
        #expect(log.messages.count == 1)
    }

    /// ファイルがないと分かる録音より前に、設定の画面で始めたダウンロードを取り消したとき
    @Test func aDownloadCancelledInSettingsIsNotStartedByDictation() async {
        fake.removeOutsideTheApp(.haas15)
        store.refresh()
        store.download(.haas15)
        await fake.waitForDownload()
        store.cancelDownload(.haas15)
        fake.finishDownload(throwing: CancellationError())
        await store.finishJobs()
        await dictate()
        #expect(log.inserted.last?.hasPrefix("アップル") == true)
        #expect(store.state(.haas15) == .notDownloaded)
        await settle()
        #expect(log.messages == [notice(.notDownloaded)])

        // ファイルが戻った後にまた消えたら、取り直す
        fake.putBack(.haas15)
        await dictate()
        #expect(log.inserted.last?.hasPrefix("モデル") == true)
        fake.removeOutsideTheApp(.haas15)
        await dictate()
        #expect(store.state(.haas15) == .downloading(0))
        await fake.waitForDownload()
        fake.finishDownload()
        await store.finishJobs()
    }

    /// 認識が終わってから入力が終わるまでの間に取り直しが失敗したら、なくなったことと一緒に 1 回だけ伝える
    @Test func aFailureBeforeTheNoticeIsShownIsAnnouncedOnce() async {
        fake.removeOutsideTheApp(.haas15)
        c.insertText = { [log, fake, store] text, _ in
            fake.finishDownload(throwing: URLError(.notConnectedToInternet))
            await store.finishJobs()
            try? await Task.sleep(for: .milliseconds(100))
            log.inserted.append(text)
            return true
        }
        c.begin(.dictate)
        await fake.waitForDownload()
        c.finish()
        #expect(await wait { log.inserted.count == 1 })
        #expect(await wait { !log.messages.isEmpty })
        await settle()
        #expect(log.messages == [notice(.failed(""))])
    }

    /// 知らせが出てすぐ次の録音を始めたら、その後に 1 回だけ出し直す
    @Test func aNoticeHiddenBeforeItCouldBeReadIsShownOnceMore() async {
        fake.removeOutsideTheApp(.haas15)
        await dictate()
        #expect(await wait { log.messages.count == 1 })
        await dictate()
        #expect(await wait { log.messages.count == 2 })
        #expect(log.messages.last == notice(.downloading(0)))
        await dictate()
        await settle()
        #expect(log.messages.count == 2)
        await fake.waitForDownload()
        fake.finishDownload()
        await store.finishJobs()
    }

    @Test func aNoticeShownLongEnoughIsNotRepeated() async {
        c.noticeReadTime = .milliseconds(50)
        fake.removeOutsideTheApp(.haas15)
        await dictate()
        #expect(await wait { log.messages.count == 1 })
        try? await Task.sleep(for: .milliseconds(100))
        await dictate()
        await settle()
        #expect(log.messages.count == 1)
        await fake.waitForDownload()
        fake.finishDownload()
        await store.finishJobs()
    }

    /// 出し直しを待つ間に取り直しが失敗しても、1 つにまとめる
    @Test func aRepeatedNoticeIncludesTheFailure() async {
        fake.removeOutsideTheApp(.haas15)
        await dictate()
        #expect(await wait { log.messages.count == 1 })
        await fake.waitForDownload()
        c.begin(.dictate)
        fake.finishDownload(throwing: URLError(.notConnectedToInternet))
        await store.finishJobs()
        try? await Task.sleep(for: .milliseconds(100))
        c.finish()
        #expect(await wait { log.messages.count == 2 })
        await settle()
        #expect(log.messages == [notice(.downloading(0)), notice(.failed(""))])
    }

    /// 言語を判定するモデルの代わりに使っている間も、Apple の音声認識には話す言語を指定する
    @Test(arguments: [true, false]) func theLanguageCanBeChangedWhileAppleIsUsed(isMissing: Bool) async {
        SpeechEngineChoice.local(.qwen3Small).apply(to: &settings.settings)
        settings.settings.dictationLanguages = ["ja-JP", "en-US"]
        settings.settings.activeDictationLanguage = "ja-JP"
        if !isMissing { fake.putBack(.qwen3Small) }
        let languages = Recorded<String>()
        c.makeAppleTranscriber = { language in
            languages.append(language)
            return StubTranscriber(streams: true) { "アップル" }
        }
        c.begin(.dictate)
        #expect(c.missingModel == (isMissing ? .qwen3Small : nil))
        c.changeDictationLanguage("en-US")
        #expect(languages.values == (isMissing ? ["ja-JP", "en-US"] : []))
        c.finish()
        #expect(await wait { log.inserted.count == 1 })
        #expect(log.inserted[0].hasPrefix(isMissing ? "アップル" : "モデル"))
        #expect(c.history.items[0].language == (isMissing ? "en-US" : "ja-JP"))
        if isMissing {
            await fake.waitForDownload()
            fake.finishDownload()
            await store.finishJobs()
        }
    }

    /// 録音中の表示がオフなら、表示のためだけの認識を Apple に頼まない
    @Test(arguments: [true, false]) func liveTextIsRequestedOnlyWhenItIsShown(shows: Bool) async {
        settings.settings.showLiveTranscript = shows
        fake.removeOutsideTheApp(.haas15)
        let requests = Recorded<Bool>()
        c.makeAppleTranscriber = { _ in StubTranscriber(streams: true, onRequest: { requests.append($0) }) { "アップル" } }
        await dictate()
        #expect(requests.values == [shows])
        await fake.waitForDownload()
        fake.finishDownload()
        await store.finishJobs()
    }

    /// 音声バーで話す言語を選べるか
    @Test func theLanguageChipIsShownWhileAppleIsUsed() {
        var s = AppSettings()
        s.dictationLanguages = ["ja-JP", "en-US"]
        SpeechEngineChoice.local(.qwen3Small).apply(to: &s)
        #expect(!VoiceBarView.choosesDictationLanguage(s, missingModel: nil))
        #expect(VoiceBarView.choosesDictationLanguage(s, missingModel: .qwen3Small))
        s.dictationLanguages = ["ja-JP"]
        #expect(!VoiceBarView.choosesDictationLanguage(s, missingModel: .qwen3Small))
        s.dictationLanguages = ["ja-JP", "en-US"]
        SpeechEngineChoice.apple.apply(to: &s)
        #expect(VoiceBarView.choosesDictationLanguage(s, missingModel: nil))
    }

    @Test func aModelDeletedInSettingsIsNotDownloadedAgain() async {
        let title = title
        // 録音の途中で消した
        c.makeTranscriber = { _ in StubTranscriber { throw TranscriptionError.modelNotDownloaded(title) } }
        c.begin(.dictate)
        store.delete(.haas15, in: settings)
        await store.finishJobs()
        c.finish()
        #expect(await wait { log.inserted.count == 1 })
        #expect(log.inserted[0].hasPrefix("アップル"))
        #expect(store.state(.haas15) == .notDownloaded && SpeechEngineChoice(settings.settings) == .apple)
        await settle()
        #expect(log.messages.isEmpty)
    }

    @Test func aFailureOfAppleStaysInHistoryWithTheReason() async {
        fake.removeOutsideTheApp(.haas15)
        c.makeAppleTranscriber = { _ in StubTranscriber { throw TranscriptionError.unsupportedLocale("th-TH") } }
        await dictate()
        let item = c.history.items[0]
        #expect(item.status == .failed && log.inserted.isEmpty)
        #expect(item.errorMessage?.contains(title) == true)
        #expect(item.errorMessage?.contains(TranscriptionError.unsupportedLocale("th-TH").localizedDescription) == true)
        await fake.waitForDownload()
        fake.finishDownload()
    }

    @Test func reprocessingFromHistoryAlsoUsesApple() async throws {
        fake.removeOutsideTheApp(.haas15)
        var item = HistoryItem(mode: .dictate, status: .failed)
        try await c.reprocess(&item, audio: RecordedAudio(samples: [0.1]), engine: nil, history: [])
        #expect(item.status == .success && item.rawTranscript == "アップル")
        #expect(log.messages == [notice(.downloading(0))])
        await fake.waitForDownload()
        fake.finishDownload()
    }

    /// 録音を始めるときに呼ぶので、ファイルを確かめるのに時間をかけない
    @Test(arguments: LocalSpeechModel.allCases) func checkingTheFilesIsFast(model: LocalSpeechModel) throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("koebumi-check-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for name in [LocalSpeechModel.readyMarkerName] + (model.requiredWeights ?? ["model.safetensors"]) {
            let file = dir.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("x".utf8).write(to: file)
        }
        let time = ContinuousClock().measure { for _ in 0..<100 { #expect(model.isReady(in: dir)) } }
        print("isReady \(model.rawValue): \(time / 100)")
        #expect(time / 100 < .milliseconds(5))
        // 置き場所を調べる時間も含める
        let whole = ContinuousClock().measure { for _ in 0..<100 { _ = model.isDownloaded } }
        print("isDownloaded \(model.rawValue): \(whole / 100)")
        #expect(whole / 100 < .milliseconds(5))
    }
}
