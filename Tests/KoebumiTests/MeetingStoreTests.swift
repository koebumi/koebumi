import Foundation
import Testing
@testable import Koebumi

@MainActor
@Suite struct MeetingStoreTests {
    private func root() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent("koebumi-store-\(UUID().uuidString)", isDirectory: true) }

    private func meeting(_ title: String, _ start: TimeInterval) -> Meeting {
        Meeting(title: title, start: Date(timeIntervalSince1970: start), kind: .online)
    }

    @Test func everythingIsReadBackAfterARestart() throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MeetingStore(root: root), first = meeting("前", 1000), second = meeting("", 2000)
        store.save(first)
        store.save(second)
        try store.append(.me, start: 5, end: 6, text: "2 行の\n文", resume: 7, to: second.id)
        try store.append(.others, start: 1, end: 2, text: "先の文", resume: 3, to: second.id)
        try store.setTranscribed(.others, until: 90, in: second.id)
        store.saveNotes("- メモ", for: second.id)
        store.saveMinutes(Minutes(title: "予算の相談", decisions: [.init(text: "増やす", sources: [1])], date: Date(timeIntervalSince1970: 3000)), for: second.id)
        let again = MeetingStore(root: root)
        #expect(again.meetings.map(\.title) == ["予算の相談", "前"], "新しい順に並び、名前のない会議には議事録の名前が付く")
        #expect(again.meetings == store.meetings)
        #expect(again.content(second.id) == store.content(second.id))
        #expect(again.content(second.id).utterances.map(\.id) == [1, 0], "話した順に並ぶ")
        #expect(again.transcribed(.me, in: second.id) == 7)
        #expect(again.transcribed(.others, in: second.id) == 90)
        try again.append(.me, start: 8, end: 9, text: "次", resume: 9, to: second.id)
        #expect(again.content(second.id).utterances.last?.id == 2)
    }

    @Test func aLineCutOffByACrashLosesOnlyThatLine() throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MeetingStore(root: root), item = meeting("a", 1)
        store.save(item)
        for i in 0..<3 { try store.append(.me, start: Double(i), end: Double(i) + 0.5, text: "文\(i)", resume: Double(i) + 1, to: item.id) }
        let url = try #require(store.folder(item.id)).appendingPathComponent("transcript.jsonl")
        let data = try Data(contentsOf: url)
        try data.dropLast(12).write(to: url)
        let again = MeetingStore(root: root)
        #expect(again.content(item.id).utterances.map(\.text) == ["文0", "文1"])
        #expect(again.transcribed(.me, in: item.id) == 2, "読めなかった文は、もう一度書き起こす")
        try again.append(.me, start: 2, end: 2.5, text: "やり直し", resume: 3, to: item.id)
        #expect(MeetingStore(root: root).content(item.id).utterances.map(\.text) == ["文0", "文1", "やり直し"], "切れた行につなげない")
    }

    @Test func anUnreadableMeetingDoesNotHideTheOthers() throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MeetingStore(root: root), good = meeting("読める", 1), bad = meeting("読めない", 2)
        store.save(good)
        store.save(bad)
        let files = FileManager.default, folder = try #require(store.folder(bad.id))
        try Data("{".utf8).write(to: folder.appendingPathComponent("meeting.json"))
        try files.copyItem(at: #require(store.folder(good.id)), to: root.appendingPathComponent("Meetings/copy"))
        #expect(MeetingStore(root: root).meetings.map(\.title) == ["読める"])
        #expect(files.fileExists(atPath: folder.path), "読めなくても消さない")
    }

    @Test func aDeletedMeetingStaysDeleted() throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MeetingStore(root: root), item = meeting("a", 1)
        store.save(item)
        store.delete(item.id)
        // 消した後に届いた発言やメモで、フォルダを作り直さない
        try store.append(.me, start: 0, end: 1, text: "遅れて届いた文", resume: 1, to: item.id)
        store.saveNotes("メモ", for: item.id)
        store.update(item.id) { $0.stage = .finished }
        #expect(store.meetings.isEmpty && store.content(item.id) == MeetingContent())
        #expect(!FileManager.default.fileExists(atPath: try #require(store.folder(item.id)).path))
    }

    @Test func aFailedSaveAddsNothing() throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MeetingStore(root: root), item = meeting("a", 1)
        store.save(item)
        let url = try #require(store.folder(item.id)).appendingPathComponent("transcript.jsonl")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        #expect(throws: (any Error).self) { try store.append(.me, start: 0, end: 1, text: "文", resume: 1, to: item.id) }
        #expect(store.content(item.id).utterances.isEmpty && store.transcribed(.me, in: item.id) == 0)
    }

    @Test func aDroppedUtteranceStaysDropped() throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MeetingStore(root: root), item = meeting("a", 1)
        store.save(item)
        for (i, speaker) in [Utterance.Speaker.me, .others, .me].enumerated() {
            try store.append(speaker, start: Double(i), end: Double(i + 1), text: "文\(i)", resume: Double(i + 1), to: item.id)
        }
        try store.drop([store.content(item.id).utterances[2]], from: item.id)
        #expect(store.content(item.id).utterances.map(\.text) == ["文0", "文1"])
        let reopened = MeetingStore(root: root)
        #expect(reopened.content(item.id) == store.content(item.id) && reopened.transcribed(.me, in: item.id) == 3)
        // 外した番号は、次の発言に使わない（議事録の根拠が、別の発言を指さないように）
        for store in [store, reopened] {
            try store.append(.me, start: 5, end: 6, text: "次", resume: 6, to: item.id)
            #expect(store.content(item.id).utterances.map(\.id) == [0, 1, 3])
        }
    }

    @Test func audioThatCouldNotBeDeletedIsStillListed() throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MeetingStore(root: root), item = meeting("a", 1)
        store.save(item)
        let folder = try #require(store.folder(item.id)), files = FileManager.default
        try Data([0, 0]).write(to: folder.appendingPathComponent(MeetingFiles.microphone))
        try files.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)
        store.deleteAudio(item.id)
        #expect(store.meeting(item.id)?.hasAudio == true)
        try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
        store.deleteAudio(item.id)
        #expect(store.meeting(item.id)?.hasAudio == false)
    }

    @Test func previewKeepsWorkingInMemory() throws {
        let item = meeting("a", 1), store = MeetingStore(preview: [])
        store.save(item)
        store.append(Utterance(id: 4, speaker: .me, start: 1, end: 2, text: "文"), to: item.id)
        try store.append(.others, start: 0, end: 1, text: "前", resume: 1, to: item.id)
        #expect(store.content(item.id).utterances.map(\.id) == [5, 4])
        #expect(store.folder(item.id) == nil)
    }

    /// 1 時間の会議 500 件。起動では一覧だけを読み、中身は一度だけ読む
    @Test func manyMeetingsStayFast() throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MeetingStore(root: root), long = meeting("長い", 0)
        for i in 1..<500 { store.save(meeting("会議\(i)", Double(i))) }
        store.save(long)
        for i in 0..<1000 { try store.append(i % 2 == 0 ? .me : .others, start: Double(i) * 3.6, end: Double(i) * 3.6 + 3, text: String(repeating: "あ", count: 30), resume: Double(i) * 3.6 + 3, to: long.id) }
        let clock = ContinuousClock()
        var again: MeetingStore!
        let launch = clock.measure { again = MeetingStore(root: root) }
        let first = clock.measure { _ = again.content(long.id) }
        let repeated = clock.measure { for _ in 0..<1000 { _ = again.content(long.id) } }
        print("meetings: launch \(launch), first content \(first), 1,000 repeats \(repeated)")
        #expect(again.meetings.count == 500 && again.content(long.id).utterances.count == 1000)
        #expect(launch < .seconds(2) && first < .seconds(1) && repeated < .seconds(1))
    }
}
