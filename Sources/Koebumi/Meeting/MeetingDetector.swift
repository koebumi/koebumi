import AppKit
import Combine

/// 会議の始まりと終わりに気付いて、知らせを出し、終わったら録音を止める。判断は MeetingDetection、音の見張りは AudioUseMonitor が行う。
/// 設定で切っている間は、何も見張らない
@MainActor
final class MeetingDetector: ObservableObject {
    enum Notice: Equatable {
        case started(MeetingApp)
        /// この時刻に録音を止める
        case ending(Date)
    }

    /// テストで差し替えるもの
    struct Dependencies {
        var makeMonitor: @MainActor (@escaping @Sendable ([AppAudioUse]) -> Void) -> any AudioUseMonitoring = { AudioUseMonitor(onChange: $0) }
        /// Mac がスリープしている間は進まない時計
        var now: @MainActor () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
        /// 止める直前の読み直しを待つ時間（秒）。AudioUseMonitor は 2 秒まで試し直すので、それより長くする
        var checkLimit: TimeInterval = 3
    }

    /// 今出しておく知らせ
    @Published private(set) var notice: Notice?

    private let controller: MeetingController
    private let settings: SettingsStore
    private let dependencies: Dependencies
    /// 切っている間は nil
    private var detection: MeetingDetection?
    private var shown: MeetingDetection.Notice?
    private var monitor: (any AudioUseMonitoring)?
    /// 見張り直した後に、前の見張りから届いたものを使わない
    private var monitorToken = UUID()
    /// 待っている読み直し。1 回ごとに変える
    private var checkID: UUID?
    private var timer: Task<Void, Never>?
    private var wake: NSObjectProtocol?
    private var recording = MeetingDetection.Recording.none
    private var isDictating = false
    private var silenced: Set<String> = []
    private var cancellables: Set<AnyCancellable> = []

    init(controller: MeetingController, settings: SettingsStore, dictation: Published<DictationController.Phase>.Publisher, _ dependencies: Dependencies = Dependencies()) {
        self.controller = controller
        self.settings = settings
        self.dependencies = dependencies
        // どれも変わったその場で受け取る。receive(on: RunLoop.main) を挟むと、メニューを開いている間は届かない
        controller.$phase.removeDuplicates().sink { [weak self] in self?.recordingChanged($0) }.store(in: &cancellables)
        dictation.map { $0 == .recording || $0 == .processing }.removeDuplicates().sink { [weak self] in
            self?.isDictating = $0
            self?.send(.dictating($0))
        }.store(in: &cancellables)
        settings.$settings.map(\.silencedMeetingApps).removeDuplicates().sink { [weak self] in
            self?.silenced = Set($0.keys)
            self?.send(.silenced(Set($0.keys)))
        }.store(in: &cancellables)
        settings.$settings.map(\.detectMeetings).removeDuplicates().sink { [weak self] in self?.setEnabled($0) }.store(in: &cancellables)
    }

    // MARK: 知らせのボタン

    /// オンラインの会議として録音を始める。始められなければ、メニューから始めたときと同じように、議事録の画面に理由が出る
    func record() {
        guard case .started = notice else { return }
        send(.record)
        controller.start(.online)
    }

    var isEnding: Bool { if case .ending = notice { true } else { false } }

    func dismiss() { send(.dismiss) }

    /// このアプリでは、もう聞かない
    func silence(_ app: MeetingApp) { settings.settings.silencedMeetingApps[app.id] = app.name ?? "" }

    func turnOff() { settings.settings.detectMeetings = false }

    func keepRecording() { send(.keepRecording) }

    func stopNow() {
        guard isEnding else { return }
        controller.stop()
    }

    // MARK: 判断に渡す

    private func recordingChanged(_ phase: MeetingController.Phase) {
        let isOnline = controller.kind != .inPerson
        switch phase {
        case .idle: recording = .none
        case .starting: recording = isOnline ? .preparing : .inPerson
        case .recording: recording = isOnline ? .online : .inPerson
        }
        send(.recording(recording))
    }

    private func setEnabled(_ isEnabled: Bool) {
        guard isEnabled != (detection != nil) else { return }
        monitorToken = UUID()
        checkID = nil
        guard isEnabled else {
            detection = nil
            monitor?.stop()
            monitor = nil
            timer?.cancel()
            timer = nil
            if let wake { NSWorkspace.shared.notificationCenter.removeObserver(wake) }
            wake = nil
            shown = nil
            notice = nil
            return
        }
        detection = MeetingDetection()
        send(.recording(recording))
        send(.dictating(isDictating))
        send(.silenced(silenced))
        wake = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.send(.woke) }
        }
        let token = monitorToken
        monitor = dependencies.makeMonitor { [weak self] uses in
            // 届いた順に渡す（Task では順番が入れ替わることがある）
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.monitorToken == token else { return }
                    self.send(.use(uses))
                }
            }
        }
        monitor?.start()
    }

    func send(_ event: MeetingDetection.Event) {
        let now = dependencies.now()
        guard let decision = detection?.handle(event, at: now) else { return }
        timer?.cancel()
        timer = decision.next.map { next in
            Task { [weak self] in
                // 早く起きて同じ時刻をすぐ待ち直すことがないように、少しだけ余分に待つ
                try? await Task.sleep(for: .seconds(max(0, next - now) + 0.01))
                if !Task.isCancelled { self?.send(.tick) }
            }
        }
        if shown != decision.notice {
            shown = decision.notice
            switch decision.notice {
            case .started(let app): notice = .started(app)
            case .ending(let at): notice = .ending(Date().addingTimeInterval(at - now))
            case nil: notice = nil
            }
        }
        if decision.needsCheck { checkBeforeStopping() }
        // 止めると、録音が止まったことがこの場で send に届くので、最後に行う
        if decision.stops {
            controller.stop(because: t("会議が終わったようなので、録音を止めました。", "Recording stopped because the meeting seems to be over."))
        }
    }

    /// 知らせが届かず、古い値のままのことがあるので、止める前に読み直す。待つ間も録音は続く
    private func checkBeforeStopping() {
        let id = UUID()
        checkID = id
        monitor?.check { [weak self] uses in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.finishCheck(id, uses) } }
        }
        Task { [weak self, limit = dependencies.checkLimit] in
            // スリープしている間は数えない
            try? await Task.sleep(for: .seconds(limit), clock: .suspending)
            self?.finishCheck(id, nil)
        }
    }

    /// 先に来たほうだけを使う。遅れて届いた返事は、もう古いので捨てる
    private func finishCheck(_ id: UUID, _ uses: [AppAudioUse]?) {
        guard checkID == id else { return }
        checkID = nil
        send(.checked(uses))
    }
}
