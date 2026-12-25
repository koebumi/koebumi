import Foundation

/// 音がある所と、印や枠がある所を比べる。時刻は 0.1 秒ごとのマスで数える
struct ProbeCorrelation {
    static let step: TimeInterval = 0.1
    /// 印が音より遅れて付く長さを、この範囲で試す（マスの数。0.1 秒ごと）
    static let lags = -5...20

    struct Match: Equatable {
        /// 音がある間と、ない間に、印があった割合
        var during: Double, without: Double
        /// 印の遅れ（秒）
        var lag: TimeInterval
        var difference: Double { during - without }
    }

    /// 音があるか。0.1 秒ごと
    let sound: [Bool]

    init(sound: [Bool]) { self.sound = sound }

    /// 10 ミリ秒ごとの大きさから決める。いちばん静かな所より十分大きい音だけを数え、文の中の短い間はつなぐ
    init(levels: [Float]) {
        let decibels = levels.map { 20 * log10(max($0, 1e-6)) }
        let quiet = decibels.isEmpty ? -120 : decibels.sorted()[decibels.count / 10]
        let threshold = min(-35, max(-55, quiet + 12))
        var isOn = decibels.map { $0 > threshold }
        func flip(_ value: Bool, shorterThan limit: Int) {
            var i = 0
            while i < isOn.count {
                var end = i
                while end < isOn.count, isOn[end] == isOn[i] { end += 1 }
                if isOn[i] == value, end - i < limit, i > 0, end < isOn.count { for j in i..<end { isOn[j].toggle() } }
                i = end
            }
        }
        flip(false, shorterThan: 30)
        flip(true, shorterThan: 10)
        sound = stride(from: 0, to: isOn.count, by: 10).map { start in isOn[start..<min(start + 10, isOn.count)].filter { $0 }.count >= 5 }
    }

    /// marks は 0.1 秒ごとの、印があったか。調べていない所は nil
    func best(_ marks: [Bool?]) -> Match? {
        var best: Match?
        // 同じくらい合うなら、0 に近いずれを選ぶ
        for lag in Self.lags.sorted(by: { abs($0) < abs($1) }) {
            var on = (count: 0, marked: 0), off = (count: 0, marked: 0)
            for (i, mark) in marks.enumerated() {
                guard let mark, sound.indices.contains(i - lag) else { continue }
                if sound[i - lag] { on = (on.count + 1, on.marked + (mark ? 1 : 0)) } else { off = (off.count + 1, off.marked + (mark ? 1 : 0)) }
            }
            // どちらかが 1 秒もなければ、比べられない
            guard on.count >= 10, off.count >= 10 else { continue }
            let match = Match(during: Double(on.marked) / Double(on.count), without: Double(off.marked) / Double(off.count), lag: Double(lag) * Self.step)
            if abs(match.difference) > abs(best?.difference ?? 0) + 0.001 || best == nil { best = match }
        }
        return best
    }
}

/// 会議の画面の記録（window/）を読んで、何が読めたかを数字と決まった語だけでまとめる
struct ProbeReport {
    enum Failure: Error { case noRecord }

    /// ある印の数の変わり方。変わったところだけを持つ
    private typealias Series = [(time: TimeInterval, count: Int)]

    private struct NameSpan {
        var start: TimeInterval
        var end: TimeInterval
        var rect: ProbeRect
        var element: Int
        var role: String
    }

    private struct Frame {
        var time: TimeInterval
        /// 画像の 1 画素が何ポイントか
        var scale: Double
        /// 画像の左上の、ウインドウの中の位置
        var origin: CGPoint
        /// 画像の中の位置（画素）を、木と同じ、ウインドウの中の位置（ポイント）にする
        func place(_ rect: CGRect) -> CGRect { rect.applying(CGAffineTransform(a: scale, b: 0, c: 0, d: scale, tx: origin.x, ty: origin.y)) }
        var borders: [ProbePixels.Border]
        var cells: ProbePixels.Cells
        var isOnScreen: Bool
    }

    private struct Window {
        var infos: [(time: TimeInterval, info: ProbeEvent.Window)] = []
        var rounds: [ProbeEvent] = []
        /// 木を読んでいる間（ProbeEvent の round）と、読めなくなった所（closed と、返事がなかった skip）。時刻の順
        var reading: [ProbeEvent] = []
        var images: [ProbeEvent] = []
        var skips: [ProbeEvent] = []
        var series: [String: Series] = [:]
        var names: [String: [NameSpan]] = [:]
        var elements = 0
        var closed: [ProbeEvent] = []
        /// 会議だと分かってからの様子
        var statuses: [(start: TimeInterval, end: TimeInterval, status: ProbeEvent.Status)] = []
        /// URL は会議でも、通話のボタンがないと分かった画面だけなら、会議ではない
        var isMeeting: Bool { infos.contains { $0.info.kind != nil } && (statuses.isEmpty || statuses.contains { $0.status.state != .away }) }
        var isUnread: Bool { rounds.isEmpty && images.isEmpty }
    }

