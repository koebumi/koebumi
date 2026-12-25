import Foundation

/// アクセシビリティの木の要素。本物では AXUIElement、テストでは作った番号を入れる
struct ProbeElement: Hashable, @unchecked Sendable {
    let raw: AnyHashable
    init(_ raw: AnyHashable) { self.raw = raw }
}

/// ウインドウの中の位置（ポイント）。左上が原点
struct ProbeRect: Codable, Hashable, Sendable {
    var x: Int, y: Int, width: Int, height: Int

    init(x: Int, y: Int, width: Int, height: Int) { (self.x, self.y, self.width, self.height) = (x, y, width, height) }

    /// 整数にできない値（無限大など）と、桁の大きすぎる値は、位置がないとみなす
    init?(_ rect: CGRect) {
        let values = [rect.origin.x, rect.origin.y, rect.size.width, rect.size.height]
        guard values.allSatisfy({ $0.isFinite && abs($0) < 1_000_000 }) else { return nil }
        self.init(x: Int(values[0].rounded()), y: Int(values[1].rounded()), width: Int(values[2].rounded()), height: Int(values[3].rounded()))
    }

    var cgRect: CGRect { CGRect(x: x, y: y, width: width, height: height) }

    func moved(from origin: CGPoint) -> ProbeRect { ProbeRect(cgRect.offsetBy(dx: -origin.x, dy: -origin.y)) ?? self }
}

/// 要素 1 つから読んだもの
struct ProbeNode: Codable, Equatable, Sendable {
    /// 文の長さの上限。長いチャットや資料の文を、ため込まない
    static let maxText = 300

    var role = ""
    var subrole: String?
    var identifier: String?
    /// ページの要素の id
    var domID: String?
    /// ページの要素の class
    var classes: [String]?
    var title: String?
    /// AXDescription。画面の外の人に読み上げる名前
    var label: String?
    var value: String?
    var url: String?
    var frame: ProbeRect?

    static let webArea = "AXWebArea", scrollArea = "AXScrollArea"
    /// ブラウザのタブ。ほかのページの題名が入っている
    static let tabSubrole = "AXTabButton"

    /// 入れ物と、ウインドウの枠のボタンのほか。中身を出していないページにも、入れ物だけはあることがある
    var isContent: Bool {
        !["AXWindow", "AXGroup", Self.scrollArea, "AXSplitGroup", "AXUnknown", Self.webArea].contains(role)
            && !["AXCloseButton", "AXMinimizeButton", "AXZoomButton", "AXFullScreenButton"].contains(subrole)
    }
}

enum ProbeRead {
    case node(ProbeNode, children: [ProbeElement])
    /// もうない
    case gone
    /// 会議アプリが、決めた時間の中に返事をしない
    case busy
    /// いつも返事がないので、聞かなかった
    case skipped
}

/// アクセシビリティの木を、少しずつ読んで前との違いを出す。1 つのウインドウに 1 つ作る。
/// 会議アプリは、1 要素を聞かれるたびに画面の処理を止めて答える。大きい木は 1 回で読み切らず、続きを次の回に読む
struct ProbeTreeReader {
    struct Limits {
        /// 1 回に読む要素の数
        var elements = 500
        /// 1 つのウインドウで覚える要素の数。これを超えた分は読まない
        var total = 8000
        /// 1 回の初めに読み直す、最近変わった要素の数。木を 1 周するのに何秒もかかると、話し中の印が付いて消えるのを見落とす
        var recent = 80
        /// 変わった後、この間は毎回読み直す（秒）
        var recentFor: TimeInterval = 30
        /// 1 つの要素の子の数
        var children = 1000
        /// 中身の要素がこれより少なければ、中身を出していないページとみなす
        var content = 5
    }

    enum Change: Equatable {
        case add(id: Int, parent: Int?, ProbeNode)
        case change(id: Int, ProbeNode)
        case remove([Int])
    }

    struct Round: Equatable {
        /// 読んだ要素の数
        var count = 0
        /// この回で、木を最後まで読み終えた
        var isComplete = false
        /// 要素が多すぎて、読まなかったところがある
        var isTruncated = false
        /// 返事がなかった
        var isBusy = false
        /// ウインドウがもうない
        var isGone = false
    }

