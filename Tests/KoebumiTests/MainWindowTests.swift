import AppKit
import SwiftUI
import Testing
@testable import Koebumi

@Suite struct StatsPeriodTests {
    private let calendar: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "Asia/Tokyo")!
        c.firstWeekday = 1
        return c
    }()

    private func day(_ y: Int, _ m: Int, _ d: Int, hour: Int = 0) -> Date {
        calendar.date(from: DateComponents(year: y, month: m, day: d, hour: hour))!
    }

    @Test func weekAndMonthEndToday() {
        let daily = ["2026-12-23": 10, "2026-12-17": 5, "2026-12-16": 99, "2026-11-24": 7, "2026-11-23": 99]
        let week = StatsSummary.make(daily: daily, period: .week, now: day(2026, 12, 23, hour: 15), calendar: calendar)
        #expect(week.bars.map(\.words) == [5, 0, 0, 0, 0, 0, 10])
        #expect(week.bars.last?.start == day(2026, 12, 23))
        #expect(week.activeDays == 2)
        let month = StatsSummary.make(daily: daily, period: .month, now: day(2026, 12, 23, hour: 15), calendar: calendar)
        #expect(month.bars.count == 30)
        #expect(month.total == 10 + 5 + 99 + 7)
    }

    @Test func allTimeStartsAtTheFirstRecordedDay() {
        let daily = ["2026-12-01": 4, "2026-12-23": 6, "2026-11-01": 0, "2027-01-01": 50, "こわれた日付": 3]
        let all = StatsSummary.make(daily: daily, period: .all, now: day(2026, 12, 23), calendar: calendar)
        #expect(all.unit == .day)
        #expect(all.bars.first?.start == day(2026, 12, 1))
        #expect(all.bars.count == 23)
        #expect(all.total == 10)
    }

    @Test func allTimeWithoutRecordsIsEmptyWeek() {
        let all = StatsSummary.make(daily: [:], period: .all, now: day(2026, 12, 23), calendar: calendar)
        #expect(all.bars.count == 7)
        #expect(all.total == 0)
        #expect(all.activeDays == 0)
    }

    @Test func longHistoryIsGroupedByWeekThenMonth() {
        var daily: [String: Int] = [:]
        for offset in 0..<100 {
            daily[StatsStore.dayKey(calendar.date(byAdding: .day, value: -offset, to: day(2026, 12, 23))!, calendar: calendar)] = 1
        }
        let weeks = StatsSummary.make(daily: daily, period: .all, now: day(2026, 12, 23), calendar: calendar, since: "2026-01-01")
        #expect(weeks.unit == .week)
        #expect(weeks.total == 100)
        #expect(weeks.bars.last?.start == day(2026, 12, 20))  // 日曜日
        #expect(weeks.bars.last?.end == day(2026, 12, 23))
        #expect(weeks.bars.last?.words == 4)
        daily["2024-01-10"] = 1
        let months = StatsSummary.make(daily: daily, period: .all, now: day(2026, 12, 23), calendar: calendar, since: "2024-01-01")
        #expect(months.unit == .month)
        #expect(months.total == 101)
        #expect(months.bars.count == 36)
        #expect(months.spansYears)
        #expect(!weeks.spansYears)
    }

    /// 時計が狂っていたときの記録で、棒が何百本にもならない
    @Test func daysBeforeTheAppExistedAreIgnored() {
        let daily = ["1970-01-01": 9, "2026-09-30": 9, "2026-12-20": 4, "2031-01-01": 9]
        let all = StatsSummary.make(daily: daily, period: .all, now: day(2026, 12, 23), calendar: calendar)
        #expect(all.bars.count == 7)
        #expect(all.total == 4)
        #expect(all.activeDays == 1)
    }

    @Test func labelsShowTheYearOnlyInLongHistory() {
        let one = StatsBar(start: day(2026, 12, 22), end: day(2026, 12, 22), words: 1)
        #expect(one.label(showsYear: false, english: true, calendar: calendar) == "Dec 22")
        #expect(one.label(showsYear: true, english: true, calendar: calendar) == "Dec 22, 2026")
        #expect(one.label(showsYear: true, english: false, calendar: calendar) == "2026年12月22日")
        let across = StatsBar(start: day(2026, 12, 27), end: day(2027, 1, 2), words: 1)
        #expect(across.label(showsYear: true, english: true, calendar: calendar) == "Dec 27, 2026 – Jan 2, 2027")
        let month = StatsBar(start: day(2026, 12, 1), end: day(2026, 12, 31), words: 1)
        #expect(month.label(showsYear: true, english: true, calendar: calendar) == "Dec 1 – Dec 31, 2026")
        #expect(month.label(showsYear: true, english: false, calendar: calendar) == "2026年12月1日〜12月31日")
    }

    @MainActor @Test func summaryIsRecomputedOnlyWhenSomethingChanged() {
        let cache = StatsSummaryCache()
        var daily = ["2026-12-20": 4]
        let noon = Calendar.current.date(from: DateComponents(year: 2026, month: 12, day: 23, hour: 12))!
        _ = cache.summary(daily: daily, period: .week, now: noon)
        _ = cache.summary(daily: daily, period: .week, now: noon.addingTimeInterval(60))
        #expect(cache.computed == 1)
        _ = cache.summary(daily: daily, period: .all, now: noon)
        #expect(cache.computed == 2)
        daily["2026-12-21"] = 5
        #expect(cache.summary(daily: daily, period: .all, now: noon).total == 9)
        #expect(cache.computed == 3)
        _ = cache.summary(daily: daily, period: .all, now: noon.addingTimeInterval(86400))
        #expect(cache.computed == 4)
    }

    @Test func datesAreWrittenTheSameWayEverywhere() {
        let now = day(2026, 12, 23, hour: 15)
        func text(_ date: Date, _ english: Bool) -> String { relativeDate(date, english: english, now: now, calendar: calendar) }
        #expect(text(day(2026, 12, 23, hour: 9), true) == "Today, 09:00")
        #expect(text(day(2026, 12, 22, hour: 23), true) == "Yesterday, 23:00")
        #expect(text(day(2026, 12, 21, hour: 23), true) == "Mon, Dec 21, 23:00")
        #expect(text(day(2026, 12, 21, hour: 23), false) == "12月21日(月) 23:00")
        #expect(dayText(day(2025, 12, 22), english: true, now: now, calendar: calendar) == "Mon, Dec 22, 2025")
        #expect(clockTime(day(2026, 12, 21, hour: 23), calendar: calendar) == "23:00")
    }
}