    private static let otherBrowser = "ほかのブラウザ"
    private static let sharingMark = "共有中の語がある要素"

    private let folder: URL
    private let events: [ProbeEvent]
    private let brokenLines: Int
    private let redactor = ProbeRedactor()
    private let others: ProbeCorrelation?, me: ProbeCorrelation?

    init(_ folder: URL) throws {
        self.folder = folder
        guard let data = try? Data(contentsOf: MeetingFiles.window(in: folder).appendingPathComponent(MeetingFiles.events)) else { throw Failure.noRecord }
        let decoder = JSONDecoder(), lines = data.split(separator: UInt8(ascii: "\n"))
        let events = lines.compactMap { try? decoder.decode(ProbeEvent.self, from: $0) }.enumerated()
            // 木と画像は別のスレッドが書くので、行の順と時刻の順が少し違うことがある
            .sorted { ($0.element.t, $0.offset) < ($1.element.t, $1.offset) }.map(\.element)
        self.events = events
        brokenLines = lines.count - events.count
        others = ProbeLevels.load(MeetingFiles.systemLevels, audio: MeetingFiles.system, in: folder).map(ProbeCorrelation.init(levels:))
        me = ProbeLevels.load(MeetingFiles.microphoneLevels, audio: MeetingFiles.microphone, in: folder).map(ProbeCorrelation.init(levels:))
    }

    func text() -> String {
        var out: [String] = ["# 会議の画面の記録", ""]
        let windows = replay()
        out += summary(windows)
        // 会議と決められなかったウインドウは、数だけを出す
        for number in windows.keys.sorted() where windows[number]!.isMeeting { out += describe(number, windows[number]!) }
        return out.joined(separator: "\n") + "\n"
    }

    /// text() に出た番号と、元の名前の表を window/ に書く。元の名前を含むので、報告には出さない
    func saveNames() {
        try? Data(redactor.table.utf8).write(to: MeetingFiles.window(in: folder).appendingPathComponent(MeetingFiles.names), options: .atomic)
    }

    // MARK: - 記録をたどる

    private func features(_ node: ProbeNode) -> Set<String> {
        let role = redactor.name(node.role)
        var features: Set<String> = []
        if let subrole = node.subrole { features.insert("副役割 \(redactor.name(subrole))（\(role)）") }
        for name in node.classes ?? [] { features.insert("クラス \(redactor.name(name))（\(role)）") }
        for name in [node.identifier, node.domID].compactMap({ $0 }) { features.insert("識別子 \(redactor.name(name))（\(role)）") }
        for (field, text) in [("題名", node.title), ("説明", node.label), ("値", node.value)] {
            guard let text else { continue }
            let label = redactor.label(text)
            // 誰の印かによらない変化も分かるように、語だけの印も作る
            for word in label.words { features.insert("\(field)に「\(word)」（\(role)）") }
            if label.token != nil { features.insert("\(field) \(label.text)（\(role)）") }
            if !Set(label.words).isDisjoint(with: ProbeRedactor.sharingWords) { features.insert(Self.sharingMark) }
        }
        return features
    }

    private func names(_ node: ProbeNode) -> Set<String> {
        guard node.frame != nil, !["AXButton", "AXMenuButton", "AXTextField", "AXTextArea", "AXLink", "AXMenuBarItem", ProbeNode.webArea, "AXWindow"].contains(node.role) else { return [] }
        return Set([node.title, node.label, node.value].compactMap { $0 }.map(redactor.label).filter(\.isName).compactMap(\.token))
    }

