import SwiftUI

/// 議事録に使う AI を選ぶ一覧。会議の文がどこへ送られるかを、選ぶ前に読めるようにする。
/// 議事録の画面と設定の画面の両方に置く
struct MinutesEngineSettings: View {
    @EnvironmentObject var settingsStore: SettingsStore

    private var s: AppSettings { settingsStore.settings }

    var body: some View {
        SettingsGroup {
            if s.minutesProvider == nil || s.minutesProvider == .appleOnDevice {
                SettingRow(title: t("選んでください", "Choose one"),
                           subtitle: s.minutesProvider == .appleOnDevice ? MinutesCoordinator.appleUnusable
                               : t("選ぶまで、会議の文はどこにも送りません", "Nothing is sent until you choose")) { EmptyView() }
            }
            ForEach(MinutesEngineInfo.order) { provider in
                MinutesEngineRow(info: MinutesEngineInfo(provider, s), isSelected: s.minutesProvider == provider) {
                    settingsStore.settings.minutesProvider = provider
                }
                if s.minutesProvider == provider {
                    detail(provider)
                        .padding(.leading, 30)
                        // エンジンを変えたら、前のエンジンの状態を引き継がない
                        .id(provider)
                }
            }
        }
    }

    @ViewBuilder
    private func detail(_ provider: LLMProvider) -> some View {
        switch provider {
        case .claude:
            MinutesKeyRow(title: "Anthropic API key", account: "anthropic", required: true)
            claudeModelRow(provider, note: nil)
        case .claudeCode:
            MinutesSubscriptionRow { await ClaudeCodeEngine.status() }
            claudeModelRow(provider, note: t("サブスクの利用枠を使います", "Uses your subscription's limits"))
        case .codex: CodexMinutesRows(model: model(provider))
        case .openAICompatible:
            let service = s.compatService
            SettingRow(title: t("サービス", "Service"),
                       subtitle: t("サービス・接続先・API キーは「文章の整形」と共通です。ここで変えると、整形にも使われます",
                                   "The service, its address and its API key are shared with Cleanup. Changing them here changes Cleanup too")) {
                PopupPicker(selection: $settingsStore.settings.compatService, options: CompatService.allCases, title: \.title, minWidth: 180)
            }
            MinutesKeyRow(title: service.requiresKey ? t("API キー", "API key") : t("API キー（任意）", "API key (optional)"),
                          account: service.keyAccount, required: service.requiresKey)
                .id(service)
            SettingRow(title: t("モデル", "Model"), subtitle: t("空なら \(MinutesModels.defaultModel(provider, s)) を使います", "Leave empty to use \(MinutesModels.defaultModel(provider, s))")) {
                AsideTextField(placeholder: MinutesModels.defaultModel(provider, s), text: model(provider)).frame(width: 260)
            }
            if service == .custom || !s.usesDefaultBaseURL(service) {
                SettingRow(title: t("ベース URL", "Base URL")) {
                    AsideTextField(placeholder: service.defaultBaseURL, text: baseURL(service)).frame(width: 260)
                }
            }
        case .appleOnDevice, .none: EmptyView()
        }
    }

    private func claudeModelRow(_ provider: LLMProvider, note: String?) -> some View {
        SettingRow(title: t("モデル", "Model"), subtitle: note) {
            PopupPicker(selection: Binding { MinutesModels.model(provider, s) } set: { model(provider).wrappedValue = $0 },
                        options: ClaudeModel.allCases.map(\.rawValue), title: { ClaudeModel(rawValue: $0)?.title ?? $0 }, minWidth: 180)
        }
    }

    private func model(_ provider: LLMProvider) -> Binding<String> {
        let key = MinutesModels.key(provider, s)
        return Binding { settingsStore.settings.minutesModels[key] ?? "" } set: { settingsStore.settings.minutesModels[key] = $0 }
    }

