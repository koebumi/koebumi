import XCTest
@testable import Koebumi

final class StatsPeriodTests: XCTestCase {
    private let calendar: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "Asia/Tokyo")!
        c.firstWeekday = 1
        return c
    }()

    private func day(_ y: Int, _ m: Int, _ d: Int, hour: Int = 0) -> Date {
        calendar.date(from: DateComponents(year: y, month: m, day: d, hour: hour))!
    }

    func testWeekAndMonthEndToday() {
        let daily = ["2026-12-23": 10, "2026-12-17": 5, "2026-12-16": 99, "2026-11-24": 7, "2026-11-23": 99]
        let week = StatsSummary.make(daily: daily, period: .week, now: day(2026, 12, 23, hour: 15), calendar: calendar)
        XCTAssertEqual(week.bars.map(\.words), [5, 0, 0, 0, 0, 0, 10])
        XCTAssertEqual(week.bars.last?.start, day(2026, 12, 23))
        XCTAssertEqual(week.activeDays, 2)
        let month = StatsSummary.make(daily: daily, period: .month, now: day(2026, 12, 23, hour: 15), calendar: calendar)
        XCTAssertEqual(month.bars.count, 30)
        XCTAssertEqual(month.total, 10 + 5 + 99 + 7)
    }

    func testAllTimeStartsAtTheFirstRecordedDay() {
        let daily = ["2026-12-01": 4, "2026-12-23": 6, "2026-11-01": 0, "2027-01-01": 50, "こわれた日付": 3]
        let all = StatsSummary.make(daily: daily, period: .all, now: day(2026, 12, 23), calendar: calendar)
        XCTAssertEqual(all.unit, .day)
        XCTAssertEqual(all.bars.first?.start, day(2026, 12, 1))
        XCTAssertEqual(all.bars.count, 23)
        XCTAssertEqual(all.total, 10)
    }

    func testAllTimeWithoutRecordsIsEmptyWeek() {
        let all = StatsSummary.make(daily: [:], period: .all, now: day(2026, 12, 23), calendar: calendar)
        XCTAssertEqual(all.bars.count, 7)
        XCTAssertEqual(all.total, 0)
        XCTAssertEqual(all.activeDays, 0)
    }

    func testLongHistoryIsGroupedByWeekThenMonth() {
        var daily: [String: Int] = [:]
        for offset in 0..<100 {
            daily[StatsStore.dayKey(calendar.date(byAdding: .day, value: -offset, to: day(2026, 12, 23))!, calendar: calendar)] = 1
        }
        let weeks = StatsSummary.make(daily: daily, period: .all, now: day(2026, 12, 23), calendar: calendar)
        XCTAssertEqual(weeks.unit, .week)
        XCTAssertEqual(weeks.total, 100)
        XCTAssertEqual(weeks.bars.last?.start, day(2026, 12, 20))  // 日曜日
        XCTAssertEqual(weeks.bars.last?.end, day(2026, 12, 23))
        XCTAssertEqual(weeks.bars.last?.words, 4)
        daily["2024-01-10"] = 1
        let months = StatsSummary.make(daily: daily, period: .all, now: day(2026, 12, 23), calendar: calendar)
        XCTAssertEqual(months.unit, .month)
        XCTAssertEqual(months.total, 101)
        XCTAssertEqual(months.bars.count, 36)
    }
}

final class HistoryListTests: XCTestCase {
    private let calendar = Calendar.current

    private func item(_ date: Date, _ output: String, mode: Mode = .dictate) -> HistoryItem {
        HistoryItem(date: date, mode: mode, output: output)
    }

    func testGroupsByDayNewestFirst() {
        let noon = calendar.date(bySettingHour: 12, minute: 0, second: 0, of: Date())!
        let yesterday = calendar.date(byAdding: .day, value: -1, to: noon)!
        let a = item(yesterday, "a"), b = item(noon, "b"), c = item(noon.addingTimeInterval(60), "c")
        XCTAssertEqual(HistoryList.entries([a, c, b]), [
            .day(calendar.startOfDay(for: noon), count: 2),
            .row(c, first: true, last: false), .row(b, first: false, last: true),
            .day(calendar.startOfDay(for: yesterday), count: 1),
            .row(a, first: true, last: true),
        ])
    }