    private struct Known {
        var id: Int
        var parent: ProbeElement?
        var node: ProbeNode
        var children: [ProbeElement]
        /// 最後に読んだ周
        var pass: Int
    }

    private let root: ProbeElement
    private let limits: Limits
    private var known: [ProbeElement: Known] = [:]
    private var nextID = 0
    private var changedAt: [ProbeElement: TimeInterval] = [:]
    // 今の周。まだ読んでいない要素と、次に読む位置
    private var queue: [(element: ProbeElement, parent: ProbeElement?)] = []
    private var cursor = 0
    private var queued: Set<ProbeElement> = []
    private var pass = 0
    private var isTruncated = false
    /// 読めなかった要素があり、「見つからなかったから消えた」とは言えない
    private var hasHoles = false
    /// 最初の 1 周では、見つけた要素をどれも「変わった」としない
    private var isFirst = true
    /// 木を最後まで読んだことがある
    var isWhole: Bool { !isFirst }
    /// 中身が読めたか。読み終わるまで分からなければ nil
    var hasContent: Bool? { known.values.lazy.filter(\.node.isContent).prefix(limits.content).count == limits.content ? true : isFirst ? nil : false }

    init(root: ProbeElement, limits: Limits = Limits()) {
        self.root = root
        self.limits = limits
    }

    /// 覚えている要素の数
    var count: Int { known.count }
    func contains(_ element: ProbeElement) -> Bool { known[element] != nil }
    func parent(of element: ProbeElement) -> ProbeElement? { known[element]?.parent }

    /// いちばん外側のページと、その外側のスクロールする領域
    var page: (element: ProbeElement, scrolls: [ProbeElement])? {
        // 番号は、上にある要素から順に付く
        guard let page = known.filter({ $0.value.node.role == ProbeNode.webArea }).min(by: { $0.value.id < $1.value.id }) else { return nil }
        var scrolls: [ProbeElement] = [], next = page.value.parent
        while let element = next, let above = known[element] {
            if above.node.role == ProbeNode.scrollArea { scrolls.append(element) }
            next = above.parent
        }
        return (page.key, scrolls)
    }

    /// 1 回分を読む。hasTime が false を返したら、続きを次の回に残す。
    /// hasTimeForRecent は、最近変わった要素の読み直しに使ってよい時間。全部を使うと、変化の多い画面では残りの要素にいつまでも進めない
    mutating func step(at now: TimeInterval, hasTime: () -> Bool, hasTimeForRecent: () -> Bool = { true }, read: (ProbeElement) -> ProbeRead, emit: (Change) -> Void) -> Round {
        var round = Round()
        changedAt = changedAt.filter { now - $0.value <= limits.recentFor && known[$0.key] != nil }
        // 最近変わった要素。その下に新しくできた要素も、続けて読む
        var recent = changedAt.sorted { ($0.value, known[$1.key]?.id ?? 0) > ($1.value, known[$0.key]?.id ?? 0) }.prefix(limits.recent)
            .map { (element: $0.key, parent: known[$0.key]?.parent) }[...]
        // 新しい木が大きくても、1 周を進める分を残す
        while round.count < limits.elements / 2, hasTime(), hasTimeForRecent(), let (element, parent) = recent.popFirst() {
            // 先に読んだ要素と一緒に消えた
            if known[element] == nil, parent.map({ known[$0] == nil }) ?? true { continue }
            let added = visit(element, parent: parent, at: now, &round, read, emit)
            if round.isBusy || round.isGone { return finished(round) }
            recent = added.map { (element: $0, parent: Optional(element)) }[...] + recent
        }
        if cursor >= queue.count { startPass() }
        while cursor < queue.count, round.count < limits.elements, hasTime() {
            let (element, parent) = queue[cursor]
            cursor += 1
            // 親が先に消えた
            if let parent, known[parent] == nil { continue }
            if known[element]?.pass != pass { visit(element, parent: parent, at: now, &round, read, emit) }
            if round.isGone { return finished(round) }
            for child in known[element]?.children ?? [] where !queued.contains(child) {
                guard queued.count < limits.total else {
                    isTruncated = true
                    break
                }
                queued.insert(child)
                queue.append((child, element))
            }
            if round.isBusy { return finished(round) }
        }
        if cursor >= queue.count {
            round.isComplete = true
            isFirst = false
            if !hasHoles, !isTruncated {
                let lost = known.filter { $0.value.pass != pass }.map(\.key)
                for element in lost { remove(element, emit) }
            }
        }
        return finished(round)
    }

