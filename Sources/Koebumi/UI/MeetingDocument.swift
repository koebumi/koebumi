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

/// 書き起こしに並べるもの。発言の間の、書き起こせなかったところと、録音中の仮の文も、その時刻の位置に出す
enum TranscriptItem: Identifiable, Equatable {
    case row(TranscriptRow)
    case missed(Int, Meeting.Missed)
    /// まだ確定していない、話している途中の文
    case draft(MeetingDrafts.Row, showsSpeaker: Bool)

    /// 発言は PageTarget.anchor と同じ型と値にする。型が違うと、まだ並んでいない離れた行が見つからず、飛べない
    var id: AnyHashable {
        switch self {
        case .row(let row): return row.anchor
        case .missed(let i, _): return AnyHashable("missed-\(i)")
        case .draft(let row, _): return AnyHashable("draft-\(row.id)")
        }
    }

    static func items(_ rows: [TranscriptRow], missed: [Meeting.Missed]) -> [TranscriptItem] {
        guard !missed.isEmpty else { return rows.map(TranscriptItem.row) }
        var gaps = missed.sorted { ($0.start, $0.end) < ($1.start, $1.end) }.enumerated().makeIterator()
        var gap = gaps.next()
        var items: [TranscriptItem] = [], follows = false
        for var row in rows {
            while let next = gap, next.element.start <= row.utterance.start {
                items.append(.missed(next.offset, next.element))
                gap = gaps.next()
                follows = true
            }
            // 間が空いた後は、同じ人が続けて話していても名前を出し直す
            if follows, !row.utterance.speaker.title.isEmpty { row.showsSpeaker = true }
            follows = false
            items.append(.row(row))
        }
        while let next = gap {
            items.append(.missed(next.offset, next.element))
            gap = gaps.next()
        }
        return items
    }

    /// 仮の文を、話し始めた時刻の位置に入れる。確定したら、同じ位置で発言に替わる
    static func items(_ rows: [TranscriptRow], missed: [Meeting.Missed], drafts: [MeetingDrafts.Row]) -> [TranscriptItem] {
        var items = items(rows, missed: missed)
        guard let first = drafts.first else { return items }
        // 仮の文は終わりのほうにだけある。長い会議でも、動かすのは後ろの数行だけにする
        var tail: [TranscriptItem] = []
        while let last = items.last, last.start > first.start { tail.append(items.removeLast()) }
        for draft in drafts {
            while let next = tail.last, next.start <= draft.start { items.append(tail.removeLast().named(after: items.last)) }
            items.append(TranscriptItem.draft(draft, showsSpeaker: false).named(after: items.last))
        }
        while let next = tail.popLast() { items.append(next.named(after: items.last)) }
        return items
    }

    var start: TimeInterval {
        switch self {
        case .row(let row): row.utterance.start
        case .missed(_, let missed): missed.start
        case .draft(let row, _): row.start
        }
    }

    /// 前と違う人が話したか、間が空いた後なら、名前を出す
    private func named(after previous: TranscriptItem?) -> TranscriptItem {
        let last: Utterance.Speaker? = switch previous {
        case .row(let row): row.utterance.speaker
        case .draft(let row, _): row.speaker
        case .missed, nil: nil
        }
        func shows(_ speaker: Utterance.Speaker) -> Bool { speaker != last && !speaker.title.isEmpty }
        switch self {
        case .row(var row):
            row.showsSpeaker = shows(row.utterance.speaker)
            return .row(row)
        case .draft(let row, _): return .draft(row, showsSpeaker: shows(row.speaker))
        case .missed: return self
        }
    }
}

extension Meeting.Missed {
    /// 「12:03〜12:33（相手）」
    var label: String {
        let time = t("\(playbackTime(start))〜\(playbackTime(end))", "\(playbackTime(start))–\(playbackTime(end))")
        return speaker.title.isEmpty ? time : time + t("（\(speaker.title)）", " (\(speaker.title))")
    }
}

