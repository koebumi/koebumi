import Combine
import Foundation

/// 議事録作りの状態。画面を移っても続くように、アプリに 1 つだけ置く
@MainActor
final class MinutesCoordinator: ObservableObject {
    static let shared = MinutesCoordinator()

    enum State: Equatable, Sendable {
        case writing
        case failed(String)
    }

    /// 作っている途中か、失敗した会議。終わったら消えて、MeetingStore に議事録が入る
    @Published private(set) var states: [UUID: State] = [:]
    /// 作っている間にメモか書き起こしが変わり、変わる前の中身で作った議事録が残っている会議。
    /// 変わったら 1 回だけ自動で作り直すので、ここに入るのは、作り直している間と、その間にまた変わったときと、作り直しに失敗したとき
    @Published private(set) var outdated: Set<UUID> = []

    /// 会議ごとに 1 つ。番号は、取り消した後に始めたものと取り違えないため
    private var jobs: [UUID: (number: Int, task: Task<Void, Never>)] = [:]
    private var lastNumber = 0
    private let store: MeetingStore
    private let dictionary: @MainActor () -> [DictionaryTerm]
    private let makeModel: @MainActor (AppSettings) -> MinutesModel?

    init(store: MeetingStore? = nil, dictionary: @escaping @MainActor () -> [DictionaryTerm] = { DictionaryStore.shared.entries.map(DictionaryTerm.init) },
         makeModel: @escaping @MainActor (AppSettings) -> MinutesModel? = { MinutesModels.make($0) }) {
        self.store = store ?? .shared
        self.dictionary = dictionary
        self.makeModel = makeModel
    }

    /// `--snapshot` とテストで、決まった状態を出すためのもの
    convenience init(preview states: [UUID: State], outdated: Set<UUID> = []) {
        self.init(store: MeetingStore(preview: []), dictionary: { [] }, makeModel: { _ in nil })
        self.states = states
        self.outdated = outdated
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
        jobs[id] = (number, Task { await self.run(id, number: number, kind: meeting.kind, model: model) })
    }

    /// 作るのをやめる。前に作った議事録があれば、そのまま残る
    func cancel(_ id: UUID) {
        jobs.removeValue(forKey: id)?.task.cancel()
        if states[id] == .writing { states[id] = nil }
    }

    private func run(_ id: UUID, number: Int, kind: Meeting.Kind, model: MinutesModel) async {
        // 取り消した後に別の仕事が始まっていたら、状態も議事録も触らない
        func isCurrent() -> Bool { jobs[id]?.number == number && !Task.isCancelled }
        /// 作っている間に会議を消されていたら、議事録を保存しない（保存すると、消した会議の中身がまたできる）
        func input() -> MinutesInput? {
            guard store.meeting(id) != nil else { return nil }
            let content = store.content(id)
            return MinutesInput(kind: kind, utterances: content.utterances, notes: content.notes, dictionary: dictionary())
        }
        func finish(_ state: State?) {
            guard jobs[id]?.number == number else { return }
            jobs[id] = nil
            states[id] = state
        }

        guard var current = input() else { return finish(nil) }
        for attempt in 0..<2 {
            do {
                let result = try await MinutesWriter(model: model).write(current)
                guard isCurrent() else { return }
                guard let latest = input() else {
                    outdated.remove(id)
                    return finish(nil)
                }
                store.saveMinutes(result.minutes, for: id)
                // 会議が終わった直後は、メモを書き足していることが多い。できた分を見せたうえで、新しいメモで作り直す。
                // 書き続けている間ずっと作り直すと、利用枠や料金がかさむので 1 回まで
                guard latest.notes != current.notes || latest.utterances != current.utterances else {
                    outdated.remove(id)
                    return finish(nil)
                }
                outdated.insert(id)
                if attempt == 1 { return finish(nil) }
                current = latest
            } catch {
                guard isCurrent() else { return }
                // 作り直しに失敗しても、1 回目の議事録は使える。失敗とは出さず、古いことだけを知らせる
                return finish(attempt == 0 ? .failed(Self.explain(error, model: model.name)) : nil)
            }
        }
    }

    /// 失敗の理由を、次に何をすればよいかが分かる文にする
    static func explain(_ error: Error, model: String) -> String {
        switch error {
        case LLMError.missingKey(let name):
            return t("\(name) の API キーがありません。議事録に使う AI の設定で、キーを入れてください",
                     "There is no \(name) API key. Enter it in the settings for the AI that writes minutes")
        case LLMError.http(let status, let message):
            switch status {
            case 401, 403:
                return t("\(model) に API キーを断られました。議事録に使う AI の設定で、キーを確かめてください", "\(model) rejected the API key. Check it in the settings for the AI that writes minutes") + " (\(status))"
            case 402 where !message.isEmpty, 429 where message.lowercased().contains("quota") || message.lowercased().contains("billing"):
                return t("\(model) の残高か利用枠がなくなっています。サービスの支払いの画面を確かめるか、別の AI を選んでください",
                         "Your balance or quota for \(model) has run out. Check billing with the service, or choose another AI")
            case 429:
                return t("\(model) の利用上限に達しました。数分待ってから、もう一度作ってください", "\(model) is rate-limiting requests. Wait a few minutes, then try again")
            case 404:
                return t("\(model) が見つかりません。議事録に使う AI の設定で、モデルの名前と接続先を確かめてください",
                         "\(model) was not found. Check the model name and base URL in the settings for the AI that writes minutes")
            case 500...:
                return t("\(model) のサービスで問題が起きています。しばらく待ってから、もう一度作ってください", "\(model) is having problems. Wait a while, then try again") + " (\(status))"
            default:
                return t("\(model) がエラーを返しました。設定を確かめるか、別の AI を選んでください", "\(model) returned an error. Check the settings or choose another AI") + " (\(status)): " + message.prefix(200)
            }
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
