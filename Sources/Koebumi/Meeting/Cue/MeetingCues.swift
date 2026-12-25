import Combine
import Foundation

/// 会議の録音から受け取る文
struct CueHeard: Equatable, Sendable {
    var speaker: Utterance.Speaker
    /// 新しく確定した文だけ（前に渡した分は含めない）。まだ変わるかもしれない下書きは渡さない
    var text: String
    /// 会議の始まりからの秒数。声の始まりと終わり
    var start: TimeInterval
    var end: TimeInterval
    /// 話が終わった（0.5 秒の無音が続いた）。false の間は、次の文を待って 1 つの発言にまとめる。
    /// 文を渡した後で終わりが分かったときは、text を空にして渡す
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

    var isAutomatic: Bool { request.kind == .automatic }
    var answer: CueAnswer? { outcome.answer }
    /// 書き終わった答え
    var isComplete: Bool { state == .finished && outcome.completed != nil && outcome.error == nil && answer != nil }
    /// 書いている途中で、オフにしたか録音を止めた
    var isCutOff: Bool { state == .finished && outcome.completed == nil }

    /// 列に出すか。自動の判定の途中は、質問だと分かるまで出さない（相づちのたびに札が出ては消えるのを避ける）
    var isShown: Bool { !isAutomatic || outcome.isQuestion == true }
}

