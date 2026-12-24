import Foundation

/// Claude Code（`claude -p`）を通して、ユーザーの Claude のサブスク（Pro・Max）で整形する。
/// Anthropic は、他社のアプリが Claude.ai のログインを扱うことやトークンを読むことを認めていない。
/// Koebumi はトークンに触れず、この Mac に入っている Claude Code をそのまま動かして、ログインは Claude Code に任せる。
/// 呼ぶたびに起動するので、API より 1 秒ほど遅い（Haiku で 2〜3 秒）。
struct ClaudeCodeEngine: LLMEngine {
    let model: String
    /// 動かすコマンド。nil なら、この Mac に入っている claude を探す（テストで偽のコマンドに差し替える）
    var executable: URL? = nil

    var name: String { t("Claude（サブスク）", "Claude (subscription)") }
    var supportsWebSearch: Bool { false }
    var destination: AskDestination { AskDestination(service: "claudeCode") }

    /// API キーの環境変数があると、Claude Code はサブスクではなく API の料金で動くので渡さない
    static let apiKeyVariables = ["ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN"]

    static var notInstalled: String {
        t("Claude Code が見つかりません。https://claude.com/claude-code の手順で入れて、ターミナルで claude を開いてログインしてください",
          "Claude Code was not found. Install it from https://claude.com/claude-code, then open claude in Terminal and sign in")
    }

    static var signedOut: String {
        t("Claude Code にログインしていません。ターミナルで claude を開き、/login で Pro・Max のアカウントにログインしてください",
          "Claude Code is not signed in. Open claude in Terminal and run /login with your Pro or Max account")
    }

    func polish(_ request: PolishRequest) async throws -> String {
        let system = request.mode == .translate ? Prompts.translateSystem : Prompts.polishSystem
        return Prompts.cleanOutput(try await complete(system: system, user: Prompts.polishUser(request)))
    }

    func ask(_ request: AskRequest, onAnswer: AskProgress?) async throws -> AskOutcome {
        var request = request
        request.history = AskHistory.fit(request.history, limit: ClaudeEngine.historyLimit)
        let raw = try await complete(system: Prompts.askSystemJSON, user: Prompts.askUser(request), onAnswer: onAnswer)
        return try Prompts.outcome(json: raw, request: request, onAnswer: onAnswer)
    }

    func analyzeStyle(samples: [StyleSample], current: StyleProfile) async throws -> StyleAnalysis {
        let raw = try await complete(system: Prompts.styleSystem, user: Prompts.styleUser(samples: samples, current: current))
        return try JSONDecoder().decode(StyleAnalysis.self, from: Data(Prompts.extractJSON(raw).utf8))
    }

    /// streams なら、書いている途中の文も 1 行ずつの JSON で受け取る（-p の stream-json には --verbose が要る）
    static func arguments(model: String, system: String, streams: Bool = false, effort: String = "low") -> [String] {
        ["-p", "--model", model, "--output-format"] + (streams ? ["stream-json", "--include-partial-messages", "--verbose"] : ["json"]) + [
            "--effort", effort,
            "--system-prompt", system,
            // ユーザーの設定・フック・プラグイン・MCP サーバーを読まず、会話も残さない（起動が速くなり、Koebumi の指示だけで動く）
            "--setting-sources", "", "--strict-mcp-config", "--no-session-persistence", "--disable-slash-commands",
            // ツールは使わせない。後ろの引数もツール名として読まれるので最後に置く
            "--tools", "",
        ]
    }

    /// patience は、書き始めるまで何も届かずに待つ秒数。onResult には、使ったトークン数も入っている結果の JSON を渡す
    func complete(system: String, user: String, effort: String = "low", patience: TimeInterval = 90,
                  onAnswer: AskProgress? = nil, onResult: ((Data) -> Void)? = nil) async throws -> String {
        guard let claude = executable ?? CommandLineTool.locate("claude") else { throw LLMError.unavailable(Self.notInstalled) }
        let reader = onAnswer.map { onAnswer in (reader: Locked(ClaudeCodeStream()), onAnswer: onAnswer) }
        let out = try await CommandLineTool.run(
            claude, arguments: Self.arguments(model: model, system: system, streams: onAnswer != nil, effort: effort), input: user, directory: Self.workspace,
            environment: CommandLineTool.environment(for: claude, removing: Self.apiKeyVariables), timeout: onAnswer == nil ? 90 : 600,
            // 届き続けている間は待つ。書き始めるまでは、考える時間の長いモデルのために長めに待つ
            silence: reader.map { r in { @Sendable in r.reader.withLock { $0.hasWritten } ? 60 : patience } },
            onOutput: reader.map { r in { @Sendable data in
                if r.reader.withLock({ $0.receive(data) }) { r.onAnswer { r.reader.withLock { $0.answer } } }
            } }
        )
        try Task.checkCancellation()
        let stream = reader?.reader.value
        // 結果が届いてから終わらずにいただけなら、その結果を使う
        if out.timedOut, stream?.result == nil { throw Self.timedOut(hasWritten: stream?.hasWritten == true) }
        guard let stream else { return try Self.result(stdout: out.stdout, stderr: out.stderr) }
        if stream.isRefused { throw LLMError.refused }
        guard let result = stream.result else {
            // 途中まで書いてから終わったなら、通信が切れたのと同じに扱う
            if stream.hasStarted { throw LLMError.interrupted }
            throw Self.failure(String(decoding: out.stderr.isEmpty ? out.stdout : out.stderr, as: UTF8.self))
        }
        onResult?(result)
        return try Self.result(stdout: result, stderr: out.stderr)
    }

