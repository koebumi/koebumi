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

    static let webArea = "AXWebArea"
    /// ブラウザのタブ。ほかのページの題名が入っている
    static let tabSubrole = "AXTabButton"
}

enum ProbeRead {
    case node(ProbeNode, children: [ProbeElement])
    /// もうない
    case gone
    /// 会議アプリが、決めた時間の中に返事をしない
    case busy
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
        var isInPage: Bool
        /// 最後に読んだ周
        var pass: Int
    }

    private let root: ProbeElement
    private let limits: Limits
    /// ブラウザのタブの題名は、会議と関係がないので残さない
    private let hidesTabs: Bool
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

    init(root: ProbeElement, hidesTabs: Bool = false, limits: Limits = Limits()) {
        self.root = root
        self.hidesTabs = hidesTabs
        self.limits = limits
    }

    /// 覚えている要素の数
    var count: Int { known.count }
    func contains(_ element: ProbeElement) -> Bool { known[element] != nil }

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
        case .gone:
            remove(element, emit)
            if element == root { round.isGone = true }
            return []
        case .node(var node, var children):
            let isInPage = node.role == ProbeNode.webArea || parent.flatMap { known[$0]?.isInPage } == true
            if hidesTabs, !isInPage, node.subrole == ProbeNode.tabSubrole {
                node = ProbeNode(role: node.role, subrole: node.subrole, frame: node.frame)
                children = []
            }
            if children.count > limits.children {
                children = Array(children.prefix(limits.children))
                isTruncated = true
            }
            guard var old = known[element] else {
                guard known.count < limits.total else {
                    isTruncated = true
                    return []
                }
                known[element] = Known(id: nextID, parent: parent, node: node, children: children, isInPage: isInPage, pass: pass)
                emit(.add(id: nextID, parent: parent.flatMap { known[$0]?.id }, node))
                nextID += 1
                if !isFirst { changedAt[element] = now }
                return children.filter { known[$0] == nil }
            }
            let removed = Set(old.children).subtracting(children), added = children.filter { known[$0] == nil }
            if old.node != node { emit(.change(id: old.id, node)) }
            if !isFirst, old.node != node || !removed.isEmpty || !added.isEmpty { changedAt[element] = now }
            (old.node, old.children, old.isInPage, old.parent, old.pass) = (node, children, isInPage, parent, pass)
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

/// ページの中身を出してもらう頼み方を、弱いものから順に試す。1 つのアプリに 1 つ作る
struct ProbeAccess {
    /// 中身が読めたときの頼み方
    enum Level: String, Codable, CaseIterable, Sendable {
        /// 何もしなくても読めた
        case untouched
        case manual, enhanced
        /// どれでも読めなかった
        case unreadable

        var attribute: String? {
            switch self {
            case .manual: "AXManualAccessibility"
            case .enhanced: "AXEnhancedUserInterface"
            case .untouched, .unreadable: nil
            }
        }
    }

    /// 頼んだ後、木ができるのを待つ時間（秒）
    static let patience: TimeInterval = 3

    private(set) var level = Level.untouched
    /// 決まったら true。後でページを移って一瞬読めなくなっても、さらに強く頼まない
    private(set) var isSettled = false
    private var askedAt: TimeInterval?

    /// 中身が読めたかを伝えると、次に試す頼み方を返す
    mutating func observe(hasPage: Bool, at now: TimeInterval) -> Level? {
        guard !isSettled else { return nil }
        if hasPage {
            isSettled = true
            return nil
        }
        // 聞かれたことで木を作り始めるアプリもあるので、最初も少し待つ
        guard let askedAt else {
            self.askedAt = now
            return nil
        }
        guard now - askedAt >= Self.patience else { return nil }
        return advance(at: now)
    }

    /// 次の頼み方へ進む。頼みを受け付けなかったときは、待たずに呼ぶ
    mutating func advance(at now: TimeInterval) -> Level? {
        askedAt = now
        switch level {
        case .untouched: level = .manual
        case .manual: level = .enhanced
        case .enhanced, .unreadable:
            level = .unreadable
            isSettled = true
        }
        return level.attribute == nil ? nil : level
    }
}
