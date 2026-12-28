import Foundation

/// 開発用: 議事録作りを、書き起こしの JSON と本物のモデルで試すコマンド。
///   Koebumi --minutes 書き起こし.json [--notes FILE] [--json]      1 件の議事録を作る
///   Koebumi --minutes-eval フォルダ [--out DIR] [--only id,id] [--trials 2]      フォルダの問題（*.json）を採点する
///   Koebumi --minutes-eval フォルダ --regrade DIR      保存してある結果を、AI を呼ばずに採点し直す
/// API キーは ANTHROPIC_API_KEY・OPENAI_API_KEY（OpenAI 互換のどのサービスでも）。なければキーチェーンのもの
@MainActor
enum MinutesCommand {
    static let usage = """
    usage: Koebumi (--minutes <transcript.json> [--notes FILE] | --minutes-eval <folder> [--out DIR] [--only id,id] [--trials N] [--regrade DIR])
                 [--llm claude|claudeCode|codex|openAICompatible] [--service openai|groq|openrouter|gemini|ollama|custom] [--model NAME] [--base-url URL]
                 [--effort low|medium|high] [--part-limit N] [--unsupported drop|keep] [--json]
    """

    /// 書き起こしの JSON。発言の配列だけでもよい
    struct Transcript: Codable, Equatable {
        struct Term: Codable, Equatable {
            var term: String
            var heard: [String]?
        }

        var id: String?
        var title: String?
        var kind: Meeting.Kind = .online
        var notes: String?
        var dictionary: [Term]?
        var utterances: [Utterance]

        var input: MinutesInput {
            MinutesInput(kind: kind, utterances: utterances, notes: notes ?? "", dictionary: (dictionary ?? []).map { DictionaryTerm(term: $0.term, heard: $0.heard ?? []) })
        }

        static func read(_ data: Data) throws -> Transcript {
            if let list = try? JSONDecoder().decode([Utterance].self, from: data) {
                return Transcript(kind: list.contains { $0.speaker == .room } ? .inPerson : .online, utterances: list)
            }
            return try JSONDecoder().decode(Transcript.self, from: data)
        }
    }

    /// 100 万トークンの料金（ドル）: 入力・キャッシュから読む・キャッシュに書く・出力。2026-12-24 に各社の料金表で確かめた
    private static let prices: [String: (input: Double, cached: Double, written: Double, output: Double)] = [
        "gpt-6-luna": (0.10, 0.01, 0.125, 0.50), "gpt-6.1-terra": (1, 0.05, 1.25, 5), "gpt-6.2-sol": (2, 0.10, 2.5, 10),
        ClaudeModel.opus.rawValue: (4, 0.20, 5, 20), ClaudeModel.sonnet.rawValue: (2, 0.10, 2.5, 10), ClaudeModel.haiku.rawValue: (0.10, 0.01, 0.125, 0.50),
    ]

    static func cost(_ usage: MinutesUsage, model: String) -> Double? {
        guard let p = prices[model.replacing("openai/", with: "")], usage.input > 0 else { return nil }
        let plain = Double(usage.input - usage.cached - usage.cacheWritten)
        return (plain * p.input + Double(usage.cached) * p.cached + Double(usage.cacheWritten) * p.written + Double(usage.output) * p.output) / 1_000_000
    }

    private struct PartLimited: MinutesModel {
        let base: MinutesModel
        let partLimit: Int
        var name: String { base.name }
        var deadline: Duration { base.deadline }
        func reply(system: String, user: String, form: MinutesForm) async throws -> MinutesReply { try await base.reply(system: system, user: user, form: form) }
    }