@Suite struct HistoryListTests {
    private let calendar = Calendar.current

    private func item(_ date: Date, _ output: String, mode: Mode = .dictate) -> HistoryItem {
        HistoryItem(date: date, mode: mode, output: output)
    }

    @Test func groupsByDayNewestFirst() {
        let noon = calendar.date(bySettingHour: 12, minute: 0, second: 0, of: Date())!
        let yesterday = calendar.date(byAdding: .day, value: -1, to: noon)!
        let a = item(yesterday, "a"), b = item(noon, "b"), c = item(noon.addingTimeInterval(60), "c")
        #expect(HistoryList.entries([a, c, b]) == [
            .day(calendar.startOfDay(for: noon), count: 2),
            .row(c, first: true, last: false), .row(b, first: false, last: true),
            .day(calendar.startOfDay(for: yesterday), count: 1),
            .row(a, first: true, last: true),
        ])
    }

    @Test func filterAndQuery() {
        let items = [item(Date(), "会議の件"), item(Date(), "会議とは", mode: .ask), item(Date(), "買い物")]
        #expect(HistoryList.entries(items, filter: .ask).count == 2)
        #expect(HistoryList.entries(items, filter: .dictations, query: " 会議 ").count == 2)
        #expect(HistoryList.entries(items, query: "なし").isEmpty)
    }
}

@Suite final class WaveformTests {
    /// テストごとに作り、終わったら消す
    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent("waveform-\(UUID().uuidString)")

