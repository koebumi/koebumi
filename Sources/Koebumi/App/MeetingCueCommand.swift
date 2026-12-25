import Foundation

/// 開発用: 会議の質問への答えを、用意した質問と資料で採点する。
///
///     OPENAI_API_KEY=… Koebumi --meeting-cue-eval --cases <json> --materials <ファイルかフォルダ>… [--general] [--max-cost 1] [--concurrency 4] [--out <json>]
///
/// キーは環境変数からだけ読む（キーチェーンは読まない）。`OPENAI_BASE_URL` で偽のサーバーにつなげるのは、このコマンドだけ。
/// 終了コード: 0 = 測り終えた、1 = 始められなかった、3 = 費用の上限で途中でやめた
enum MeetingCueCommand {
    struct Failure: LocalizedError {
        var message: String
        init(_ message: String) { self.message = message }
        var errorDescription: String? { message }
    }

    struct Options: Equatable {
        var cases: URL
        var materials: [URL]
        var isGeneral = false
        var maxCost = 1.0
        var concurrency = 4
        var out: URL?

        init(_ args: [String]) throws {
            func values(_ name: String) -> [String] {
                guard let start = args.firstIndex(of: name) else { return [] }
                return Array(args[(start + 1)...].prefix { !$0.hasPrefix("--") })
            }
            func url(_ path: String) -> URL { URL(fileURLWithPath: (path as NSString).expandingTildeInPath) }
            /// 数でない値を既定の値として扱うと、気づかずに違う条件で測ってしまう
            func number(_ name: String, _ fallback: Double) throws -> Double {
                guard args.contains(name) else { return fallback }
                guard let number = values(name).first.flatMap(Double.init), number.isFinite, number > 0 else { throw Failure("\(name) には 0 より大きい数を指定してください") }
                return number
            }
            guard let cases = values("--cases").first else { throw Failure("--cases <json> を指定してください") }
            self.cases = url(cases)
            materials = values("--materials").map(url)
            guard !materials.isEmpty || !args.contains("--materials") else { throw Failure("--materials の後に、ファイルかフォルダを書いてください") }
            isGeneral = args.contains("--general")
            maxCost = try number("--max-cost", 1)
            concurrency = Int(min(16, max(1, try number("--concurrency", 4))))
            if args.contains("--out") {
                guard let out = values("--out").first else { throw Failure("--out の後に、書き出す場所を書いてください") }
                self.out = url(out)
            }
        }
    }

    struct Case {
        var id: String
        var kind: CueCaseKind
        var request: CueRequest
        /// 答えに含まれるはずの語（正規表現）
        var expect: [String]

        init(_ json: [String: Any]) throws {
            let name = json["id"] as? String ?? "?"
            guard let kind = (json["kind"] as? String).flatMap(CueCaseKind.init), let utterance = json["utterance"] as? String else {
                throw Failure("例 \(name) の kind か utterance を読めません")
            }
            id = name
            self.kind = kind
            request = CueRequest(context: (json["context"] as? [[String: Any]] ?? []).map {
                CueTurn(speaker: $0["speaker"] as? String ?? "相手", text: $0["text"] as? String ?? "")
            }, utterance: utterance)
            expect = try Self.expect(json, kind: kind, name: name)
        }

        /// 書き忘れや型の間違いを空とみなすと、何を答えても合格になる。書き間違えた正規表現は、どの答えにも一致しない。測る前に気づけるようにする
        private static func expect(_ json: [String: Any], kind: CueCaseKind, name: String) throws -> [String] {
            let isNeeded = kind == .inDoc || kind == .partial
            guard let value = json["expect"] else {
                if isNeeded { throw Failure("例 \(name) に expect がありません（答えに含まれるはずの語を、正規表現で書いてください）") }
                return []
            }
            guard let expect = value as? [String] else { throw Failure("例 \(name) の expect は、文字列の配列で書いてください") }
            if expect.isEmpty, isNeeded { throw Failure("例 \(name) の expect が空です。このままでは、何を答えても合格になります") }
            for pattern in expect where pattern.isEmpty || (try? NSRegularExpression(pattern: pattern)) == nil {
                throw Failure("例 \(name) の expect を正規表現として読めません: \(pattern)")
            }
            return expect
        }