    static func run(_ args: [String]) async -> Int32 {
        func value(_ flag: String) -> String? {
            guard let i = args.firstIndex(of: flag), i + 1 < args.count else { return nil }
            return args[i + 1]
        }
        func fail(_ message: String) -> Int32 {
            print("ERROR: \(message)")
            return 2
        }
        // 知らない名前のまま進むと、別の AI の結果を、頼んだ AI の結果と取り違える
        var settings = SettingsStore.shared.settings
        if let name = value("--llm") {
            guard let llm = LLMProvider(rawValue: name) else { return fail("unknown --llm \(name)") }
            guard llm != .appleOnDevice else { return fail(MinutesCoordinator.appleUnusable) }
            settings.minutesProvider = llm
        }
        if let name = value("--service") {
            guard let service = CompatService(rawValue: name) else { return fail("unknown --service \(name)") }
            settings.minutesCompatService = service
        }
        if let url = value("--base-url") { settings.minutesCompatBaseURLs[settings.minutesService.rawValue] = url }
        if let model = value("--model"), let provider = settings.minutesProvider { settings.minutesModels[MinutesModels.key(provider, settings)] = model }
        guard let policy = MinutesCheck.Unsupported(rawValue: value("--unsupported") ?? MinutesCheck.Unsupported.standard.rawValue) else { return fail("unknown --unsupported") }

        if let folder = value("--minutes-eval"), let results = value("--regrade") {
            return regrade(folder: URL(fileURLWithPath: folder), results: URL(fileURLWithPath: results), policy: policy)
        }
        let environment = ProcessInfo.processInfo.environment
        guard var model = MinutesModels.make(settings, effort: value("--effort"), key: { account in
            environment[account == "anthropic" ? "ANTHROPIC_API_KEY" : "OPENAI_API_KEY"] ?? Keychain.get(account) ?? ""
        }) else {
            print(usage)
            return 2
        }
        if let limit = value("--part-limit").flatMap(Int.init) { model = PartLimited(base: model, partLimit: limit) }
        let modelID = MinutesModels.model(settings.minutesProvider ?? .none, settings)
        let writer = MinutesWriter(model: model, policy: policy)
        // 接続先は設定からも決まるので、どこへ送るかを先に出す
        FileHandle.standardError.write(Data("sending to: \(MinutesModels.destination(settings) ?? "") model: \(modelID)\n".utf8))

        do {
            if let folder = value("--minutes-eval") {
                let only = value("--only").map { Set($0.split(separator: ",").map(String.init)) }
                let cases = try readCases(URL(fileURLWithPath: folder)).filter { only?.contains($0.id) ?? true }
                guard !cases.isEmpty else { return fail("no cases in \(folder)") }
                let stamp = Date().formatted(.verbatim("\(year: .defaultDigits)\(month: .twoDigits)\(day: .twoDigits)-\(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased))\(minute: .twoDigits)\(second: .twoDigits)", timeZone: .current, calendar: .current))
                let out = URL(fileURLWithPath: value("--out") ?? "\(folder)/results/\(stamp)")
                return try await evaluate(cases, writer: writer, model: modelID, trials: max(1, value("--trials").flatMap(Int.init) ?? 1), out: out)
            }
            guard let path = value("--minutes"), let data = FileManager.default.contents(atPath: path) else {
                print(usage)
                return 2
            }
            var transcript = try Transcript.read(data)
            if let notes = value("--notes") { transcript.notes = try String(contentsOfFile: notes, encoding: .utf8) }
            let start = Date()
            let result = try await writer.write(transcript.input)
            let seconds = Date().timeIntervalSince(start)
            if args.contains("--json") {
                print(String(decoding: try encoder.encode(result.minutes), as: UTF8.self))
            } else {
                print(text(result.minutes))
            }
            FileHandle.standardError.write(Data((summary(result, seconds: seconds, model: modelID) + "\n").utf8))
            return 0
        } catch {
            print("ERROR: \(MinutesCoordinator.explain(error, model: model.name))")
            return 1
        }
    }

    private static var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    private static func summary(_ result: MinutesResult, seconds: Double, model: String) -> String {
        let usage = result.usage
        return String(format: "%.1fs", seconds) + "  parts \(result.parts)  calls \(usage.calls)  retries \(result.retries)"
            + "  tokens in \(usage.input) (cached \(usage.cached)) out \(usage.output) (reasoning \(usage.reasoning))"
            + (cost(usage, model: model).map { String(format: "  $%.5f", $0) } ?? "")
    }

    /// 目で読むための形
    static func text(_ minutes: Minutes) -> String {
        func mark(_ sources: [Int], _ fromNotes: Bool) -> String { sources.isEmpty ? (fromNotes ? "  [メモ]" : "  [根拠なし]") : "  " + sources.map(String.init).joined(separator: ",").wrapped }
        func section(_ title: String, _ lines: [String]) -> String { lines.isEmpty ? "" : "\n## \(title)\n" + lines.map { "- \($0)\n" }.joined() }
        func plain(_ lines: [Minutes.Line]) -> [String] { lines.map { $0.text + mark($0.sources, $0.fromNotes) } }
        return "# \(minutes.title)\n" + section("要点", plain(minutes.summary)) + section("決まったこと", plain(minutes.decisions))
            + section("やること", minutes.actions.map { "\($0.task)（担当: \($0.owner ?? "—")\($0.isOwnerUnconfirmed ? "［要確認］" : "")、期限: \($0.due ?? "—")\($0.isDueUnconfirmed ? "［要確認］" : "")）" + mark($0.sources, $0.fromNotes) })
            + section("決まらなかったこと", plain(minutes.openQuestions)) + minutes.topics.map { section($0.heading, plain($0.points)) }.joined()
    }

    // MARK: - 評価

