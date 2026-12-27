import Combine
import Foundation

/// 話し終わった 1 つの発言
struct CueHeard: Equatable, Sendable {
    var speaker: Utterance.Speaker
    var text: String
    /// 会議の始まりからの秒数。声の始まりと終わり
    var start: TimeInterval
    var end: TimeInterval
    /// 質問として扱ってよいか。文になるのが遅れたときは false で、会話としてだけ残す
    var isAnswerable = true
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
    /// 会話の中で、答えを置く所（会議の始まりからの秒数）。相手の質問なら、その終わり。自分で頼んだものなら、頼んだ時
    var place: TimeInterval?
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

/// 右の列と端の窓が分け合う、画面の状態。画面の部品は、窓を閉じるかページを移るたびに作り直すので、ここに置く。
/// 打つたびに答えの一覧まで描き直さないよう、MeetingCues とは別にする
@MainActor
final class CueDesk: ObservableObject {
    /// 打ちかけの質問。次の会議には持ち越さない
    @Published var question = ""
    /// 右の列で読める中で、いちばん新しい答え。列が見えていないか、古い答えを読んでいる間は nil
    @Published var listed: Int?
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
        /// 「今の話から答える」で、話している途中の文を待つ秒数の上限
        var catchesUpWithin = 1.5
    }

    enum Preparation: Equatable, Sendable {
        /// 会議をしていないか、オフ
        case none
        case reading
        case ready
        /// 使える資料がなく、一般的な知識で答えるのもオフ。送っても「資料にありません」しか返らないので、頼んでも送らない
        case noMaterials
        /// 資料が多すぎて送れない。多さと、外せば収まる資料を書いた文
        case tooMany(String)
        /// OpenAI のキーがない
        case noKey(CueKey.Place)

        /// 何も送れない理由と、直し方。送れるか、まだ分からなければ nil
        var problem: String? {
            switch self {
            case .none, .reading, .ready: nil
            case .noMaterials: CueMaterialStore.needed
            case .tooMany(let reason): reason
            case .noKey(let place): CueKey.missing(place)
            }
        }
        var isBlocked: Bool { problem != nil }
    }

    /// 自動で答えるのを止めた理由
    struct Pause: Equatable, Sendable {
        var reason: String
        var link: URL?
        /// 「もう一度」で始め直せるか。回数の上限は、始め直しても戻らない
        var canResume = true
        /// 金額の上限で止めた。「続ける」で、上限を足して始め直せる
        var isSpending = false
        /// OpenAI がキーを断ったときの、キーを直す所
        var keyPlace: CueKey.Place?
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
    /// 続きとみなす間の上限（秒）
    static let joinWithin = 2.0
    /// つないだ発言の長さの上限（秒）。話し続ける相手の発言を、際限なくつながない
    static let joinedLimit = 45.0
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
    /// 「今の話から答える」を押した後、話している途中の文を待っている
    @Published private(set) var isCatchingUp = false
    /// 相手が話しているか、その話を文にしているところ
    @Published private var isHearing = false
    /// 発言を文にできない理由。1 回でも文にできれば消える
    @Published private(set) var hearingProblem: String?
    /// この会議で送れる回数を使い切った
    @Published private(set) var isExhausted = false

    let settings: SettingsStore
    let materials: CueMaterialStore
    let desk = CueDesk()
    /// 失敗を見た札。「質問への答え」のタブを開いたときに増える
    @Published private(set) var dismissed: Set<Int> = []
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
    /// 聞いた発言。届いた順
    @Published private var turns: [Turn] = []
    /// 録音から発言を取り出す所。録音中で、オンの間だけある
    private var listener: CueListener?
    private var makeListener: MakeListener?
    /// この会議の、確定の文
    private var recorded: () -> [Utterance] = { [] }
    /// 会議の始まりからの秒数
    private var now: () -> TimeInterval? = { nil }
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
    /// まだ見ていない失敗。自分で頼んだ質問は、後の質問に答えた後も知らせる
    var unseenFailure: MeetingCue? {
        let shown = shown
        return shown.first { $0.outcome.error != nil && !dismissed.contains($0.id) && (!$0.isAutomatic || $0.id == shown[0].id) }
    }
    /// 失敗を全部見た
    func dismissFailures() { dismissed = Set(shown.filter { $0.outcome.error != nil }.map(\.id)) }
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
    /// 「今の話から答える」の元になる話があるか。相手が話している途中でもよい
    var hasTalk: Bool { !turns.isEmpty || isHearing || !recorded().isEmpty }

    // MARK: 会議から呼ぶ

    /// 発言を受け取る口と、文にできない理由を受け取る口を渡す
    typealias MakeListener = (_ onHeard: @escaping (CueHeard) -> Void, _ onProblem: @escaping (String?) -> Void) throws -> CueListener