    private func replay() -> [Int: Window] {
        var windows: [Int: Window] = [:]
        var nodes: [Int: [Int: (node: ProbeNode, features: Set<String>, names: Set<String>, since: TimeInterval)]] = [:]
        var counts: [Int: [String: Int]] = [:]
        func count(_ feature: String, _ change: Int, _ number: Int, _ time: TimeInterval) {
            let new = (counts[number]?[feature] ?? 0) + change
            counts[number, default: [:]][feature] = new
            if windows[number]!.series[feature]?.last?.time == time {
                windows[number]!.series[feature]![windows[number]!.series[feature]!.count - 1].count = new
            } else {
                windows[number]!.series[feature, default: []].append((time, new))
            }
        }
        func set(_ id: Int, _ node: ProbeNode?, _ number: Int, _ time: TimeInterval) {
            let old = nodes[number]?[id]
            let features = node.map(features) ?? [], names = node.map(names) ?? []
            for feature in (old?.features ?? []).subtracting(features) { count(feature, -1, number, time) }
            for feature in features.subtracting(old?.features ?? []) { count(feature, 1, number, time) }
            if let old, let rect = old.node.frame {
                for name in old.names {
                    windows[number]!.names[name, default: []].append(NameSpan(start: old.since, end: time, rect: rect, element: id, role: redactor.name(old.node.role)))
                }
            }
            nodes[number, default: [:]][id] = node.map { ($0, features, names, time) }
            windows[number]!.elements = max(windows[number]!.elements, nodes[number]!.count)
        }
        for event in events {
            guard let number = event.w else { continue }
            windows[number] = windows[number] ?? Window()
            switch event.k {
            case .window: if let info = event.window { windows[number]!.infos.append((event.t, info)) }
            case .add, .change: if let id = event.id, let node = event.node { set(id, node, number, event.t) }
            case .remove: for id in event.ids ?? [] { set(id, nil, number, event.t) }
            case .status:
                if let last = windows[number]!.statuses.indices.last { windows[number]!.statuses[last].end = event.t }
                if let status = event.status { windows[number]!.statuses.append((event.t, .infinity, status)) }
            case .closed:
                // 理由がなければ、ウインドウそのものがなくなった
                if event.reason == nil, let last = windows[number]!.statuses.indices.last { windows[number]!.statuses[last].end = event.t }
                for id in nodes[number].map({ $0.keys.sorted() }) ?? [] { set(id, nil, number, event.t) }
                windows[number]!.closed.append(event)
                windows[number]!.reading.append(event)
            case .round:
                windows[number]!.rounds.append(event)
                windows[number]!.reading.append(event)
            case .image: windows[number]!.images.append(event)
            case .skip:
                windows[number]!.skips.append(event)
                if event.part == .tree { windows[number]!.reading.append(event) }
            case .start, .apps, .access, .stop: break
            }
        }
        let end = events.last?.t ?? 0
        for number in windows.keys { if let last = windows[number]!.statuses.indices.last { windows[number]!.statuses[last].end = min(windows[number]!.statuses[last].end, end) } }
        for number in windows.keys { for id in nodes[number].map({ $0.keys.sorted() }) ?? [] { set(id, nil, number, end + 0.001) } }
        return windows
    }

    // MARK: - 全体

    private func summary(_ windows: [Int: Window]) -> [String] {
        var out: [String] = []
        let stop = events.last { $0.k == .stop }
        out.append("- 記録した時間: \(Self.seconds(events.first?.t ?? 0))〜\(Self.seconds(events.last?.t ?? 0))。終わった理由: \(stop?.reason.map(Self.text) ?? "分からない（途中で切れている）")")
        if brokenLines > 0 { out.append("- 読めなかった行: \(brokenLines)") }
        let ids = events.flatMap { $0.apps ?? [] }, known = ids.compactMap(MeetingWindowRules.name)
        out.append("- マイクを使ったアプリ: \(known.isEmpty ? "表にあるアプリはなし" : Self.unique(known).joined(separator: "、"))。表にないアプリ: \(ids.count - known.count) 個")
        for event in events where event.k == .access {
            guard let id = event.bundleID, let level = event.level else { continue }
            out.append("- \(MeetingWindowRules.name(id) ?? Self.otherBrowser) のページの中身（\(Self.seconds(event.t))）: \(Self.text(level, isSettled: event.isSettled == true))")
        }
        for event in events where event.k == .skip && event.w == nil {
            let part = event.part == .image ? "画像" : "木"
            out.append("- \(part)で飛ばしたもの（\(Self.seconds(event.t))）: \(event.reason.map(Self.text) ?? "理由が分からない")\(event.code.map { "、番号 \($0)" } ?? "")")
        }
        for (name, sound) in [("相手の音", others), ("マイクの音", me)] {
            guard let sound = sound?.sound, !sound.isEmpty else {
                out.append("- \(name): 大きさの記録がない")
                continue
            }
            let starts = sound.indices.filter { sound[$0] && ($0 == 0 || !sound[$0 - 1]) }.count
            out.append("- \(name): 音がある所は \(Self.percent(Double(sound.filter { $0 }.count) / Double(sound.count)))、\(starts) 回")
        }
        let meetings = windows.values.filter(\.isMeeting).count
        out.append("- 見つけたウインドウ: 会議 \(meetings) 個、不明 \(windows.values.filter { !$0.isMeeting && !$0.infos.isEmpty }.count) 個")
        return out + [""]
    }

    // MARK: - ウインドウごと

