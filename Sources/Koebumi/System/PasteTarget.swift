import AppKit
import ApplicationServices

/// フォーカスのある場所。値（入力欄の文字）は、必要なときだけ別に読む
struct FocusedPlace {
    var pid: pid_t
    var bundleID: String?
    /// フォーカスのあるウインドウと要素。読めなければ nil
    var window: AXUIElement?
    var element: AXUIElement?
    var windowTitle: String?
    /// 入力欄の名前（Slack の「#general へのメッセージ」など）
    var label: String?

    var isTerminal: Bool { CodingAgent.isTerminal(bundleID) }

    /// ウインドウの題名から、同じ会話のまま変わる部分（未読の数・変更の印）を除く。
    /// それ以外が変わったら、別の会話やタブに移ったとみなす
    static func stableTitle(_ title: String) -> String {
        let volatile = #"^\d+ (new items?|unread.*|notifications?|件の.+)$|^(Edited|編集済み)$"#
        return title.replacingOccurrences(of: #"^(\(\d+\+?\)|[!*•●])\s*"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: " — ", with: " - ")
            .components(separatedBy: " - ")
            .filter { $0.range(of: volatile, options: .regularExpression) == nil }
            .joined(separator: " - ")
    }
}

/// 文を入力したときの入力先。画像と Enter を送る直前に、まだ同じ場所にいるかを確かめる
struct PasteTarget {
    var place: FocusedPlace
    /// 端末で、そのとき画面に出ていたエージェント。端末でないか、調べていなければ nil
    var agent: AgentOnScreen?
}

/// 端末の画面に出ているエージェント。作業フォルダやコマンドは読まないので、AgentWorkspace.locate より速い
struct AgentOnScreen: Equatable {
    var agents: [CodingAgent] = []
    /// herdr で選んでいる区画
    var pane: String?
    /// 声で答えられる許可の確認。どの区画のものか分からなければ nil なので、Enter を押してよいかは promptState で決める
    var prompt: PermissionPrompt?
    var promptState = PromptState.none
    /// 画面の文字。エージェントの印が隠れたときに、入力した文を探す
    var screen: String?
}

/// 許可の確認が出ているか。出ているときに Enter を押すと、許可してしまう
enum PromptState {
    case none, shown
    /// 区画の文字を読めなかった
    case unknown
}

/// 入力先の調べ方（テストで差し替える）
@MainActor
struct TargetProbe {
    var place: () -> FocusedPlace? = TargetProbe.focusedPlace
    /// フォーカスのある入力欄の文字
    var text: () -> String? = { TextInserter.focusedElement().flatMap(TextInserter.value(of:)) }
    var agent: @Sendable (pid_t, String?) -> AgentOnScreen = { AgentWorkspace.look(pid: $0, windowTitle: $1) }
    /// 読めないときに、読み直すまでの間
    var retry: Duration = .milliseconds(50)

    /// 文を入力する直前の入力先を覚える。pid と started は、録音を始めたときのアプリとエージェント。
    /// 端末では、画面に出ているエージェントも調べる。同じ端末なのに started が見えなければ、一時的に読めないだけかもしれないので読み直す。
    /// 文の入力を長く待たせないように、時間のかかる調べ（SSH 先の herdr）は繰り返さない
    func capture(forImages: Bool, startedIn pid: pid_t?, with started: AgentTarget) async -> PasteTarget? {
        guard var now = place() else { return nil }
        if now.isTerminal {
            // 別のアプリに移っていたら Enter は押さないので、画像がなければ調べない
            guard forImages || now.pid == pid else { return PasteTarget(place: now) }
            let start = ContinuousClock.now
            var seen = AgentOnScreen()
            for attempt in 0..<4 {
                if attempt > 0 {
                    try? await Task.sleep(for: retry)
                    guard let next = place() else { return nil }
                    now = next
                    guard now.isTerminal else { return PasteTarget(place: now) }
                }
                let (current, title) = (now.pid, now.windowTitle)
                seen = await Task.detached { [agent] in agent(current, title) }.value
                if now.pid != pid || seen.shows(started) || .now - start > .milliseconds(500) { break }
            }
            return PasteTarget(place: now, agent: seen)
        }
        guard forImages else { return PasteTarget(place: now) }
        // 話している間に移ってきた Electron のアプリは、頼まれてから入力欄を公開する
        if now.element == nil {
            TextInserter.enableAccessibility(for: now.pid)
            for _ in 0..<10 where now.element == nil {
                try? await Task.sleep(for: retry)
                guard let next = place() else { return nil }
                now = next
            }
        }
        return PasteTarget(place: now)
    }

