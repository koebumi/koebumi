import Foundation

/// セットアップの段階。上から 1 つずつ進める
enum SetupStep: Int, CaseIterable, Identifiable {
    case microphone, accessibility, fnKey, engine, tryOut
    var id: Int { rawValue }
}

/// システム設定の「🌐キーを押して」。AppleFnUsageType に入っている
enum FnKeyUsage: Equatable {
    case doNothing, changeInputSource, emoji, dictation
    /// 値がない（一度も変えていない）か、知らない値。Mac の機種などで既定が違うので決めつけない
    case unknown

    init(rawPreference value: Int?) {
        switch value {
        case 0: self = .doNothing
        case 1: self = .changeInputSource
        case 2: self = .emoji
        case 3: self = .dictation
        default: self = .unknown
        }
    }

    /// システム設定での表示名
    var title: String? {
        switch self {
        case .doNothing: return t("何もしない", "Do Nothing")
        case .changeInputSource: return t("入力ソースを変更", "Change Input Source")
        case .emoji: return t("絵文字と記号を表示", "Show Emoji & Symbols")
        case .dictation: return t("音声入力を開始", "Start Dictation")
        case .unknown: return nil
        }
    }
}

/// セットアップで確かめた状態から、次にすることを決める
struct SetupStatus: Equatable {
    var microphone = false
    /// 確認で「許可しない」を選んだ。もう確認は出ないので、システム設定でオンにしてもらう
    var microphoneDenied = false
    var accessibility = false
    var fnUsage: FnKeyUsage = .unknown
    /// 設定の値を読めないときに「できた」を押した
    var fnConfirmed = false
    /// Fn キーの設定を変えずに先へ進んだ
    var fnSkipped = false
    /// 登録しているショートカットに Fn を使うものがある
    var usesFn = true
    /// 音声認識のエンジンを選ぶ段階を出すか。セットアップを開いたときに、もう選んである人には出さない
    var offersEngine = false
    var engineChosen = false
    /// 選んだエンジンをダウンロードしている（失敗して再試行を待っているときも含む）。終わるのを待たずに先へ進める
    var engineDownloading = false

    /// 出す段階
    var steps: [SetupStep] { SetupStep.allCases.filter { $0 != .engine || offersEngine } }

    func step(after step: SetupStep) -> SetupStep? { steps.first { $0.rawValue > step.rawValue } }

    func isDone(_ step: SetupStep) -> Bool {
        switch step {
        case .microphone: return microphone
        case .accessibility: return accessibility
        // ほかの用途に使われていると読めているなら、「できた」を押してあっても済んでいない
        case .fnKey: return !usesFn || fnUsage == .doNothing || (fnUsage == .unknown && fnConfirmed)
        case .engine: return !offersEngine || engineChosen
        case .tryOut: return false
        }
    }

    /// 済んではいないが、飛ばして先へ進んだ
    func isSkipped(_ step: SetupStep) -> Bool { step == .fnKey && fnSkipped && !isDone(step) }

    /// 済んだか、飛ばしたか、ダウンロード中なら、先へ進める
    func isPassed(_ step: SetupStep) -> Bool { isDone(step) || isSkipped(step) || (step == .engine && engineDownloading) }

    /// まだ済ませても飛ばしてもいない最初の段階。途中で閉じても、次に開いたときはここから始まる
    var current: SetupStep { steps.first { !isPassed($0) } ?? .tryOut }

    /// 上の一覧から開ける段階。通った所は見返せて、まだの所は順番に進める
    func canOpen(_ step: SetupStep) -> Bool { step.rawValue <= current.rawValue }

    /// 見ている段階をいま済ませたか飛ばしたなら、次に開く段階。見返しているだけのときや、まだのときは nil
    static func next(from step: SetupStep, before: SetupStatus, after: SetupStatus) -> SetupStep? {
        // ダウンロードを始めたときは、進み具合が見えるように、この段階にとどまる
        if step == .engine, !after.isDone(step) { return nil }
        guard (!before.isDone(step) && after.isDone(step)) || (!before.isPassed(step) && after.isPassed(step)) else { return nil }
        return after.current
    }
}
