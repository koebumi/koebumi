import Combine
import Foundation

/// 議事録作りの状態。画面を移っても続くように、アプリに 1 つだけ置く
@MainActor
final class MinutesCoordinator: ObservableObject {
    static let shared = MinutesCoordinator(settings: .shared)

    enum State: Equatable, Sendable {
        case writing
        case failed(String)
    }

    /// 作っている途中か、失敗した会議。終わったら消えて、MeetingStore に議事録が入る
    @Published private(set) var states: [UUID: State] = [:]

    private struct Job {
        /// 取り消した後に始めたものと取り違えないための番号
        var number: Int
        /// 会議の文の送り先（MinutesModels.destination）
        var destination: String?
        /// メモか書き起こしが変わったので、自動で作り直している。1 回目の議事録は、もう保存してある
        var isRewriting = false
        var task: Task<Void, Never>
    }

    /// 会議ごとに 1 つ
    private var jobs: [UUID: Job] = [:]
    private var lastNumber = 0
    /// 長い会議で書けた部分。失敗か取り消しの後にもう一度作るとき、続きから送る
    private var progress: [UUID: MinutesProgress] = [:]
    private var watching: Set<AnyCancellable> = []
    private let store: MeetingStore
    /// 今の設定。nil なら、作り始めたときの設定を使い続ける
    private let settingsStore: SettingsStore?
    private let dictionary: @MainActor () -> [DictionaryTerm]
    private let makeModel: @MainActor (AppSettings) -> MinutesModel?

    init(store: MeetingStore? = nil, settings: SettingsStore? = nil, dictionary: @escaping @MainActor () -> [DictionaryTerm] = { DictionaryStore.shared.entries.map(DictionaryTerm.init) },
         makeModel: @escaping @MainActor (AppSettings) -> MinutesModel? = { MinutesModels.make($0) }) {
        self.store = store ?? .shared
        self.dictionary = dictionary
        self.makeModel = makeModel
        settingsStore = settings
        // 変える前の値が残っているうちに届くので、届いた値で比べる
        settings?.$settings.sink { [weak self] in self?.stopJobs(notSentTo: MinutesModels.destination($0)) }.store(in: &watching)
        settings?.minutesKeyChanged.sink { [weak self] in self?.stopJobsAfterKeyChange() }.store(in: &watching)
        self.store.$meetings.sink { [weak self] meetings in
            guard let self, !progress.isEmpty else { return }
            let known = Set(meetings.map(\.id))
            progress = progress.filter { known.contains($0.key) }
        }.store(in: &watching)
    }

    /// `--snapshot` とテストで、決まった状態を出すためのもの
    convenience init(preview states: [UUID: State]) {
        self.init(store: MeetingStore(preview: []), dictionary: { [] }, makeModel: { _ in nil })
        self.states = states
    }

    /// 議事録に使える AI を選んであるか。選ぶまでは、会議の文をどこにも送らない
    static func isReady(_ settings: AppSettings) -> Bool {
        switch settings.minutesProvider {
        case nil, .some(.none), .appleOnDevice: return false
        case .claude, .claudeCode, .codex, .openAICompatible: return true
        }
    }

    nonisolated static var appleUnusable: String {
        t("Apple オンデバイスは、決まったことの多くが抜けるため、議事録には使えません。別の AI を選んでください",
          "Apple on-device misses too many decisions to write minutes. Choose another AI")
    }

    /// 書き起こしが終わったときに呼ぶ。AI を選んでいなければ何もしない
    func writeAfterMeeting(_ id: UUID, settings: AppSettings) {
        if Self.isReady(settings) { write(id, settings: settings) }
    }

    /// 議事録を作る。もうあれば作り直す。作っている途中なら、それを続ける
    func write(_ id: UUID, settings: AppSettings) {
        guard jobs[id] == nil, let meeting = store.meeting(id) else { return }
        guard Self.isReady(settings), let model = makeModel(settings) else {
            states[id] = .failed(settings.minutesProvider == .appleOnDevice ? Self.appleUnusable : t("議事録に使う AI が選ばれていません。AI を選んでから、もう一度作ってください", "No AI is chosen for minutes. Choose one, then try again"))
            return
        }
        lastNumber += 1
        let number = lastNumber
        states[id] = .writing
        jobs[id] = Job(number: number, destination: MinutesModels.destination(settings),
                       task: Task { await self.run(id, number: number, kind: meeting.kind, settings: settings, model: model) })
    }

