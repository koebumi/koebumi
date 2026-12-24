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
/// Core Audio も時計も呼ばないので、作った値の並びで確かめられる。
/// 録音を誤って止めると、会議の残りは戻らない。止め忘れは後で消せるので、迷ったら止めない
struct MeetingDetection {
    /// マイクと音の出力を、同時にこれだけ続けて使ったら、会議とみなす（秒）。
    /// 0.5 秒の音を鳴らすだけでも、出力を使っていると見える時間は 2.7 秒ある（NSSound と AVAudioPlayer での実測）
    static let startAfter: TimeInterval = 5
    /// マイクか出力が途切れても、これより短ければ続けて使っているとみなす。装置の切り替えなどで、一瞬だけ放すことがある
    static let blip: TimeInterval = 1
    /// マイクと音の出力の両方をこれだけ使わなければ、通話が終わったとみなす
    static let endAfter: TimeInterval = 10
    /// 終わったと知らせてから、録音を止めるまで
    static let countdown: TimeInterval = 60
    /// 始まりを知らせているアプリがマイクを放してから、知らせを消すまで
    static let askingAfterMic: TimeInterval = 30
    /// マイクをこれだけ使わなければ、前の会議は終わったとみなす。ブラウザは、会議を抜けた後も動画などで鳴り続けることがある
    static let forgetAfterMic: TimeInterval = 600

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
        /// needsCheck に応えて、止める直前に読み直した結果。読めなければ nil
        case checked([AppAudioUse]?)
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
        /// 止める時刻になった。音の状態を 1 回読み直して、checked で渡す
        var needsCheck = false
        /// 録音を今止める
        var stops = false
        /// ほかに何も起きなければ、次に tick を渡す時刻。nil なら待つものはない
        var next: TimeInterval?
    }

    /// マイクか出力の片方を、続けて使っている時間
    private struct Run {
        var isOn = false
        /// 続けて使い始めた時刻。短い途切れでは変わらない
        var since: TimeInterval?
        /// 放した時刻。まだ使っていなければ、見始めた時刻
        var lostAt: TimeInterval

        mutating func set(_ new: Bool, _ now: TimeInterval) {
            if new, !isOn, since == nil || now - lostAt > MeetingDetection.blip { since = now }
            if !new, isOn { lostAt = now }
            isOn = new
        }

        /// スリープの前後の時間をつながない
        mutating func woke(_ now: TimeInterval) { since = isOn ? now : nil }
    }

    /// アプリが音を使い始めてから、マイクと出力の両方を endAfter だけ使わなくなるまで。
    /// プロセスの番号ではなくアプリで数えるので、落ちて開き直しても、番号が使い回されても、混ざらない
    private struct Call {
        let app: MeetingApp
        var input: Run
        var output: Run
        /// 両方とも使わなくなった時刻
        var quietSince: TimeInterval?
        var isMeeting = false
        /// 始まりを聞いてよい。マイクを放してしばらくしたら、また条件を満たすまで聞かない
        var canAsk = false
        /// もう答えたか、録音した。この会議では、もう聞かない
        var isSettled = false

        init(_ app: MeetingApp, _ now: TimeInterval) {
            self.app = app
            input = Run(lostAt: now)
            output = Run(lostAt: now)
        }

        var isActive: Bool { input.isOn || output.isOn }

        /// 会議とみなす時刻。このまま使い続けたときのもの。floor より前の時間は数えない
        func meetingAt(after floor: TimeInterval = -.infinity) -> TimeInterval? {
            guard input.isOn, output.isOn, let a = input.since, let b = output.since else { return nil }
            return max(a, b, floor) + MeetingDetection.startAfter
        }
    }

    /// 使い始めた順
    private var calls: [Call] = []
    private var recording = Recording.none
    private var isDictating = false
    private var silenced: Set<String> = []
    /// 始まりを知らせているアプリ
    private var asking: String?
    /// 録音している会議のアプリ。すべてが音を使わなくなったら、会議が終わったかもしれない
    private(set) var recorded: Set<String> = []
    /// recorded のすべてが音を使わなくなった。どれかがまた使ったら false に戻る
    private var isOver = false
    /// 録音中に音を使ったアプリ。どれかが本当の会議かもしれないので、使っている間は止めない。
    /// 相手が黙って音が長く途切れることがあるので、録音が終わるまで外さない。
    /// recorded がすべて静かになった後に、音の出力だけを使ったアプリは、会議の後に流した音楽や動画とみなして入れない
    private var holding: Set<String> = []
    /// isOver で、holding も音を使わなくなった時刻
    private var quietSince: TimeInterval?
    private var endingAt: TimeInterval?
    /// 止める直前の読み直しを待っている
    private var isChecking = false
    /// 「続ける」を押した時刻。その後の使い方だけで、どれかのアプリが会議とみなされるまで、終わりを知らせない
    private var keptAt: TimeInterval?

    mutating func handle(_ event: Event, at now: TimeInterval) -> Decision {
        // 前に呼ばれてから今までに過ぎた時刻を、先に片付ける
        updateCalls(now)
        apply(event, now)
        updateCalls(now)
        updateAsking()
        var decision = Decision()
        updateEnding(now)
        if let endingAt, now >= endingAt {
            if case .checked = event {
                decision.stops = true
                (self.endingAt, isChecking) = (nil, false)
                // 録音が止まったと伝わるまでに、もう一度止めない
                keptAt = now
            } else if !isChecking {
                decision.needsCheck = true
                isChecking = true
            }
        }
        decision.notice = asking.flatMap { id in calls.first { $0.app.id == id } }.map { .started($0.app) } ?? endingAt.map { .ending(at: $0) }
        decision.next = next(now)
        return decision
    }

    private mutating func apply(_ event: Event, _ now: TimeInterval) {
        switch event {
        case .use(let uses), .checked(let uses?): apply(uses, now)
        case .checked(nil):
            // 今の状態が分からないまま止めない。知らせが何度も出直さないように、「続ける」と同じ扱いにする
            if isChecking { keep(now) }
        case .recording(let new): apply(new)
        case .dictating(let new): isDictating = new
        case .silenced(let new):
            silenced = new
        case .record:
            if let asking { recorded.insert(asking) }
            asking = nil
            // この Mac の音をまとめて録るので、同時に続いているほかの会議のことも聞かない
            for i in calls.indices where calls[i].isMeeting { calls[i].isSettled = true }
        case .dismiss:
            for i in calls.indices where calls[i].app.id == asking { calls[i].isSettled = true }
            asking = nil
        case .keepRecording:
            if endingAt != nil { keep(now) }
        case .woke:
            // 戻った直後は、アプリが音を使い直すのに時間がかかる
            for i in calls.indices {
                calls[i].input.woke(now)
                calls[i].output.woke(now)
                if calls[i].quietSince != nil { calls[i].quietSince = now }
            }
            restartQuiet(now)
        case .tick: break
        }
    }

    /// 改めて会議とみなせるまで、終わりを知らせない
    private mutating func keep(_ now: TimeInterval) {
        (endingAt, isChecking) = (nil, false)
        keptAt = now
    }

    private mutating func restartQuiet(_ now: TimeInterval) {
        if quietSince != nil { quietSince = now }
        (endingAt, isChecking) = (nil, false)
    }

    private mutating func apply(_ uses: [AppAudioUse], _ now: TimeInterval) {
        for use in uses where (use.input || use.output) && !calls.contains(where: { $0.app.id == use.app.id }) {
            calls.append(Call(use.app, now))
        }
        for i in calls.indices {
            let use = uses.first { $0.app.id == calls[i].app.id }
            calls[i].input.set(use?.input ?? false, now)
            calls[i].output.set(use?.output ?? false, now)
            calls[i].quietSince = calls[i].isActive ? nil : calls[i].quietSince ?? now
        }
    }

    private mutating func apply(_ new: Recording) {
        guard new != recording else { return }
        let wasOnline = recording == .online || recording == .preparing
        // 「記録する」で決めたアプリは、準備から録音に移っても引き継ぐ
        if new == .none || new == .inPerson {
            if wasOnline { for i in calls.indices where recorded.contains(calls[i].app.id) { calls[i].isSettled = true } }
            (recorded, holding, isOver) = ([], [], false)
        }
        recording = new
        forgetEnding()
        keptAt = nil
    }

    private mutating func forgetEnding() { (quietSince, endingAt, isChecking) = (nil, nil, false) }

    private mutating func updateCalls(_ now: TimeInterval) {
        for i in calls.indices {
            if let at = calls[i].meetingAt(), now >= at { (calls[i].isMeeting, calls[i].canAsk) = (true, true) }
            // 「聞かない」にしたアプリは、終わりを見るきっかけにしない
            if let keptAt, !silenced.contains(calls[i].app.id), let at = calls[i].meetingAt(after: keptAt), now >= at { self.keptAt = nil }
            // 録音している会議のことは、止めた後にも聞かない
            if calls[i].isMeeting, recording == .online || recording == .preparing { calls[i].isSettled = true }
            if !calls[i].input.isOn {
                if now >= calls[i].input.lostAt + Self.askingAfterMic { calls[i].canAsk = false }
                if now >= calls[i].input.lostAt + Self.forgetAfterMic { (calls[i].isMeeting, calls[i].isSettled) = (false, false) }
            }
        }
        calls.removeAll { call in call.quietSince.map { now >= $0 + Self.endAfter } ?? false }
    }

    private mutating func updateAsking() {
        func canAsk(_ call: Call) -> Bool { call.canAsk && !call.isSettled && !silenced.contains(call.app.id) }
        if recording != .none {
            // 知らせを見て、自分で録音を始めた
            for i in calls.indices where calls[i].app.id == asking { calls[i].isSettled = true }
            asking = nil
        }
        if let id = asking, !calls.contains(where: { $0.app.id == id && canAsk($0) }) { asking = nil }
        guard asking == nil, recording == .none, !isDictating else { return }
        asking = calls.first { canAsk($0) && $0.isActive }?.app.id
    }

    private mutating func updateEnding(_ now: TimeInterval) {
        guard recording == .online || recording == .preparing else { return }
        // 録音中に別のアプリで会議が始まったら、そちらも終わるまで止めない
        if recording == .online { recorded.formUnion(calls.filter { $0.isMeeting && $0.isActive }.map(\.app.id)) }
        // 「聞かない」にしたアプリは会議でないことがあるので、それをきっかけに止めることはしない
        recorded.subtract(silenced)
        let active = calls.filter(\.isActive), wasOver = isOver
        isOver = !recorded.isEmpty && !active.contains { recorded.contains($0.app.id) }
        if !isOver {
            holding.formUnion(active.map(\.app.id))
        } else if !wasOver {
            // 同時に変わったものや、途切れている間のものも含める（calls には、静かになって 10 秒までのアプリが残っている）
            holding.formUnion(calls.map(\.app.id))
        } else {
            holding.formUnion(active.filter(\.input.isOn).map(\.app.id))
        }
        guard recording == .online, isOver, !active.contains(where: { holding.contains($0.app.id) }) else { return forgetEnding() }
        let since = quietSince ?? now
        quietSince = since
        if keptAt == nil, endingAt == nil, now >= since + Self.endAfter { endingAt = now + Self.countdown }
    }

    private func next(_ now: TimeInterval) -> TimeInterval? {
        var times: [TimeInterval?] = []
        for call in calls {
            if !call.isMeeting || !call.canAsk { times.append(call.meetingAt()) }
            if let keptAt, !silenced.contains(call.app.id) { times.append(call.meetingAt(after: keptAt)) }
            times.append(call.quietSince.map { $0 + Self.endAfter })
            if !call.input.isOn {
                if call.canAsk { times.append(call.input.lostAt + Self.askingAfterMic) }
                if call.isMeeting || call.isSettled { times.append(call.input.lostAt + Self.forgetAfterMic) }
            }
        }
        if let endingAt { times.append(isChecking ? nil : endingAt) } else if keptAt == nil { times.append(quietSince.map { $0 + Self.endAfter }) }
        return times.compactMap { $0 }.min()
    }
}