    /// 録音を始めた。前の会議の答えは、ここで消す。資料は手元で読むだけで、声が聞こえるまで送らない。
    /// recorded はこの会議の確定の文、now は会議の始まりからの秒数、listen は録音から発言を取り出す所を作る（オンのときだけ呼ぶ）
    func begin(meeting: UUID, kind: Meeting.Kind, recorded: @escaping () -> [Utterance] = { [] }, now: @escaping () -> TimeInterval? = { nil }, listen: MakeListener? = nil) {
        cancelAll()
        forgetTalk()
        cues = []
        (sent, sentAutomatically, isExhausted) = (0, 0, false)
        (spent, allowance) = (Locked(0), Self.spendLimit)
        (lastUse, hasHeard) = (nil, false)
        (pause, failure) = (nil, nil)
        desk.question = ""
        materials.forgetTemporary()
        meetingID = meeting
        self.kind = kind
        isActive = true
        (self.recorded, self.now, makeListener) = (recorded, now, listen)
        startListening()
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
        (turns, recorded, now, makeListener) = ([], { [] }, { nil }, nil)
    }

    /// 途中でオンにしたときは、その時点から聞く
    private func startListening() {
        guard isOn, isActive, listener == nil, let makeListener else { return }
        do {
            let listener = try makeListener({ [weak self] in self?.hear($0) }, { [weak self] in self?.hearingProblem = $0 })
            listener.onHearing = { [weak self] in self?.isHearing = $0 }
            self.listener = listener
        } catch {
            hearingProblem = error.localizedDescription
        }
    }

    /// 話し終わった発言を受け取る
    func hear(_ heard: CueHeard) {
        let text = heard.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isOn, isActive, !text.isEmpty else { return }
        hasHeard = true
        let turn = Turn(id: nextTurn, speaker: heard.speaker, text: text, start: heard.start, end: heard.end)
        nextTurn += 1
        // 送るのは直近の 12 発言と、つないでいる発言だけ
        turns = (turns + [turn]).suffix(40)
        // 止まっている間の発言は、会話として残すだけにする。直した後に、古い質問をまとめて送らない。
        // その発言をまたいで前後をつなぐと、質問から抜けるので、次の発言からは新しい質問にする
        if heard.speaker == .others { if heard.isAnswerable, isAutomatic { evaluate(turn) } else { joined = [] } }
        // すぐ上で質問として送っていれば、それが資料のキャッシュも作るので、別には送らない
        warm()
    }

    // MARK: 利用者が頼む

    /// 「今の話から答える」。質問かどうかは判定しない。相手がまだ話していれば、ここまでの話を文にしてから送る
    func answerNow() {
        guard canAsk, !isCatchingUp else { return }
        // 答えは、押した時点の会話の下に置く
        let place = now()
        guard let listener else { return answerLast(at: place) }
        isCatchingUp = true
        let epoch = epoch
        Task {
            await listener.catchUp(within: dependencies.catchesUpWithin)
            guard epoch == self.epoch else { return }
            isCatchingUp = false
            answerLast(at: place)
        }
    }

    private func answerLast(at place: TimeInterval?) {
        let said = said
        /// 聞いた発言を先に選ぶ。途中でオンにしたか、オフの間に話が進んだか、最後の話を聞き取れなければ、確定の文のほうが新しい
        func latest(mine: Bool) -> Turn? {
            let heard = turns.last { ($0.speaker == .me) == mine }, final = said.last { ($0.speaker == .me) == mine }
            guard let heard, let final else { return heard ?? final }
            return final.start >= heard.end || final.end >= heard.end + 1 ? final : heard
        }
        guard canAsk, let last = latest(mine: false) ?? latest(mine: true) else { return }
        // 相手の最後の発言より後に自分が話したことも渡す
        start(CueRequest(kind: .manual, context: context(answering: [last]), utterance: last.text, speaker: Self.name(last.speaker)), question: last.text, time: last.start, place: place)
    }

    /// 自分で打った質問に答える
    func ask(_ question: String) {
        let question = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard canAsk, !question.isEmpty else { return }
        start(CueRequest(kind: .typed, context: context(), utterance: String(question.prefix(2000))), question: question, place: now())
    }