    private func baseURL(_ service: CompatService) -> Binding<String> {
        Binding { settingsStore.settings.compatBaseURLs[service.rawValue] ?? "" } set: { settingsStore.settings.compatBaseURLs[service.rawValue] = $0 }
    }
}

/// 一覧の 1 行の中身
struct MinutesEngineInfo {
    static let order: [LLMProvider] = [.openAICompatible, .claude, .claudeCode, .codex, .none]

    let title: String
    /// 会議の文がどこへ送られるか
    let destination: String
    /// 会議の文が Mac の外に出るか
    let leavesMac: Bool

    init(_ provider: LLMProvider, _ settings: AppSettings) {
        func sent(_ to: String) -> String {
            t("書き起こし・メモ・辞書の語を \(to) に送ります。録音は送りません", "Sends the transcript, your notes and dictionary words to \(to). Audio is never sent")
        }
        switch provider {
        case .openAICompatible:
            let service = settings.minutesService, url = settings.minutesBaseURL(service)
            title = t("OpenAI 互換", "OpenAI-compatible")
            let host = URLComponents(string: url.trimmingCharacters(in: .whitespaces))?.host ?? url
            let engine = OpenAICompatibleEngine(service: service, baseURL: url, model: MinutesModels.model(provider, settings), apiKey: "")
            leavesMac = !engine.runsOnThisMac
            if engine.runsOnThisMac {
                destination = t("この Mac の中（\(host)）で処理します。会議の文は外に出ません", "Processed on this Mac (\(host)). Nothing leaves it")
            } else if OpenAICompatibleEngine.isLoopback(url) {
                // Ollama のクラウドのモデルは、手元の Ollama を通って外に出る
                destination = sent("Ollama Cloud")
            } else {
                destination = sent(AppSettings.isSameURL(url, service.defaultBaseURL) && service != .custom ? service.title : host)
                    + t("。外に出したくないときは、サービスで Ollama などを選べます", ". To keep it on this Mac, choose Ollama or similar as the service")
            }
        case .claude:
            title = t("Claude（API キー）", "Claude (API key)")
            (destination, leavesMac) = (sent("Anthropic"), true)
        case .claudeCode:
            title = provider.title
            (destination, leavesMac) = (sent("Anthropic"), true)
        case .codex:
            title = provider.title
            (destination, leavesMac) = (sent("OpenAI"), true)
        case .appleOnDevice:
            // 選択肢には出さない
            title = provider.title
            destination = MinutesCoordinator.appleUnusable
            leavesMac = false
        case .none:
            title = t("議事録を作らない（書き起こしだけ）", "No minutes (transcript only)")
            destination = t("会議の文はどこにも送りません", "Nothing is sent anywhere")
            leavesMac = false
        }
    }
}

private struct MinutesEngineRow: View {
    let info: MinutesEngineInfo
    let isSelected: Bool
    let select: () -> Void
    @State private var hovering = false