    init() throws { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
    deinit { try? FileManager.default.removeItem(at: folder) }

    private func write(_ data: Data) throws -> URL {
        let url = folder.appendingPathComponent("\(UUID().uuidString).wav")
        try data.write(to: url)
        return url
    }

    @Test func peaksFollowTheSound() throws {
        // 前半は無音、後半は音量 0.5
        let samples = [Float](repeating: 0, count: 16000) + (0..<16000).map { Float(sin(Double($0) * 0.2)) * 0.5 }
        let waveform = try Waveform.load(write(WAV.encode(RecordedAudio(samples: samples))), bars: 10)
        #expect(abs(waveform.duration - 2) <= 0.001)
        #expect(waveform.peaks.prefix(5).max() == 0)
        #expect(waveform.peaks.suffix(5).min() ?? 0 > 0.95)
    }

    @Test func quietNoiseIsNotStretchedToFullHeight() throws {
        let samples = (0..<16000).map { Float(sin(Double($0) * 0.2)) * 0.005 }
        let waveform = try Waveform.load(write(WAV.encode(RecordedAudio(samples: samples))), bars: 10)
        #expect(waveform.peaks.max() ?? 1 < 0.2)
    }

    @Test func shorterThanTheNumberOfBars() throws {
        let waveform = try Waveform.load(write(WAV.encode(RecordedAudio(samples: [0.5, -0.5, 0.5]))), bars: 96)
        #expect(waveform.peaks.count == 96)
    }

    @Test func missingAndBrokenFiles() throws {
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).wav")
        #expect(throws: Waveform.Failure.missing) { try Waveform.load(missing) }
        let encoded = WAV.encode(RecordedAudio(samples: [0.1, 0.2]))
        for data in [Data(), Data("not audio".utf8), Data(repeating: 7, count: 5000), Data(encoded.prefix(44))] {
            let url = try write(data)
            #expect(throws: Waveform.Failure.broken) { try Waveform.load(url) }
        }
    }

    /// 10 分の音声でも、すべての点を読まずに作る
    @Test func tenMinutesIsQuick() throws {
        let url = try write(WAV.encode(RecordedAudio(samples: [Float](repeating: 0.3, count: 600 * 16000))))
        let start = Date()
        let waveform = try Waveform.load(url)
        let elapsed = Date().timeIntervalSince(start)
        print("waveform of 10 min: \(Int(elapsed * 1000)) ms")
        #expect(elapsed < 0.5)
        #expect(abs(waveform.duration - 600) <= 0.01)
    }
}

@MainActor
@Suite struct AudioPlaybackTests {
    private func waitUntilLoaded(_ playback: AudioPlayback) async {
        for _ in 0..<200 where playback.state == .loading { try? await Task.sleep(for: .milliseconds(10)) }
    }

    @Test func missingFileIsReportedAndCloseResets() async {
        let playback = AudioPlayback()
        let id = UUID()
        playback.open(id, url: URL(fileURLWithPath: "/nonexistent/\(id).wav"))
        #expect(playback.itemID == id)
        await waitUntilLoaded(playback)
        #expect(playback.state == .failed(.missing))
        playback.close(UUID())
        #expect(playback.itemID == id, "ほかの履歴の行が消えても、開いている欄は閉じない")
        playback.close(id)
        #expect(playback.itemID == nil)
    }

    @Test func openingAnotherReplacesTheFirst() async {
        let playback = AudioPlayback()
        let a = UUID(), b = UUID()
        playback.open(a, url: URL(fileURLWithPath: "/nonexistent/a.wav"))
        playback.open(b, url: URL(fileURLWithPath: "/nonexistent/b.wav"))
        await waitUntilLoaded(playback)
        #expect(playback.itemID == b)
        #expect(!playback.isPlaying)
    }

    /// 録音に再生中の音が入らないよう、録音を始めるより前に再生を止める
    @Test func recordingStopsPlaybackFirst() {
        let id = UUID(), controller = DictationController()
        controller.microphoneGranted = { true }
        controller.currentContext = { _ in .unknown }
        controller.startEngines = { _ in }
        var openAtStart: UUID? = id
        controller.startRecorder = { _ in openAtStart = AudioPlayback.shared.itemID }
        AudioPlayback.shared.setPreview(id, state: .loading, time: 0, playing: true)
        controller.begin(.dictate)
        #expect(openAtStart == nil)
        controller.cancel()
    }

