import Combine
import Foundation

/// 会議の録音から受け取る文
struct CueHeard: Equatable, Sendable {
    var speaker: Utterance.Speaker
    /// 新しく確定した文だけ（前に渡した分は含めない）。まだ変わるかもしれない下書きは渡さない
    var text: String
    /// 会議の始まりからの秒数。声の始まりと終わり。文を渡すときは、その文が書き起こしに出てくる範囲
    var start: TimeInterval
    var end: TimeInterval
    /// 話が終わった（0.5 秒の無音が続いた）。false の間は、次の文を待って 1 つの発言にまとめる。
    /// 終わりだけを渡すときは、text を空にし、end に声が終わった時刻（終わったと決めた時刻ではない）を入れる。
    /// 文より先に渡しても、後に渡してもよい
    var endsTurn: Bool
}

/// 1 つの質問と答え
struct MeetingCue: Identifiable, Sendable {
    enum State: Equatable, Sendable { case waiting, running, finished }

    /// アプリが動いている間、同じ番号は使わない
    let id: Int
    /// 元になった発言。途中の間で切れた発言をつないだときは 2 つ以上になる
    var utterances: [Int]
    /// 聞き取ったままの質問か、自分で打った質問
    var question: String
    /// 質問の始まり（会議の始まりからの秒数）。打った質問では nil
    var time: TimeInterval?
    var request: CueRequest
    var state = State.waiting
    var started: ContinuousClock.Instant?
    var outcome = CueOutcome()
    /// 失敗したものを、自分で送り直した
    var isAskedAgain = false

    /// 相手の発言が終わったので送ったもの。自分で頼んだものは、先に送り、自動の上限には数えない
    var isAutomatic: Bool { request.kind == .automatic && !isAskedAgain }
    var answer: CueAnswer? { outcome.answer }
    /// 書き終わった答え
    var isComplete: Bool { state == .finished && outcome.completed != nil && outcome.error == nil && answer != nil }
    /// 書いている途中で、オフにしたか録音を止めた
    var isCutOff: Bool { state == .finished && outcome.completed == nil }

    /// 列に出すか。自動の判定の途中は、質問だと分かるまで出さない（相づちのたびに札が出ては消えるのを避ける）
    var isShown: Bool { request.kind != .automatic || outcome.isQuestion == true }
}

/// 会話で出た質問への答え。会議 1 回ごとに begin で始め直す。録音を始めただけでは何も送らず、声が聞こえてから送る（対面では、頼んだときだけ）。
/// 発言と答えはメモリの中だけに置き、ファイル・ログ・議事録には書かない。次の会議を始めるか、アプリを終えると消える。
///
/// 途中の間で 2 つに切れた発言は、待たずに次のように扱う（試作で測って決めた）。
/// 1. 前の部分の判定がまだ出ていなければ、つないで判定し直す。動いている呼び出しは取り消す。
///    ただし、返事が遅いときに取り消し続けると、相手が話し終わるまで答えが出ない。始めてから 1.5 秒たった呼び出しと、送り直している呼び出しは取り消さない。
///    取り消すのは続けて 2 回まで
/// 2. 判定が済んでいるか、取り消さないときは、続きだけを、前の部分を含む会話つきで判定する。
///    前の部分への答えは止めない（質問の後の「はい」や「お願いします」で、答えが遅れないように）
@MainActor
final class MeetingCues: ObservableObject {
    static let shared = MeetingCues()

    @MainActor
    struct Dependencies {
        var settings: SettingsStore = .shared
        var materials: CueMaterialStore = .shared
        /// OpenAI のキー。なければ nil
        var key: @MainActor (SettingsStore) -> String? = { CueKey.resolve($0.settings, read: $0.apiKey) }
        /// 資料に番号を付けるのに時間がかかるので、メインスレッドの外で呼ぶ
        /// 最後の引数には、送るたびに使った金額（ドル）を渡す
        var makeEngine: @Sendable (CueMaterials, CueInstructions, String, @escaping @Sendable (Double) -> Void) -> any CueAnswering = {
            CueEngine(materials: $0, instructions: $1, client: CueOpenAIClient(apiKey: $2, onSpend: $3))
        }
        /// 新しい答えを VoiceOver に読ませる
        var announce: @MainActor (String) -> Void = CueAnnouncement.post
        /// 自動で送る回数と、自分で頼む分と資料を温める分も含めた回数の上限
        var automaticLimit = MeetingCues.automaticLimit
        var totalLimit = MeetingCues.totalLimit
        /// 始めてからこれだけたった呼び出しは、続きが来ても取り消さない（秒）。普段の返事は 2 秒以内に届く
        var cancelsWithin = 1.5
        /// 資料のキャッシュを使ってからこれだけたっていたら、次に声が聞こえたときに入れ直す（秒）
        var rewarmsAfter = CueEngine.rewarmsAfter
    }

