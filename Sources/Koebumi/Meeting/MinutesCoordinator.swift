import Combine
import Foundation

/// 議事録作りの状態。画面を移っても続くように、アプリに 1 つだけ置く。
/// 骨組み: まだ書かない
@MainActor
final class MinutesCoordinator: ObservableObject {
    static let shared = MinutesCoordinator()

    enum State: Equatable, Sendable {
        case writing
        case failed(String)
    }

    /// 作っている途中か、失敗した会議。終わったら消えて、MeetingStore に議事録が入る
    @Published private(set) var states: [UUID: State] = [:]

    init() {}

    /// `--snapshot` とテストで、決まった状態を出すためのもの
    init(preview states: [UUID: State]) { self.states = states }

    /// 議事録に使う AI を選んであるか。選ぶまでは、会議の文をどこにも送らない
    static func isReady(_ settings: AppSettings) -> Bool { settings.minutesProvider.map { $0 != .none } ?? false }

    /// 書き起こしが終わったときに呼ぶ。AI を選んでいなければ何もしない
    func writeAfterMeeting(_ id: UUID, settings: AppSettings) {
        if Self.isReady(settings) { write(id, settings: settings) }
    }

    /// 議事録を作る。もうあれば作り直す
    func write(_ id: UUID, settings: AppSettings) {}

    func cancel(_ id: UUID) {}
}
