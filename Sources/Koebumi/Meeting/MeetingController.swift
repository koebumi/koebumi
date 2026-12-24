import Combine
import Foundation

/// 会議の録音と書き起こし。画面を移っても続くように、アプリに 1 つだけ置く。
/// 骨組み: まだ録音しない
@MainActor
final class MeetingController: ObservableObject {
    static let shared = MeetingController()

    enum Phase: Equatable, Sendable {
        case idle
        /// 録音の許可を待っているか、録音の準備をしている
        case starting
        case recording
    }

    /// 録音中に知らせること。録音は続いている
    enum Warning: Equatable, Sendable {
        /// マイクの音が届かない
        case noMicrophone
        /// この Mac の音が届かない。システム音声の録音が許可されていないか、まだ誰も話していない
        case noSystemAudio
        /// ディスクの空きが少ない
        case lowDisk
        /// 書き起こせない理由（モデルがない、サービスにつながらないなど）。録音は残るので、後で書き起こせる
        case transcription(String)
    }

    /// 音の大きさ（0...1）。1 秒に何度も変わるので、ほかの表示を描き直さないように分けてある
    @MainActor
    final class Levels: ObservableObject {
        @Published var me: Float = 0
        @Published var others: Float = 0
    }

    @Published private(set) var phase: Phase = .idle
    /// 録音している会議。止めたら nil
    @Published private(set) var meetingID: UUID?
    /// 録音を始めた時刻。経過時間はここから数える
    @Published private(set) var startedAt: Date?
    @Published private(set) var warnings: [Warning] = []
    /// 始められなかった理由
    @Published var startError: String?
    let levels = Levels()

    /// アプリを終了すると、録音が途中で終わるか
    var losesWorkOnQuit: Bool { phase != .idle }

    init() {}

    /// `--snapshot` とテストで、決まった状態を出すためのもの
    init(preview phase: Phase, meetingID: UUID? = nil, startedAt: Date? = nil, warnings: [Warning] = [], startError: String? = nil) {
        self.phase = phase
        self.meetingID = meetingID
        self.startedAt = startedAt
        self.warnings = warnings
        self.startError = startError
    }

    /// 録音を始める。書き起こせた発言は MeetingStore に足していく
    func start(_ kind: Meeting.Kind) {}

    /// 録音を止める。残りの書き起こしは裏で続き、終わったら議事録を作り始める（MinutesCoordinator）
    func stop() {}

    /// 起動したときに呼ぶ。前回、録音か書き起こしの途中で終わった会議を、残っている録音から書き起こす
    func resumeUnfinished() {}

    /// 書き起こしが止まった会議を、残っている録音からやり直す
    func retryTranscription(_ id: UUID) {}
}