        static func load(_ url: URL) throws -> [Case] {
            guard let json = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any], let list = json["cases"] as? [[String: Any]], !list.isEmpty
            else { throw Failure("--cases の JSON に cases がありません") }
            return try list.map(Case.init)
        }
    }

    /// 費用の上限。走っている分は、どれも見積もりいっぱいまでかかるとみなし、合わせて上限を超えるなら始めない
    struct Budget {
        let limit: Double
        private(set) var spent = 0.0
        private(set) var running = 0
        /// 1 件にかかる費用の、多めの見積もり
        private var next: Double

        init(limit: Double, each: Double) { (self.limit, next) = (limit, each) }

        /// 今、もう 1 件始めてよいか。走っているものが安く済めば始められるときも false なので、終わるたびに聞き直す
        mutating func begin() -> Bool {
            guard spent + Double(running + 1) * next <= limit else { return false }
            running += 1
            return true
        }

        /// 見積もりより高くついたら、次からの見積もりを引き上げる
        mutating func end(_ dollars: Double) {
            running -= 1
            spent += dollars
            next = max(next, dollars)
        }
    }

    private static func log(_ text: String) { FileHandle.standardError.write(Data((text + "\n").utf8)) }

    static func run(_ args: [String], environment: [String: String] = ProcessInfo.processInfo.environment) async -> Int32 {
        do {
            return try await evaluate(Options(args), environment)
        } catch {
            log(error.localizedDescription)
            return 1
        }
    }

    private static func evaluate(_ options: Options, _ environment: [String: String]) async throws -> Int32 {
        let cases = try Case.load(options.cases)
        guard let key = environment["OPENAI_API_KEY"], !key.isEmpty else { throw Failure("環境変数 OPENAI_API_KEY にキーを入れてください") }
        var base = CueOpenAIClient.official
        if let other = environment["OPENAI_BASE_URL"], !other.isEmpty {
            guard let url = URL(string: other), url.host != nil else { throw Failure("OPENAI_BASE_URL を読めません") }
            base = url
            log("接続先: \(AppSettings.origin(other))")
        }
        let materials = try load(options.materials), instructions: CueInstructions = options.isGeneral ? .general : .materialsOnly
        if let overflow = CueMaterialsOverflow(materials.documents.map { ($0.title, TokenEstimate.tokens(CueMaterials(documents: [$0]).numberedText)) }) { throw overflow }
        // 測るときは、混雑で落ちた例を減らすため、多めに送り直す
        let engine = CueEngine(materials: materials, instructions: instructions, client: CueOpenAIClient(apiKey: key, maxRetries: 5, base: base))

        // キャッシュに当たらないこともあるので、毎回、資料を書き込み直す費用で見積もる。量の目安は外れることがあるので 1.5 倍にする
        let size = Int(Double(TokenEstimate.tokens(materials.numberedText) + TokenEstimate.tokens(instructions.rules)) * 1.5)
        let each = CuePrice.dollars(CueUsage(input: 2000, cacheWrite: size, output: 1000))
        var budget = Budget(limit: options.maxCost, each: each)
        guard budget.begin() else { throw Failure(String(format: "1 回送るだけで約 $%.3f かかることがあり、上限の $%.2f を超えます", each, options.maxCost)) }
        var warmed = 0.0
        if !materials.documents.isEmpty { warmed = try await engine.warmCalls().reduce(0) { $0 + $1.dollars } }
        budget.end(warmed)

        var results: [Int: [String: Any]] = [:]
        await withTaskGroup(of: (Int, CueOutcome).self) { group in
            var next = 0
            func add() {
                while next < cases.count, budget.running < options.concurrency, budget.begin() {
                    let index = next, request = cases[index].request
                    next += 1
                    group.addTask { (index, await engine.run(request) { _ in }) }
                }
            }
            add()
            for await (index, outcome) in group {
                budget.end(outcome.dollars)
                results[index] = record(cases[index], outcome)
                log("\(cases[index].id): \(outcome.error ?? outcome.text.prefix(40).replacingOccurrences(of: "\n", with: " / "))")
                add()
            }
        }
        let records = results.sorted { $0.key < $1.key }.map(\.value), skipped = cases.count - records.count
        let summary = summary(records, spent: budget.spent, limit: options.maxCost, skipped: skipped)
        if let out = options.out {
            try write(["model": CueInstructions.model, "effort": CueInstructions.effort, "general": options.isGeneral, "concurrency": options.concurrency,
                       "materials": materials.documents.map { ["title": $0.title, "blocks": $0.blocks.count] as [String: Any] }, "summary": summary, "results": records]).write(to: out)
        }
        print(String(decoding: try write(summary), as: UTF8.self))
        return skipped > 0 ? 3 : 0
    }

    private static func write(_ json: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
    }

    /// アプリと同じ読み方で読む。1 つでも読めなければ、条件が変わるので始めない
    static func load(_ urls: [URL]) throws -> CueMaterials {
        var files: [URL] = []
        for url in urls {
            var isFolder: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isFolder) else { throw Failure("資料がありません: \(url.lastPathComponent)") }
            guard isFolder.boolValue else { files.append(url); continue }
            let found = try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)
                .filter { MaterialReader.extensions.contains($0.pathExtension.lowercased()) }
            guard !found.isEmpty else { throw Failure("読める資料がありません: \(url.lastPathComponent)") }
            files += found
        }
        var materials = CueMaterials()
        for file in files.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            do {
                materials.documents.append(MaterialDocument(title: file.lastPathComponent, blocks: try MaterialReader.blocks(file)))
            } catch {
                throw Failure("資料 \(file.lastPathComponent) を読めません: \(error.localizedDescription)")
            }
        }
        return materials
    }

    private static func record(_ item: Case, _ outcome: CueOutcome) -> [String: Any] {
        let answer = outcome.answer
        let grade = outcome.error.map { (pass: false, reason: "エラー: \($0)") } ?? CueGrader.grade(kind: item.kind, expect: item.expect, cue: answer)
        let basis: Any = answer?.kind == .answer ? "\(outcome.basis)" : NSNull()
        return [
            "id": item.id, "kind": item.kind.rawValue, "utterance": item.request.utterance, "text": outcome.text, "pass": grade.pass, "reason": grade.reason,
            "shown": answer != nil && outcome.error == nil, "basis": basis, "sources": outcome.citations.map(\.source), "invalid_sources": outcome.reading?.unknownSources ?? [],
            "error": outcome.error ?? NSNull(), "cost_usd": rounded(outcome.dollars, 6), "retried": outcome.calls.contains { $0.retries > 0 || $0.isResent },
            "first_line": rounded(outcome.firstLine), "completed": rounded(outcome.completed), "cache_read": outcome.calls.reduce(0) { $0 + $1.usage.cacheRead },
        ]
    }

    private static func summary(_ records: [[String: Any]], spent: Double, limit: Double, skipped: Int) -> [String: Any] {
        func count(_ list: [[String: Any]], _ key: String) -> Int { list.filter { $0[key] as? Bool == true }.count }
        var kinds: [String: Any] = [:]
        for (kind, list) in Dictionary(grouping: records, by: { $0["kind"] as? String ?? "" }) {
            kinds[kind] = ["total": list.count, "pass": count(list, "pass"), "shown": count(list, "shown")]
        }
        // 送り直した例は、待った時間が入るので、速さの集計から外す
        let steady = records.filter { $0["shown"] as? Bool == true && $0["retried"] as? Bool != true }
        return [
            "total": records.count, "pass": count(records, "pass"), "failed": records.filter { $0["pass"] as? Bool != true }.compactMap { $0["id"] as? String }, "by_kind": kinds,
            "errors": records.filter { $0["error"] is String }.count, "retried": count(records, "retried"), "skipped_by_max_cost": skipped,
            "with_cache_read": records.filter { $0["cache_read"] as? Int ?? 0 > 0 }.count, "basis": Dictionary(records.compactMap { $0["basis"] as? String }.map { ($0, 1) }, uniquingKeysWith: +),
            "seconds": Dictionary(uniqueKeysWithValues: ["first_line", "completed"].map { key in (key, latency(steady.compactMap { ($0[key] as? NSNumber)?.doubleValue })) }),
            "cost_usd": rounded(spent, 6), "max_cost_usd": limit,
        ]
    }

    private static func latency(_ values: [Double]) -> [String: Any] {
        let sorted = values.sorted()
        guard let last = sorted.last else { return ["count": 0] }
        func at(_ q: Double) -> Double { sorted[min(sorted.count - 1, Int((Double(sorted.count) * q).rounded(.up)) - 1)] }
        return ["count": sorted.count, "median": rounded(at(0.5)), "p90": rounded(at(0.9)), "max": rounded(last)]
    }

    /// JSON に書く数を、読みやすい桁にそろえる
    private static func rounded(_ value: Double?, _ digits: Int = 3) -> Any {
        guard let value, value.isFinite else { return NSNull() }
        return NSDecimalNumber(string: String(format: "%.\(digits)f", value))
    }
}
