import Combine
import Foundation

/// 会議の保存。この Mac の中（~/Library/Application Support/Koebumi/Meetings/<id>/）だけに置く。
/// 起動したときは一覧の分（meeting.json）だけを読み、書き起こしなどの中身は、開いたときに読む
@MainActor
final class MeetingStore: ObservableObject {
    static let shared = MeetingStore()

    /// 新しい順
    @Published private(set) var meetings: [Meeting] = []
    /// 書き起こしか議事録が変わった会議。変わった後に届く。中身は @Published にせず、開いている画面だけがこれを受けて読み直す（ほかの画面を描き直さない）
    let contentChanges = PassthroughSubject<UUID, Never>()
    /// 読んだ中身。body の中で何度聞かれても、ファイルを読み直さない
    private var loaded: [UUID: LoadedMeeting] = [:]
    /// 中身を最後に使った順（新しいものが後ろ）
    private var recent: [UUID] = []
    /// 持っておく会議の数。1 時間の会議の中身は約 1,000 発言で、数百 KB になる
    private static let kept = 8

    /// 会議のフォルダを置くところ。nil なら、ファイルに書かない（`--snapshot` とテスト）
    private let root: URL?

    /// transcript.jsonl の 1 行。発言と、その発言まで書き起こしたら次にどこから始めるかを、1 回で書く。
    /// 別々に書くと、間で落ちたときに、同じ文が 2 回入る。発言のないところを読み飛ばしたときは、speaker と resume だけになる。
    /// 発言を外すときは、元の行を残したまま、id と isDropped だけの行を足す
    private struct Line: Codable {
        var id: Int?
        var speaker: Utterance.Speaker
        var start: TimeInterval?
        var end: TimeInterval?
        var text: String?
        var resume: TimeInterval?
        var isDropped: Bool?

        var utterance: Utterance? {
            guard let id, let start, let end, let text else { return nil }
            return Utterance(id: id, speaker: speaker, start: start, end: end, text: text)
        }
    }

    convenience init() { self.init(root: Storage.root) }

    /// root の下の Meetings に置く
    init(root: URL) {
        let root = root.appendingPathComponent("Meetings", isDirectory: true)
        self.root = root
        let folders = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        meetings = folders.compactMap { folder in
            // 読めない会議（途中で切れた meeting.json など）は飛ばす。フォルダは消さない。
            // Finder で複製したフォルダには同じ id が入っているので、名前と合うものだけを使う
            guard let id = UUID(uuidString: folder.lastPathComponent),
                  let meeting = Storage.load(Meeting.self, at: folder.appendingPathComponent(MeetingFiles.meeting)), meeting.id == id else { return nil }
            return meeting
        }.sorted { $0.start > $1.start }
    }

    /// `--snapshot` とテストで、決まった会議を出すためのもの。ファイルに書かない
    init(preview: [(Meeting, MeetingContent)]) {
        root = nil
        meetings = preview.map(\.0).sorted { $0.start > $1.start }
        loaded = Dictionary(uniqueKeysWithValues: preview.map {
            ($0.0.id, LoadedMeeting(content: $0.1, nextID: ($0.1.utterances.map(\.id).max() ?? -1) + 1))
        })
    }

    func meeting(_ id: UUID) -> Meeting? { meetings.first { $0.id == id } }

    /// 会議のファイルを置くフォルダ。ファイルに書かない置き場なら nil
    func folder(_ id: UUID) -> URL? { root?.appendingPathComponent(id.uuidString, isDirectory: true) }

    /// 会議の中身。初めて聞かれたときだけファイルから読む
    func content(_ id: UUID) -> MeetingContent { meeting(id) == nil ? MeetingContent() : load(id).content }