    /// 画像を渡すか、端末で Enter を押してはいけない理由。同じ入力先にいると確かめられたら nil。
    /// 一時的に読めないことがあるので、少し待って読み直す。それでも確かめられなければ、違う相手に渡さないように止める。
    /// inserted は、直前に入力した文
    func problem(since old: PasteTarget?, inserted: String?) async -> ImagePasteProblem? {
        guard let old else { return .unverified }
        var found: ImagePasteProblem?
        for attempt in 0..<4 {
            if attempt > 0 { try? await Task.sleep(for: retry) }
            var seen: AgentOnScreen?
            if old.place.isTerminal {
                let (pid, title) = (old.place.pid, place()?.windowTitle)
                seen = await Task.detached { [agent] in agent(pid, title) }.value
            }
            // 画面を読んでいる間に移ることもあるので、フォーカスは最後に読む
            guard let now = place(), now.pid == old.place.pid else { return .moved }
            found = old.place.isTerminal
                ? Self.terminalProblem(old, now: now, agent: seen ?? AgentOnScreen(), inserted: inserted)
                : Self.appProblem(old.place, now: now, inserted: inserted, text: text)
            if found == nil { return nil }
        }
        return found
    }

    /// 端末では、フォーカスのある要素（タブや区画ごとに別）と、画面に出ているエージェントを比べる。
    /// 題名は、Claude Code が動いている間に変わり続けるので比べない。文が入っても、要素は作り直されない。
    /// herdr は 1 つの要素の中で区画を分けるので、区画の番号も比べる。番号が分かるなら、要素を読めなくてもよい
    /// 入力した文で印が隠れることがある（Codex は「/」の候補を出すと案内の行を消す。低い画面では、長い文が入力欄の上端を押し出す）。
    /// そのときは、同じ要素に入力した文が見えていれば、移っていないとみなす
    static func terminalProblem(_ old: PasteTarget, now: FocusedPlace, agent: AgentOnScreen, inserted: String? = nil) -> ImagePasteProblem? {
        guard let seen = old.agent, !seen.agents.isEmpty else { return .moved }
        if let a = old.place.element, let b = now.element {
            guard CFEqual(a, b) else { return .moved }
        } else if seen.pane == nil {
            return .unverified
        }
        guard agent.pane == seen.pane else { return .moved }
        if agent.prompt != nil || agent.promptState == .shown { return .prompt }
        if agent.promptState == .unknown { return .unverified }
        if agent.agents == seen.agents { return nil }
        guard let inserted, let screen = agent.screen, agent.agents.allSatisfy(seen.agents.contains),
              CodingAgent.showsInput(inserted, in: screen) else { return .moved }
        return nil
    }

    /// 端末でないアプリでは、まずウインドウを比べる。次のどちらかなら、同じ入力欄とみなす。
    /// - 直前に入力した文が、いまの入力欄に入っている。文が入ると題名が変わるアプリや、入力欄を作り直すアプリでも見分けられる
    /// - 要素・題名・入力欄の名前がどれも同じ。ブラウザのタブを移ると要素が変わる。Slack のように 1 つの入力欄を
    ///   使い回すかもしれないアプリで会話を移ると、題名か名前が変わる
    static func appProblem(_ old: FocusedPlace, now: FocusedPlace, inserted: String?, text: () -> String?) -> ImagePasteProblem? {
        if let a = old.window, let b = now.window, !CFEqual(a, b) { return .moved }
        guard let b = now.element else { return .unverified }
        if let inserted, contains(text(), inserted) { return nil }
        guard let a = old.element else { return .unverified }
        guard CFEqual(a, b), old.windowTitle.map(FocusedPlace.stableTitle) == now.windowTitle.map(FocusedPlace.stableTitle),
              old.label == now.label else { return .moved }
        return nil
    }