    private func describe(_ number: Int, _ window: Window) -> [String] {
        var out = ["## ウインドウ \(number)", ""]
        var last = ""
        for (time, info) in window.infos {
            let kind = info.kind.map { "\(Self.text($0.service)) の\($0.form == .app ? "アプリ版" : " Web 版")" } ?? "不明"
            let line = "\(kind)、\(MeetingWindowRules.name(info.bundleID) ?? Self.otherBrowser)、理由: \(info.reason.map(Self.text) ?? "決められない")"
                + "、大きさ \(info.width)×\(info.height)、副役割 \(info.subrole.map(redactor.name) ?? "なし")、題名 \(info.title.map { redactor.label($0).text } ?? "残していない")"
            if line != last { out.append("- \(Self.seconds(time)): \(line)") }
            last = line
        }
        func count(_ events: [ProbeEvent], _ part: ProbeEvent.Part?, _ reason: ProbeEvent.Reason) -> Int { events.filter { $0.part == part && $0.reason == reason }.count }
        if window.isUnread {
            let states = window.statuses.map(\.status), reasons = states.compactMap(\.reason) + window.skips.compactMap(\.reason)
            let texts = (states.contains { $0.state == .empty } ? [Self.text(.empty)] : []) + reasons.map(Self.text)
            out.append("- 会議だが読めなかった。理由: \(texts.isEmpty ? "分からない" : Self.unique(texts).joined(separator: "、"))")
        }
        out += describeTime(window)
        out.append("- 会議の画面から移った: \(count(window.closed, nil, .notMeeting)) 回。ウインドウが閉じた: \(window.closed.filter { $0.reason == nil }.count) 回")
        out.append("- 確かめる間に返事がなかった: 木 \(count(window.skips, .tree, .noAnswer)) 回、画像 \(count(window.skips, .image, .noAnswer)) 回")
        for (name, part) in [("木", ProbeEvent.Part.discardedTree), ("画像", .discardedImage)] {
            out.append("- 後で確かめられずに捨てた\(name): 返事がない \(count(window.skips, part, .noAnswer)) 回、URL がない \(count(window.skips, part, .noAddress)) 回、会議の画面でなくなった \(count(window.skips, part, .notMeeting)) 回"
                + (part == .discardedImage ? "、ページの位置が読めない \(count(window.skips, part, .noArea)) 回、位置か大きさが変わった \(count(window.skips, part, .moved)) 回" : ""))
        }

        let rounds = window.rounds, times = rounds.compactMap(\.ms)
        out.append("- 木: 要素は最大 \(window.elements) 個、\(rounds.count) 回読んだ。1 回の時間は\(Self.middle(times, "ミリ秒"))、1 回の要素は\(Self.middle(rounds.compactMap { $0.count.map(Double.init) }, "個"))")
        let complete = rounds.filter { $0.isComplete == true }
        let laps = zip(complete, complete.dropFirst()).map { $1.t - $0.t }
        out.append("  最後まで読めた回: \(complete.count)、1 周の時間は\(Self.middle(laps, "秒"))。多すぎて切った回: \(rounds.filter { $0.isTruncated == true }.count)、返事がなかった回: \(rounds.filter { $0.isBusy == true }.count)")
        let shots = window.skips.filter { $0.part == .image }
        out.append("- 画像: \(window.images.count) 枚、1 枚の時間は\(Self.middle(window.images.compactMap(\.ms), "ミリ秒"))。撮れなかった回数: \(shots.count)")
        for (reason, skips) in Dictionary(grouping: shots, by: \.reason).sorted(by: { ($0.value.count, $1.key?.rawValue ?? "") > ($1.value.count, $0.key?.rawValue ?? "") }) {
            let codes = Self.unique(skips.compactMap { $0.code.map(String.init) })
            out.append("  \(reason.map(Self.text) ?? "理由が分からない"): \(skips.count) 回\(codes.isEmpty ? "" : "（番号 \(codes.prefix(5).joined(separator: "、"))）")、うちウインドウが隠れていた \(skips.filter { $0.isOnScreen == false }.count) 回")
        }
        let frames = load(window.images)
        let hidden = frames.filter { !$0.isOnScreen }
        out.append("  隠れている間に撮れた画像: \(hidden.count) 枚。1 色だけの画像: \(frames.filter(\.cells.isBlank).count) 枚\(frames.count < window.images.count ? "。開けなかった画像: \(window.images.count - frames.count) 枚" : "")")
        out += ["", "### 名前の候補", ""] + describeNames(window)
        out += ["", "### 相手の音と一緒に変わる印", ""] + describeMarks(window)
        out += ["", "### 相手の音と一緒に現れる枠", ""] + describeBorders(window, frames)
        out += ["", "### 画面の共有", ""] + describeSharing(window, frames)
        return out + [""]
    }