    /// 会議を足すか、書き換える
    func save(_ meeting: Meeting) {
        if let i = meetings.firstIndex(where: { $0.id == meeting.id }) {
            guard meetings[i] != meeting else { return }
            meetings[i] = meeting
        } else {
            meetings.insert(meeting, at: meetings.firstIndex { $0.start < meeting.start } ?? meetings.count)
        }
        guard let folder = folder(meeting.id) else { return }
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        Storage.save(meeting, at: folder.appendingPathComponent(MeetingFiles.meeting))
    }

    /// 今の内容に変更を加える。消した会議には何もしない。
    /// 録音や書き起こしの間に付けた名前などを、前に読んだ内容で上書きしない
    func update(_ id: UUID, _ change: (inout Meeting) -> Void) {
        guard var meeting = meeting(id) else { return }
        change(&meeting)
        save(meeting)
    }

    // MARK: - 書き起こし

    /// 書き起こせた発言を足す
    func append(_ utterance: Utterance, to id: UUID) {
        do { try append(utterance, resume: nil, to: id) } catch {
            NSLog("Koebumi: could not save an utterance: \((error as NSError).domain) \((error as NSError).code)")
        }
    }

    /// 書き起こせた発言を、番号を付けて足す。resume は、次に続きから始める位置（秒）。
    /// 保存できなければエラーを投げ、何も足さない（続きから書き起こせば、同じ発言がもう一度届く）
    func append(_ speaker: Utterance.Speaker, start: TimeInterval, end: TimeInterval, text: String, resume: TimeInterval, to id: UUID) throws {
        try append(Utterance(id: load(id).nextID, speaker: speaker, start: start, end: end, text: text), resume: resume, to: id)
    }

    private func append(_ utterance: Utterance, resume: TimeInterval?, to id: UUID) throws {
        guard meeting(id) != nil else { return }
        // 書く前に読んでおく。書いた後に読むと、今の発言が 2 回入る
        _ = load(id)
        try write(Line(id: utterance.id, speaker: utterance.speaker, start: utterance.start, end: utterance.end, text: utterance.text, resume: resume), to: id)
        loaded[id]?.add(utterance)
        loaded[id]?.advance(utterance.speaker, to: resume)
        contentChanges.send(id)
    }

    /// 発言のないところを読み終えた位置を残す
    func setTranscribed(_ speaker: Utterance.Speaker, until resume: TimeInterval, in id: UUID) throws {
        guard meeting(id) != nil, resume > transcribed(speaker, in: id) else { return }
        try write(Line(speaker: speaker, resume: resume), to: id)
        loaded[id]?.advance(speaker, to: resume)
    }

    /// 書き起こせずに飛ばすところを記録してから、済んだ位置を進める。逆の順では、間で落ちたときに、飛ばしたことが分からなくなる。
    /// 記録を保存できなければエラーを投げ、済んだ位置は進めない
    func skip(_ missed: Meeting.Missed, resume: TimeInterval, in id: UUID) throws {
        guard meeting(id) != nil else { return }
        update(id) {
            // 記録した直後に落ちて、もう一度飛ばすことがある
            $0.missed.removeAll { $0.overlaps(missed.speaker, missed.start, missed.end) }
            $0.missed.append(missed)
            $0.missed.sort { $0.start < $1.start }
        }
        if let folder = folder(id), Storage.load(Meeting.self, at: folder.appendingPathComponent(MeetingFiles.meeting))?.missed.contains(missed) != true {
            throw CocoaError(.fileWriteUnknown)
        }
        try setTranscribed(missed.speaker, until: resume, in: id)
    }

    /// 飛ばしたところを書き起こせた。発言をまとめて足してから、記録を外す。間で落ちたら、次は記録を外すだけにする
    func recover(_ missed: Meeting.Missed, with sections: [TranscribedSection], in id: UUID) throws {
        guard meeting(id) != nil else { return }
        let known = load(id)
        if !known.content.utterances.contains(where: { missed.overlaps($0.speaker, $0.start, $0.end) }) {
            let new = sections.enumerated().map { Utterance(id: known.nextID + $0, speaker: missed.speaker, start: $1.start, end: $1.end, text: $1.text) }
            try write(new.map { Line(id: $0.id, speaker: $0.speaker, start: $0.start, end: $0.end, text: $0.text) }, to: id)
            for utterance in new { loaded[id]?.add(utterance) }
            contentChanges.send(id)
        }
        update(id) { $0.missed.removeAll { $0 == missed } }
    }