    @Test func clock() {
        #expect(AudioStrip.clock(0) == "0:00")
        #expect(AudioStrip.clock(75.9) == "1:15")
        #expect(AudioStrip.clock(600) == "10:00")
    }

    @Test func arrowKeysMoveInSmallerStepsForShortAudio() {
        #expect(AudioStrip.step(24) == 1)
        #expect(AudioStrip.step(60) == 5)
    }
}

@Suite struct SetupFlowTests {
    @Test func startsAtTheFirstUnfinishedStep() {
        var s = SetupStatus()
        #expect(s.current == .microphone)
        s.microphone = true
        #expect(s.current == .accessibility)
        s.accessibility = true
        #expect(s.current == .fnKey)
        s.fnConfirmed = true
        #expect(s.current == .tryOut)
        s.microphone = false  // 後から許可を外した
        #expect(s.current == .microphone)
    }

    @Test func fnKeyIsDoneOnlyWhenKnown() {
        var s = SetupStatus(microphone: true, accessibility: true)
        for usage in [FnKeyUsage.unknown, .emoji, .dictation, .changeInputSource] {
            s.fnUsage = usage
            #expect(!s.isDone(.fnKey))
        }
        s.fnUsage = .doNothing
        #expect(s.isDone(.fnKey))
        s.fnUsage = .emoji
        s.usesFn = false
        #expect(s.isDone(.fnKey), "Fn を使わないショートカットなら設定は要らない")
        #expect(FnKeyUsage(rawPreference: 0) == .doNothing)
        #expect(FnKeyUsage(rawPreference: nil) == .unknown)
        #expect(FnKeyUsage(rawPreference: 9) == .unknown)
    }

    @Test func advancesOnlyWhenTheShownStepJustFinished() {
        let before = SetupStatus()
        let after = SetupStatus(microphone: true)
        #expect(SetupStatus.next(from: .microphone, before: before, after: after) == .accessibility)
        #expect(SetupStatus.next(from: .microphone, before: after, after: after) == nil)
        // 先にアクセシビリティが済んでいれば飛ばす
        #expect(SetupStatus.next(from: .microphone, before: SetupStatus(accessibility: true),
                                        after: SetupStatus(microphone: true, accessibility: true)) == .fnKey)
    }

    @Test func onlyReachedStepsCanBeOpened() {
        let s = SetupStatus(microphone: true)
        #expect(s.canOpen(.microphone))
        #expect(s.canOpen(.accessibility))
        #expect(!s.canOpen(.fnKey))
    }

    @Test func oldSettingsWithoutTheNewKeyStillLoad() throws {
        let old = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"onboardingCompleted":true}"#.utf8))
        #expect(old.onboardingCompleted)
        #expect(!old.fnKeyConfirmed)
        #expect(!old.fnKeySkipped)
    }

    @Test func skippedFnKeyIsNotDoneButDoesNotBlock() {
        let before = SetupStatus(microphone: true, accessibility: true, fnUsage: .emoji)
        var s = before
        s.fnSkipped = true
        #expect(!s.isDone(.fnKey))
        #expect(s.isSkipped(.fnKey))
        #expect(s.current == .tryOut)
        #expect(s.canOpen(.fnKey), "戻って設定を開ける")
        #expect(SetupStatus.next(from: .fnKey, before: before, after: s) == .tryOut)
        // 後で設定を変えたら、済んだことになる
        s.fnUsage = .doNothing
        #expect(s.isDone(.fnKey))
        #expect(!s.isSkipped(.fnKey))
    }

    @Test func confirmingDoesNotCountWhenTheKeyIsKnownToDoSomethingElse() {
        var s = SetupStatus(microphone: true, accessibility: true, fnUsage: .unknown, fnConfirmed: true)
        #expect(s.isDone(.fnKey))
        s.fnUsage = .emoji
        #expect(!s.isDone(.fnKey))
        #expect(s.current == .fnKey)
    }
}

