// Mac の中だけで、質問の判定・資料の検索・答えを試す（使い捨て）
import Foundation
import FoundationModels
import NaturalLanguage

struct Chunk { var doc: String; var head: String; var text: String; var full: String { "\(head)\n\(text)" } }
func split(_ s: String, _ limit: Int) -> [String] {
    guard s.count > limit else { return [s] }
    var out: [String] = [], cur = ""
    for part in s.split(separator: "。", omittingEmptySubsequences: true).map({ $0 + "。" }) {
        if !cur.isEmpty, cur.count + part.count > limit { out.append(cur); cur = "" }
        cur += part
    }
    if !cur.isEmpty { out.append(cur) }
    return out
}
func chunks(_ dir: URL) throws -> [Chunk] {
    var out: [Chunk] = []
    for url in try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil).sorted(by: { $0.path < $1.path }) where url.pathExtension == "md" {
        var h2 = "", h3 = "", header = "", code = false
        for raw in try String(contentsOf: url, encoding: .utf8).components(separatedBy: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("```") { code.toggle(); continue }
            if code || line.isEmpty { if line.isEmpty { header = "" }; continue }
            if line.hasPrefix("#") { let t = line.drop { $0 == "#" }.trimmingCharacters(in: .whitespaces); if line.hasPrefix("## ") || line.hasPrefix("# ") { h2 = t; h3 = "" } else { h3 = t }; continue }
            if line.hasPrefix("**"), line.count < 60 { h3 = line.replacingOccurrences(of: "**", with: ""); continue }
            if line.hasPrefix("|---") { continue }
            var prefix = ""
            if line.hasPrefix("|") { if header.isEmpty { header = line; continue }; prefix = header + "\n" }
            let head = [url.lastPathComponent, h2, h3].filter { !$0.isEmpty }.joined(separator: " > ")
            for part in split(line, 420) { out.append(Chunk(doc: url.lastPathComponent, head: head, text: prefix + part)) }
        }
    }
    return out
}
func norm(_ s: String) -> [Character] { Array(s.precomposedStringWithCompatibilityMapping.lowercased().filter { $0.isLetter || $0.isNumber }) }
func grams(_ s: String) -> [String] { let c = norm(s); return c.count < 2 ? [] : (0..<(c.count - 1)).map { String(c[$0...($0 + 1)]) } }
struct BM25 {
    var tf: [[String: Int]], len: [Double], idf: [String: Double], avg: Double
    init(_ docs: [String]) {
        tf = docs.map { Dictionary(grams($0).map { ($0, 1) }, uniquingKeysWith: +) }
        len = tf.map { Double($0.values.reduce(0, +)) }; avg = len.reduce(0, +) / Double(len.count)
        var df: [String: Int] = [:]; for t in tf { for k in t.keys { df[k, default: 0] += 1 } }
        let n = Double(docs.count); idf = df.mapValues { log(1 + (n - Double($0) + 0.5) / (Double($0) + 0.5)) }
    }
    func scores(_ q: String) -> [Double] {
        let terms = Set(grams(q))
        return tf.indices.map { i in terms.reduce(0) { s, t in
            guard let f = tf[i][t] else { return s }
            return s + idf[t]! * Double(f) * 2.2 / (Double(f) + 1.2 * (0.25 + 0.75 * len[i] / avg)) } }
    }
}
let emb = NLContextualEmbedding(language: .japanese)
func vector(_ s: String) -> [Double]? {
    guard let emb, let r = try? emb.embeddingResult(for: s, language: .japanese) else { return nil }
    var sum = [Double](repeating: 0, count: emb.dimension), n = 0.0
    r.enumerateTokenVectors(in: s.startIndex..<s.endIndex) { v, _ in for i in v.indices { sum[i] += v[i] }; n += 1; return true }
    let l = sqrt(sum.reduce(0) { $0 + $1 * $1 }); return n == 0 ? nil : sum.map { $0 / l }
}
func rank(_ s: [Double]) -> [Int] { s.indices.sorted { s[$0] > s[$1] } }
func fuse(_ a: [Int], _ b: [Int]) -> [Int] { var r: [Int: Double] = [:]; for l in [a, b] { for (i, d) in l.enumerated() { r[d, default: 0] += 1 / Double(20 + i) } }; return r.keys.sorted { r[$0]! > r[$1]! } }