    /// 発言を外す。保存できなければエラーを投げ、何も外さない
    func drop(_ utterances: [Utterance], from id: UUID) throws {
        guard meeting(id) != nil, !utterances.isEmpty else { return }
        _ = load(id)
        try write(utterances.map { Line(id: $0.id, speaker: $0.speaker, isDropped: true) }, to: id)
        let dropped = Set(utterances.map(\.id))
        loaded[id]?.content.utterances.removeAll { dropped.contains($0.id) }
        contentChanges.send(id)
    }

    /// 書き起こしの済んだ位置（秒）。続きはここから始める
    func transcribed(_ speaker: Utterance.Speaker, in id: UUID) -> TimeInterval { load(id).resume[speaker] ?? 0 }

    // MARK: - メモと議事録

    func saveNotes(_ notes: String, for id: UUID) {
        guard meeting(id) != nil, load(id).content.notes != notes else { return }
        loaded[id]?.content.notes = notes
        guard let folder = folder(id) else { return }
        do { try Data(notes.utf8).write(to: folder.appendingPathComponent(MeetingFiles.notes), options: .atomic) } catch {
            NSLog("Koebumi: could not save the meeting notes: \((error as NSError).domain) \((error as NSError).code)")
        }
    }

    func saveMinutes(_ minutes: Minutes, for id: UUID) {
        guard meeting(id) != nil else { return }
        _ = load(id)
        loaded[id]?.content.minutes = minutes
        if let folder = folder(id) { Storage.save(minutes, at: folder.appendingPathComponent(MeetingFiles.minutes)) }
        contentChanges.send(id)
        update(id) {
            $0.hasMinutes = true
            // 自分で付けた名前は変えない
            if $0.title.isEmpty { $0.title = minutes.title }
        }
    }

    // MARK: - 消す

    /// 会議を、録音・書き起こし・メモ・議事録ごと消す
    func delete(_ id: UUID) {
        loaded[id] = nil
        recent.removeAll { $0 == id }
        if meeting(id) != nil, let folder = folder(id) { try? FileManager.default.removeItem(at: folder) }
        meetings.removeAll { $0.id == id }
    }

    /// すべての会議を消す。meeting.json が壊れていて一覧に出ない会議も残さないように、Meetings フォルダごと消す
    func deleteAll() {
        loaded = [:]
        recent = []
        if let root { try? FileManager.default.removeItem(at: root) }
        meetings = []
    }

    /// 録音だけを消す。消せなかったら hasAudio は true のままにする
    func deleteAudio(_ id: UUID) {
        if let folder = folder(id) {
            let files = MeetingFiles.audio(in: folder)
            // 書き起こしがディスクに残ったことを確かめてから消す。電源が落ちたときに、両方を失わない
            if Self.flush(folder.appendingPathComponent(MeetingFiles.transcript)) {
                for file in files { try? FileManager.default.removeItem(at: file) }
            }
            if files.contains(where: { FileManager.default.fileExists(atPath: $0.path) }) {
                NSLog("Koebumi: could not delete the meeting audio")
                return
            }
        }
        update(id) { $0.hasAudio = false }
    }

    /// 書いた内容をディスクに確定させる。ファイルがなければ何もしない
    private static func flush(_ url: URL) -> Bool {
        guard FileManager.default.fileExists(atPath: url.path) else { return true }
        guard let file = try? FileHandle(forUpdating: url) else { return false }
        defer { try? file.close() }
        // synchronize だけでは、ディスクの中の一時的な記憶に残ることがある。外付けのディスクなどでは F_FULLFSYNC が使えない
        if fcntl(file.fileDescriptor, F_FULLFSYNC) == 0 { return true }
        return (try? file.synchronize()) != nil
    }