    /// 印が出なかったのか、見えていなかったのかを見分けるための、時間の内訳
    private func describeTime(_ window: Window) -> [String] {
        func total(_ matches: (ProbeEvent.Status) -> Bool) -> TimeInterval { window.statuses.filter { matches($0.status) }.reduce(0) { $0 + $1.end - $1.start } }
        let all = total { _ in true }
        guard all > 0 else { return [] }
        func share(_ time: TimeInterval) -> String { "\(Self.seconds(time))（\(Self.percent(time / all))）" }
        func states(_ matches: (ProbeEvent.Status) -> Bool) -> String {
            ProbeEvent.Status.State.allCases.map { state in "\(Self.text(state)) \(share(total { $0.state == state && matches($0) }))" }.joined(separator: "、")
        }
        return ["- 会議だと分かってからの \(Self.seconds(all)): \(states { _ in true })",
                "  分からない時間のうち: 返事がない \(share(total { $0.reason == .noAnswer }))、URL がない \(share(total { $0.reason == .noAddress }))",
                "  一覧にない（別のデスクトップなど）: \(share(total { !$0.isListed }))。その間は \(states { !$0.isListed })"]
    }

    private func describeNames(_ window: Window) -> [String] {
        guard !window.names.isEmpty else { return ["見つからない"] }
        // 会議の名前は、長く出ている。チャットやメニューの短い文は後ろになる
        let ranked = window.names.map { name, spans in (name: name, spans: spans, length: Self.covered(spans)) }.sorted { ($0.length, $1.name) > ($1.length, $0.name) }
        return ["\(ranked.count) 個。出ていた時間の長い順（多ければ 30 個まで）", ""] + ranked.prefix(30).map { name, spans, length in
            let elements = Dictionary(grouping: spans, by: \.element)
            let moves = elements.values.reduce(0) { sum, spans in sum + zip(spans, spans.dropFirst()).filter { $0.rect != $1.rect }.count }
            let xs = spans.map(\.rect.x), ys = spans.map(\.rect.y)
            let roles = Self.unique(spans.map(\.role)).prefix(4).joined(separator: "、")
            return "- \(name): \(Self.seconds(length))、要素 \(elements.count) 個（\(roles)）、動いた \(moves) 回、左上は横 \(xs.min()!)〜\(xs.max()!)・縦 \(ys.min()!)〜\(ys.max()!)"
        }
    }

    private static func covered(_ spans: [NameSpan]) -> TimeInterval {
        var total = 0.0, end = -Double.infinity
        for span in spans.sorted(by: { $0.start < $1.start }) where span.end > end {
            total += span.end - max(span.start, end)
            end = span.end
        }
        return total
    }

    /// 0.1 秒ごとの、印の数。木を読んでいない間は nil
    private func grid(_ window: Window) -> [Bool] {
        guard let last = window.rounds.last?.t else { return [] }
        var isRead = [Bool](repeating: false, count: Int(last / ProbeCorrelation.step) + 1), isWhole = false
        for (i, event) in window.reading.enumerated() {
            switch event.k {
            // 区切った後は、木を最後まで読み終えるまで、何があるか分からない
            case .closed: isWhole = false
            case .round:
                var from = event.t
                if !isWhole, event.isComplete == true {
                    isWhole = true
                    from += (event.ms ?? 0) / 1000
                }
                guard isWhole else { continue }
                // 次の回か区切りが来るまでは、同じ状態が続くとみなす。返事がなければ、そこから分からない
                let next = window.reading.indices.contains(i + 1) ? window.reading[i + 1].t : .infinity
                let first = Int(from / ProbeCorrelation.step)
                for i in first..<max(first, Int(min(event.t + 1.5, next) / ProbeCorrelation.step)) where isRead.indices.contains(i) { isRead[i] = true }
            default: break
            }
        }
        // 中身が出ていない間に印がないのは、見えていないだけ
        for (start, end, status) in window.statuses where status.state == .empty {
            for i in Int(start / ProbeCorrelation.step)..<Int(end / ProbeCorrelation.step) + 1 where isRead.indices.contains(i) { isRead[i] = false }
        }
        return isRead
    }

    private static func values(_ series: Series, _ isRead: [Bool]) -> [Int?] {
        var next = 0, count = 0
        return isRead.indices.map { i in
            let time = Double(i) * ProbeCorrelation.step
            while next < series.count, series[next].time <= time {
                count = series[next].count
                next += 1
            }
            return isRead[i] ? count : nil
        }
    }

    /// いちばん少ないときより多い間を、印があるとみなす。ほかの人のタイルにも同じクラスがあっても、増減で分かる
    private static func marks(_ values: [Int?]) -> [Bool?]? {
        let known = values.compactMap { $0 }
        guard let low = known.min(), let high = known.max(), low < high else { return nil }
        return values.map { $0.map { $0 > low } }
    }

    private static func changes(_ marks: [Bool?]) -> Int {
        let known = marks.compactMap { $0 }
        return zip(known, known.dropFirst()).filter { $0 != $1 }.count
    }

