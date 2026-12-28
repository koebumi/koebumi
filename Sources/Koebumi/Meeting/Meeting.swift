import CryptoKit
import Foundation

/// 会議 1 回分の記録。一覧に出す分だけを持ち、書き起こしなどの中身（MeetingContent）は開いたときに読む
struct Meeting: Codable, Identifiable, Equatable, Sendable {
    enum Kind: String, Codable, CaseIterable, Identifiable, Sendable {
        /// マイクと、この Mac で鳴っている音を別々に録る。自分と相手を分けられる
        case online
        /// マイクだけで録る。同じ部屋の会議のように、全員の声が 1 つのマイクに入るとき
        case inPerson
        var id: String { rawValue }
    }

    /// 何度試しても書き起こせず、飛ばして先へ進んだところ
    struct Missed: Codable, Equatable, Sendable {
        var speaker: Utterance.Speaker
        /// 会議の始まりからの秒数
        var start: TimeInterval
        var end: TimeInterval
    }

    enum Stage: String, Codable, Sendable {
        /// 録音している。起動したときにこの状態で残っていれば、前回アプリが途中で終わっている
        case recording
        /// 録音は終わり、残りを書き起こしている
        case transcribing
        case finished
    }

    var id = UUID()
    /// 空なら、まだ名前がない。画面では displayTitle を使う
    var title = ""
    var start = Date()
    /// 録音した長さ（秒）
    var duration: TimeInterval = 0
    var kind: Kind
    var stage: Stage = .recording
    /// 書き起こしが止まった理由。nil なら問題なし
    var problem: String?
    /// 書き起こせなかったところ。残っている間は、設定にかかわらず録音も残す
    var missed: [Missed] = []
    /// 録音のファイルが残っているか
    var hasAudio = true
    var hasMinutes = false

    var displayTitle: String {
        guard title.isEmpty else { return title }
        // 日付は Mac の言語ではなく、アプリの言語で書く。「今日」とすると明日には違う名前になるので、いつも年から書く
        let date = relativeDate(start, now: .distantPast)
        return t("\(date) の会議", "Meeting on \(date)")
    }
}

/// 会議の中身
struct MeetingContent: Equatable, Sendable {
    /// 話した順（start の順）
    var utterances: [Utterance] = []
    /// 会議中に自分で書いたメモ（Markdown）
    var notes = ""
    var minutes: Minutes?

    /// 議事録を作った後に、メモか書き起こしが変わったか。材料の印がない議事録（この項目ができる前のもの）では、分からないので false
    var isMinutesOutdated: Bool { minutes?.material.map { $0 != material } ?? false }