    enum Preparation: Equatable, Sendable {
        /// 会議をしていないか、オフ
        case none
        case reading
        case ready
        /// 使える資料がなく、一般的な知識で答えるのもオフ。送っても「資料にありません」しか返らないので、頼んでも送らない
        case noMaterials
        /// 何も送れない理由
        case blocked(String)

        var isBlocked: Bool {
            switch self {
            case .noMaterials, .blocked: true
            case .none, .reading, .ready: false
            }
        }
    }

    /// 自動で答えるのを止めた理由
    struct Pause: Equatable, Sendable {
        var reason: String
        var link: URL?
        /// 「もう一度」で始め直せるか。回数の上限は、始め直しても戻らない
        var canResume = true
        /// 金額の上限で止めた。「続ける」で、上限を足して始め直せる
        var isSpending = false
    }

    /// 質問か決まる前に失敗した発言。読んでいる答えの列には混ぜない
    struct Failure: Equatable, Sendable {
        var cue: Int
        var question: String
        var reason: String
    }

    /// 1 時間に 300 発言として、3 時間余り。1 件は、通信の失敗で最大 3 回まで送る（CueOpenAIClient の maxRetries）ので、
    /// どんなときも 1 回の会議で 3,300 回を超えて送らない
    nonisolated static let automaticLimit = 1000
    nonisolated static let totalLimit = 1100
    /// 1 回の会議で、自動の答えと資料の温めに使ってよい金額（ドル）。「続ける」を押すたびに、同じだけ足す。自分で頼んだ質問は、超えた後も送る。
    /// 資料が上限いっぱいでも、普通は 1 時間で約 0.33 ドル（CueEstimate）。これに達するのは、長い会議か、キャッシュに当たり続けないときだけ
    static let spendLimit = 1.0
    /// 同時に送る数。普段の返事は 2 秒ほどなので、これを超えるのは返事が遅いときだけ
    static let concurrency = 3
    /// 順番を待たせる自動の発言の数。古い話への答えは、遅れて出ても使えない
    static let waitingLimit = 3
    /// 順番を待たせる、自分で頼んだ質問の数。これを超えたら、空くまで頼めない
    static let askingLimit = 3
    /// 残しておく答えの数
    static let keptAnswers = 50
    /// 一緒に送る、直近の会話の数
    static let contextTurns = 12
    /// 続きとみなす間の上限（秒）。これ以上空いた文は、終わりが届いていなくても、別の発言にする
    static let joinWithin = 2.0
    /// つないだ発言の長さの上限（秒）。話し続ける相手の発言を、際限なくつながない
    static let joinedLimit = 45.0
    /// 書き起こしの終わりと声の終わりの、食い違いの幅（秒）。書き起こしは、声の終わりより 0.5 秒ほど早く終わることがある
    static let endSlack = 0.7
    /// 終わりの時刻まで文が届ききらないときに、残りの文を待つ秒数。過ぎたら、届いた分で区切る。
    /// 書き起こしがどこまで進んだかを伝えてもらう形にはしない。伝え忘れると答えが出なくなり、残りの文が後から届いても、続きの発言としてつなげるため
    static let settlesWithin = 1.0
    /// 続けて取り消してよい回数
    static let cancelLimit = 2

    /// 会議中に受け取った発言。送るのに要る分だけを残す
    private struct Turn {
        var id: Int
        var speaker: Utterance.Speaker
        var text: String
        var start: TimeInterval
        var end: TimeInterval
    }