    private struct Ranked {
        var name: String
        var match: ProbeCorrelation.Match
        var mine: ProbeCorrelation.Match?
        var changes: Int

        var line: String {
            "- \(name): 鳴っている間 \(percent(match.during))、いない間 \(percent(match.without))、差 \(points(match.difference))、ずれ \(String(format: "%+.1f", match.lag)) 秒、切り替わり \(changes) 回"
                + (mine.map { "、マイクの音との差 \(points($0.difference))" } ?? "")
        }

        private func points(_ value: Double) -> String { String(format: "%+.0f", value * 100) }
    }

    private func rank(_ marks: [Bool?], _ name: String) -> Ranked? {
        let changes = Self.changes(marks)
        // 1 度だけ変わったものは、画面を開いたことなどで、話し始めと話し終わりには付いてこない
        guard changes >= 2, let match = others?.best(marks), abs(match.difference) >= 0.1 else { return nil }
        return Ranked(name: name, match: match, mine: me?.best(marks), changes: changes)
    }

    private static let cannotCompare = "相手の音の大きさがないか、音のある所とない所のどちらかが短すぎて、比べられない"

    private var canCompare: Bool {
        guard let sound = others?.sound else { return false }
        return sound.filter { $0 }.count >= 10 && sound.filter { !$0 }.count >= 10
    }

    private func describeMarks(_ window: Window) -> [String] {
        guard canCompare else { return [Self.cannotCompare] }
        let isRead = grid(window)
        let ranked = window.series.compactMap { name, series in Self.marks(Self.values(series, isRead)).flatMap { rank($0, name) } }
            .sorted { (abs($0.match.difference), $1.name) > (abs($1.match.difference), $0.name) }
        guard let first = ranked.first else { return ["見つからない"] }
        return ["\(ranked.count) 個。いちばん合う印のずれは \(String(format: "%+.1f", first.match.lag)) 秒（プラスは、印が音より遅い）。差の大きい順に 25 個まで。差がマイナスの印は、鳴っている間に消える", ""]
            + ranked.prefix(25).map(\.line)
    }

    // MARK: - 画像

    private func load(_ images: [ProbeEvent]) -> [Frame] {
        let window = MeetingFiles.window(in: folder)
        let frames = Locked([Frame?](repeating: nil, count: images.count))
        DispatchQueue.concurrentPerform(iterations: images.count) { i in
            autoreleasepool {
                let image = images[i]
                // 記録を書き換えられても、フォルダの外は読まない
                guard let file = image.file, !file.contains("/"), let width = image.width, width > 0,
                      let pixels = ProbePixels.load(window.appendingPathComponent(file), width: width) else { return }
                let frame = Frame(time: image.t + (image.ms ?? 0) / 2000, scale: Double(width) / Double(pixels.width), origin: image.area?.cgRect.origin ?? .zero, borders: pixels.borders(),
                                  cells: pixels.cells(), isOnScreen: image.isOnScreen != false)
                frames.withLock { $0[i] = frame }
            }
        }
        return frames.value.compactMap { $0 }
    }

    /// 画像を撮った時刻の値を、前後 0.3 秒の間の値とみなす
    private static func spread(_ values: [(time: TimeInterval, isOn: Bool)]) -> [Bool?] {
        guard let last = values.last?.time else { return [] }
        var marks = [Bool?](repeating: nil, count: Int((last + 0.3) / ProbeCorrelation.step) + 1)
        var near = [Double](repeating: .infinity, count: marks.count)
        for (time, isOn) in values {
            for i in max(0, Int((time - 0.3) / ProbeCorrelation.step))...Int((time + 0.3) / ProbeCorrelation.step) where marks.indices.contains(i) {
                let distance = abs(Double(i) * ProbeCorrelation.step - time)
                if distance < near[i] { (marks[i], near[i]) = (isOn, distance) }
            }
        }
        return marks
    }

