import Foundation

/// 選んだ「この Mac のモデル」のファイルがないときに、どうするか
struct MissingModelPlan: Equatable {
    /// この起動の間の、取り直しの状態
    enum Refetch: Equatable {
        case none
        case running
        /// 失敗したか、利用者が取り消した。アプリを次に起動するか、利用者が自分でダウンロードするまで始めない
        case stopped(failed: Bool)
    }

    /// この 1 回は Apple の音声認識を使う
    var usesApple = false
    /// 裏でモデルを取り直し始める
    var startsRefetch = false
    /// 利用者に知らせる（なくなったと分かってから 1 回だけ）
    var announces = false

    /// download は、設定の画面から始めたものも含む、このモデルのダウンロードの状態。
    /// isAnotherRefetching は、別のモデルを取り直している途中か（取り直しは同時に 1 つだけ）
    static func make(isMissing: Bool, download: LocalModelStore.State, refetch: Refetch, isAnotherRefetching: Bool,
                     announced: Bool) -> MissingModelPlan {
        guard isMissing else { return MissingModelPlan() }
        var plan = MissingModelPlan(usesApple: true, announces: !announced)
        switch download {
        case .downloading, .failed: break
        // .ready は、ファイルが消える前に調べた状態
        case .notDownloaded, .ready: plan.startsRefetch = refetch == .none && !isAnotherRefetching
        }
        return plan
    }
}

/// 選んだモデルのファイルが消えていたら、代わりに Apple の音声認識を使えるように知らせ、裏でモデルを取り直す。設定で選んだエンジンは変えない
@MainActor
final class MissingModelRecovery {
    private let models: LocalModelStore
    private let settingsStore: SettingsStore
    private var refetches: [LocalSpeechModel: MissingModelPlan.Refetch] = [:]
    /// なくなったことを、もう知らせたモデル
    private var announced: Set<LocalSpeechModel> = []
    /// 取り直せなかったことを、なくなったことと一緒に伝えたモデル
    private var announcedFailure: Set<LocalSpeechModel> = []
    /// 取り直しに失敗して、failureNotice を出すとき
    var onFailure: (LocalSpeechModel) -> Void = { _ in }

    init(models: LocalModelStore, settings: SettingsStore) {
        self.models = models
        settingsStore = settings
    }

    private var selected: LocalSpeechModel? {
        settingsStore.settings.sttProvider == .local ? settingsStore.settings.localSpeechModel : nil
    }

    /// 録音や再処理を始めるときに呼ぶ。選んだモデルのファイルがなければ、取り直しを始めて、そのモデルを返す
    func missingModel() -> LocalSpeechModel? {
        guard let id = selected else { return nil }
        guard models.isMissing(id) else {
            // 元に戻ったので、次に消えたときはまた知らせて取り直す
            if refetches[id] != .running { refetches[id] = nil }
            announced.remove(id)
            announcedFailure.remove(id)
            models.forgetCancellation(id)
            return nil
        }
        handleMissing(id)
        return id
    }

    /// 認識の途中で、モデルがないと分かったときに呼ぶ。利用者が消すか別のエンジンに変えていたら、取り直さず nil を返す
    func foundMissing(_ title: String) -> LocalSpeechModel? {
        guard let id = selected, id.title == title else { return nil }
        handleMissing(id)
        return id
    }

    private func plan(_ id: LocalSpeechModel) -> MissingModelPlan {
        // 設定の画面で始めたダウンロードを取り消したときも、取り直しを取り消したときと同じに扱う
        .make(isMissing: true, download: models.state(id),
              refetch: refetches[id] ?? (models.wasCancelled(id) ? .stopped(failed: false) : .none),
              isAnotherRefetching: refetches.contains { $0.key != id && $0.value == .running }, announced: announced.contains(id))
    }

    private func handleMissing(_ id: LocalSpeechModel) {
        guard plan(id).startsRefetch else { return }
        NSLog("Koebumi: \(id.rawValue) is missing; downloading it again")
        refetches[id] = .running
        models.refetch(id)
        Task {
            switch await models.finishedState(id) {
            case .ready:
                refetches[id] = nil
            case .failed:
                refetches[id] = .stopped(failed: true)
                if selected == id { onFailure(id) }
            case .notDownloaded, .downloading:
                // 利用者が取り消した
                refetches[id] = .stopped(failed: false)
            }
        }
    }

    // MARK: 知らせ

    /// 代わりに Apple の音声認識で認識できたときに出す知らせ。もう知らせてあれば nil
    func takeNotice(_ id: LocalSpeechModel) -> String? {
        guard plan(id).announces else { return nil }
        announced.insert(id)
        return notice(id)
    }

    /// 取り直しの、今の状態に合わせた文
    func notice(_ id: LocalSpeechModel) -> String {
        let download = models.isMissing(id) ? models.state(id) : .ready
        if case .failed = download { announcedFailure.insert(id) }
        return Self.notice(id.title, download: download)
    }

    /// 取り直しに失敗したときの知らせ。なくなったことをまだ知らせていないか、一緒に伝え終えていれば nil。
    /// 待たせている間に変わるので、出すときにも呼ぶ
    func failureNotice(_ id: LocalSpeechModel) -> String? {
        guard announced.contains(id), !announcedFailure.contains(id), refetches[id] == .stopped(failed: true),
              case .failed = models.state(id) else { return nil }
        return Self.failureNotice(id.title)
    }

    nonisolated static func notice(_ model: String, download: LocalModelStore.State) -> String {
        let used = t("\(model) のファイルがないため、Apple の音声認識を使いました。", "The files for \(model) are missing, so Apple speech recognition was used. ")
        switch download {
        case .downloading: return used + t("モデルを取り直しています", "Downloading the model again")
        case .ready: return used + t("モデルを取り直したので、次の録音から使います", "The model has been downloaded again and will be used from the next recording")
        case .failed: return used + t("モデルは取り直せませんでした（設定 > AI エンジン で再試行）", "The model could not be downloaded again (retry in Settings > AI engines)")
        case .notDownloaded: return used + t("設定 > AI エンジン でダウンロードできます", "You can download the model in Settings > AI engines")
        }
    }

    nonisolated static func failureNotice(_ model: String) -> String {
        t("\(model) を取り直せませんでした。Apple の音声認識を使い続けます（設定 > AI エンジン で再試行）",
          "\(model) could not be downloaded again. Apple speech recognition stays in use (retry in Settings > AI engines)")
    }
}