    private func finished(_ round: Round) -> Round {
        var round = round
        round.isTruncated = isTruncated
        return round
    }

    private mutating func startPass() {
        pass += 1
        queue = [(root, nil)]
        queued = [root]
        cursor = 0
        isTruncated = false
        hasHoles = false
    }

    /// 1 つ読んで、違いを出す。新しく現れた子を返す
    @discardableResult
    private mutating func visit(_ element: ProbeElement, parent: ProbeElement?, at now: TimeInterval, _ round: inout Round,
                                _ read: (ProbeElement) -> ProbeRead, _ emit: (Change) -> Void) -> [ProbeElement] {
        round.count += 1
        switch read(element) {
        case .busy:
            round.isBusy = true
            hasHoles = true
            return []
        case .skipped:
            hasHoles = true
            return []
        case .gone:
            remove(element, emit)
            if element == root { round.isGone = true }
            return []
        case .node(let node, var children):
            if children.count > limits.children {
                children = Array(children.prefix(limits.children))
                isTruncated = true
            }
            guard var old = known[element] else {
                guard known.count < limits.total else {
                    isTruncated = true
                    return []
                }
                known[element] = Known(id: nextID, parent: parent, node: node, children: children, pass: pass)
                emit(.add(id: nextID, parent: parent.flatMap { known[$0]?.id }, node))
                nextID += 1
                if !isFirst { changedAt[element] = now }
                return children.filter { known[$0] == nil }
            }
            let removed = Set(old.children).subtracting(children), added = children.filter { known[$0] == nil }
            if old.node != node { emit(.change(id: old.id, node)) }
            if !isFirst, old.node != node || !removed.isEmpty || !added.isEmpty { changedAt[element] = now }
            (old.node, old.children, old.parent, old.pass) = (node, children, parent, pass)
            known[element] = old
            // 別の親の下に移っただけの要素は、消さない
            for child in removed where known[child]?.parent == element { remove(child, emit) }
            return added
        }
    }

    /// 要素を、下にあるものごと消す
    private mutating func remove(_ element: ProbeElement, _ emit: (Change) -> Void) {
        var waiting = [element], ids: [Int] = []
        while let next = waiting.popLast() {
            guard let gone = known.removeValue(forKey: next) else { continue }
            changedAt[next] = nil
            ids.append(gone.id)
            waiting += gone.children.filter { known[$0]?.parent == next }
        }
        if !ids.isEmpty { emit(.remove(ids.sorted())) }
    }
}

/// ウインドウの中の、いちばん外側のページを、上から順に探す。1 回で見終わらなければ、続きを次に見る
struct ProbePageSearch {
    enum Result {
        /// scrolls は、ページの外側のスクロールする領域。ページの位置は、見えている範囲より大きいことがある
        case found(ProbeElement, ProbeNode, scrolls: [ProbeElement])
        /// 最後まで見たが、なかった
        case none
        case more
    }

    /// ページは、ふつう 40 個ほど見れば見つかる
    private static let limit = 2000
    private var queue: [(element: ProbeElement, scrolls: [ProbeElement])]
    private var seen: Set<ProbeElement>
    private var next = 0

    init(_ window: ProbeElement) { (queue, seen) = ([(window, [])], [window]) }