    private func describeBorders(_ window: Window, _ frames: [Frame]) -> [String] {
        guard !frames.isEmpty else { return ["画像がない"] }
        guard canCompare else { return [Self.cannotCompare] }
        struct Group {
            var color: ProbeColor
            var rect: CGRect?
            var frames: Set<Int> = []
        }
        var colors: [Group] = [], places: [Group] = []
        for (i, frame) in frames.enumerated() {
            for border in frame.borders {
                let rect = frame.place(border.rect)
                func add(_ groups: inout [Group], _ rect: CGRect?) {
                    let j = groups.firstIndex { group in
                        group.color.distance(border.color) <= 90 && (rect.map { ProbePixels.isSame($0, group.rect ?? .null, within: 8) } ?? true)
                    }
                    if let j { groups[j].frames.insert(i) } else { groups.append(Group(color: border.color, rect: rect, frames: [i])) }
                }
                add(&colors, nil)
                add(&places, rect)
            }
        }
        func ranked(_ groups: [Group], _ name: (Group) -> String) -> [Ranked] {
            groups.compactMap { group in
                rank(Self.spread(frames.enumerated().map { ($1.time, group.frames.contains($0)) }), name(group))
            }.sorted { ($0.match.difference, $1.name) > ($1.match.difference, $0.name) }.filter { $0.match.difference > 0 }
        }
        let byColor = ranked(colors) { "色 \($0.color.text) の枠（どこかにある）" }
        guard !byColor.isEmpty else { return ["見つからない（枠の形は \(places.count) 通り、どれも相手の音と一緒に変わらない）"] }
        let byPlace = ranked(places) { group in
            let rect = group.rect ?? .zero
            return "横 \(Int(rect.minX))・縦 \(Int(rect.minY))・大きさ \(Int(rect.width))×\(Int(rect.height))、色 \(group.color.text)、重なる名前 \(names(window, rect, group.frames.map { frames[$0].time }))"
        }
        return ["色ごと（5 色まで）:"] + byColor.prefix(5).map(\.line) + ["", "場所ごと（10 か所まで）:"] + (byPlace.isEmpty ? ["見つからない"] : byPlace.prefix(10).map(\.line))
    }

    /// 枠が出ていた間に、その中に真ん中があった名前の候補。多く重なったものから 4 つまで
    private func names(_ window: Window, _ rect: CGRect, _ times: [TimeInterval]) -> String {
        let found = window.names.compactMap { name, spans -> (name: String, count: Int)? in
            let inside = spans.filter { rect.contains(CGPoint(x: $0.rect.cgRect.midX, y: $0.rect.cgRect.midY)) }
            let count = times.filter { time in inside.contains { $0.start <= time && time < $0.end } }.count
            return count * 2 >= times.count && count > 0 ? (name, count) : nil
        }.sorted { ($0.count, $1.name) > ($1.count, $0.name) }
        return found.isEmpty ? "なし" : found.prefix(4).map(\.name).joined(separator: "・") + (found.count > 4 ? " ほか \(found.count - 4) 個" : "")
    }

    private func describeSharing(_ window: Window, _ frames: [Frame]) -> [String] {
        var out: [String] = []
        // 2 秒ずつの、いちばん大きい動かない領域
        let still = frames.indices.compactMap { i -> (time: TimeInterval, share: Double, rect: CGRect, detail: Double)? in
            var first = i
            while first > 0, frames[i].time - frames[first - 1].time <= 2.2 { first -= 1 }
            guard frames[i].time - frames[first].time >= 1.4, let found = ProbePixels.largestStill(frames[first...i].map(\.cells)) else { return nil }
            let cells = frames[i].cells, size = Double(ProbePixels.cell)
            return (frames[i].time, Double(found.rect.width * found.rect.height) / Double(cells.columns * cells.rows),
                    frames[i].place(found.rect.applying(CGAffineTransform(scaleX: size, y: size))), found.detail)
        }
        func text(_ still: (time: TimeInterval, share: Double, rect: CGRect, detail: Double)) -> String {
            "\(Int(still.rect.width))×\(Int(still.rect.height))（横 \(Int(still.rect.minX))・縦 \(Int(still.rect.minY))、撮った範囲の \(Self.percent(still.share))、模様のある所 \(Self.percent(still.detail))）"
        }
        if let largest = still.max(by: { $0.share < $1.share }) { out.append("- 2 秒以上動かない、いちばん大きい領域: \(text(largest))、\(Self.seconds(largest.time))") }
        let isRead = grid(window)
        var starts: [TimeInterval] = []
        if let marks = window.series[Self.sharingMark].flatMap({ Self.marks(Self.values($0, isRead)) }) {
            for i in marks.indices.dropFirst() where marks[i] == true && marks[i - 1] == false { starts.append(Double(i) * ProbeCorrelation.step) }
            out.append("- 共有中の語が現れた: \(starts.count) 回")
        } else {
            out.append("- 共有中の語が現れるか消えるかする所: なし")
        }
        if starts.isEmpty {
            // 語がないアプリでは、動かない領域が急に大きくなった所を、共有の始まりかもしれないとみなす
            for (old, new) in zip(still, still.dropFirst(4)) where new.share - old.share >= 0.25 && new.time - (starts.last ?? -.infinity) > 10 { starts.append(new.time - 2) }
            if !starts.isEmpty { out.append("- 動かない領域が急に大きくなった所を、共有の始まりとみなした（語では分からない）: \(starts.count) 回") }
        }
        let values = starts.isEmpty ? [:] : window.series.mapValues { Self.values($0, isRead) }
        for start in starts.prefix(5) {
            out.append("- \(Self.seconds(start)) に始まった共有")
            if let before = still.last(where: { $0.time < start }), let after = still.first(where: { $0.time >= start + 3 }) {
                out.append("  動かない領域: 前 \(text(before)) → 後 \(text(after))")
            }
            func average(_ values: [Int?], _ from: TimeInterval, _ to: TimeInterval) -> Double? {
                let range = Int(max(0, from) / ProbeCorrelation.step)..<max(Int(max(0, from) / ProbeCorrelation.step), Int(max(0, to) / ProbeCorrelation.step))
                let known = values[range.clamped(to: values.indices)].compactMap { $0 }
                return known.count < 10 ? nil : Double(known.reduce(0, +)) / Double(known.count)
            }
            let grown = values.compactMap { name, values -> (name: String, before: Double, after: Double)? in
                guard name != Self.sharingMark, let before = average(values, start - 8, start - 1), let after = average(values, start + 1, start + 9), after - before >= 0.7 else { return nil }
                return (name, before, after)
            }.sorted { ($0.before, $1.after, $0.name) < ($1.before, $0.after, $1.name) }
            out.append(grown.isEmpty ? "  増えた印: なし" : "  増えた印: \(grown.count) 個（前になかったものから 20 個まで）")
            out += grown.prefix(20).map { "  - \($0.name): \(String(format: "%.1f → %.1f", $0.before, $0.after)) 個" }
        }
        return out
    }