/// 画面に開いている会議の中身。会議はファイルから読むので、開いたときと変わったときだけ読む
@MainActor
final class MeetingDocument: ObservableObject {
    let id: UUID
    /// メモは打つたびに変わるので、書き起こしや議事録を描き直さないように分ける
    let notes: MeetingNotesDraft
    /// 打ちかけの名前。録音が止まると画面が入れ替わるので、画面ではなくここに持つ
    let title: MeetingTitleDraft
    @Published private(set) var rows: [TranscriptRow] = []
    @Published private(set) var minutes: Minutes?
    /// 議事録を作った後に、メモか書き起こしが変わった。指紋の計算は 1,000 発言で約 1.4 ミリ秒かかるので、描くたびではなく、中身が変わったときだけ比べる
    @Published private(set) var isOutdated = false
    /// 根拠の番号から発言を引く
    private(set) var utterances: [Int: Utterance] = [:]
    private let store: MeetingStore
    private var changes: AnyCancellable?

    init(_ id: UUID, store: MeetingStore) {
        self.id = id
        self.store = store
        let content = store.content(id)
        notes = MeetingNotesDraft(content.notes) { [weak store] in store?.saveNotes($0, for: id) }
        title = MeetingTitleDraft { [weak store] name in store?.update(id) { $0.title = name } }
        show(content)
        changes = store.contentChanges.filter { $0 == id }.sink { [weak self] _ in
            guard let self else { return }
            show(self.store.content(id))
        }
        notes.didSave = { [weak self] in
            guard let self else { return }
            compare(self.store.content(id))
        }
    }

    private func show(_ content: MeetingContent) {
        utterances = Dictionary(content.utterances.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let new = TranscriptRow.rows(content.utterances)
        if new != rows { rows = new }
        if content.minutes != minutes { minutes = content.minutes }
        compare(content)
    }

    private func compare(_ content: MeetingContent) {
        let new = content.isMinutesOutdated
        if new != isOutdated { isOutdated = new }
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
    /// 保存した後に呼ぶ
    var didSave: () -> Void = {}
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
        didSave()
    }

    /// 保存していない分を捨てる。会議を消した後に、メモだけを書き戻さないようにする
    func discard() {
        pending?.cancel()
        saved = text
    }
}

/// 打っている会議の名前。nil なら、名前を変えていない
@MainActor
final class MeetingTitleDraft: ObservableObject {
    @Published var text: String?
    private let save: (String) -> Void
    private var quitting: AnyCancellable?

