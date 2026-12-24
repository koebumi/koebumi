import Foundation

/// 音を使っているアプリ。ブラウザの helper などは、親のアプリに読み替えてある（AudioAppResolver）
struct MeetingApp: Equatable, Sendable {
    /// bundle ID
    var id: String
    /// 画面に出す名前。分からなければ nil
    var name: String?
}

/// あるアプリが、今マイクと音の出力を使っているか
struct AppAudioUse: Equatable, Sendable {
    var app: MeetingApp
    var input = false
    var output = false
}

/// 会議の始まりと終わりの判断。時刻と起きたことを渡すと、何を出すか・止めるかを返す。
/// Core Audio も時計も呼ばないので、作った値の並びで確かめられる
struct MeetingDetection {
    /// マイクをこれだけ続けて使い、その間に音の出力も使っていたら、会議とみなす（秒）
    static let startAfter: TimeInterval = 5
    /// マイクが途切れても、これより短ければ続けて使っているとみなす。装置の切り替えなどで、一瞬だけ放すことがある
    static let blip: TimeInterval = 1
    /// マイクと音の出力の両方をこれだけ使わなければ、通話が終わったとみなす
    static let endAfter: TimeInterval = 10
    /// 終わったと知らせてから、録音を止めるまで
    static let countdown: TimeInterval = 60

    enum Recording: Equatable {
        case none
        /// オンラインの会議の、録音の準備をしている
        case preparing
        case online
        /// 対面の会議。準備中も含む。アプリの音は関係ないので、終わりを見ない
        case inPerson
    }

    enum Event {
        /// 音を使っているアプリが変わった。ここにないアプリは、何も使っていない
        case use([AppAudioUse])
        case recording(Recording)
        /// 音声入力の録音中か
        case dictating(Bool)
        /// 「聞かない」にしたアプリ
        case silenced(Set<String>)
        /// 始まりの知らせで「記録する」を押した
        case record
        /// 始まりの知らせを閉じた
        case dismiss
        /// 終わりの知らせで「続ける」を押した
        case keepRecording
        /// Mac がスリープから戻った
        case woke
        /// 前に返した next の時刻になった
        case tick
    }

    enum Notice: Equatable {
        case started(MeetingApp)
        /// at に録音を止める
        case ending(at: TimeInterval)
    }

    struct Decision: Equatable {
        /// 今出しておく知らせ。nil なら消す
        var notice: Notice?
        /// 録音を今止める
        var stops = false
        /// ほかに何も起きなければ、次に tick を渡す時刻。nil なら待つものはない
        var next: TimeInterval?
    }

    /// アプリが音を使い始めてから、マイクと出力の両方を endAfter だけ使わなくなるまで。
    /// プロセスの番号ではなくアプリで数えるので、落ちて開き直しても、番号が使い回されても、混ざらない
    private struct Call {
        var use: AppAudioUse
        /// マイクを使い始めた時刻
        var micSince: TimeInterval?
        /// マイクを放した時刻。使っている間は nil
        var micLostAt: TimeInterval?
        /// 音の出力を最後に使っていた時刻
        var outputAt: TimeInterval?
        /// 両方とも使わなくなった時刻
        var quietSince: TimeInterval?
        var isMeeting = false
        /// もう聞いたか、録音した。この通話では、もう聞かない
        var isSettled = false

        var isActive: Bool { use.input || use.output }

        /// 会議とみなす時刻。このまま使い続けたときのもの
        var meetingAt: TimeInterval? {
            guard !isMeeting, use.input, let micSince, let outputAt, outputAt >= micSince else { return nil }
            return micSince + MeetingDetection.startAfter
        }
    }

    /// 使い始めた順
    private var calls: [Call] = []
    private var recording = Recording.none
    private var isDictating = false
    private var silenced: Set<String> = []
    /// 始まりを知らせているアプリ
    private var asking: String?
    /// 録音している会議のアプリ。すべてが音を使わなくなったら、会議が終わったとみなす
    private var recorded: Set<String> = []
    /// 録音中に、recorded のどれも音を使わなくなった時刻
    private var quietSince: TimeInterval?
    private var endingAt: TimeInterval?
    /// 「続ける」を押した。recorded のどれかがまた音を使うまで、終わりを知らせない
    private var isKept = false

    mutating func handle(_ event: Event, at now: TimeInterval) -> Decision {
        // 前に呼ばれてから今までに過ぎた時刻を、先に片付ける
        updateCalls(now)
        apply(event, now)
        updateCalls(now)
        updateAsking()
        let stops = updateEnding(now)
        let notice = asking.flatMap { id in calls.first { $0.use.app.id == id } }.map { Notice.started($0.use.app) } ?? endingAt.map { .ending(at: $0) }
        return Decision(notice: notice, stops: stops, next: next)
    }