@Suite struct MotionTests {
    @Test func movingKindsAreReplacedWhenMotionIsReduced() {
        for motion in [Motion.press, .reveal, .page, .slide, .confirm, .grow] {
            #expect(motion.resolved(reduceMotion: true) == nil, "\(motion) は位置や大きさも変わる")
            #expect(motion.resolved(reduceMotion: false) != nil)
        }
        // 色と不透明度だけの変化は残す
        for motion in [Motion.hover, .fade] { #expect(motion.resolved(reduceMotion: true) != nil) }
    }

    @Test func entrancesOnlyFadeWhenMotionIsReduced() {
        let entrance = Entrance(x: 12, y: -8, scale: 0.9)
        #expect(entrance.resolved(reduceMotion: false) == entrance)
        #expect(entrance.resolved(reduceMotion: true) == Entrance(x: 0, y: 0, scale: 1, fadesAlone: true))
    }
}

@MainActor
@Suite struct DictionaryHeardTests {
    @Test func addAndRemoveInPlace() {
        let store = DictionaryStore(file: nil)
        store.register("Claude Code", heard: ["クロードコード"])
        store.editHeard(store.entries[0], adding: "クラウドコード、 くろーどこーど, クロードコード,Claude Code")
        #expect(store.entries[0].aliases == ["クロードコード", "クラウドコード", "くろーどこーど"])
        store.editHeard(store.entries[0], removing: "クロードコード")
        #expect(store.entries[0].aliases == ["クラウドコード", "くろーどこーど"])
        store.editHeard(store.entries[0], removing: "クラウドコード")
        store.editHeard(store.entries[0], removing: "くろーどこーど")
        #expect(store.entries.count == 1)
        #expect(store.entries[0].replaced == nil)
    }

    @Test func repeatedReadingsAreMerged() {
        #expect(DictionaryEntry.splitHeard("クロード, クロード、くろーど，クロード") == ["クロード", "くろーど"])
    }

    /// 自動で追加された語でも、手で足した読みは必ず置き換える。自動で学んだ漢字・ひらがなの読みは置き換えない
    @Test func readingsAddedByHandAlwaysReplace() {
        let store = DictionaryStore(file: nil)
        store.learn("講演", replaced: "公園")
        #expect(store.aliases.isEmpty)
        #expect(store.aliasHints == ["公園": "講演"])
        store.editHeard(store.entries[0], adding: "こうえん")
        #expect(store.entries[0].source == .auto)
        #expect(store.aliases == ["こうえん": "講演"])
        #expect(store.aliasHints == ["公園": "講演"])
        // 自動で学んだ読みを、手でも登録し直した
        store.register("講演", heard: ["公園"])
        #expect(store.aliases == ["こうえん": "講演", "公園": "講演"])
        // 外したら、手で足した印も消える
        store.editHeard(store.entries[0], removing: "こうえん")
        #expect(store.entries[0].heardByHand == ["公園"])
    }

    /// 編集シートで、自動で学んだ読みと同じものを入力したら、手で足したものとして扱う
    @Test func typingALearnedReadingInTheSheetMakesItByHand() {
        let store = DictionaryStore(file: nil)
        store.learn("講演", replaced: "公園")
        // 何も入力せずに保存しても、扱いは変わらない
        store.update(store.entries[0], term: "講演", heard: ["公園"])
        #expect(store.aliases.isEmpty)
        store.update(store.entries[0], term: "講演", heard: ["公園"], typed: ["公園"])
        #expect(store.aliases == ["公園": "講演"])
        // 入力した後に消したものは足さない
        store.update(store.entries[0], term: "講演", heard: [], typed: ["公園"])
        #expect(store.entries[0].aliases.isEmpty)
    }

