/// 会議の窓に、会話と答えのどちらを出すかと、見出しの 1 か所に何を出すか。
/// 画面のことは知らず、起きたことを順に伝えれば決まる
struct CueFace: Equatable {
    enum Face: Equatable {
        case talk
        /// 答えの面。thinking は、自分で頼んだ質問を考えている間
        case thinking, answer
    }

    /// 見出しの、時間の横に出すもの。上にあるものを優先し、2 つは出さない
    enum Status: Equatable {
        /// 次の答えを見るボタン
        case next
        case thinking
        /// 隠れている答えを見るボタン
        case answer
        /// 相手の質問の答えが、資料にない
        case missing
        /// 資料を読んでいる
        case preparing
    }

    private(set) var face = Face.talk
    /// 会話を上へ読み返している。相手の質問の答えが来ても、替えない
    var isReadingBack = false

    /// 自分で質問を送ったか、「直前の話に答える」を押した。読んでいる答えは替えない
    mutating func ask() { if face == .talk { face = .thinking } }
    /// 新しい答えの 1 行目が届いた
    mutating func arrive() { if face != .talk || !isReadingBack { face = .answer } }
    /// 利用者が、答えを見ることを選んだ
    mutating func look() { face = .answer }
    /// 利用者が、会話を見ることを選んだ
    mutating func talk() { face = .talk }
    /// 見せる答えも、頼んだ質問もなくなったら、会話に戻す
    mutating func settle(hasAnswer: Bool, isAsking: Bool) {
        if face == .answer && !hasAnswer || face == .thinking && !isAsking { face = .talk }
    }

    static func status(_ face: Face, hasAnswer: Bool, hasNext: Bool, isThinking: Bool, isMissing: Bool, isPreparing: Bool) -> Status? {
        if face == .answer, hasNext { return .next }
        if isThinking, face != .thinking { return .thinking }
        if face == .talk, hasAnswer { return .answer }
        // 答えの面では、読んでいる答えのことに見える
        if face == .talk, isMissing { return .missing }
        return isPreparing ? .preparing : nil
    }
}