    // MARK: - 書き方

    private static func unique(_ values: [String]) -> [String] {
        var seen: Set<String> = []
        return values.filter { seen.insert($0).inserted }
    }

    private static func seconds(_ time: TimeInterval) -> String { String(format: "%.1f 秒", time) }
    fileprivate static func percent(_ value: Double) -> String { String(format: "%.0f%%", value * 100) }

    /// 中央値と最大
    private static func middle(_ values: [Double], _ unit: String) -> String {
        guard !values.isEmpty else { return "記録なし" }
        let sorted = values.sorted(), n = sorted.count
        let median = n % 2 == 1 ? sorted[n / 2] : (sorted[n / 2 - 1] + sorted[n / 2]) / 2
        return String(format: "中央値 %.1f・最大 %.1f ", median, sorted[n - 1]) + unit
    }

    private static func text(_ service: MeetingWindowKind.Service) -> String {
        switch service {
        case .zoom: "Zoom"
        case .teams: "Teams"
        case .meet: "Meet"
        }
    }

    private static func text(_ reason: MeetingWindowRules.Reason) -> String {
        switch reason {
        case .document: "ウインドウの URL"
        case .webArea: "ページの URL"
        case .title: "アプリの決まった題名"
        case .controls: "通話のボタン"
        }
    }

    private static func text(_ state: ProbeEvent.Status.State) -> String {
        switch state {
        case .read: "読めた"
        case .empty: "中身が出ない"
        case .unknown: "分からない"
        case .away: "会議の画面でない"
        }
    }

    private static func text(_ level: ProbeAccess.Level, isSettled: Bool) -> String {
        switch level {
        case .untouched: "何も頼まずに読めた"
        case .manual: "AXManualAccessibility \(isSettled ? "で読めた" : "を頼んだ")"
        case .enhanced: "AXEnhancedUserInterface \(isSettled ? "で読めた" : "を頼んだ")"
        case .unreadable: "どの頼み方でも、まだ読めない"
        }
    }

    private static func text(_ reason: ProbeEvent.Reason) -> String {
        switch reason {
        case .noAccessibility: "アクセシビリティの許可がない"
        case .noScreenCapture: "画面収録の許可がない"
        case .notListed: "撮る側の一覧にウインドウがない"
        case .captureFailed: "撮影が失敗した"
        case .encodeFailed: "画像を書けない"
        case .captureStuck: "撮影が返ってこない"
        case .listStuck: "ウインドウの一覧が返ってこない"
        case .noAnswer: "会議の画面だと確かめる間に返事がなかった"
        case .noAddress: "会議のウインドウの URL が読めなかった"
        case .notMeeting: "会議の画面ではなくなった"
        case .noArea: "会議のページの位置が読めなかった"
        case .moved: "撮る間に位置か大きさが変わった"
        case .noWindowNumber: "ウインドウの番号を引けない"
        case .settingUnreadable: "設定がないので、変えなかった"
        case .settingNotRemembered: "設定の控えを書けないので、変えなかった"
        case .settingNotRestored: "変えた設定を戻せなかった（次の起動か録音で、もう一度戻す）"
        case .lowDisk: "ディスクの空きが少ない"
        case .sizeLimit: "記録が大きさの上限に達した"
        case .writeFailed: "記録を書けない"
        case .timeLimit: "10 分たった"
        case .recordingStopped: "録音が止まった"
        }
    }
}

private func percent(_ value: Double) -> String { ProbeReport.percent(value) }