    private static func readCases(_ folder: URL) throws -> [MinutesEval.Case] {
        try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).filter { $0.pathExtension == "json" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }.map { url in
                do { return try JSONDecoder().decode(MinutesEval.Case.self, from: Data(contentsOf: url)) } catch {
                    throw LLMError.unavailable("\(url.lastPathComponent): \(error)")
                }
            }
    }

    private struct Row: Codable {
        var id: String
        var trial: Int
        var model: String
        var seconds: Double
        var parts: Int?
        var retries: Int?
        var usage: MinutesUsage?
        var cost: Double?
        var error: String?
        var minutes: Minutes?
        var draft: MinutesDraft?
        var report: MinutesCheck.Report?
        var grade: MinutesEval.Grade?
    }

    private static func evaluate(_ cases: [MinutesEval.Case], writer: MinutesWriter, model: String, trials: Int, out: URL) async throws -> Int32 {
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        var rows: [Row] = []
        for c in cases {
            for trial in 1...trials {
                let start = Date()
                var row = Row(id: c.id, trial: trial, model: writer.model.name, seconds: 0)
                do {
                    let result = try await writer.write(c.transcript.input)
                    row.minutes = result.minutes
                    row.report = result.report
                    row.draft = result.draft
                    row.parts = result.parts
                    row.retries = result.retries
                    row.usage = result.usage
                    row.cost = cost(result.usage, model: model)
                } catch MinutesError.empty {
                    row.minutes = Minutes(title: "")
                } catch {
                    row.error = MinutesCoordinator.explain(error, model: writer.model.name)
                }
                row.grade = MinutesEval.grade(row.minutes ?? Minutes(title: ""), c)
                row.seconds = Date().timeIntervalSince(start)
                rows.append(row)
                // 途中で止めても残るように、1 件ごとに書く
                try save(row, to: out)
                print(line(row))
            }
        }
        print(total(rows))
        print("saved: \(out.path)")
        return rows.contains { $0.error != nil } ? 1 : 0
    }

    private static func save(_ row: Row, to folder: URL) throws {
        let name = "\(row.id)-\(row.trial)"
        try encoder.encode(row).write(to: folder.appendingPathComponent(name + ".json"))
        if let minutes = row.minutes { try text(minutes).write(to: folder.appendingPathComponent(name + ".md"), atomically: true, encoding: .utf8) }
    }

    /// 確かめる前の議事録（draft）が残っていれば、確かめるところからやり直す。なければ、採点だけをやり直す
    private static func regrade(folder: URL, results: URL, policy: MinutesCheck.Unsupported) -> Int32 {
        do {
            let cases = Dictionary(try readCases(folder).map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            var rows: [Row] = []
            for url in try FileManager.default.contentsOfDirectory(at: results, includingPropertiesForKeys: nil).sorted(by: { $0.path < $1.path }) where url.pathExtension == "json" {
                // 前の成績は作り直すので読まない（項目が増えると、古い成績は読めない）
                var json = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any] ?? [:]
                json["grade"] = nil
                var row = try decoder.decode(Row.self, from: JSONSerialization.data(withJSONObject: json))
                guard let c = cases[row.id] else { continue }
                if let draft = row.draft, let old = row.minutes {
                    var (minutes, report) = MinutesCheck(MinutesPrompt(c.transcript.input), policy: policy).minutes(draft, engine: old.engine)
                    (minutes.isJoinedOnly, minutes.date) = (old.isJoinedOnly, old.date)
                    // 番号の数は、分けて書いたときの途中の分も入っているので、前のものを使う
                    (report.sources, report.invalidSources) = (row.report?.sources ?? report.sources, row.report?.invalidSources ?? report.invalidSources)
                    (row.minutes, row.report) = (minutes, report)
                }
                row.grade = MinutesEval.grade(row.minutes ?? Minutes(title: ""), c)
                try save(row, to: results)
                rows.append(row)
                print(line(row))
            }
            print(total(rows))
            return 0
        } catch {
            print("ERROR: \(error)")
            return 1
        }
    }

    private static func line(_ row: Row) -> String {
        let grade = row.grade ?? .init()
        var out = "[\(row.id) #\(row.trial)] " + (row.error.map { "ERROR \($0)  " } ?? "") + "\(grade.line)  " + String(format: "%.1fs", row.seconds) + "  parts \(row.parts ?? 1) retries \(row.retries ?? 0)"
        if let usage = row.usage { out += "  in \(usage.input) out \(usage.output)" }
        if let cost = row.cost { out += String(format: "  $%.5f", cost) }
        if let report = row.report { out += "  bad ids \(report.invalidSources)/\(report.sources) unsupported \(report.unsupported.count)" }
        for problem in grade.problems { out += "\n    \(problem)" }
        return out
    }

    private static func total(_ rows: [Row]) -> String {
        let grades = rows.compactMap(\.grade)
        let sum = grades.reduce(into: MinutesEval.Grade()) { $0.add($1) }
        let seconds = rows.map(\.seconds).sorted()
        return "\nTOTAL \(rows.count { $0.error == nil })/\(rows.count) written  \(sum.line)"
            + (seconds.isEmpty ? "" : String(format: "  median %.1fs max %.1fs", seconds[seconds.count / 2], seconds.last!))
            + String(format: "  $%.5f", rows.compactMap(\.cost).reduce(0, +))
    }
}

private extension String {
    var wrapped: String { "[\(self)]" }
}