    /// 手で登録した語でも、自動で学んだ同音語の読みは、必ず置き換えるものにしない
    @Test func learnedReadingsOfManualWordsDependOnContext() {
        let store = DictionaryStore(file: nil)
        store.register("講演", heard: ["こうえん"])
        #expect(store.learn("講演", replaced: "公園"))
        #expect(store.aliases == ["こうえん": "講演"])
        #expect(store.aliasHints == ["公園": "講演"])
        // 逆向きに直したら、学んだ読みだけを外す。手で登録した語と読みは残す
        #expect(store.learn("公園", replaced: "講演"))
        #expect(store.entries.first { $0.term == "講演" }?.aliases == ["こうえん"])
        #expect(store.aliasHints == ["講演": "公園"])
        // 手で登録した読みは、逆向きに直しても外さない
        #expect(!store.learn("こうえん", replaced: "講演"))
        // 手で足し直したら、必ず置き換える
        store.register("講演", heard: ["公園"])
        #expect(store.aliases["公園"] == "講演")
    }

    /// 前の版と CLI は replaced だけを読む。前の版が書いたファイルも、そのまま読める
    @Test func fileStaysReadableByOlderVersions() throws {
        var entry = DictionaryEntry(term: "講演", source: .auto, replaced: "公園")
        let old = try JSONSerialization.jsonObject(with: JSONEncoder().encode(entry)) as? [String: Any]
        #expect(old?["heardByHand"] == nil)
        let read = try JSONDecoder().decode(DictionaryEntry.self, from: JSONEncoder().encode(entry))
        #expect(read.heardByHand == nil)
        entry.setHeard(["公園", "こうえん"], byHand: ["こうえん"])
        let new = try JSONSerialization.jsonObject(with: JSONEncoder().encode(entry)) as? [String: Any]
        #expect(new?["replaced"] as? String == "公園, こうえん")
    }

    /// 編集シートを開いている間に足された読みを消さない
    @Test func editingAppliesOnlyTheDifference() {
        let store = DictionaryStore(file: nil)
        store.register("Koebumi", heard: ["コエブミ", "声文"])
        let opened = store.entries[0]
        store.editHeard(store.entries[0], adding: "こえぶみ")
        store.update(opened, term: "KOEBUMI", heard: ["コエブミ", "越文"])
        #expect(store.entries[0].term == "KOEBUMI")
        #expect(store.entries[0].aliases == ["コエブミ", "こえぶみ", "越文"])
    }
}

@MainActor
@Suite(.serialized) struct NavigationTests {
    /// 画面のメニューから移ったときも、⌘K の窓は閉じる。前に開いた窓の後始末は、いまの窓を閉じない
    @Test func paletteClosesOnlyForItsOwnOpening() {
        let navigation = Navigation.shared
        defer { navigation.showPalette = false }
        navigation.showPalette = true
        let first = navigation.paletteOpening
        navigation.go(navigation.selection)
        #expect(!navigation.showPalette)
        navigation.showPalette = true
        navigation.closePalette(opening: first)
        #expect(navigation.showPalette)
        navigation.closePalette(opening: navigation.paletteOpening)
        #expect(!navigation.showPalette)
    }
}

@MainActor
@Suite struct PaletteFocusTests {
    /// 画面には出さないウィンドウで確かめる
    @Test func returnsToTheFieldAndSelectionFromBefore() throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 80), styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let before = NSTextField(string: "会議の件"), palette = NSTextField(string: "")
        before.frame = NSRect(x: 0, y: 0, width: 200, height: 24)
        palette.frame = NSRect(x: 0, y: 40, width: 200, height: 24)
        window.contentView?.addSubview(before)
        window.contentView?.addSubview(palette)
        #expect(window.makeFirstResponder(before))
        try #require(before.currentEditor()).selectedRange = NSRange(location: 2, length: 1)

        let focus = PaletteFocus()
        focus.remember(in: window)
        #expect(window.makeFirstResponder(palette))
        #expect(before.currentEditor() == nil)
        focus.restore()
        #expect(before.currentEditor()?.selectedRange == NSRange(location: 2, length: 1))

        // 戻る先が画面からなくなっていたら、何もしない
        focus.remember(in: window)
        window.makeFirstResponder(palette)
        before.removeFromSuperview()
        focus.restore()
        #expect(palette.currentEditor() != nil)
    }
}