    /// 送り先を変えたら、前の送り先にこれ以上送らない。モデルだけを変えたときは、そのまま続ける
    private func stopJobs(notSentTo destination: String?) {
        for (id, job) in jobs where job.destination != destination {
            cancel(id)
            progress[id] = nil
            // 1 回目の議事録があるときと、議事録を作らない設定にしたときは、理由を出すまでもない
            guard !job.isRewriting, destination != nil else { continue }
            states[id] = .failed(t("議事録に使う AI か接続先を変えたので、作るのをやめました。今の設定でよければ、もう一度作ってください",
                                   "Stopped because you changed the AI or address used for minutes. If the current settings are right, write them again"))
        }
    }

    /// キーを消したか変えたら、前のキーでこれ以上送らない。送り先は同じなので、書けた部分は残し、次は続きから送る
    private func stopJobsAfterKeyChange() {
        for (id, job) in jobs {
            cancel(id)
            guard !job.isRewriting else { continue }
            states[id] = .failed(t("議事録に使う API キーが変わったので、作るのをやめました。キーを確かめてから、もう一度作ってください",
                                   "Stopped because the API key used for minutes changed. Check the key, then write them again"))
        }
    }

    /// 作るのをやめる。前に作った議事録があれば、そのまま残る
    func cancel(_ id: UUID) {
        jobs.removeValue(forKey: id)?.task.cancel()
        if states[id] == .writing { states[id] = nil }
    }

    private func run(_ id: UUID, number: Int, kind: Meeting.Kind, settings: AppSettings, model: MinutesModel) async {
        // 取り消した後に別の仕事が始まっていたら、状態も議事録も触らない
        func isCurrent() -> Bool { jobs[id]?.number == number && !Task.isCancelled }
        /// 作っている間に会議を消されていたら、議事録を保存しない（保存すると、消した会議の中身がまたできる）
        func content() -> MeetingContent? { store.meeting(id) == nil ? nil : store.content(id) }
        func finish(_ state: State?) {
            guard jobs[id]?.number == number else { return }
            jobs[id] = nil
            states[id] = state
        }

        guard var current = content() else { return finish(nil) }
        var model = model
        for attempt in 0..<2 {
            do {
                let written = progress[id] ?? MinutesProgress()
                progress[id] = written
                let input = MinutesInput(kind: kind, utterances: current.utterances, notes: current.notes, dictionary: dictionary())
                var minutes = try await MinutesWriter(model: model, progress: written).write(input).minutes
                guard isCurrent() else { return }
                progress[id] = nil
                guard let latest = content() else { return finish(nil) }
                minutes.material = current.material
                store.saveMinutes(minutes, for: id)
                // 会議が終わった直後は、メモを書き足していることが多い。できた分を見せたうえで、新しいメモで作り直す。
                // 書き続けている間ずっと作り直すと、利用枠や料金がかさむので 1 回まで
                guard attempt == 0, latest.material != minutes.material else { return finish(nil) }
                // 作っている間に変えた設定（モデルやキー）で作り直す。送り先が変わっていれば、ここに来る前に取り消してある
                let settings = settingsStore?.settings ?? settings
                guard Self.isReady(settings), let new = makeModel(settings) else { return finish(nil) }
                (model, current) = (new, latest)
                jobs[id]?.isRewriting = true
            } catch {
                guard isCurrent() else { return }
                // 作り直しに失敗しても、1 回目の議事録は使える。失敗とは出さず、古いことだけを知らせる
                return finish(attempt == 0 ? .failed(Self.explain(error, model: model.name)) : nil)
            }
        }
    }