let args = CommandLine.arguments
func opt(_ k: String, _ d: String) -> String { args.firstIndex(of: k).map { args[$0 + 1] } ?? d }
let cases = (try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: opt("--cases", "")))) as! [String: Any])["cases"] as! [[String: Any]]
let all = try chunks(URL(fileURLWithPath: opt("--materials", "")))
let bm = BM25(all.map(\.full))
func query(_ c: [String: Any]) -> String {
    let ctx = (c["context"] as! [[String: String]]).suffix(2).map { $0["text"]! }.joined(separator: " ")
    return ctx.isEmpty ? c["utterance"] as! String : ctx + " " + (c["utterance"] as! String)
}
let clock = ContinuousClock()
func sec(_ d: Duration) -> Double { (d / .milliseconds(1)).rounded() / 1000 }
func talk(_ c: [String: Any]) -> String {
    let ctx = (c["context"] as! [[String: String]]).map { "\($0["speaker"]!): \($0["text"]!)" }.joined(separator: "\n")
    return (ctx.isEmpty ? "" : "ここまでの会話:\n\(ctx)\n\n") + "相手の発言: \(c["utterance"]!)"
}
switch args[1] {
case "retrieve":
    let gold = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: opt("--gold", "")))) as! [String: String]
    if let emb { if !emb.hasAvailableAssets { print("assets:", try await emb.requestAssets().rawValue) }; try emb.load() }
    let t0 = clock.now; let vecs = all.map { vector($0.full) }; print("chunks", all.count, "embed", sec(clock.now - t0))
    var hit: [String: [Int]] = [:]
    for c in cases { guard let g = gold[c["id"] as! String] else { continue }
        let q = query(c), t = clock.now, a = rank(bm.scores(q)), tb = clock.now, qv = vector(q)
        let b = rank(vecs.map { v in guard let v, let qv else { return -1 }; return zip(v, qv).reduce(0) { $0 + $1.0 * $1.1 } }), te = clock.now
        var row = "\(c["id"]!)"
        for (n, r) in [("bm25", a), ("embed", b), ("fuse", fuse(a, b))] {
            let p = r.firstIndex { all[$0].full.range(of: g, options: .regularExpression) != nil } ?? 999
            hit[n, default: []].append(p); row += "  \(n)=\(p + 1)"
        }
        print(row, sec(tb - t), sec(te - tb))
    }
    for (n, p) in hit.sorted(by: { $0.key < $1.key }) { print(n, [1, 3, 5, 8, 12].map { k in "@\(k)=\(p.filter { $0 < k }.count)/\(p.count)" }.joined(separator: " ")) }
case "judge":
    // 小さいモデルが選びやすいよう、発言の種類を選ばせる
    let kinds = ["質問", "進行の確認", "ほかの人への依頼", "感想や相づち", "説明や報告"]
    let schema = try GenerationSchema(root: DynamicGenerationSchema(name: "Kind", anyOf: kinds), dependencies: [])
    let rules = """
    オンライン会議で相手が話した最後の発言の種類を 1 つ選びます。
    質問: 製品やサービスなど、内容について答えを求めている。「〜が気になっていて」「〜を教えてください」も含む
    進行の確認: 画面や音声が届いているか、時間があるか、もう一度言ってほしい、次に進もう、など会議の進め方
    ほかの人への依頼: 名前で呼びかけた別の人への頼みごと
    感想や相づち: 納得、驚き、ほめ言葉、挨拶。「すごいですね」「便利じゃないですか」も含む
    説明や報告: 自分の状況や経験を話している、独り言
    """
    var ok = 0, times: [Double] = []
    let warm = LanguageModelSession(instructions: rules); _ = try await warm.respond(to: "相手の発言: こんにちは。", schema: schema)
    for c in cases {
        let s = LanguageModelSession(instructions: rules); s.prewarm()
        let t = clock.now
        let r = try await s.respond(to: talk(c), schema: schema, options: GenerationOptions(samplingMode: .greedy)).content
        let v = try r.value(String.self); times.append(sec(clock.now - t))
        let want = ["q", "in_doc", "partial", "not_in_doc"].contains(c["kind"] as! String), got = v == "質問"
        if want == got { ok += 1 }
        print(want == got ? "o" : "x", c["id"]!, times.last!, v, want == got ? "" : c["utterance"]!)
    }
    print("ok", ok, "/", cases.count, "median", times.sorted()[times.count / 2], "max", times.max()!)