    /// 失敗したものを、同じ中身で送り直す。札は同じ場所に残す。送れないときは、何も変えない
    func retry(_ id: Int) {
        guard canAsk, let index = cues.firstIndex(where: { $0.id == id }), cues[index].state == .finished, cues[index].outcome.error != nil else { return }
        if failure?.cue == id { failure = nil }
        // また失敗したら、もう一度知らせる
        dismissed.remove(id)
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
            startListening()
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
            let isGeneral = isGeneral
            switch decide(loaded.map(\.documents.count), isGeneral: isGeneral) {
            case .failure(let problem):
                giveUpWaiting(problem.preparation.problem ?? "")
                preparation = problem.preparation
            case .success(let key):
                guard case .success(let materials) = loaded else { return }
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

    private struct Problem: Error { var preparation: Preparation }

    /// 資料を読み終わった後に、答えられるかを決め、使うキーを返す。documents は、使える資料の数。キーは、資料で止まらないときだけ読む
    private func decide(_ documents: Result<Int, CueMaterialsOverflow>, isGeneral: Bool) -> Result<String, Problem> {
        switch documents {
        case .failure(let overflow): return .failure(Problem(preparation: .tooMany(overflow.localizedDescription)))
        case .success(let count):
            guard isGeneral || count > 0 else { return .failure(Problem(preparation: .noMaterials)) }
            guard let key = dependencies.key(settings) else { return .failure(Problem(preparation: .noKey(keyPlace))) }
            return .success(key)
        }
    }

    private var keyPlace: CueKey.Place { CueKey.place(settings.settings, read: settings.apiKey) }

    /// 今の設定と資料で録音を始めたら、どうなるか。何も送らない。オンで、資料を読み終わっているときだけ、キーを読む
    func foresee() -> Preparation {
        guard settings.settings.meetingCueOn else { return .none }
        guard materials.isMeasured else { return .reading }
        switch decide(materials.overflow.map { .failure($0) } ?? .success(materials.usableCount), isGeneral: settings.settings.meetingCueGeneral) {
        case .failure(let problem): return problem.preparation
        case .success: return .ready
        }
    }

    /// 資料をキャッシュに入れて、次の答えを早くする。前に使ってから声を聞いていて、キャッシュの期限が近いか、まだ入れていないときだけ。
    /// 対面では、頼んだときにしか送らない
    private func warm() {
        // 頼んだ発言を待っている間は、すぐ後に送るその質問がキャッシュを作る
        guard let engine, !isCatchingUp, kind == .online, pause == nil, !isOverspent, hasHeard, given?.materials.documents.isEmpty == false,
              lastUse.map({ $0.elapsed >= dependencies.rewarmsAfter }) ?? true, count() else { return }
        use()
        let epoch = epoch
        warming?.cancel()
        warming = Task {
            do {
                try await engine.warm()
            } catch let error as OpenAIFailure where error.needsUser {
                guard !Task.isCancelled, epoch == self.epoch else { return }
                let place = error.kind == .invalidKey ? keyPlace : nil
                stopAutomatic(place.map(CueKey.rejected) ?? error.localizedDescription, link: error.link, keyPlace: place)
            } catch {
                // 温められなくても、答えることはできる
            }
            // 温めだけで上限に達したことも、案内する
            if !Task.isCancelled, epoch == self.epoch { pump() }
        }
    }

    private func use() { (lastUse, hasHeard) = (.now, false) }

    /// 聞くのも、動いているものも、全部止める。遅れて届いた結果は、epoch が違うので捨てる
    private func cancelAll() {
        epoch = UUID()
        listener?.stop()
        (listener, isCatchingUp, isHearing, hearingProblem) = (nil, false, false, nil)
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
        let text = parts.map(\.text).joined(separator: " ")
        start(CueRequest(context: context(answering: parts), utterance: text), question: text, time: parts.first?.start, place: parts.last?.end, utterances: joined)
    }

    private func start(_ request: CueRequest, question: String, time: TimeInterval? = nil, place: TimeInterval?, utterances: [Int] = []) {
        let cue = MeetingCue(id: nextCue, utterances: utterances, question: question, time: time, place: place, request: request)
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
        var outcome = outcome
        let place = outcome.isKeyRejected ? keyPlace : nil
        if let place { outcome.error = CueKey.rejected(place) }
        let wasQuestion = cues[index].outcome.isQuestion
        (cues[index].state, cues[index].outcome) = (.finished, outcome)
        if outcome.error != nil { cues[index].outcome.isQuestion = outcome.isQuestion ?? wasQuestion }
        let cue = cues[index]
        if let error = outcome.error {
            if outcome.needsUser { stopAutomatic(error, link: outcome.link, keyPlace: place) }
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
    private func stopAutomatic(_ reason: String, link: URL? = nil, canResume: Bool = true, isSpending: Bool = false, keyPlace: CueKey.Place? = nil) {
        pause = Pause(reason: reason, link: link, canResume: canResume, isSpending: isSpending, keyPlace: keyPlace)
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

    /// 最後のほうの確定の文。会議が長くなっても、見る数は増やさない
    private var said: [Turn] {
        recorded().suffix(40).map { Turn(id: -1, speaker: $0.speaker, text: $0.text, start: $0.start, end: $0.end) }
    }

    /// 一緒に送る直近の会話。話し終わった順。確定の文が届いている所は確定の文、まだの所だけ聞いた発言を使う。
    /// answering は、聞いたまま質問として送る発言。確定の文の区切りは最長 20 秒で、質問とその前の話が 1 つに入っていることがあるので、同じ話し手の確定の文は、質問の前に終わったものだけを使う
    /// 確定の文（id が -1）に答えるときは、その文と、そこに入っている発言だけを除く。前の文は、時刻が少し重なっていても別の話
    private func context(answering: [Turn] = []) -> [CueTurn] {
        let said = said.filter { said in !answering.contains { $0.speaker == said.speaker && ($0.id < 0 ? $0.start == said.start : $0.start < said.end) } }
        let known = said + answering.filter { $0.id < 0 }
        let heard = turns.filter { turn in !answering.contains { $0.id == turn.id } }.compactMap { Self.rest(of: $0, after: known) }
        return (said + heard).sorted { $0.end < $1.end }.suffix(Self.contextTurns).map { CueTurn(speaker: Self.name($0.speaker), text: $0.text) }
    }

    /// 聞いた発言のうち、確定の文にまだない所。話し続けると、確定の文は発言の途中でも区切れるので、入っている所は字で合わせて切る。
    /// 残りが 0.5 秒か、発言の半分より短ければ、時刻のずれとみなして捨てる。字が合わなければ、抜けるより重なるほうを選んで残す
    private static func rest(of turn: Turn, after said: [Turn]) -> Turn? {
        let length = turn.end - turn.start, least = min(0.5, length / 2)
        /// share は、その時点の残りのうち、確定の文と重なっている割合
        var rest = turn, overlaps: [(text: String, coversStart: Bool, share: Double)] = []
        for said in said where said.speaker == turn.speaker && min(said.end, rest.end) - max(said.start, rest.start) > min(0.3, length / 2) {
            let coversStart = said.start < rest.start + 0.5
            // 発言の中ほどだけの確定の文では、前と後ろのどちらも捨てられない
            guard coversStart || said.end > rest.end - 0.5 else { continue }
            let before = rest.end - rest.start
            if coversStart { rest.start = said.end } else { rest.end = said.start }
            guard rest.end - rest.start > least else { return nil }
            overlaps.append((said.text, coversStart, 1 - (rest.end - rest.start) / before))
        }
        // 字を合わせるのは重いので、時刻で捨てる発言を除いた後にする。「A は 1200 円で、B は 1500 円です」のように似た言い回しが続くと、
        // 1 つ先まで合ってしまうので、時刻の割合より 2 割先までしか切らない（話す速さは、所によって変わる）
        func cut(_ text: String, _ said: String, _ share: Double) -> String {
            guard let count = DraftText.reach(of: said, in: text, limit: share + 0.2) else { return text }
            return String(DraftText.split(text, after: count).rest.drop { !$0.isLetter && !$0.isNumber })
        }
        for (said, coversStart, share) in overlaps {
            rest.text = coversStart ? cut(rest.text, said, share) : String(cut(String(rest.text.reversed()), String(said.reversed()), share).reversed())
        }
        return rest.text.isEmpty ? nil : rest
    }

    /// モデルに伝える話し手の名前。指示文に合わせて、いつも日本語にする
    private static func name(_ speaker: Utterance.Speaker) -> String {
        switch speaker {
        case .me: "自分"
        case .others: "相手"
        case .room: "参加者"
        }
    }

    // MARK: 見本

    /// 画像の書き出しとテストの見本。何も送らない
    init(preview cues: [MeetingCue], settings: SettingsStore, materials: CueMaterialStore, key: String? = nil, kind: Meeting.Kind = .online, meeting: UUID? = nil, isActive: Bool = true,
         preparation: Preparation = .ready, pause: Pause? = nil, failure: Failure? = nil, isCatchingUp: Bool = false, hearingProblem: String? = nil) {
        dependencies = Dependencies(settings: settings, materials: materials, key: { _ in key }, announce: { _ in })
        (self.settings, self.materials) = (settings, materials)
        isOn = settings.settings.meetingCueOn
        isGeneral = settings.settings.meetingCueGeneral
        (self.cues, self.kind, self.isActive, self.preparation, self.pause, self.failure) = (cues, kind, isActive, preparation, pause, failure)
        (self.isCatchingUp, self.hearingProblem) = (isCatchingUp, hearingProblem)
        meetingID = meeting
        materialIDs = materials.items.map(\.id)
        turns = [Turn(id: 0, speaker: .others, text: "", start: 0, end: 0)]
    }
}