    /// 残高切れと、時間がたてば使える上限を、別の文にする
    private static func explain(_ limited: MinutesRateLimited, model: String) -> String {
        if limited.isOutOfQuota {
            return t("\(model) の残高か利用枠がなくなっています。サービスの支払いの画面を確かめるか、別の AI を選んでください",
                     "Your balance or quota for \(model) has run out. Check billing with the service, or choose another AI")
        }
        guard let seconds = limited.retryAfter, seconds >= 60 else {
            return t("\(model) の利用上限に達しました。数分待ってから、もう一度作ってください", "\(model) is rate-limiting requests. Wait a few minutes, then try again")
        }
        let minutes = Int((seconds / 60).rounded(.up)), hours = Int((seconds / 3_600).rounded(.up))
        return minutes < 90
            ? t("\(model) の利用上限に達しました。あと約 \(minutes) 分で使えます。その後で作り直すか、別の AI を選んでください", "You reached the usage limit for \(model). It resets in about \(minutes) minutes. Try again then, or choose another AI")
            : t("\(model) の利用上限に達しました。あと約 \(hours) 時間で使えます。その後で作り直すか、別の AI を選んでください", "You reached the usage limit for \(model). It resets in about \(hours) hours. Try again then, or choose another AI")
    }

    /// 失敗の理由を、次に何をすればよいかが分かる文にする
    static func explain(_ error: Error, model: String) -> String {
        switch error {
        case LLMError.missingKey(let name):
            return t("\(name) の API キーがありません。議事録に使う AI の設定で、キーを入れてください",
                     "There is no \(name) API key. Enter it in the settings for the AI that writes minutes")
        case let limited as MinutesRateLimited: return explain(limited, model: model)
        case LLMError.http(429, let message): return explain(MinutesRateLimited(message: message), model: model)
        case LLMError.http(let status, let message):
            // 残高切れを 400（Anthropic）や 403（OpenRouter の「Key limit exceeded」）で返すサービスもある
            let isOutOfQuota = status == 402 || [400, 403].contains(status) && MinutesRateLimited.mentionsBalance(message) || status == 403 && message.lowercased().contains("limit")
            switch status {
            case _ where isOutOfQuota: return explain(MinutesRateLimited(message: message, codes: ["insufficient_balance"]), model: model)
            case 401, 403:
                return t("\(model) に API キーを断られました。議事録に使う AI の設定で、キーを確かめてください", "\(model) rejected the API key. Check it in the settings for the AI that writes minutes") + " (\(status))"
            case 404:
                return t("\(model) が見つかりません。議事録に使う AI の設定で、モデルの名前と接続先を確かめてください",
                         "\(model) was not found. Check the model name and base URL in the settings for the AI that writes minutes")
            case 500...:
                return t("\(model) のサービスで問題が起きています。しばらく待ってから、もう一度作ってください", "\(model) is having problems. Wait a while, then try again") + " (\(status))"
            default:
                return t("\(model) がエラーを返しました。設定を確かめるか、別の AI を選んでください", "\(model) returned an error. Check the settings or choose another AI") + " (\(status)): " + message.prefix(200)
            }
        case LLMError.unavailable(let reason) where [CodexAppServer.timedOut, ClaudeCodeEngine.timedOut].contains { reason == $0(false).localizedDescription || reason == $0(true).localizedDescription }:
            return reason + t("。少し待ってからもう一度作るか、別の AI を選んでください", ". Wait a moment and try again, or choose another AI")
        case LLMError.contextTooLong:
            return t("会議が長すぎて、\(model) では議事録を作れません。別の AI を選んでください", "The meeting is too long for \(model). Choose another AI")
        case LLMError.refused:
            return t("\(model) がこの会議の内容の処理を断りました。別の AI を選んでください", "\(model) declined to process this meeting. Choose another AI")
        case let error as URLError:
            switch error.code {
            case .notConnectedToInternet, .networkConnectionLost, .dataNotAllowed:
                return t("インターネットにつながっていません。つながってから、もう一度作ってください", "You're offline. Connect to the internet, then try again")
            case .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed:
                return t("\(model) につながりません。インターネットの接続と、接続先を確かめてください（Ollama などは、起動しているかも）",
                         "Can't connect to \(model). Check your internet connection and the base URL (and that Ollama or similar is running)")
            default: return error.localizedDescription
            }
        default:
            return error.localizedDescription
        }
    }
}