    // MARK: - ファイル

    private func load(_ id: UUID) -> LoadedMeeting {
        if recent.last != id {
            recent.removeAll { $0 == id }
            recent.append(id)
        }
        if let known = loaded[id] { return known }
        guard let folder = folder(id) else {
            loaded[id] = LoadedMeeting()
            return LoadedMeeting()
        }
        var read = LoadedMeeting()
        let data = (try? Data(contentsOf: folder.appendingPathComponent(MeetingFiles.transcript))) ?? Data()
        let decoder = JSONDecoder()
        var ids: Set<Int> = [], dropped: Set<Int> = []
        // 壊れた行（書いている途中で落ちたときの最後の行など）は飛ばす
        for bytes in data.split(separator: UInt8(ascii: "\n")) {
            guard let line = try? decoder.decode(Line.self, from: bytes) else { continue }
            read.advance(line.speaker, to: line.resume)
            if line.isDropped == true, let id = line.id { dropped.insert(id) }
            if let utterance = line.utterance, ids.insert(utterance.id).inserted { read.add(utterance) }
        }
        // 番号は、外した発言の分も数えたままにする
        read.content.utterances.removeAll { dropped.contains($0.id) }
        read.content.notes = (try? String(contentsOf: folder.appendingPathComponent(MeetingFiles.notes), encoding: .utf8)) ?? ""
        read.content.minutes = Storage.load(Minutes.self, at: folder.appendingPathComponent(MeetingFiles.minutes))
        loaded[id] = read
        // どれもファイルにあるので、長く使っていない会議は手放してよい
        while recent.count > Self.kept { loaded[recent.removeFirst()] = nil }
        return read
    }

    /// 1 行を書き足す。前の行が途中で切れていたら、改行してから書く（つなげると、この行まで読めなくなる）
    private func write(_ line: Line, to id: UUID) throws { try write([line], to: id) }

    private func write(_ lines: [Line], to id: UUID) throws {
        guard let folder = folder(id) else { return }
        let url = folder.appendingPathComponent(MeetingFiles.transcript)
        if !FileManager.default.fileExists(atPath: url.path) { try Data().write(to: url) }
        let file = try FileHandle(forUpdating: url)
        defer { try? file.close() }
        var data = Data()
        let end = try file.seekToEnd()
        if end > 0 {
            try file.seek(toOffset: end - 1)
            if try file.read(upToCount: 1) != Data([UInt8(ascii: "\n")]) { data.append(UInt8(ascii: "\n")) }
        }
        // 文の中の改行は \n と書かれるので、1 発言は必ず 1 行になる
        for line in lines {
            data.append(try JSONEncoder().encode(line))
            data.append(UInt8(ascii: "\n"))
        }
        do { try file.write(contentsOf: data) } catch {
            try? file.truncate(atOffset: end)
            throw error
        }
    }
}

extension Meeting.Missed {
    func overlaps(_ speaker: Utterance.Speaker, _ start: TimeInterval, _ end: TimeInterval) -> Bool {
        self.speaker == speaker && self.start < end && start < self.end
    }
}

/// 読んだ会議の中身
private struct LoadedMeeting {
    var content = MeetingContent()
    /// 済んだ位置（秒）。続きはここから書き起こす
    var resume: [Utterance.Speaker: TimeInterval] = [:]
    var nextID = 0

    /// 話した順に入れる。ほとんどは最後に足すので、後ろから探す
    mutating func add(_ utterance: Utterance) {
        let i = content.utterances.lastIndex { $0.start <= utterance.start }.map { $0 + 1 } ?? 0
        content.utterances.insert(utterance, at: i)
        nextID = max(nextID, utterance.id + 1)
    }

    mutating func advance(_ speaker: Utterance.Speaker, to position: TimeInterval?) {
        if let position { resume[speaker] = max(resume[speaker] ?? 0, position) }
    }
}