case "judge2":
    // 例を付けて Q / N を選ばせる
    let schema = try GenerationSchema(root: DynamicGenerationSchema(name: "Kind", anyOf: ["Q", "N"]), dependencies: [])
    let ex: [(String, String)] = [("それ、料金はいくらですか？", "Q"), ("画面、見えてますか？", "N"), ("なるほど、いいですね。", "N"), ("納期について教えてください。", "Q"), ("山田さん、あとで送ってもらえますか？", "N"), ("前は別のを使ってて、大変だったんですよ。", "N"), ("セキュリティがどうなってるのか気になっていて。", "Q"), ("声、届いてますか？", "N"), ("すごく使いやすそうじゃないですか。", "N"), ("すみません、聞き取れなかったのでもう一度お願いします。", "N"), ("社内のサーバーに置くことってできます？", "Q"), ("では次の話に移りましょうか。", "N")]
    let rules = "オンライン会議で相手が話した最後の発言を分類する。\nQ: 製品や仕事の内容について、答えを求めている\nN: それ以外（相づち、感想、報告、独り言、挨拶、画面や音声や時間など会議の進め方の確認、名前で呼びかけた別の人への依頼）"
    func session() -> LanguageModelSession {
        var e: [Transcript.Entry] = [.instructions(.init(segments: [.text(.init(content: rules))], toolDefinitions: []))]
        for (q, a) in ex { e.append(.prompt(.init(segments: [.text(.init(content: "相手の発言: " + q))]))); e.append(.response(.init(assetIDs: [], segments: [.text(.init(content: a))]))) }
        return LanguageModelSession(transcript: Transcript(entries: e))
    }
    _ = try await session().respond(to: "相手の発言: こんにちは。", schema: schema)
    var ok = 0, times: [Double] = []
    for c in cases {
        let s = session(); s.prewarm()
        let t = clock.now
        let v = try await s.respond(to: talk(c), schema: schema, options: GenerationOptions(samplingMode: .greedy)).content.value(String.self)
        times.append(sec(clock.now - t))
        let want = ["q", "in_doc", "partial", "not_in_doc"].contains(c["kind"] as! String), got = v == "Q"
        if want == got { ok += 1 } else { print("x", c["id"]!, v, c["utterance"]!) }
    }
    print("fm-fewshot ok", ok, "/", cases.count, "median", times.sorted()[times.count / 2], "max", times.max()!)
case "chunks":
    try JSONSerialization.data(withJSONObject: all.map { ["doc": $0.doc, "head": $0.head, "text": $0.text] }).write(to: URL(fileURLWithPath: opt("--out", "")))
case "answer":
    let ctx = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: opt("--ctx", "")))) as! [String: [[String: String]]]
    let k = Int(opt("--k", "10"))!
    let rules = """
    会議中の「自分」に、相手の質問への答えをカンペとして出す。
    渡された資料の一節に書いてあることだけで答える。一般知識や推測で補わない。
    まず、聞かれたことの答えそのものが書いてある一節を探し、その番号を source に書く。似た話題があるだけで、答えが書いていなければ source は 0 にする。
    answer には、そのまま口に出せる短い答えを 1 文で書く。聞かれた数や名前を必ず入れる。source が 0 なら「資料にありません」と書く。
    """
    var out: [[String: Any]] = []
    do { let w = LanguageModelSession(instructions: rules); _ = try await w.respond(to: "準備", options: GenerationOptions(maximumResponseTokens: 1)) } catch {}
    for c in cases.prefix(Int(opt("--limit", "999"))!) { guard let list = ctx[c["id"] as! String]?.prefix(k) else { continue }
        let schema = try GenerationSchema(root: DynamicGenerationSchema(name: "Cue", properties: [
            .init(name: "source", schema: DynamicGenerationSchema(name: "Source", anyOf: (0...list.count).map(String.init))),
            .init(name: "answer", schema: DynamicGenerationSchema(type: String.self))]), dependencies: [])
        let passages = list.enumerated().map { "[\($0.offset + 1)] \($0.element["head"]!)\n\($0.element["text"]!)" }.joined(separator: "\n\n")
        let s = LanguageModelSession(model: SystemLanguageModel(guardrails: .permissiveContentTransformations), instructions: rules), t = clock.now
        var row: [String: Any] = ["id": c["id"]!, "kind": c["kind"]!]
        do {
            let r = try await s.respond(to: "資料:\n\(passages)\n\n\(talk(c))\n\n最後の発言の質問に答える。", schema: schema, options: GenerationOptions(samplingMode: .greedy, maximumResponseTokens: 160)).content
            row["source"] = Int(try r.value(String.self, forProperty: "source")) ?? 0; row["answer"] = try r.value(String.self, forProperty: "answer")
        } catch { row["error"] = "\(error)" }
        row["sec"] = sec(clock.now - t); out.append(row); FileHandle.standardError.write(Data("\(row["id"]!) \(row["sec"]!) \(row["source"] ?? "-") \(row["answer"] ?? row["error"]!)\n".utf8))
    }
    try JSONSerialization.data(withJSONObject: out).write(to: URL(fileURLWithPath: opt("--out", "")))