/// 会話で出た質問への答え。会議 1 回ごとに begin で始め直す。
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
        var makeEngine: @MainActor (CueMaterials, CueInstructions, String) -> any CueAnswering = {
            CueEngine(materials: $0, instructions: $1, client: CueOpenAIClient(apiKey: $2))
        }
        /// 新しい答えを VoiceOver に読ませる
        var announce: @MainActor (String) -> Void = CueAnnouncement.post
        /// 自動で送る回数と、自分で頼む分も含めた回数の上限
        var automaticLimit = MeetingCues.automaticLimit
        var totalLimit = MeetingCues.totalLimit
        /// 始めてからこれだけたった呼び出しは、続きが来ても取り消さない（秒）。普段の返事は 2 秒以内に届く
        var cancelsWithin = 1.5
        /// 資料のキャッシュを見直す間隔
        var warmCheck: Duration = .seconds(60)
    }

    enum Preparation: Equatable, Sendable {
        /// 会議をしていないか、オフ
        case none
        case reading
        case ready
        /// 何も送れない理由
        case blocked(String)
    }

    /// 自動で答えるのを止めた理由
    struct Pause: Equatable, Sendable {
        var reason: String
        var link: URL?
    }

    /// 質問か決まる前に失敗した発言。読んでいる答えの列には混ぜない
    struct Failure: Equatable, Sendable {
        var cue: Int
        var question: String
        var reason: String
    }

    /// 1 時間に 300 発言として、3 時間余り
    nonisolated static let automaticLimit = 1000
    nonisolated static let totalLimit = 1100
    /// 同時に送る数。普段の返事は 2 秒ほどなので、これを超えるのは返事が遅いときだけ
    static let concurrency = 3
    /// 順番を待たせる自動の発言の数。古い話への答えは、遅れて出ても使えない
    static let waitingLimit = 3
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
    /// 自分で頼んでも送れない理由
    @Published private(set) var isExhausted = false

    let settings: SettingsStore
    let materials: CueMaterialStore
    private let dependencies: Dependencies
    private var engine: (any CueAnswering)?
    private var hasMaterials = false
    /// 今の会議と設定の印。変わったら、遅れて届いた結果を捨てる
    private var epoch = UUID()
    private var preparing: Task<Void, Never>?
    private var warming: Task<Void, Never>?
    private var tasks: [Int: Task<Void, Never>] = [:]
    private var turns: [Turn] = []
    /// まだ話の終わりが来ていない発言
    private var unfinished: [Utterance.Speaker: Turn] = [:]
    /// つないでいる途中の、相手の発言
    private var joined: [Int] = []
    private var nextTurn = 0
    private var nextCue = 0
    private var sentAutomatically = 0
    private var sent = 0
    private var lastUse = ContinuousClock.now
    private var isGeneral: Bool
    private var cancellables: Set<AnyCancellable> = []

    init(_ dependencies: Dependencies? = nil) {
        let dependencies = dependencies ?? Dependencies()
        self.dependencies = dependencies
        settings = dependencies.settings
        materials = dependencies.materials
        isOn = settings.settings.meetingCueOn
        isGeneral = settings.settings.meetingCueGeneral
        settings.$settings.dropFirst().sink { [weak self] in self?.apply($0) }.store(in: &cancellables)
        // 会議の途中で資料を足したか外した。読み終わりではなく、一覧が変わったときだけ
        materials.$items.map { $0.map(\.id) }.removeDuplicates().dropFirst().receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.prepare() }.store(in: &cancellables)
    }

    // MARK: 画面から読む

    /// 列に出す質問と答え。新しい順
    var shown: [MeetingCue] { cues.reversed().filter(\.isShown) }
    /// 相手の発言が、質問かを確かめている
    var isChecking: Bool { cues.contains { !$0.isShown && $0.state != .finished } }
    /// 自動で答えるか。対面の会議では、誰の声かを分けられないので、自分で頼んだときだけ答える
    var isAutomatic: Bool { isOn && isActive && kind == .online && pause == nil }
    /// 自分で頼めるか
    var canAsk: Bool {
        if case .blocked = preparation { return false }
        return isOn && isActive && !isExhausted
    }
    /// 「今の話から答える」の元になる話があるか
    var hasTalk: Bool { !turns.isEmpty || !unfinished.isEmpty }

    // MARK: 会議から呼ぶ

    /// 録音を始めた。前の会議の答えは、ここで消す
    func begin(meeting: UUID, kind: Meeting.Kind) {
        cancelAll()
        (cues, turns, unfinished, joined) = ([], [], [:], [])
        (sent, sentAutomatically, isExhausted) = (0, 0, false)
        (pause, failure) = (nil, nil)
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
        (turns, unfinished, joined) = ([], [:], [])
        (preparation, failure) = (.none, nil)
    }

    /// 書き起こした文を受け取る。オフの間も、途中でオンにしたときのために直近の会話だけは覚えておく（送らない）
    func hear(_ heard: CueHeard) {
        guard isActive else { return }
        let text = heard.text.trimmingCharacters(in: .whitespacesAndNewlines)
        var turn = unfinished[heard.speaker] ?? Turn(id: 0, speaker: heard.speaker, text: "", start: heard.start, end: heard.end)
        if !text.isEmpty {
            turn.text = Self.join(turn.text, text)
            turn.end = heard.end
        }
        guard !turn.text.isEmpty else { return }
        // 終わりが来ないまま話し続けるときも、どこかで区切る
        guard heard.endsTurn || turn.end - turn.start >= Self.joinedLimit else {
            unfinished[heard.speaker] = turn
            return
        }
        unfinished[heard.speaker] = nil
        turn.id = nextTurn
        nextTurn += 1
        turns.append(turn)
        // 送るのは直近の 12 発言と、つないでいる発言だけ
        turns.removeFirst(max(0, turns.count - 40))
        if turn.speaker == .others, isAutomatic { evaluate(turn) }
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

    /// 失敗したものを、同じ中身で送り直す
    func retry(_ id: Int) {
        guard canAsk, let index = cues.firstIndex(where: { $0.id == id }), cues[index].state == .finished, cues[index].outcome.error != nil else { return }
        let old = cues.remove(at: index)
        if failure?.cue == id { failure = nil }
        start(old.request, question: old.question, time: old.time, utterances: old.utterances)
    }

    /// 止まっていた自動の答えを、もう一度始める。キーや資料を直したときも、ここから
    func resume() {
        (pause, failure, sentAutomatically) = (nil, nil, 0)
        prepare()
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
            // 設定の変わった後の値を読ませる（この時点では、まだ前の値が入っている）
            DispatchQueue.main.async { [weak self] in self?.prepare() }
        }
    }

    /// 資料を読み直し、答える用意をする。その間に来た質問は待たせておく
    private func prepare() {
        guard isOn, isActive else { return }
        preparing?.cancel()
        warming?.cancel()
        engine = nil
        preparation = .reading
        let epoch = epoch
        preparing = Task {
            let loaded = await materials.load()
            guard !Task.isCancelled, epoch == self.epoch else { return }
            switch loaded {
            case .failure(let overflow): block(overflow.localizedDescription)
            case .success(let materials):
                guard let key = dependencies.key(settings) else { return block(CueKey.missing) }
                hasMaterials = !materials.documents.isEmpty
                engine = dependencies.makeEngine(materials, isGeneral ? .general : .materialsOnly, key)
                preparation = .ready
                if hasMaterials { keepWarm() }
                pump()
            }
        }
    }

    private func block(_ reason: String) {
        cues.removeAll { $0.state == .waiting }
        preparation = .blocked(reason)
    }

    /// 始めに資料をキャッシュに入れ、相手が長く黙っていて 30 分の期限が近づいたら入れ直す
    private func keepWarm() {
        guard let engine else { return }
        let epoch = epoch
        warming = Task {
            var isFirst = true
            while !Task.isCancelled, epoch == self.epoch {
                if isFirst || (lastUse.elapsed >= CueEngine.rewarmsAfter && pause == nil) {
                    isFirst = false
                    lastUse = .now
                    do {
                        try await engine.warm()
                    } catch let error as OpenAIFailure where error.needsUser {
                        guard !Task.isCancelled, epoch == self.epoch else { return }
                        stopAutomatic(error.localizedDescription, link: error.link)
                    } catch {
                        // 温められなくても、答えることはできる
                    }
                }
                if (try? await Task.sleep(for: dependencies.warmCheck)) == nil { return }
            }
        }
    }

    /// 動いているものを全部止める。遅れて届いた結果は、epoch が違うので捨てる
    private func cancelAll() {
        epoch = UUID()
        preparing?.cancel()
        warming?.cancel()
        tasks.values.forEach { $0.cancel() }
        (preparing, warming, tasks, engine) = (nil, nil, [:], nil)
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
            tasks.removeValue(forKey: cue.id)?.cancel()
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
        let waiting = cues.filter { $0.isAutomatic && $0.state == .waiting }
        if waiting.count > Self.waitingLimit, let oldest = waiting.first { cues.removeAll { $0.id == oldest.id } }
        pump()
    }

    /// 空いていれば、待っているものを送る。自分で頼んだものを先に、その後は新しい順（今の話に近いものほど要る）
    private func pump() {
        while let engine, tasks.count < Self.concurrency,
              let index = cues.lastIndex(where: { $0.state == .waiting && !$0.isAutomatic }) ?? cues.lastIndex(where: { $0.state == .waiting }) {
            let cue = cues[index]
            if cue.isAutomatic, sentAutomatically >= dependencies.automaticLimit || sent >= dependencies.totalLimit {
                return stopAutomatic(t("この会議で送れる回数（\(dependencies.automaticLimit) 回）に達したので、自動で答えるのを止めました",
                                       "Stopped answering automatically: this meeting reached the limit of \(dependencies.automaticLimit) requests"))
            }
            sent += 1
            if cue.isAutomatic { sentAutomatically += 1 }
            isExhausted = sent >= dependencies.totalLimit
            run(cue, engine)
        }
    }

    private func run(_ cue: MeetingCue, _ engine: any CueAnswering) {
        let id = cue.id, epoch = epoch
        update(id) { ($0.state, $0.started) = (.running, .now) }
        lastUse = .now
        tasks[id] = Task { [weak self] in
            let outcome = await engine.run(cue.request) { progress in
                Task { @MainActor in
                    guard let self, self.epoch == epoch, self.tasks[id] != nil else { return }
                    // 順番が入れ替わって届いた、前の途中経過で戻さない
                    self.update(id) { if $0.state == .running, progress.text.count >= $0.outcome.text.count { $0.outcome = progress } }
                }
            }
            guard let self, self.epoch == epoch, self.tasks[id] != nil else { return }
            self.finish(id, outcome)
        }
    }

    private func finish(_ id: Int, _ outcome: CueOutcome) {
        tasks[id] = nil
        defer { pump() }
        guard let index = cues.firstIndex(where: { $0.id == id }) else { return }
        guard !outcome.isCancelled else {
            cues.remove(at: index)
            return
        }
        (cues[index].state, cues[index].outcome) = (.finished, outcome)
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
    private func stopAutomatic(_ reason: String, link: URL? = nil) {
        pause = Pause(reason: reason, link: link)
        cues.removeAll { $0.isAutomatic && $0.state == .waiting }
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
        turns = [Turn(id: 0, speaker: .others, text: "", start: 0, end: 0)]
    }
}