    mutating func step(hasTime: () -> Bool, read: (ProbeElement) -> ProbeRead, accept: (ProbeNode) -> Bool = { _ in true }) -> Result {
        while next < queue.count, next < Self.limit {
            guard hasTime() else { return .more }
            var (element, scrolls) = queue[next]
            next += 1
            guard case .node(let node, let children) = read(element) else { continue }
            if node.role == ProbeNode.webArea {
                if accept(node) { return .found(element, node, scrolls: scrolls) }
            } else if node.subrole != ProbeNode.tabSubrole {
                if node.role == ProbeNode.scrollArea { scrolls.append(element) }
                for child in children where seen.insert(child).inserted { queue.append((child, scrolls)) }
            }
        }
        return .none
    }
}

/// ページの中身を出してもらう頼み方を、弱いものから順に試す。1 つのアプリに 1 つ作る
struct ProbeAccess {
    /// 中身が読めたときの頼み方
    enum Level: String, Codable, CaseIterable, Sendable {
        /// 何もしなくても読めた
        case untouched
        case manual, enhanced
        /// どれでも、まだ読めない
        case unreadable
    }

    enum Outcome: Equatable {
        /// 真にした。変わったかを確かめられなかったときも入れる
        case asked
        /// もともと真だった。変えずに待つ
        case alreadyOn
        /// 設定がない、断られた、控えを書けない
        case unavailable
        /// 返事がなかった。後でやり直す
        case noAnswer
    }

    /// 頼んだ後、木ができるのを待つ時間（秒）
    static let patience: TimeInterval = 3
    /// 頼み直す間隔（秒）。ほかのアプリと設定を取り合って、切り替え続けないため
    static let askAgainEvery: TimeInterval = 10
    static let steps: [(level: Level, attribute: String)] = [(.manual, "AXManualAccessibility"), (.enhanced, "AXEnhancedUserInterface")]

    /// 最後に真にしたもの
    private(set) var level = Level.untouched
    /// 読めたら true。後でページを移って一瞬読めなくなっても、さらに強く頼まない
    private(set) var isReadable = false
    private var next = 0
    private var waitsSince: TimeInterval?
    /// 初めに見た値。真だったものは、頼み直しても、会議の後に偽へ戻さない
    private var first: [String: Bool]
    /// 1 度は真だったもの。偽に戻っていたら、頼み直す
    private var wasOn: Set<String>
    private var askedAt = -TimeInterval.infinity

    init(first: [String: Bool]) { (self.first, wasOn) = (first, Set(first.filter(\.value).keys)) }

    /// 中身が読めたかを伝える。空のまま待ち終わっていれば、偽に戻った設定を頼み直すか、次の設定を頼む。伝えることができたら、それを返す
    mutating func observe(hasContent: Bool, at now: TimeInterval, ask: (_ attribute: String, _ wasOnAtFirst: Bool) -> Outcome) -> (level: Level, isSettled: Bool)? {
        if hasContent {
            waitsSince = nil
            guard !isReadable else { return nil }
            isReadable = true
            return (level, true)
        }
        // 聞かれたことで木を作り始めるアプリもあるので、最初も少し待つ
        guard let since = waitsSince else {
            waitsSince = now
            return nil
        }
        guard now - since >= Self.patience else { return nil }
        waitsSince = now
        if now - askedAt >= Self.askAgainEvery {
            var isAsked = false
            for step in Self.steps where wasOn.contains(step.attribute) {
                let outcome = ask(step.attribute, first[step.attribute] == true)
                if outcome == .asked || outcome == .unavailable { askedAt = now }
                if outcome == .asked { (level, isAsked) = (step.level, true) }
            }
            if isAsked {
                isReadable = false
                return (level, false)
            }
        }
        guard !isReadable, next <= Self.steps.count else { return nil }
        while next < Self.steps.count {
            let step = Self.steps[next], outcome = ask(step.attribute, first[step.attribute] == true)
            if outcome == .noAnswer {
                waitsSince = since
                return nil
            }
            next += 1
            if outcome == .unavailable { continue }
            first[step.attribute] = first[step.attribute] ?? (outcome == .alreadyOn)
            wasOn.insert(step.attribute)
            guard outcome == .asked else { return nil }
            (level, askedAt) = (step.level, now)
            return (level, false)
        }
        next += 1
        return (.unreadable, false)
    }
}