    /// 答えの列。古い順
    @Published private(set) var cues: [MeetingCue] = []
    @Published private(set) var isOn: Bool
    /// 録音している会議か、最後に録音した会議
    @Published private(set) var meetingID: UUID?
    /// 録音しているか
    @Published private(set) var isActive = false
    @Published private(set) var kind = Meeting.Kind.online
    @Published private(set) var preparation = Preparation.none
    @Published private(set) var pause: Pause?
    @Published var failure: Failure?
    /// この会議で送れる回数を使い切った
    @Published private(set) var isExhausted = false

    let settings: SettingsStore
    let materials: CueMaterialStore
    private let dependencies: Dependencies
    private var engine: (any CueAnswering)?
    /// engine に渡した資料と、一般的な知識を使うか
    private var given: (materials: CueMaterials, isGeneral: Bool)?
    /// 今の会議と設定の印。変わったら、遅れて届いた結果を捨てる
    private var epoch = UUID()
    private var preparing: Task<Void, Never>?
    private var warming: Task<Void, Never>?
    /// 送っているもの。同じ札を送り直すことがあるので、札の番号だけでは、遅れて届いた前の返事と見分けられない
    private var running: [Int: (token: UUID, task: Task<Void, Never>)] = [:]
    /// 一覧にある資料。外したことに気づくため
    private var materialIDs: [UUID]
    private var turns: [Turn] = []
    /// まだ話の終わりが来ていない発言
    private var unfinished: [Utterance.Speaker: Turn] = [:]
    /// 文より先に届いた、話の終わりの時刻
    private var ends: [Utterance.Speaker: [TimeInterval]] = [:]
    /// 残りの文を待っている
    private var settling: [Utterance.Speaker: Task<Void, Never>] = [:]
    /// つないでいる途中の、相手の発言
    private var joined: [Int] = []
    private var nextTurn = 0
    private var nextCue = 0
    private var sentAutomatically = 0
    private var sent = 0
    /// この会議で使った金額（ドル）。会議ごとに作り直すので、前の会議の呼び出しが遅れて届いても混ざらない
    private var spent = Locked(0.0)
    /// ここまで使ったら、自動の答えと温めを止める
    private var allowance = MeetingCues.spendLimit
    /// 今の資料を最後に送った時刻。まだ送っていなければ nil
    private var lastUse: ContinuousClock.Instant?
    /// 最後に資料を送ってから、声を聞いた。録音の止め忘れで、誰も話していないのに送り続けないため
    private var hasHeard = false
    private var isGeneral: Bool
    private var cancellables: Set<AnyCancellable> = []

    init(_ dependencies: Dependencies? = nil) {
        let dependencies = dependencies ?? Dependencies()
        self.dependencies = dependencies
        settings = dependencies.settings
        materials = dependencies.materials
        isOn = settings.settings.meetingCueOn
        isGeneral = settings.settings.meetingCueGeneral
        materialIDs = materials.items.map(\.id)
        settings.$settings.dropFirst().sink { [weak self] in self?.apply($0) }.store(in: &cancellables)
        // 会議の途中で資料を足したか外した。読み終わりではなく、一覧が変わったときだけ
        materials.$items.map { $0.map(\.id) }.removeDuplicates().dropFirst().sink { [weak self] in self?.materialsChanged($0) }.store(in: &cancellables)
    }

    // MARK: 画面から読む

    /// 列に出す質問と答え。新しい順
    var shown: [MeetingCue] { cues.reversed().filter(\.isShown) }
    /// 相手の発言が、質問かを確かめている
    var isChecking: Bool { cues.contains { !$0.isShown && $0.state != .finished } }
    /// 自動で答えるか。対面の会議では、誰の声かを分けられないので、自分で頼んだときだけ答える
    var isAutomatic: Bool { isOn && isActive && kind == .online && pause == nil && !preparation.isBlocked }
    /// 自分で頼めるか
    var canAsk: Bool { isOn && isActive && !preparation.isBlocked && askingProblem == nil }
    /// 答えられる状態なのに、今は頼めない理由
    var askingProblem: String? {
        if isExhausted { return totalReason }
        guard cues.filter({ !$0.isAutomatic && $0.state == .waiting }).count >= Self.askingLimit else { return nil }
        return t("\(Self.askingLimit) 件が順番を待っています。1 つ送ると、また頼めます", "\(Self.askingLimit) questions are waiting. You can ask again once one is sent")
    }
    /// 「今の話から答える」の元になる話があるか
    var hasTalk: Bool { !turns.isEmpty || !unfinished.isEmpty }