    static func timedOut(hasWritten: Bool) -> LLMError {
        .unavailable(hasWritten ? t("Claude Code の応答が途中で止まりました", "Claude Code stopped partway through its response")
            : t("Claude Code から応答がありませんでした", "Claude Code did not respond"))
    }

    /// 作業フォルダは空のフォルダにする（どこかのプロジェクトの CLAUDE.md を読まないように）
    private static var workspace: URL {
        let dir = Storage.root.appendingPathComponent("ClaudeCode", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// `claude -p --output-format json` の出力から本文を取り出す。ログインしていないときなども JSON で is_error が返る
    static func result(stdout: Data, stderr: Data) throws -> String {
        guard let json = try? JSONSerialization.jsonObject(with: stdout) as? [String: Any] else {
            throw failure(String(decoding: stderr.isEmpty ? stdout : stderr, as: UTF8.self))
        }
        let text = (json["result"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if json["is_error"] as? Bool == true { throw failure(text) }
        // 長さの上限で切れると、Claude Code は自分で続きを頼み、最後に書いた分だけを返す（ツールを使わせていないので、ほかに 2 往復になることはない）。
        // 前半の抜けた文を、完成した文として使わない
        if json["num_turns"] as? Int ?? 1 > 1 || json["stop_reason"] as? String == "max_tokens" { throw LLMError.interrupted }
        return text
    }

    static func failure(_ message: String) -> LLMError {
        let message = message.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = message.lowercased()
        if lower.contains("not logged in") || lower.contains("/login") || lower.contains("invalid api key") {
            return .unavailable(signedOut)
        }
        if lower.contains("usage limit") || lower.contains("hit your limit") || lower.contains("rate limit") {
            return .unavailable(t("Claude のサブスクの利用上限に達しました。上限が戻るまで待つか、設定で別の AI エンジンを選んでください",
                                  "You reached your Claude plan's usage limit. Wait for it to reset or choose another AI engine in Settings"))
        }
        if message.isEmpty { return .badResponse }
        return .unavailable("Claude Code: " + message.prefix(300))
    }

    // MARK: - 設定画面に出す状態

    static func status() async -> SubscriptionStatus {
        guard let claude = CommandLineTool.locate("claude") else { return .notInstalled(notInstalled) }
        // ログインしていないときは終了コード 1 で、JSON は返る
        guard let out = try? await CommandLineTool.run(claude, arguments: ["auth", "status", "--json"],
                                                       environment: CommandLineTool.environment(for: claude, removing: apiKeyVariables), timeout: 20),
              let json = try? JSONSerialization.jsonObject(with: out.stdout) as? [String: Any]
        else { return .failed(t("Claude Code のログイン状態を確かめられませんでした", "Could not check Claude Code's sign-in status")) }
        return status(auth: json)
    }

    /// `claude auth status --json` の結果を、設定画面の表示にする
    static func status(auth json: [String: Any]) -> SubscriptionStatus {
        guard json["loggedIn"] as? Bool == true else { return .signedOut(signedOut) }
        guard json["authMethod"] as? String == "claude.ai" else {
            return .signedIn(t("Claude Code に API キーでログインしています。サブスクではなく API の料金がかかります。",
                               "Claude Code is signed in with an API key, so usage is billed at API rates, not to your plan."))
        }
        let plan = (json["subscriptionType"] as? String).map(planName) ?? "Claude"
        return .signedIn(t("\(plan) プランでログインしています。使った分は Claude Code と同じ利用枠から引かれます。",
                           "Signed in with \(plan). Usage counts toward the same limits as Claude Code."))
    }

    private static func planName(_ raw: String) -> String {
        switch raw.lowercased() {
        case "max": return "Max"
        case "pro": return "Pro"
        case "team": return "Team"
        case "enterprise": return "Enterprise"
        default: return raw.prefix(1).uppercased() + raw.dropFirst()
        }
    }
}

/// `claude -p --output-format stream-json --include-partial-messages` の出力（1 行に 1 つの JSON）を読む
struct ClaudeCodeStream {
    private var line = Data()
    private var reader = StreamedAskJSON()
    /// 最後に届く、`--output-format json` と同じ形の結果
    private(set) var result: Data?
    private(set) var hasStarted = false
    /// 文を書き始めたか
    private(set) var hasWritten = false
    private(set) var isRefused = false

    /// ここまでに届いた回答。回答だと分かっていなければ nil
    var answer: String? { reader.answer }

    /// 届いた出力を読む。回答が変わったかもしれなければ true
    mutating func receive(_ data: Data) -> Bool {
        var changed = false
        for byte in data {
            guard byte == 0x0A else {
                line.append(byte)
                continue
            }
            if read(line) { changed = true }
            line = Data()
        }
        return changed
    }

    private mutating func read(_ line: Data) -> Bool {
        guard let message = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { return false }
        if message["type"] as? String == "result" {
            result = line
            return false
        }
        guard message["type"] as? String == "stream_event", let event = message["event"] as? [String: Any] else { return false }
        let delta = event["delta"] as? [String: Any]
        switch event["type"] as? String {
        case "message_start":
            // Claude Code が送り直すと、応答は最初から始まる
            reader = StreamedAskJSON()
            hasStarted = true
            hasWritten = false
            isRefused = false
        case "content_block_delta" where delta?["type"] as? String == "text_delta":
            reader.append(delta?["text"] as? String ?? "")
            hasWritten = true
        case "message_delta":
            isRefused = delta?["stop_reason"] as? String == "refusal"
        default:
            return false
        }
        return true
    }
}