    var body: some View {
        HStack(alignment: .center, spacing: 14) {
            // 音声認識の一覧（SpeechEngineList）の選択の丸と同じ形
            Circle().strokeBorder(isSelected ? Palette.inverse : Palette.controlBorder, lineWidth: isSelected ? 5 : 1.5)
                .frame(width: 16, height: 16)
                .motion(.confirm, value: isSelected)
            VStack(alignment: .leading, spacing: 4) {
                Text(info.title).font(.ui(13.5, .medium)).foregroundStyle(Palette.text)
                Text(info.destination)
                    .font(.ui(12.5))
                    .foregroundStyle(Palette.textSecondary)
                    .lineSpacing(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Badge(text: info.leavesMac ? t("外部に送信", "Sent out") : t("Mac の中だけ", "Stays on Mac"), tone: .neutral,
                  symbol: info.leavesMac ? "arrow.up.right" : "lock.fill")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 13)
        .background(isSelected || hovering ? Palette.hover : .clear)
        .contentShape(Rectangle())
        .onTapGesture(perform: select)
        .onHover { hovering = $0 }
        .motion(.hover, value: hovering)
        .accessibilityElement(children: .combine)
        .accessibilityAction(named: t("使う", "Use"), select)
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
    }
}

/// API キーの欄。入っていなければ、作る前にその場で分かるようにする
private struct MinutesKeyRow: View {
    let title: String
    let account: String
    let required: Bool
    @EnvironmentObject private var settingsStore: SettingsStore
    @Environment(\.isSnapshot) private var isSnapshot
    @State private var isMissing = false

    var body: some View {
        // 狭い画面で横に並べると「保存」がつぶれるので、入り切らなければ欄を下の段に置く
        ViewThatFits(in: .horizontal) {
            SettingRow(title: title, subtitle: problem) {
                HStack(spacing: 8) {
                    badge
                    APIKeyField(account: account).fixedSize()
                }
            }
            VStack(alignment: .leading, spacing: 0) {
                SettingRow(title: title, subtitle: problem) { badge }
                APIKeyField(account: account).padding(.horizontal, 16).padding(.bottom, 12)
            }
        }
        .onAppear(perform: reload)
        // 保存する前に知らせが来るので、保存が終わってから読む
        .onReceive(settingsStore.objectWillChange) { _ in Task { reload() } }
    }

    private var problem: String? {
        isMissing ? t("キーが入っていません。入れて保存すると、議事録を作れます", "No key yet. Enter and save one to write minutes") : nil
    }

    @ViewBuilder
    private var badge: some View {
        if isMissing { Badge(text: t("キーがありません", "No key"), tone: .warning, symbol: "exclamationmark").fixedSize() }
    }

    private func reload() {
        // 見本やテストでは、本物のキーチェーンを読まない
        guard required, !isSnapshot else { return }
        isMissing = settingsStore.apiKey(account).isEmpty
    }
}

/// サブスクのログインの状態。使えないときは、次に何をすればよいかが detail に入る
private struct MinutesSubscriptionRow: View {
    let check: () async -> SubscriptionStatus
    @State private var status: SubscriptionStatus?
    @State private var checking = false
    @Environment(\.isSnapshot) private var isSnapshot

    var body: some View {
        SettingRow(title: t("状態", "Status"), subtitle: status?.detail ?? t("確認しています…", "Checking…")) {
            HStack(spacing: 8) {
                if checking {
                    ProgressView().controlSize(.small)
                } else if let status {
                    Badge(text: status.isReady ? t("ログイン済み", "Signed in") : t("使えません", "Unavailable"),
                          tone: status.isReady ? .neutral : .warning, symbol: status.isReady ? "checkmark" : "exclamationmark")
                }
                Button(t("再確認", "Check again")) { Task { await reload() } }
                    .buttonStyle(.aside)
                    .disabled(checking)
            }
        }
        .task { if !isSnapshot { await reload() } }
    }

    private func reload() async {
        checking = true
        status = await check()
        checking = false
    }
}

private struct CodexMinutesRows: View {
    @Binding var model: String
    @State private var models: [CodexAppServer.Model] = []

    var body: some View {
        MinutesSubscriptionRow {
            let (status, found) = await CodexAppServer.shared.status()
            models = found
            return status
        }
        SettingRow(title: t("モデル", "Model"), subtitle: t("サブスクの利用枠を使います", "Uses your subscription's limits")) {
            // 一覧にないモデルを選んでいたら、それも残す（Codex を確かめる前や、モデルが外されたとき）
            let ids = models.map(\.id)
            PopupPicker(selection: $model, options: [""] + ids + (model.isEmpty || ids.contains(model) ? [] : [model]),
                        title: { id in id.isEmpty ? t("Codex の既定", "Codex default") : models.first { $0.id == id }?.name ?? id }, minWidth: 180)
        }
    }
}
