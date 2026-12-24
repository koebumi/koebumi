import Combine
import Foundation

/// 会議の保存。この Mac の中（~/Library/Application Support/Koebumi/Meetings/<id>/）だけに置く。
/// 骨組み: まだメモリの中だけで動く
@MainActor
final class MeetingStore: ObservableObject {
    static let shared = MeetingStore()

    /// 新しい順
    @Published private(set) var meetings: [Meeting] = []
    /// 書き起こしか議事録が変わった会議。中身は @Published にせず、開いている画面だけがこれを受けて読み直す（ほかの画面を描き直さない）
    let contentChanges = PassthroughSubject<UUID, Never>()
    private var contents: [UUID: MeetingContent] = [:]

    init() {}

    /// `--snapshot` とテストで、決まった会議を出すためのもの。ファイルに書かない
    init(preview: [(Meeting, MeetingContent)]) {
        meetings = preview.map(\.0).sorted { $0.start > $1.start }
        contents = Dictionary(uniqueKeysWithValues: preview.map { ($0.0.id, $0.1) })
    }

    func meeting(_ id: UUID) -> Meeting? { meetings.first { $0.id == id } }

    /// 会議の中身。ファイルから読むので、body の中で何度も呼ばない
    func content(_ id: UUID) -> MeetingContent { contents[id] ?? MeetingContent() }

    /// 会議を足すか、書き換える
    func save(_ meeting: Meeting) {
        if let i = meetings.firstIndex(where: { $0.id == meeting.id }) {
            meetings[i] = meeting
        } else {
            meetings.insert(meeting, at: meetings.firstIndex { $0.start < meeting.start } ?? meetings.count)
        }
    }

    /// 書き起こせた発言を足す
    func append(_ utterance: Utterance, to id: UUID) {
        var content = content(id)
        content.utterances.insert(utterance, at: content.utterances.firstIndex { $0.start > utterance.start } ?? content.utterances.count)
        contents[id] = content
        contentChanges.send(id)
    }

    func saveNotes(_ notes: String, for id: UUID) {
        contents[id, default: MeetingContent()].notes = notes
    }

    func saveMinutes(_ minutes: Minutes, for id: UUID) {
        contents[id, default: MeetingContent()].minutes = minutes
        contentChanges.send(id)
        guard var meeting = meeting(id) else { return }
        meeting.hasMinutes = true
        // 自分で付けた名前は変えない
        if meeting.title.isEmpty { meeting.title = minutes.title }
        save(meeting)
    }

    /// 会議を、録音・書き起こし・メモ・議事録ごと消す
    func delete(_ id: UUID) {
        meetings.removeAll { $0.id == id }
        contents[id] = nil
    }
}