case "pick":
    // 資料の文に番号を付けて渡し、答えが書いてある文の番号だけを選ばせる。出すのは資料の文そのもの。
    let ctx = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: opt("--ctx", "")))) as! [String: [[String: String]]]
    let two = args.contains("--reason"), shots = !args.contains("--noshots")
    let rules = """
    会議で相手から質問された。答えがそのまま書いてある資料の文を 1 つ選び、番号で答える。
    同じ話題でも、聞かれたことの答えが書いていない文は選ばない。答えの書いてある文が 1 つもなければ 0 と答える。
    """
    func prompt(_ list: [[String: String]], _ q: String) -> String {
        var head = "", o = "資料の文:\n"
        for (i, x) in list.enumerated() { if x["head"]! != head { head = x["head"]!; o += "## \(head)\n" }; o += "\(i + 1): \(x["text"]!)\n" }
        return o + "\n\(q)\n\n答えが書いてある文の番号は？"
    }
    func e(_ h: String, _ t: String) -> [String: String] { ["head": h, "text": t] }
    let bin = [e("給湯器 > 設置", "設置には、幅 60 センチの場所が必要です。"), e("給湯器 > 設置", "工事は半日で終わります。"), e("給湯器 > 保証", "保証は 5 年です。"), e("給湯器 > 保証", "消耗品は保証の対象になりません。"), e("給湯器 > 色", "本体の色は白だけです。")]
    let ex: [(String, String)] = [("相手の発言: 取り付けって、どのくらい時間かかります？", "2"), ("相手の発言: これ、月々の電気代はいくらくらいですか", "0"), ("相手の発言: 黒いのもあったりします？", "5"), ("相手の発言: フィルターが壊れたら、ただで替えてもらえるんですか", "4"), ("相手の発言: 他社のと比べて、売れてるんですか", "0")]
    let base: [Transcript.Entry] = [.instructions(.init(segments: [.text(.init(content: rules))], toolDefinitions: []))] + (shots ? ex.flatMap { [.prompt(.init(segments: [.text(.init(content: prompt(bin, $0.0)))])), .response(.init(assetIDs: [], segments: [.text(.init(content: $0.1))]))] } : [])
    let model = SystemLanguageModel(guardrails: .permissiveContentTransformations)
    _ = two
    var out: [[String: Any]] = []
    do { let w = LanguageModelSession(model: model, transcript: Transcript(entries: base)); _ = try await w.respond(to: "準備", options: GenerationOptions(maximumResponseTokens: 1)) } catch {}
    for c in cases.prefix(Int(opt("--limit", "999"))!) { guard let list = ctx[c["id"] as! String] else { continue }
        let schema = try GenerationSchema(root: DynamicGenerationSchema(name: "Number", anyOf: (0...list.count).map(String.init)), dependencies: [])
        let s = LanguageModelSession(model: model, transcript: Transcript(entries: base)), t = clock.now
        var row: [String: Any] = ["id": c["id"]!, "kind": c["kind"]!]
        do {
            let r = try await s.respond(to: prompt(list, talk(c)), schema: schema, options: GenerationOptions(samplingMode: .greedy, maximumResponseTokens: 8)).content
            let n = Int(try r.value(String.self)) ?? 0; row["source"] = n; row["answer"] = n == 0 ? "資料にありません" : list[n - 1]["text"]!
        } catch { row["error"] = "\(error)" }
        row["sec"] = sec(clock.now - t); out.append(row)
        try JSONSerialization.data(withJSONObject: out).write(to: URL(fileURLWithPath: opt("--out", "")))
    }
case "ask":
    // 会議の前に、資料の一節ごとに「来そうな質問」を作っておく。--shard i/n
    let sh = opt("--shard", "0/1").split(separator: "/").map { Int($0)! }, lim = Int(opt("--limit", "9999"))!
    let cs = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: opt("--chunks", "")))) as! [[String: Any]]
    let rules = """
    製品の資料の一節を読み、その一節に答えが書いてある質問を 4 つ作る。
    会議の相手は資料を読んでいない。資料の用語をそのまま使わず、ふだんの話し言葉で短く聞く。
    4 つは、聞く内容か言い方を変える。一節に答えが書いていない質問は作らない。
    """
    let schema = try GenerationSchema(root: DynamicGenerationSchema(name: "Questions", properties: [.init(name: "questions", schema: DynamicGenerationSchema(arrayOf: DynamicGenerationSchema(type: String.self), minimumElements: 4, maximumElements: 4))]), dependencies: [])
    var out: [String: Any] = [:]; let t0 = clock.now
    for (i, c) in cs.enumerated() where i % sh[1] == sh[0] && i < lim {
        let s = LanguageModelSession(model: SystemLanguageModel(guardrails: .permissiveContentTransformations), instructions: rules)
        do { let r = try await s.respond(to: "\(c["head"]!)\n\(c["text"]!)", schema: schema, options: GenerationOptions(samplingMode: .greedy, maximumResponseTokens: 130)).content
            out["\(i)"] = try r.value([String].self, forProperty: "questions") } catch { out["\(i)"] = ["ERR \(error)"] }
        try JSONSerialization.data(withJSONObject: out).write(to: URL(fileURLWithPath: opt("--out", "")))
    }
    print(out.count, sec(clock.now - t0))
default: print("?")
}