    func testFilterAndQuery() {
        let items = [item(Date(), "会議の件"), item(Date(), "会議とは", mode: .ask), item(Date(), "買い物")]
        XCTAssertEqual(HistoryList.entries(items, filter: .ask).count, 2)
        XCTAssertEqual(HistoryList.entries(items, filter: .dictations, query: " 会議 ").count, 2)
        XCTAssertTrue(HistoryList.entries(items, query: "なし").isEmpty)
    }
}

final class WaveformTests: XCTestCase {
    private func write(_ data: Data) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).wav")
        try data.write(to: url)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    func testPeaksFollowTheSound() throws {
        // 前半は無音、後半は音量 0.5
        let samples = [Float](repeating: 0, count: 16000) + (0..<16000).map { Float(sin(Double($0) * 0.2)) * 0.5 }
        let waveform = try Waveform.load(write(WAV.encode(RecordedAudio(samples: samples))), bars: 10)
        XCTAssertEqual(waveform.duration, 2, accuracy: 0.001)
        XCTAssertEqual(waveform.peaks.prefix(5).max(), 0)
        XCTAssertGreaterThan(waveform.peaks.suffix(5).min() ?? 0, 0.95)
    }

    func testQuietNoiseIsNotStretchedToFullHeight() throws {
        let samples = (0..<16000).map { Float(sin(Double($0) * 0.2)) * 0.005 }
        let waveform = try Waveform.load(write(WAV.encode(RecordedAudio(samples: samples))), bars: 10)
        XCTAssertLessThan(waveform.peaks.max() ?? 1, 0.2)
    }

    func testShorterThanTheNumberOfBars() throws {
        let waveform = try Waveform.load(write(WAV.encode(RecordedAudio(samples: [0.5, -0.5, 0.5]))), bars: 96)
        XCTAssertEqual(waveform.peaks.count, 96)
    }

    func testMissingAndBrokenFiles() throws {
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).wav")
        XCTAssertThrowsError(try Waveform.load(missing)) { XCTAssertEqual($0 as? Waveform.Failure, .missing) }
        let encoded = WAV.encode(RecordedAudio(samples: [0.1, 0.2]))
        for data in [Data(), Data("not audio".utf8), Data(repeating: 7, count: 5000), Data(encoded.prefix(44))] {
            let url = try write(data)
            XCTAssertThrowsError(try Waveform.load(url)) { XCTAssertEqual($0 as? Waveform.Failure, .broken) }
        }
    }

    /// 10 分の音声でも、すべての点を読まずに作る
    func testTenMinutesIsQuick() throws {
        let url = try write(WAV.encode(RecordedAudio(samples: [Float](repeating: 0.3, count: 600 * 16000))))
        let start = Date()
        let waveform = try Waveform.load(url)
        let elapsed = Date().timeIntervalSince(start)
        print("waveform of 10 min: \(Int(elapsed * 1000)) ms")
        XCTAssertLessThan(elapsed, 0.5)
        XCTAssertEqual(waveform.duration, 600, accuracy: 0.01)
    }
}

@MainActor
final class AudioPlaybackTests: XCTestCase {
    private func waitUntilLoaded(_ playback: AudioPlayback) async {
        for _ in 0..<200 where playback.state == .loading { try? await Task.sleep(for: .milliseconds(10)) }
    }

    func testMissingFileIsReportedAndCloseResets() async {
        let playback = AudioPlayback()
        let id = UUID()
        playback.open(id, url: URL(fileURLWithPath: "/nonexistent/\(id).wav"))
        XCTAssertEqual(playback.itemID, id)
        await waitUntilLoaded(playback)
        XCTAssertEqual(playback.state, .failed(.missing))
        playback.close(UUID())
        XCTAssertEqual(playback.itemID, id, "ほかの履歴の行が消えても、開いている欄は閉じない")
        playback.close(id)
        XCTAssertNil(playback.itemID)
    }

    func testOpeningAnotherReplacesTheFirst() async {
        let playback = AudioPlayback()
        let a = UUID(), b = UUID()
        playback.open(a, url: URL(fileURLWithPath: "/nonexistent/a.wav"))
        playback.open(b, url: URL(fileURLWithPath: "/nonexistent/b.wav"))
        await waitUntilLoaded(playback)
        XCTAssertEqual(playback.itemID, b)
        XCTAssertFalse(playback.isPlaying)
    }