    /// メモと書き起こしの指紋（SHA-256）。前後の空白だけの違いでは変えない
    var material: String {
        var hash = SHA256()
        func add(_ text: String) {
            hash.update(data: Data(text.utf8))
            hash.update(data: Data([0]))
        }
        add(notes.trimmingCharacters(in: .whitespacesAndNewlines))
        for u in utterances {
            add("\(u.id) \(u.speaker.rawValue) \(u.start)")
            add(u.text)
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

/// 書き起こした 1 発言
struct Utterance: Codable, Identifiable, Equatable, Sendable {
    enum Speaker: String, Codable, Sendable {
        /// 自分のマイクの声
        case me
        /// この Mac で鳴った声（会議の相手）
        case others
        /// 対面の会議。誰の声かは分けられない
        case room

        var title: String {
            switch self {
            case .me: return t("自分", "Me")
            case .others: return t("相手", "Them")
            case .room: return ""
            }
        }
    }

    /// 書き起こせた順に付く番号（0 から）。議事録の根拠がこの番号を指すので、付けた後は変えない。
    /// 2 つの音声を別々に書き起こすので、話した順（start の順）とは一致しないことがある
    var id: Int
    var speaker: Speaker
    /// 会議の始まりからの秒数
    var start: TimeInterval
    var end: TimeInterval
    var text: String
}

/// AI が書いた議事録
struct Minutes: Codable, Equatable, Sendable {
    /// 1 行と、その根拠になった発言
    struct Line: Codable, Equatable, Sendable {
        var text: String
        /// 根拠の発言の番号（Utterance.id）。自分のメモだけが根拠の行と、根拠が見つからない行では空
        var sources: [Int] = []
        /// 自分のメモが根拠に入っているか。sources が空でこれも false なら、AI が根拠を示せなかった行
        var fromNotes = false
    }

    struct Action: Codable, Equatable, Sendable {
        var task: String
        /// 担当。会議で決まっていなければ nil
        var owner: String?
        /// 期限。話したとおりの言い方（「来週の金曜」など）。決まっていなければ nil
        var due: String?
        var sources: [Int] = []
        var fromNotes = false
        /// 担当・期限が、書き起こしにもメモにも見つからなかった。正しいこともあるので、消さずに「要確認」と示す
        var isOwnerUnconfirmed = false
        var isDueUnconfirmed = false
    }

    struct Topic: Codable, Equatable, Sendable {
        var heading: String
        var points: [Line]
    }

    /// 会議の名前の案
    var title: String
    /// 要点
    var summary: [Line] = []
    /// 決まったこと
    var decisions: [Line] = []
    /// やること
    var actions: [Action] = []
    /// 決まらなかったこと、持ち帰ったこと
    var openQuestions: [Line] = []
    /// 話したこと（話題ごと）
    var topics: [Topic] = []
    /// 書いた AI の名前（画面に出す）
    var engine = ""
    var date = Date()
    /// 長い会議の部分ごとの議事録を、AI にまとめさせられず、つないだだけのもの。同じことが何度も出たり、後で変わった結論が残ったりする
    var isJoinedOnly = false
    /// 材料にしたメモと書き起こしの指紋（MeetingContent.material）
    var material: String?

    /// 1 行も入っていない
    var isEmpty: Bool { (summary + decisions + openQuestions).isEmpty && actions.isEmpty && topics.allSatisfy(\.points.isEmpty) }
}

// 項目を足しても、前に保存した議事録を読めるように、欠けた項目は既定の値にする
extension Minutes {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(title: try c.decode(String.self, forKey: .title))
        summary = try c.decodeIfPresent([Line].self, forKey: .summary) ?? []
        decisions = try c.decodeIfPresent([Line].self, forKey: .decisions) ?? []
        actions = try c.decodeIfPresent([Action].self, forKey: .actions) ?? []
        openQuestions = try c.decodeIfPresent([Line].self, forKey: .openQuestions) ?? []
        topics = try c.decodeIfPresent([Topic].self, forKey: .topics) ?? []
        engine = try c.decodeIfPresent(String.self, forKey: .engine) ?? ""
        date = try c.decodeIfPresent(Date.self, forKey: .date) ?? .distantPast
        isJoinedOnly = try c.decodeIfPresent(Bool.self, forKey: .isJoinedOnly) ?? false
        material = try c.decodeIfPresent(String.self, forKey: .material)
    }
}

extension Minutes.Line {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(text: try c.decode(String.self, forKey: .text), sources: try c.decodeIfPresent([Int].self, forKey: .sources) ?? [],
                  fromNotes: try c.decodeIfPresent(Bool.self, forKey: .fromNotes) ?? false)
    }
}

extension Minutes.Action {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(task: try c.decode(String.self, forKey: .task), owner: try c.decodeIfPresent(String.self, forKey: .owner),
                  due: try c.decodeIfPresent(String.self, forKey: .due), sources: try c.decodeIfPresent([Int].self, forKey: .sources) ?? [],
                  fromNotes: try c.decodeIfPresent(Bool.self, forKey: .fromNotes) ?? false,
                  isOwnerUnconfirmed: try c.decodeIfPresent(Bool.self, forKey: .isOwnerUnconfirmed) ?? false,
                  isDueUnconfirmed: try c.decodeIfPresent(Bool.self, forKey: .isDueUnconfirmed) ?? false)
    }
}