    // MARK: 会議から呼ぶ

    /// 録音を始めた。前の会議の答えは、ここで消す。資料は手元で読むだけで、声が聞こえるまで送らない
    func begin(meeting: UUID, kind: Meeting.Kind) {
        cancelAll()
        forgetTalk()
        cues = []
        (sent, sentAutomatically, isExhausted) = (0, 0, false)
        (spent, allowance) = (Locked(0), Self.spendLimit)
        (lastUse, hasHeard) = (nil, false)
        (pause, failure) = (nil, nil)
        materials.forgetTemporary()
        meetingID = meeting
        self.kind = kind
        isActive = true
        prepare()
    }

    /// 録音を止めた。送っている途中のものは取り消し、出ている答えは次の会議まで残す
    func end() {
        guard isActive else { return }
        isActive = false
        cancelAll()
        forgetTalk()
        (preparation, failure) = (.none, nil)
    }

    private func forgetTalk() {
        settling.values.forEach { $0.cancel() }
        (turns, unfinished, ends, settling, joined) = ([], [:], [:], [:], [])
    }

    /// 書き起こした文と、話の終わりを受け取る。どちらが先に届いても、同じ発言に区切る。
    /// オフの間も、途中でオンにしたときのために直近の会話だけは覚えておく（送らない）
    func hear(_ heard: CueHeard) {
        guard isActive else { return }
        let speaker = heard.speaker, text = heard.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            if heard.endsTurn { ended(speaker, at: heard.end) }
            return
        }
        hasHeard = true
        if let turn = unfinished[speaker], heard.start - turn.end >= Self.joinWithin { complete(speaker) }
        // この文より前の終わりは、もう使わない（音だけで、文にならなかったもの）
        ends[speaker]?.removeAll { $0 <= heard.start }
        var turn = unfinished[speaker] ?? Turn(id: 0, speaker: speaker, text: "", start: heard.start, end: heard.end)
        turn.text = Self.join(turn.text, text)
        turn.end = heard.end
        unfinished[speaker] = turn
        let waiting = ends[speaker] ?? []
        // 終わりが来ないまま話し続けるときも、どこかで区切る
        if heard.endsTurn || turn.end - turn.start >= Self.joinedLimit || waiting.contains(where: { $0 - turn.end <= Self.endSlack }) {
            complete(speaker)
        } else if !waiting.isEmpty {
            settle(speaker)
        }
        // すぐ上で質問として送っていれば、それが資料のキャッシュも作るので、別には送らない
        warm()
    }

    /// 話の終わりだけが届いた
    private func ended(_ speaker: Utterance.Speaker, at end: TimeInterval) {
        if let turn = unfinished[speaker] {
            if end - turn.end <= Self.endSlack { return complete(speaker) }
            settle(speaker)
        } else if let last = turns.last(where: { $0.speaker == speaker }), end - last.end <= Self.endSlack {
            // もう区切った発言の終わり
            return
        }
        ends[speaker, default: []].append(end)
    }

    /// 残りの文を少しだけ待ち、来なければ、届いた分で区切る
    private func settle(_ speaker: Utterance.Speaker) {
        settling[speaker]?.cancel()
        settling[speaker] = Task { [weak self] in
            guard (try? await Task.sleep(for: .seconds(Self.settlesWithin))) != nil else { return }
            self?.complete(speaker)
        }
    }

    /// 溜めていた文を、1 つの発言として区切る
    private func complete(_ speaker: Utterance.Speaker) {
        settling.removeValue(forKey: speaker)?.cancel()
        guard var turn = unfinished.removeValue(forKey: speaker) else { return }
        ends[speaker]?.removeAll { $0 - turn.end <= Self.endSlack }
        turn.id = nextTurn
        nextTurn += 1
        turns.append(turn)
        // 送るのは直近の 12 発言と、つないでいる発言だけ
        turns.removeFirst(max(0, turns.count - 40))
        // 止まっている間の発言は、会話として残すだけにする。直した後に、古い質問をまとめて送らない
        if speaker == .others, isAutomatic { evaluate(turn) }
    }

    // MARK: 利用者が頼む

    /// 「今の話から答える」。質問かどうかは判定しない
    func answerNow() {
        guard canAsk else { return }
        // 話している途中でも、ここまでの文で答える
        let talk = (turns + unfinished.values).sorted { $0.start < $1.start }
        guard let last = talk.last(where: { $0.speaker != .me }) ?? talk.last else { return }
        // 相手の最後の発言より後に自分が話したことも渡す
        let context = talk.filter { $0.id != last.id || $0.start != last.start || $0.speaker != last.speaker }
        start(CueRequest(kind: .manual, context: Self.context(context), utterance: last.text, speaker: Self.name(last.speaker)), question: last.text, time: last.start)
    }

    /// 自分で打った質問に答える
    func ask(_ question: String) {
        let question = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard canAsk, !question.isEmpty else { return }
        let talk = (turns + unfinished.values).sorted { $0.start < $1.start }
        start(CueRequest(kind: .typed, context: Self.context(talk), utterance: String(question.prefix(2000))), question: question)
    }

    /// 失敗したものを、同じ中身で送り直す。札は同じ場所に残す。送れないときは、何も変えない
    func retry(_ id: Int) {
        guard canAsk, let index = cues.firstIndex(where: { $0.id == id }), cues[index].state == .finished, cues[index].outcome.error != nil else { return }
        if failure?.cue == id { failure = nil }
        cues[index].isAskedAgain = true
        rewind(index)
        pump()
    }

    /// 送る前の状態に戻す。質問だと分かっていた札は、見せたままにする
    private func rewind(_ index: Int) {
        cues[index].outcome = CueOutcome(isQuestion: cues[index].outcome.isQuestion)
        (cues[index].state, cues[index].started) = (.waiting, nil)
    }

    /// 止まっていた自動の答えを、もう一度始める。キーや資料を直したときも、ここから。送った回数は戻さない
    func resume() {
        (pause, failure) = (nil, nil)
        materials.forgetTemporary()
        prepare()
    }

    /// 金額の上限で止まった自動の答えを続ける。ここから、もう一度上限と同じだけ使える
    func keepSpending() {
        guard pause?.isSpending == true else { return }
        allowance = spent.value + Self.spendLimit
        pause = nil
        pump()
        warm()
    }

    /// オンとオフは、次の会議でも同じになるように設定に残す
    func setOn(_ on: Bool) { settings.settings.meetingCueOn = on }

    // MARK: 準備

    private func apply(_ new: AppSettings) {
        let wasOn = isOn, wasGeneral = isGeneral
        (isOn, isGeneral) = (new.meetingCueOn, new.meetingCueGeneral)
        if wasOn, !isOn {
            // オフにしたら、送っている途中のものも止める
            cancelAll()
            (preparation, pause, failure) = (.none, nil, nil)
        } else if isOn, !wasOn || isGeneral != wasGeneral {
            // 前の設定で動いているものと待っているものを、新しい設定の用意ができるまで送らない
            if wasOn, isActive { withdraw() }
            // 設定の変わった後の値を読ませる（この時点では、まだ前の値が入っている）
            DispatchQueue.main.async { [weak self] in self?.prepare() }
        }
    }

    /// 資料の一覧が変わった。外した資料は、この場で送るのをやめる（送り直しの待ちと温めも）。足しただけなら、動いているものは止めない
    private func materialsChanged(_ ids: [UUID]) {
        let isRemoved = !Set(materialIDs).isSubset(of: ids)
        materialIDs = ids
        // 外した資料の中身を、覚えたままにしない
        if isRemoved { given = nil }
        guard isOn, isActive else { return }
        if isRemoved { withdraw() }
        // 知らせが届くのは、一覧が変わる直前
        DispatchQueue.main.async { [weak self] in self?.prepare() }
    }

    /// 今の資料で動いているものを全部止め、答えの途中の札は、新しい資料で送り直すために待たせる
    private func withdraw() {
        preparing?.cancel()
        warming?.cancel()
        engine = nil
        running.values.forEach { $0.task.cancel() }
        running = [:]
        for index in cues.indices where cues[index].state == .running { rewind(index) }
        if !preparation.isBlocked { preparation = .reading }
    }

    /// 資料を読み直し、答える用意をする。その間に来た質問は待たせておく
    private func prepare() {
        guard isOn, isActive else { return }
        preparing?.cancel()
        engine = nil
        preparation = .reading
        let epoch = epoch
        preparing = Task {
            let loaded = await materials.load()
            guard !Task.isCancelled, epoch == self.epoch else { return }
            switch loaded {
            case .failure(let overflow): block(.blocked(overflow.localizedDescription), overflow.localizedDescription)
            case .success(let materials):
                let isGeneral = isGeneral
                guard isGeneral || !materials.documents.isEmpty else { return block(.noMaterials, CueMaterialStore.needed) }
                guard let key = dependencies.key(settings) else { return block(.blocked(CueKey.missing), CueKey.missing) }
                let make = dependencies.makeEngine, spent = spent
                let made = await Task.detached(priority: .userInitiated) {
                    make(materials, isGeneral ? .general : .materialsOnly, key) { dollars in spent.withLock { $0 += dollars } }
                }.value
                guard !Task.isCancelled, epoch == self.epoch else { return }
                // 同じ資料なら、OpenAI に残っているキャッシュを使える
                if given?.materials != materials || given?.isGeneral != isGeneral { lastUse = nil }
                given = (materials, isGeneral)
                engine = made
                preparation = .ready
                pump()
                warm()
            }
        }
    }

    private func block(_ preparation: Preparation, _ reason: String) {
        giveUpWaiting(reason)
        self.preparation = preparation
    }

    /// 資料をキャッシュに入れて、次の答えを早くする。前に使ってから声を聞いていて、キャッシュの期限が近いか、まだ入れていないときだけ。
    /// 対面では、頼んだときにしか送らない
    private func warm() {
        guard let engine, kind == .online, pause == nil, !isOverspent, hasHeard, given?.materials.documents.isEmpty == false,
              lastUse.map({ $0.elapsed >= dependencies.rewarmsAfter }) ?? true, count() else { return }
        use()
        let epoch = epoch
        warming?.cancel()
        warming = Task {
            do {
                try await engine.warm()
            } catch let error as OpenAIFailure where error.needsUser {
                guard !Task.isCancelled, epoch == self.epoch else { return }
                stopAutomatic(error.localizedDescription, link: error.link)
            } catch {
                // 温められなくても、答えることはできる
            }
            // 温めだけで上限に達したことも、案内する
            if !Task.isCancelled, epoch == self.epoch { pump() }
        }
    }

    private func use() { (lastUse, hasHeard) = (.now, false) }

    /// 動いているものを全部止める。遅れて届いた結果は、epoch が違うので捨てる
    private func cancelAll() {
        epoch = UUID()
        preparing?.cancel()
        warming?.cancel()
        running.values.forEach { $0.task.cancel() }
        (preparing, warming, running, engine) = (nil, nil, [:], nil)
        // 途中まで出ていた答えは、読めるように残す
        cues.removeAll { $0.state != .finished && $0.answer == nil }
        for index in cues.indices { cues[index].state = .finished }
        joined = []
    }

    // MARK: 送る

    private func evaluate(_ turn: Turn) {
        if let first = turns.first(where: { $0.id == joined.first }), let last = turns.first(where: { $0.id == joined.last }),
           turn.start - last.end < Self.joinWithin, turn.end - first.start < Self.joinedLimit,
           let cue = cues.last(where: { $0.utterances == joined && $0.isAutomatic }), cue.state != .finished, cue.outcome.isQuestion == nil,
           joined.count <= Self.cancelLimit, !cue.outcome.isRetrying, cue.started.map({ $0.elapsed < dependencies.cancelsWithin }) ?? true {
            running.removeValue(forKey: cue.id)?.task.cancel()
            cues.removeAll { $0.id == cue.id }
            joined.append(turn.id)
        } else {
            joined = [turn.id]
        }
        let parts = turns.filter { joined.contains($0.id) }
        let context = turns.filter { !joined.contains($0.id) && ($0.id < joined[0] || $0.speaker == .me) }
        let text = parts.map(\.text).joined(separator: " ")
        start(CueRequest(context: Self.context(context), utterance: text), question: text, time: parts.first?.start, utterances: joined)
    }

    private func start(_ request: CueRequest, question: String, time: TimeInterval? = nil, utterances: [Int] = []) {
        let cue = MeetingCue(id: nextCue, utterances: utterances, question: question, time: time, request: request)
        nextCue += 1
        cues.append(cue)
        let waiting = cues.filter { $0.isAutomatic && !$0.isShown && $0.state == .waiting }
        if waiting.count > Self.waitingLimit, let oldest = waiting.first { cues.removeAll { $0.id == oldest.id } }
        pump()
    }

    /// 送る直前に、ここだけで上限を見て数える。自動・手動・温め・送り直しの、どれもここを通る。送ってよければ true
    private func count(isAutomatic: Bool = false) -> Bool {
        guard sent < dependencies.totalLimit, !isAutomatic || sentAutomatically < dependencies.automaticLimit else { return false }
        sent += 1
        if isAutomatic { sentAutomatically += 1 }
        isExhausted = sent >= dependencies.totalLimit
        return true
    }

    /// 自動で使ってよい金額に達した
    private var isOverspent: Bool { spent.value >= allowance }

    private var spentReason: String {
        let amount = String(format: "$%.2f", spent.value).replacingOccurrences(of: ".00", with: "")
        return t("この会議で約 \(amount) 使ったので、自動で答えるのを止めました", "Stopped answering automatically: this meeting has used about \(amount)")
    }

    private var totalReason: String {
        t("この会議で送れる回数（\(dependencies.totalLimit) 回）に達しました", "This meeting reached the limit of \(dependencies.totalLimit) requests")
    }

    /// 空いていれば、待っているものを送る。自分で頼んだものを先に、その後は新しい順（今の話に近いものほど要る）
    private func pump() {
        if isOverspent, kind == .online, isActive {
            // 先に別の理由で止まっていても、待っている自動の発言は送らない
            if pause == nil { stopAutomatic(spentReason, canResume: false, isSpending: true) } else { giveUpWaiting(spentReason) { $0.isAutomatic } }
        }
        while let engine, running.count < Self.concurrency,
              let index = cues.lastIndex(where: { $0.state == .waiting && !$0.isAutomatic }) ?? cues.lastIndex(where: { $0.state == .waiting }) {
            let cue = cues[index]
            if count(isAutomatic: cue.isAutomatic) {
                run(cue, engine)
            } else if isExhausted {
                stopAutomatic(totalReason, canResume: false)
                giveUpWaiting(totalReason)
            } else {
                stopAutomatic(t("この会議で送れる回数（\(dependencies.automaticLimit) 回）に達したので、自動で答えるのを止めました",
                                "Stopped answering automatically: this meeting reached the limit of \(dependencies.automaticLimit) requests"), canResume: false)
            }
        }
    }

    private func run(_ cue: MeetingCue, _ engine: any CueAnswering) {
        let id = cue.id, token = UUID()
        update(id) { ($0.state, $0.started) = (.running, .now) }
        use()
        let task = Task { [weak self] in
            let outcome = await engine.run(cue.request) { progress in
                Task { @MainActor in
                    guard let self, self.running[id]?.token == token else { return }
                    // 順番が入れ替わって届いた、前の途中経過で戻さない
                    self.update(id) {
                        guard $0.state == .running, progress.text.count >= $0.outcome.text.count else { return }
                        let wasQuestion = $0.outcome.isQuestion
                        $0.outcome = progress
                        // 送り直している間も、見せていた札を消さない
                        $0.outcome.isQuestion = progress.isQuestion ?? wasQuestion
                    }
                }
            }
            guard let self, self.running[id]?.token == token else { return }
            self.finish(id, outcome)
        }
        running[id] = (token, task)
    }

    private func finish(_ id: Int, _ outcome: CueOutcome) {
        running[id] = nil
        defer { pump() }
        guard let index = cues.firstIndex(where: { $0.id == id }) else { return }
        guard !outcome.isCancelled else {
            cues.remove(at: index)
            return
        }
        let wasQuestion = cues[index].outcome.isQuestion
        (cues[index].state, cues[index].outcome) = (.finished, outcome)
        if outcome.error != nil { cues[index].outcome.isQuestion = outcome.isQuestion ?? wasQuestion }
        let cue = cues[index]
        if let error = outcome.error {
            if outcome.needsUser { stopAutomatic(error, link: outcome.link) }
            // 質問かどうかも分からないまま失敗した。札にはせず、送り直せるように 1 件だけ残す
            if !cue.isShown {
                cues.removeAll { $0.id != id && !$0.isShown && $0.state == .finished }
                failure = outcome.needsUser ? nil : Failure(cue: id, question: cue.question, reason: error)
            }
            return
        }
        failure = nil
        cues.removeAll { !$0.isShown && $0.state == .finished }
        if cue.isComplete { dependencies.announce(CueAnnouncement.text(cue)) }
        let finished = cues.filter { $0.state == .finished }
        if finished.count > Self.keptAnswers {
            let extra = Set(finished.prefix(finished.count - Self.keptAnswers).map(\.id))
            cues.removeAll { extra.contains($0.id) }
        }
    }

    /// 自動で答えるのを止める。待っている自動の発言は送らない
    private func stopAutomatic(_ reason: String, link: URL? = nil, canResume: Bool = true, isSpending: Bool = false) {
        pause = Pause(reason: reason, link: link, canResume: canResume, isSpending: isSpending)
        giveUpWaiting(reason) { $0.isAutomatic }
        joined = []
    }

    /// 待っているものを送らずに終える。見せている札は、理由を付けて残す
    private func giveUpWaiting(_ reason: String, where matches: (MeetingCue) -> Bool = { _ in true }) {
        cues.removeAll { $0.state == .waiting && !$0.isShown && matches($0) }
        for index in cues.indices where cues[index].state == .waiting && matches(cues[index]) {
            (cues[index].state, cues[index].outcome.error) = (.finished, reason)
        }
    }

    private func update(_ id: Int, _ change: (inout MeetingCue) -> Void) {
        if let index = cues.firstIndex(where: { $0.id == id }) { change(&cues[index]) }
    }

    // MARK: 文

    private static func context(_ turns: [Turn]) -> [CueTurn] {
        turns.suffix(contextTurns).map { CueTurn(speaker: name($0.speaker), text: $0.text) }
    }

    /// モデルに伝える話し手の名前。指示文に合わせて、いつも日本語にする
    private static func name(_ speaker: Utterance.Speaker) -> String {
        switch speaker {
        case .me: "自分"
        case .others: "相手"
        case .room: "参加者"
        }
    }

    /// 英数字どうしの境目にだけ空白を入れる
    private static func join(_ a: String, _ b: String) -> String {
        guard let last = a.unicodeScalars.last, let first = b.unicodeScalars.first else { return a + b }
        return a + (last.isASCII && first.isASCII ? " " : "") + b
    }

    // MARK: 見本

    /// 画像の書き出しとテストの見本。何も送らない
    init(preview cues: [MeetingCue], settings: SettingsStore, materials: CueMaterialStore, kind: Meeting.Kind = .online, meeting: UUID? = nil, isActive: Bool = true,
         preparation: Preparation = .ready, pause: Pause? = nil, failure: Failure? = nil) {
        dependencies = Dependencies(settings: settings, materials: materials, key: { _ in nil }, announce: { _ in })
        (self.settings, self.materials) = (settings, materials)
        isOn = settings.settings.meetingCueOn
        isGeneral = settings.settings.meetingCueGeneral
        (self.cues, self.kind, self.isActive, self.preparation, self.pause, self.failure) = (cues, kind, isActive, preparation, pause, failure)
        meetingID = meeting
        materialIDs = materials.items.map(\.id)
        turns = [Turn(id: 0, speaker: .others, text: "", start: 0, end: 0)]
    }
}