    private mutating func apply(_ event: Event, _ now: TimeInterval) {
        switch event {
        case .use(let uses): apply(uses, now)
        case .recording(let new): apply(new)
        case .dictating(let new): isDictating = new
        case .silenced(let new): silenced = new
        case .record:
            if let asking { recorded.insert(asking) }
            asking = nil
        case .dismiss: asking = nil
        case .keepRecording:
            guard endingAt != nil else { return }
            endingAt = nil
            isKept = true
        case .woke:
            // スリープの前後の時間をつながない。戻った直後は、アプリが音を使い直すのに時間がかかる
            for i in calls.indices {
                calls[i].micSince = calls[i].use.input ? now : nil
                calls[i].micLostAt = nil
                if calls[i].quietSince != nil { calls[i].quietSince = now }
            }
            if quietSince != nil { quietSince = now }
            endingAt = nil
        case .tick: break
        }
    }

    private mutating func apply(_ uses: [AppAudioUse], _ now: TimeInterval) {
        for use in uses where (use.input || use.output) && !calls.contains(where: { $0.use.app.id == use.app.id }) {
            calls.append(Call(use: AppAudioUse(app: use.app)))
        }
        for i in calls.indices {
            let old = calls[i].use
            let new = uses.first { $0.app.id == old.app.id } ?? AppAudioUse(app: old.app)
            calls[i].use = new
            if new.input, !old.input {
                let isBlip = calls[i].micLostAt.map { now - $0 <= Self.blip } ?? false
                if !isBlip { calls[i].micSince = now }
                calls[i].micLostAt = nil
            } else if !new.input, old.input {
                calls[i].micLostAt = now
            }
            if new.output { calls[i].outputAt = now }
            calls[i].quietSince = calls[i].isActive ? nil : calls[i].quietSince ?? now
        }
    }

    private mutating func apply(_ new: Recording) {
        guard new != recording else { return }
        let wasOnline = recording == .online || recording == .preparing
        // 「記録する」で決めたアプリは、準備から録音に移っても引き継ぐ
        if new == .none || new == .inPerson {
            if wasOnline { for i in calls.indices where recorded.contains(calls[i].use.app.id) { calls[i].isSettled = true } }
            recorded = []
        }
        recording = new
        (quietSince, endingAt, isKept) = (nil, nil, false)
    }

    private mutating func updateCalls(_ now: TimeInterval) {
        for i in calls.indices {
            if calls[i].use.output { calls[i].outputAt = now }
            if let at = calls[i].meetingAt, now >= at { calls[i].isMeeting = true }
            // 録音している会議のことは、止めた後にも聞かない
            if calls[i].isMeeting, recording == .online || recording == .preparing { calls[i].isSettled = true }
        }
        calls.removeAll { call in call.quietSince.map { now >= $0 + Self.endAfter } ?? false }
    }

    private mutating func updateAsking() {
        if recording != .none { asking = nil }
        if let id = asking, silenced.contains(id) || !calls.contains(where: { $0.use.app.id == id }) { asking = nil }
        guard asking == nil, recording == .none, !isDictating,
              let i = calls.firstIndex(where: { $0.isMeeting && !$0.isSettled && $0.isActive && !silenced.contains($0.use.app.id) }) else { return }
        asking = calls[i].use.app.id
        calls[i].isSettled = true
    }

    /// 録音を今止めるなら true
    private mutating func updateEnding(_ now: TimeInterval) -> Bool {
        guard recording == .online else { return false }
        // 録音中に別のアプリで会議が始まったら、そちらも終わるまで止めない
        recorded.formUnion(calls.filter { $0.isMeeting && $0.isActive }.map(\.use.app.id))
        // 「聞かない」にしたアプリは会議でないことがあるので、それだけを見て止めることはしない
        recorded.subtract(silenced)
        let isUsed = calls.contains { $0.isActive && recorded.contains($0.use.app.id) }
        guard !recorded.isEmpty, !isUsed else {
            (quietSince, endingAt, isKept) = (nil, nil, false)
            return false
        }
        let since = quietSince ?? now
        quietSince = since
        guard !isKept else { return false }
        if let endingAt {
            guard now >= endingAt else { return false }
            // 録音が止まったと伝わるまでに、もう一度止めない
            self.endingAt = nil
            isKept = true
            return true
        }
        if now >= since + Self.endAfter { endingAt = now + Self.countdown }
        return false
    }

    private var next: TimeInterval? {
        var times = calls.flatMap { [$0.meetingAt, $0.quietSince.map { $0 + Self.endAfter }] }
        if let endingAt { times.append(endingAt) } else if !isKept { times.append(quietSince.map { $0 + Self.endAfter }) }
        return times.compactMap { $0 }.min()
    }
}