    func testClock() {
        XCTAssertEqual(AudioStrip.clock(0), "0:00")
        XCTAssertEqual(AudioStrip.clock(75.9), "1:15")
        XCTAssertEqual(AudioStrip.clock(600), "10:00")
    }
}

final class SetupFlowTests: XCTestCase {
    func testStartsAtTheFirstUnfinishedStep() {
        var s = SetupStatus()
        XCTAssertEqual(s.current, .microphone)
        s.microphone = true
        XCTAssertEqual(s.current, .accessibility)
        s.accessibility = true
        XCTAssertEqual(s.current, .fnKey)
        s.fnConfirmed = true
        XCTAssertEqual(s.current, .tryOut)
        s.microphone = false  // 後から許可を外した
        XCTAssertEqual(s.current, .microphone)
    }

    func testFnKeyIsDoneOnlyWhenKnown() {
        var s = SetupStatus(microphone: true, accessibility: true)
        for usage in [FnKeyUsage.unknown, .emoji, .dictation, .changeInputSource] {
            s.fnUsage = usage
            XCTAssertFalse(s.isDone(.fnKey))
        }
        s.fnUsage = .doNothing
        XCTAssertTrue(s.isDone(.fnKey))
        s.fnUsage = .emoji
        s.usesFn = false
        XCTAssertTrue(s.isDone(.fnKey), "Fn を使わないショートカットなら設定は要らない")
        XCTAssertEqual(FnKeyUsage(rawPreference: 0), .doNothing)
        XCTAssertEqual(FnKeyUsage(rawPreference: nil), .unknown)
        XCTAssertEqual(FnKeyUsage(rawPreference: 9), .unknown)
    }

    func testAdvancesOnlyWhenTheShownStepJustFinished() {
        let before = SetupStatus()
        let after = SetupStatus(microphone: true)
        XCTAssertEqual(SetupStatus.next(from: .microphone, before: before, after: after), .accessibility)
        XCTAssertNil(SetupStatus.next(from: .microphone, before: after, after: after))
        // 先にアクセシビリティが済んでいれば飛ばす
        XCTAssertEqual(SetupStatus.next(from: .microphone, before: SetupStatus(accessibility: true),
                                        after: SetupStatus(microphone: true, accessibility: true)), .fnKey)
    }

    func testOnlyReachedStepsCanBeOpened() {
        let s = SetupStatus(microphone: true)
        XCTAssertTrue(s.canOpen(.microphone))
        XCTAssertTrue(s.canOpen(.accessibility))
        XCTAssertFalse(s.canOpen(.fnKey))
    }

    func testOldSettingsWithoutTheNewKeyStillLoad() throws {
        let old = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"onboardingCompleted":true}"#.utf8))
        XCTAssertTrue(old.onboardingCompleted)
        XCTAssertFalse(old.fnKeyConfirmed)
    }
}

final class MotionTests: XCTestCase {
    func testMovingKindsAreReplacedWhenMotionIsReduced() {
        XCTAssertNil(Motion.slide.resolved(reduceMotion: true))
        XCTAssertNotNil(Motion.slide.resolved(reduceMotion: false))
        XCTAssertNotNil(Motion.page.resolved(reduceMotion: true))
    }
}

@MainActor
final class DictionaryHeardTests: XCTestCase {
    func testAddAndRemoveInPlace() {
        let store = DictionaryStore(file: nil)
        store.register("Claude Code", heard: ["クロードコード"])
        store.editHeard(store.entries[0], adding: "クラウドコード、 くろーどこーど, クロードコード,Claude Code")
        XCTAssertEqual(store.entries[0].aliases, ["クロードコード", "クラウドコード", "くろーどこーど"])
        store.editHeard(store.entries[0], removing: "クロードコード")
        XCTAssertEqual(store.entries[0].aliases, ["クラウドコード", "くろーどこーど"])
        store.editHeard(store.entries[0], removing: "クラウドコード")
        store.editHeard(store.entries[0], removing: "くろーどこーど")
        XCTAssertEqual(store.entries.count, 1)
        XCTAssertNil(store.entries[0].replaced)
    }
}