    /// 短い文は別の会話の入力欄にもありうるので、手がかりにしない。改行と空白は、アプリが変えることがあるので比べない
    static func contains(_ text: String?, _ inserted: String) -> Bool {
        let bare = { (s: String) in s.filter { !$0.isWhitespace } }
        let wanted = bare(inserted)
        guard wanted.count >= 8, let text else { return false }
        return bare(text).contains(wanted)
    }

    static func focusedPlace() -> FocusedPlace? {
        guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
        var place = FocusedPlace(pid: app.processIdentifier, bundleID: app.bundleIdentifier)
        func read(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
            // 応答の遅いアプリで、メインスレッドを長く止めない
            AXUIElementSetMessagingTimeout(element, 0.15)
            var value: CFTypeRef?
            return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
        }
        func element(_ value: CFTypeRef?) -> AXUIElement? {
            guard let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
            return (value as! AXUIElement)
        }
        let root = AXUIElementCreateApplication(app.processIdentifier)
        place.window = element(read(root, kAXFocusedWindowAttribute))
        place.windowTitle = place.window.flatMap { read($0, kAXTitleAttribute) as? String }
        place.element = element(read(root, kAXFocusedUIElementAttribute))
        place.label = place.element.flatMap { read($0, kAXDescriptionAttribute) as? String }
        return place
    }
}

extension AgentOnScreen {
    /// 録音を始めたときのエージェントが見えているか。herdr の区画が分かっていたのに今は分からないなら、読めなかったとみなす
    func shows(_ started: AgentTarget) -> Bool {
        guard !started.agents.isEmpty else { return true }
        return started.agents.contains(where: agents.contains) && (started.herdrPane == nil || pane != nil)
    }
}

extension AgentWorkspace {
    /// 画面に出ているエージェントだけを調べる
    static func look(pid: pid_t, windowTitle: String?) -> AgentOnScreen {
        if let pane = Herdr.focusedPane(windowTitle: windowTitle) {
            let reads = pane.agent != nil || pane.remote == nil
            return onScreen(pane, text: reads ? Herdr.visibleText(of: pane.id, windowTitle: windowTitle) : nil)
        }
        return CodingAgent.readScreen(pid: pid).map(onScreen) ?? AgentOnScreen()
    }

    /// 左右や上下に分けた画面では、どの区画に入力するか分からないので、どこかに許可の確認があれば、出ているとみなす
    static func onScreen(_ screen: String) -> AgentOnScreen {
        AgentOnScreen(agents: CodingAgent.detect(in: screen), prompt: CodingAgent.permissionPrompt(in: screen),
                      promptState: CodingAgent.showsPermissionPrompt(in: screen) ? .shown : .none, screen: screen)
    }

    /// herdr で選んでいる区画。text はその区画の文字で、読めなければ nil。
    /// herdr はプロセスでエージェントを見分けるので、許可の確認が出ていてもエージェントがいると答える。区画の中で tmux が画面を分けていることもある。
    /// Codex の確認は形で見分けられないので、入力欄が見えているときだけ Codex がいるとみなす（文で隠れたときは、terminalProblem が文を探す）
    static func onScreen(_ pane: Herdr.Pane, text: String?) -> AgentOnScreen {
        var seen = AgentOnScreen(agents: pane.agent.map { [$0] } ?? [], pane: pane.id, screen: text)
        guard let text else {
            seen.promptState = .unknown
            return seen
        }
        if pane.agent == .claudeCode { seen.prompt = CodingAgent.permissionPrompt(in: text.components(separatedBy: "\n"), atBottom: false) }
        if seen.prompt != nil || CodingAgent.showsPermissionPrompt(in: text) { seen.promptState = .shown }
        if pane.agent == .codex, !CodingAgent.detect(in: text).contains(.codex) { seen.agents = [] }
        return seen
    }
}