    init(save: @escaping (String) -> Void) {
        self.save = save
        quitting = NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.leave() } }
    }

    func commit() {
        guard let text else { return }
        self.text = nil
        save(text.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    func discard() { text = nil }

    /// 「保存」を押さずに画面を離れたとき。打った名前は残す。空にしたまま離れただけなら、前の名前を消さない
    func leave() {
        if text?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false { commit() } else { discard() }
    }
}

/// 新しい発言に合わせて下へ進むか。自分で上へ動かしたら止め、いちばん下まで戻したらまた進める
struct TranscriptFollow: Equatable {
    struct Geometry: Equatable {
        var offset: CGFloat
        var contentHeight: CGFloat
        var viewHeight: CGFloat
        /// 上の余白。端の窓で、答えの場所が重なる高さ
        var top: CGFloat = 0
        /// いちばん下までの残り
        var remaining: CGFloat { contentHeight - viewHeight - offset }
    }

    /// 下の端から、これだけ離れるまでは「いちばん下」とみなす
    static let slack: CGFloat = 24
    var isFollowing = true { didSet { if isFollowing { unread = 0 } } }
    /// 読み返している間に増えた発言の数。仮の文は数えない
    private(set) var unread = 0

    init(isFollowing: Bool = true, unread: Int = 0) { (self.isFollowing, self.unread) = (isFollowing, unread) }

    mutating func added(_ count: Int) { if !isFollowing { unread = max(0, unread + count) } }

    mutating func scrolled(from old: Geometry, to new: Geometry) {
        // 発言が増えたときは、位置はそのままで残りだけが増える。上へ動かしたのとは、位置が戻ったかどうかで見分ける
        if new.remaining <= Self.slack {
            isFollowing = true
        } else if new.offset < old.offset - max(0, old.contentHeight - new.contentHeight) - 0.5 {
            // 仮の文が消えて中身が縮むと、読み返していなくても、縮んだ分までは位置が戻る
            isFollowing = false
        }
    }
}

/// 一覧と画面に出す、会議の状態
enum MeetingStatus: Equatable {
    /// 録音の装置を開いている。まだ録れていない
    case preparing
    case recording
    case transcribing
    /// 書き起こしが止まった理由
    case stopped(String)
    case writing
    /// 議事録を作れなかった理由
    case failed(String)
    case idle

    @MainActor
    init(_ meeting: Meeting, _ controller: MeetingController, _ minutes: MinutesCoordinator) {
        self.init(meeting, recording: controller.meetingID, opening: controller.opening, minutes: minutes.states[meeting.id])
    }

    init(_ meeting: Meeting, recording: UUID?, opening: Set<UUID> = [], minutes: MinutesCoordinator.State?) {
        if meeting.id == recording {
            self = .recording
        } else if opening.contains(meeting.id) {
            self = .preparing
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

    /// 議事録がまだない会議で、議事録のところに何を出すか
    enum Offer: Equatable {
        case nothing
        /// 書き起こしもメモもないので、作れない
        case noSpeech
        case chooseEngine
        case write
    }

    func offer(hasContent: Bool, choosingEngine: Bool) -> Offer {
        switch self {
        case .preparing, .recording, .writing: return .nothing
        // まだ文がなくても、これから届く。選んでおけば、終わったときに続けて作る
        case .transcribing: return choosingEngine ? .chooseEngine : .nothing
        // 送るものがないのに、送り先を選ばせない
        case _ where !hasContent: return self == .idle ? .noSpeech : .nothing
        // 書き起こしが止まっていても、ここまでの分で作れる
        case .idle, .stopped: return choosingEngine ? .chooseEngine : .write
        // 理由の横に「もう一度」がある
        case .failed: return choosingEngine ? .chooseEngine : .nothing
        }
    }

    var isStopped: Bool {
        if case .stopped = self { return true }
        return false
    }

    var isBusy: Bool { self == .preparing || self == .transcribing || self == .writing }

    var title: String {
        switch self {
        case .preparing: return t("録音の準備中", "Preparing to record")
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
            // 許可がないときと、許可はあるのに出力先の不調で音が届かないときがある。どちらかは見分けられない
            return t("この Mac の音（相手の声）が届いていません。録音は続いています。相手が話しているのに消えないときは、システム設定 > プライバシーとセキュリティ > 画面収録とシステムオーディオ録音で、Koebumi が許可されているかを確かめてください。許可してあれば、イヤホンやスピーカーをつなぎ直すか、音の出力先を切り替えてください。",
                     "No sound is coming from this Mac (the other side). Recording continues. If they are talking and this stays, check that Koebumi is allowed in System Settings > Privacy & Security > Screen & System Audio Recording. If it is, reconnect your headphones or speakers, or switch the sound output.")
        case .lowDisk:
            return t("ディスクの空きが少なくなっています。録音は続いています。録れなくなる前に、いらないファイルを消して空きを増やしてください。",
                     "Disk space is low. Recording continues. Delete files you don’t need before space runs out.")
        case .transcription(let reason):
            return t("書き起こしが止まっています。録音は続いていて、直ると続きから書き起こします。理由: \(reason)",
                     "Transcription has stopped. Recording continues, and transcription resumes once this is fixed. Reason: \(reason)")
        }
    }
}
