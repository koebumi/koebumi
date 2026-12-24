import AppKit
import Combine
import Foundation

/// 書き起こしの 1 行。話し手が前の行から変わったときだけ、名前を出す
struct TranscriptRow: Identifiable, Equatable {
    var utterance: Utterance
    var showsSpeaker: Bool
    var id: Int { utterance.id }
    /// 議事録の根拠から飛んでくるときの目印（PageTarget.anchor と同じ型）
    var anchor: AnyHashable { AnyHashable(utterance.id) }

    static func rows(_ utterances: [Utterance]) -> [TranscriptRow] {
        var last: Utterance.Speaker?
        return utterances.map { utterance in
            defer { last = utterance.speaker }
            return TranscriptRow(utterance: utterance, showsSpeaker: utterance.speaker != last && !utterance.speaker.title.isEmpty)
        }
    }
}

/// 画面に開いている会議の中身。会議はファイルから読むので、開いたときと変わったときだけ読む
@MainActor
final class MeetingDocument: ObservableObject {
    let id: UUID
    /// メモは打つたびに変わるので、書き起こしや議事録を描き直さないように分ける
    let notes: MeetingNotesDraft
    @Published private(set) var rows: [TranscriptRow] = []
    @Published private(set) var minutes: Minutes?
    /// 根拠の番号から発言を引く
    private(set) var utterances: [Int: Utterance] = [:]
    private let store: MeetingStore
    private var changes: AnyCancellable?

    init(_ id: UUID, store: MeetingStore) {
        self.id = id
        self.store = store
        let content = store.content(id)
        notes = MeetingNotesDraft(content.notes) { [weak store] in store?.saveNotes($0, for: id) }
        show(content)
        changes = store.contentChanges.filter { $0 == id }.sink { [weak self] _ in
            guard let self else { return }
            show(self.store.content(id))
        }
    }

    private func show(_ content: MeetingContent) {
        utterances = Dictionary(content.utterances.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let new = TranscriptRow.rows(content.utterances)
        if new != rows { rows = new }
        if content.minutes != minutes { minutes = content.minutes }
    }

    /// 根拠の発言。話した順に並べ、なくなった番号は除く
    func sources(_ ids: [Int]) -> [Utterance] {
        Set(ids).compactMap { utterances[$0] }.sorted { ($0.start, $0.id) < ($1.start, $1.id) }
    }

    /// 書き出す中身。打ったばかりのメモも入れる
    func exported() -> MeetingContent {
        notes.flush()
        return store.content(id)
    }
}

/// 打っているメモ。打つ手が止まってから保存する
@MainActor
final class MeetingNotesDraft: ObservableObject {
    @Published var text: String {
        didSet { if text != oldValue { schedule() } }
    }
    private var saved: String
    private let delay: Duration
    private let save: (String) -> Void
    private var pending: Task<Void, Never>?
    private var quitting: AnyCancellable?

    init(_ text: String, delay: Duration = .milliseconds(600), save: @escaping (String) -> Void) {
        self.text = text
        saved = text
        self.delay = delay
        self.save = save
        // 打った直後に終了しても残す
        quitting = NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.flush() } }
    }

    private func schedule() {
        pending?.cancel()
        pending = Task { [weak self, delay] in
            try? await Task.sleep(for: delay)
            if !Task.isCancelled { self?.flush() }
        }
    }

    /// 待たずに保存する。画面を離れるときに呼ぶ
    func flush() {
        pending?.cancel()
        guard text != saved else { return }
        saved = text
        save(text)
    }

    /// 保存していない分を捨てる。会議を消した後に、メモだけを書き戻さないようにする
    func discard() {
        pending?.cancel()
        saved = text
    }
}

/// 新しい発言に合わせて下へ進むか。自分で上へ動かしたら止め、いちばん下まで戻したらまた進める
struct TranscriptFollow: Equatable {
    struct Geometry: Equatable {
        var offset: CGFloat
        var contentHeight: CGFloat
        var viewHeight: CGFloat
        /// いちばん下までの残り
        var remaining: CGFloat { contentHeight - viewHeight - offset }
    }

    /// 下の端から、これだけ離れるまでは「いちばん下」とみなす
    static let slack: CGFloat = 24
    var isFollowing = true

    mutating func scrolled(from old: Geometry, to new: Geometry) {
        // 発言が増えたときは、位置はそのままで残りだけが増える。上へ動かしたのとは、位置が戻ったかどうかで見分ける
        if new.remaining <= Self.slack {
            isFollowing = true
        } else if new.offset < old.offset - 0.5 {
            isFollowing = false
        }
    }
}

/// 一覧と画面に出す、会議の状態
enum MeetingStatus: Equatable {
    case recording
    case transcribing
    /// 書き起こしが止まった理由
    case stopped(String)
    case writing
    /// 議事録を作れなかった理由
    case failed(String)
    case idle

    init(_ meeting: Meeting, recording: UUID?, minutes: MinutesCoordinator.State?) {
        if meeting.id == recording {
            self = .recording
        } else if minutes == .writing {
            self = .writing
        } else if let problem = meeting.problem {
            self = .stopped(problem)
        } else if meeting.stage != .finished {
            // 録音の途中でアプリが終わった会議も、残りを書き起こす
            self = .transcribing
        } else if case .failed(let reason) = minutes {
            self = .failed(reason)
        } else {
            self = .idle
        }
    }

    var isBusy: Bool { self == .transcribing || self == .writing }

    var title: String {
        switch self {
        case .recording: return t("録音中", "Recording")
        case .transcribing: return t("書き起こし中", "Transcribing")
        case .stopped: return t("書き起こしが止まっています", "Transcription stopped")
        case .writing: return t("議事録を作成中", "Writing minutes")
        case .failed: return t("議事録を作れませんでした", "Couldn’t write the minutes")
        case .idle: return ""
        }
    }
}

extension MeetingController.Warning {
    /// 録音が続いていることと、直し方
    var message: String {
        switch self {
        case .noMicrophone:
            return t("マイクの音が届いていません。録音は続いています。マイクがつながっているかと、システム設定でマイクが許可されているかを確かめてください。",
                     "No sound is coming from the microphone. Recording continues. Check that the microphone is connected and allowed in System Settings.")
        case .noSystemAudio:
            return t("この Mac の音（相手の声）が届いていません。録音は続いています。相手が話しているのに消えないときは、システム設定 > プライバシーとセキュリティ > 画面収録とシステムオーディオ録音で、Koebumi を許可してください。",
                     "No sound is coming from this Mac (the other side). Recording continues. If they are talking and this stays, allow Koebumi in System Settings > Privacy & Security > Screen & System Audio Recording.")
        case .lowDisk:
            return t("ディスクの空きが少なくなっています。録音は続いています。録れなくなる前に、いらないファイルを消して空きを増やしてください。",
                     "Disk space is low. Recording continues. Delete files you don’t need before space runs out.")
        case .transcription(let reason):
            return t("書き起こしが止まっています。録音は続いていて、直ると続きから書き起こします。理由: \(reason)",
                     "Transcription has stopped. Recording continues, and transcription resumes once this is fixed. Reason: \(reason)")
        }
    }
}
