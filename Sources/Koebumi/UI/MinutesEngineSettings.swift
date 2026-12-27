import SwiftUI

/// 議事録に使う AI を選ぶ一覧。会議の文がどこへ送られるかを、選ぶ前に読めるようにする。
/// 議事録の画面と設定の画面の両方に置く
struct MinutesEngineSettings: View {
    /// 選んでいないときに「選んでください」の行を出すか。同じことを書いた見出しの下に置くときは false
    var asksToChoose = true
    /// いちばん上に、何を選ぶ所かを書いた行を出すか。議事録の画面には、同じことを書いた見出しがある
    var showsTitle = false
    @EnvironmentObject var settingsStore: SettingsStore
    /// Codex に自分のプロバイダーを設定しているか。確かめるまでは nil
    @State private var codexUsesOwnProvider: Bool?

    private var s: AppSettings { settingsStore.settings }

    var body: some View {
        let title = t("議事録を書く AI", "AI for meeting minutes")
        SettingsGroup {
            if showsTitle {
                SettingRow(title: title, subtitle: t("会議が終わると、書き起こし・メモ・辞書の語をこの AI に送って議事録を作ります。選ぶまでは、どこにも送りません。",
                                                     "When a meeting ends, the transcript, your notes and dictionary words are sent to this AI to write the minutes. Nothing is sent until you choose."))
            }
            if s.minutesProvider == .appleOnDevice {
                SettingRow(title: t("今は Apple オンデバイスが選ばれています", "Apple on-device is currently chosen"), subtitle: MinutesCoordinator.appleUnusable) { EmptyView() }
            } else if s.minutesProvider == nil, asksToChoose {
                SettingRow(title: t("選んでください", "Choose one"), subtitle: t("選ぶまで、会議の文はどこにも送りません", "Nothing is sent until you choose")) { EmptyView() }
            }
            ForEach(MinutesEngineInfo.order) { provider in
                MinutesEngineRow(info: MinutesEngineInfo(provider, s, codexUsesOwnProvider: codexUsesOwnProvider), isSelected: s.minutesProvider == provider) {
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
        // 中の行は選んだ AI で変わるので、⌘K の窓からは題の行へ移る（中の行の目印を外に出さない）
        .transformPreference(SettingAnchorsKey.self) { $0 = $0.filter { $0.key == title } }
    }

    @ViewBuilder
    private func detail(_ provider: LLMProvider) -> some View {
        switch provider {
        case .claude:
            KeyRow(title: "Anthropic API key", account: "anthropic", required: true,
                          note: t("「文章の整形」と共通です。ここで消すと、整形でも使えなくなります", "Shared with Cleanup. Removing it here removes it there too"))
            claudeModelRow(provider, note: nil)
        case .claudeCode:
            MinutesSubscriptionRow { await ClaudeCodeEngine.status() }
            claudeModelRow(provider, note: t("サブスクの利用枠を使います", "Uses your subscription's limits"))
        case .codex: CodexMinutesRows(model: model(provider), usesOwnProvider: $codexUsesOwnProvider)
        case .openAICompatible:
            let service = s.minutesService
            SettingRow(title: t("サービス", "Service"),
                       subtitle: t("「文章の整形」とは別に選びます。整形の設定を変えても、議事録の送り先は変わりません",
                                   "Chosen separately from Cleanup. Changing Cleanup never changes where minutes are sent")) {
                PopupPicker(selection: Binding { service } set: { settingsStore.settings.minutesCompatService = $0 }, options: CompatService.allCases, title: \.title, minWidth: 180)
            }
            // 間違った接続先に気づけるように、既定のままでも出しておく
            SettingRow(title: t("ベース URL", "Base URL"), subtitle: t("空なら、サービスの既定を使います", "Leave empty for the service's default")) {
                AsideTextField(placeholder: service.defaultBaseURL, text: baseURL(service)).frame(width: 260)
            }
            KeyRow(title: service.requiresKey ? t("API キー", "API key") : t("API キー（任意）", "API key (optional)"),
                          account: AppSettings.minutesAccount(service), required: service.requiresKey,
                          note: t("接続先が同じなら、「文章の整形」や音声認識と共通です。ここで消すと、議事録でだけ使わなくなり、次に入れるキーは議事録だけのものになります。共通に戻すには、共通と同じキーを入れてください",
                                  "Shared with Cleanup and speech recognition when they use the same address. Removing it here only stops minutes from using it, and the next key you enter is for minutes only. To share again, enter the same key"))
                // キーは接続先ごとに別なので、接続先を変えたら読み直す
                .id(s.minutesKeyAccount(service))
            SettingRow(title: t("モデル", "Model"), subtitle: t("空なら \(MinutesModels.defaultModel(provider, s)) を使います", "Leave empty to use \(MinutesModels.defaultModel(provider, s))")) {
                AsideTextField(placeholder: MinutesModels.defaultModel(provider, s), text: model(provider)).frame(width: 260)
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
        Binding { settingsStore.settings.minutesCompatBaseURLs[service.rawValue] ?? "" } set: { settingsStore.settings.minutesCompatBaseURLs[service.rawValue] = $0 }
    }
}

/// 一覧の 1 行の中身
struct MinutesEngineInfo {
    static let order: [LLMProvider] = [.openAICompatible, .claude, .claudeCode, .codex, .none]

    let title: String
    /// 会議の文がどこへ送られるか
    let destination: String
    /// 会議の文が Mac の外に出るか。nil なら、この Mac のサーバーに渡した後のことが分からない
    let leavesMac: Bool?
    /// 送り先の印を付けるか。議事録を作らないときに「Mac の中だけ」と付けると、Mac の中で作るように読める
    var showsBadge = true

    init(_ provider: LLMProvider, _ settings: AppSettings, codexUsesOwnProvider: Bool? = nil) {
        func sent(_ to: String) -> String {
            t("書き起こし・メモ・辞書の語を \(to) に送ります。録音は送りません", "Sends the transcript, your notes and dictionary words to \(to). Audio is never sent")
        }
        // 初めて選ぶと、整形の接続先とモデルが写る。選ぶ前の説明も、写った後の設定で作る
        var settings = settings
        settings.minutesProvider = provider
        switch provider {
        case .openAICompatible:
            let service = settings.minutesService, url = settings.minutesBaseURL(service)
            title = t("OpenAI 互換", "OpenAI-compatible")
            let host = URLComponents(string: url.trimmingCharacters(in: .whitespaces))?.host ?? url
            let engine = OpenAICompatibleEngine(service: service, baseURL: url, model: MinutesModels.model(provider, settings), apiKey: "")
            let isLoopback = OpenAICompatibleEngine.isLoopback(url)
            // 手元のサーバーが外のサービスへ中継していることがある（LiteLLM など）。Ollama だけは、モデルの名前で分かる
            leavesMac = !isLoopback ? true : service == .ollama ? !engine.runsOnThisMac : nil
            if isLoopback, service != .ollama {
                destination = t("書き起こし・メモ・辞書の語を、この Mac の \(host) に送ります。その先で外に出るかは、サーバーの設定によります。録音は送りません",
                                "Sends the transcript, your notes and dictionary words to \(host) on this Mac. Whether they go further depends on that server. Audio is never sent")
            } else if engine.runsOnThisMac {
                destination = t("この Mac の中（\(host)）で処理します。会議の文は外に出ません", "Processed on this Mac (\(host)). Nothing leaves it")
            } else if isLoopback {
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
            leavesMac = true
            switch codexUsesOwnProvider {
            case true?: destination = sent(t("Codex に設定したプロバイダー", "the provider configured in Codex"))
            case false?: destination = sent("OpenAI")
            case nil: destination = sent("OpenAI") + t("。Codex に自分のプロバイダーを設定しているときは、そのプロバイダーに送ります",
                                                       ". If you configured your own provider in Codex, they go to that provider instead")
            }
        case .appleOnDevice:
            // 選択肢には出さない
            title = provider.title
            destination = MinutesCoordinator.appleUnusable
            leavesMac = false
        case .none:
            title = t("議事録を作らない（書き起こしだけ）", "No minutes (transcript only)")
            destination = t("会議の文はどこにも送りません", "Nothing is sent anywhere")
            leavesMac = false
            showsBadge = false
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
            if info.showsBadge {
                switch info.leavesMac {
                case true?: Badge(text: t("外部に送信", "Sent out"), tone: .neutral, symbol: "arrow.up.right")
                case false?: Badge(text: t("Mac の中だけ", "Stays on Mac"), tone: .neutral, symbol: "lock.fill")
                case nil: Badge(text: t("サーバーによる", "Depends on server"), tone: .neutral, symbol: "questionmark")
                }
            }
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

/// API キーの欄。入っていなければ、使う前にその場で分かるようにする
struct KeyRow: View {
    let title: String
    let account: String
    let required: Bool
    /// キーが入っていないときの文
    var missing = t("キーが入っていません。入れて保存すると、議事録を作れます", "No key yet. Enter and save one to write minutes")
    var note: String?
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
        .onChange(of: required) { reload() }
    }

    private var problem: String? {
        isMissing ? missing : note
    }

    @ViewBuilder
    private var badge: some View {
        if isMissing { Badge(text: t("キーがありません", "No key"), tone: .warning, symbol: "exclamationmark").fixedSize() }
    }

    private func reload() {
        // 見本やテストでは、本物のキーチェーンを読まない
        guard !isSnapshot else { return }
        isMissing = required && settingsStore.apiKey(account).isEmpty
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
    @Binding var usesOwnProvider: Bool?
    @State private var models: [CodexAppServer.Model] = []

    var body: some View {
        MinutesSubscriptionRow {
            let (status, found) = await CodexAppServer.shared.status()
            models = found
            usesOwnProvider = status.isReady ? await CodexAppServer.shared.usesOwnProvider : nil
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
