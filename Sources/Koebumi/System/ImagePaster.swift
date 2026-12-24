import AppKit

/// 画像の貼り付け方
enum ImagePasteRoute: Equatable {
    /// ⌘V。ふつうのアプリ
    case command
    /// ⌃V。端末の Claude Code と Codex は、このキーで Mac のクリップボードの画像を読む（⌘V は端末が文字の貼り付けに使う）。
    /// https://code.claude.com/docs/en/interactive-mode と、Codex の tui/src/keymap.rs の fixed.paste_image
    case control
    /// 貼り付けずに、クリップボードに残す
    case clipboard(ImagePasteProblem)

    /// 入力先から選ぶ。agent は、端末で動いているエージェント
    static func choose(bundleID: String?, hasTarget: Bool, agent: AgentTarget) -> ImagePasteRoute {
        guard hasTarget else { return .clipboard(.noField) }
        guard CodingAgent.isTerminal(bundleID) else { return .command }
        guard !agent.agents.isEmpty else { return .clipboard(.shell) }
        // SSH 先のエージェントは、SSH 先のクリップボードを読む
        guard agent.runsHere else { return .clipboard(.remote) }
        // 許可の確認が出ている間は、入力欄がない
        guard agent.prompt == nil else { return .clipboard(.noField) }
        return .control
    }
}

enum ImagePasteProblem: Equatable {
    case noField, shell, remote
    /// 貼り付けのキーを送っても、アプリがクリップボードの画像を読まなかった
    case notRead
    /// 音声認識などに失敗して、文を入力できなかった
    case textFailed
    /// 文を入力した場所から、別のアプリ・タブ・会話へ移った
    case moved
    /// 文を入力した場所にいるかを、画面から読み取れなかった
    case unverified
    /// Claude Code が許可の確認を出した
    case prompt
    /// T3 Code で、メッセージの入力欄にフォーカスがない
    case notComposer
    /// 貼り付けている間に、ほかの内容がコピーされた。それを消さないように、画像はクリップボードに残さない
    case interrupted

    var reason: String {
        switch self {
        case .noField: return t("入力欄がない", "there’s no text field")
        case .shell: return t("端末に Claude Code も Codex も見つからない", "Claude Code or Codex wasn’t found in the terminal")
        case .remote: return t("SSH 先には画像を渡せない", "images can’t be sent over SSH")
        case .notRead: return t("アプリが画像を受け取らなかった", "the app didn’t take the image")
        case .textFailed: return t("文を入力できなかった", "the text couldn’t be typed")
        case .moved: return t("入力先が別の場所に変わった", "the focus moved somewhere else")
        case .unverified: return t("入力先が同じかを確かめられない", "the text field couldn’t be verified")
        case .prompt: return t("許可の確認が出ている", "a permission prompt is showing")
        case .notComposer: return t("T3 Code の入力欄ではない", "the T3 Code message box isn’t focused")
        case .interrupted: return t("ほかの内容がコピーされた", "something else was copied")
        }
    }

    /// 画像は届いたが、「送信」の Enter を押さなかったことの知らせ
    var notSentMessage: String { t("\(reason)ので、まだ送信していません", "Nothing was sent yet because \(reason)") }

    /// クリップボードに残したことの知らせ。textCopied なら、文も一緒に残した
    func message(images: Int, textCopied: Bool, heldReturn: Bool) -> String {
        if self == .interrupted {
            let text = t("\(reason)ので、画像 \(images) 枚を貼り付けていません", "\(PenHintView.imageCount(images)) not pasted because \(reason)")
            return heldReturn ? text + t("。まだ送信していません", ". Nothing was sent yet") : text
        }
        let copied = textCopied
            ? t("\(reason)ので、文と画像をクリップボードにコピーしました", "Copied the text and \(PenHintView.imageCount(images)) to the clipboard because \(reason)")
            : t("\(reason)ので、画像 \(images) 枚をクリップボードにコピーしました", "Copied \(PenHintView.imageCount(images)) to the clipboard because \(reason)")
        return heldReturn ? copied + t("。まだ送信していません", ". Nothing was sent yet") : copied
    }
}

/// クリップボードに置いた画像を、ほかのアプリが読んだかを知るための置き方。中身は、求められたときに初めて渡す
final class PastedImage: NSObject, NSPasteboardItemDataProvider {
    private let png: Data
    private(set) var wasRead = false

    init(png: Data) { self.png = png }

    func item() -> NSPasteboardItem {
        let item = NSPasteboardItem()
        item.setDataProvider(self, forTypes: [.png, .tiff])
        item.setData(Data(), forType: TextInserter.transientType)
        return item
    }

    func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
        guard let data = Self.data(png, as: type) else { return }
        item.setData(data, forType: type)
        wasRead = true
    }

    static func data(_ png: Data, as type: NSPasteboard.PasteboardType) -> Data? {
        type == .tiff ? NSBitmapImageRep(data: png)?.tiffRepresentation : png
    }
}

/// 画像の貼り付け。文の貼り付けの後に呼ぶ
@MainActor
struct ImagePaster {
    var pasteboard = NSPasteboard.general
    var press: (ImagePasteRoute) -> Void = { route in
        TextInserter.postKey(KeyNames.vKey, flags: route == .control ? .maskControl : .maskCommand)
    }
    /// アプリが読み始めるのを待つ上限。Codex は、画像を 5 秒まで待つ
    var readLimit: Duration = .seconds(5)
    /// 読み始めてから、次の画像か元のクリップボードに替えるまで。Claude Code と Codex は別の処理で読むので、長めに待つ
    var settle: (ImagePasteRoute) -> Duration = { $0 == .control ? .milliseconds(1500) : .milliseconds(700) }
    /// 画像を渡してはいけない理由。1 枚ごとに、貼り付ける直前に確かめる
    var blocked: () async -> ImagePasteProblem? = { nil }

    /// 画像を 1 枚ずつ貼り付け、元のクリップボードを戻す。貼り付けられなければ、残りの画像をクリップボードに残し、その理由と枚数を返す。
    /// 待っている間に取り消されたら、残りは貼り付けない
    func paste(_ images: [Data], route: ImagePasteRoute, afterText: Bool) async -> (problem: ImagePasteProblem, left: Int)? {
        // 文を読み終える前に、クリップボードを画像に替えない
        if afterText { await TextInserter.waitForTextPaste() }
        guard !Task.isCancelled else { return nil }
        if case .clipboard(let problem) = route {
            copy(images)
            return (problem, images.count)
        }
        TextInserter.saveClipboard(pasteboard)
        for (i, png) in images.enumerated() {
            guard !Task.isCancelled else { break }
            if let problem = await blocked() {
                guard !Task.isCancelled else { break }
                let rest = Array(images[i...])
                TextInserter.forgetSavedClipboard()
                copy(rest)
                return (problem, rest.count)
            }
            let image = PastedImage(png: png)
            // ほかの Mac や iPhone のクリップボードには送らない
            pasteboard.prepareForNewContents(with: .currentHostOnly)
            pasteboard.writeObjects([image.item()])
            let change = pasteboard.changeCount
            press(route)
            // キーを送った後は、取り消されても読み終わるまで待つ。先に戻すと、アプリが元のクリップボードを貼り付けてしまう
            let isRead = await Task { await waitUntilRead(image, change: change, route: route) }.value
            // 待っている間にほかの内容をコピーされたら、それを消さない
            guard pasteboard.changeCount == change else {
                TextInserter.forgetSavedClipboard()
                let left = images.count - i - (image.wasRead ? 1 : 0)
                return left == 0 ? nil : (.interrupted, left)
            }
            guard isRead else {
                if Task.isCancelled { break }
                let rest = Array(images[i...])
                TextInserter.forgetSavedClipboard()
                copy(rest)
                return (.notRead, rest.count)
            }
        }
        TextInserter.restoreSavedClipboard(pasteboard)
        return nil
    }

    private func waitUntilRead(_ image: PastedImage, change: Int, route: ImagePasteRoute) async -> Bool {
        let start = ContinuousClock.now
        while !image.wasRead {
            guard .now - start < readLimit, pasteboard.changeCount == change else { return false }
            try? await Task.sleep(for: .milliseconds(20))
        }
        try? await Task.sleep(for: settle(route))
        return true
    }

    /// 画像（と文）をクリップボードに残す
    func copy(_ images: [Data], text: String? = nil) {
        pasteboard.prepareForNewContents(with: .currentHostOnly)
        var items: [NSPasteboardItem] = []
        if let text {
            let item = NSPasteboardItem()
            item.setString(text, forType: .string)
            items.append(item)
        }
        items += images.map { png in
            let item = NSPasteboardItem()
            item.setData(png, forType: .png)
            return item
        }
        pasteboard.writeObjects(items)
    }
}

/// 話し終えたときに渡す、ペンの画像と入力先
@MainActor
struct PenDelivery {
    var drawings: PenImages
    /// 文を入力したときの入力先。ここから移ったら、画像を貼り付けない
    var target: PasteTarget?
    /// 録音を始めたときに前面にあったアプリと、その端末で動いていたエージェント。調べていなければ nil
    var pid: pid_t?
    var agent: AgentTarget?
    /// 直前に貼り付けた文。なければ nil
    var text: String?
    /// 入力欄がなくて入力できなかった文
    var uninserted: String?
    /// 画像の後に Enter を押すつもりか
    var submit = false
    /// 貼り付けずに、クリップボードに残す理由
    var problem: ImagePasteProblem?

    // 入力先の調べ方と貼り付け方（テストで差し替える）
    var probe = TargetProbe()
    var locateAgents: @Sendable (pid_t, String?) -> AgentTarget = { AgentWorkspace.locate(pid: $0, windowTitle: $1) }
    var hasPasteTarget: () -> Bool = TextInserter.hasPasteTarget
    var paster = ImagePaster()

    /// 画像を、文を入力した場所に貼り付ける。arrived は、すべて届いたか
    func paste() async -> (arrived: Bool, message: String?) {
        let missed = drawings.failed == 0 ? nil : Self.missedMessage(submit: submit)
        guard !drawings.isEmpty else {
            // 文はもうクリップボードにあるので、そのことも伝える
            return (drawings.failed == 0, uninserted == nil ? missed : [DictationController.copiedMessage, missed].compactMap { $0 }.joined(separator: "\n"))
        }
        if let uninserted {
            paster.copy(drawings.images, text: uninserted)
            return (false, ImagePasteProblem.noField.message(images: drawings.images.count, textCopied: true, heldReturn: submit))
        }
        var paster = paster
        paster.blocked = { [probe, target, text] in await probe.problem(since: target, inserted: text) }
        guard let left = await paster.paste(drawings.images, route: await route(), afterText: text != nil) else { return (missed == nil, missed) }
        return (false, left.problem.message(images: left.left, textCopied: false, heldReturn: submit))
    }

    /// 話している間に別のアプリやタブへ移っていたら、移った先に合わせる
    func route() async -> ImagePasteRoute {
        if let problem { return .clipboard(problem) }
        guard let target else { return .clipboard(.unverified) }
        let place = target.place
        var found = AgentTarget()
        if place.isTerminal {
            // 録音を始めたときと同じエージェントなら、調べ直さない
            if let agent, place.pid == pid, let seen = target.agent, seen.agents == agent.agents, seen.pane == agent.herdrPane {
                found = agent
                found.prompt = seen.prompt
            } else {
                found = await Task.detached { [locateAgents] in locateAgents(place.pid, place.windowTitle) }.value
            }
        }
        return .choose(bundleID: place.bundleID, hasTarget: hasPasteTarget(), agent: found)
    }

    static func missedMessage(submit: Bool) -> String {
        let text = t("画面を撮れなかったので、画像を貼り付けていません", "Couldn’t capture the screen, so an image is missing")
        return submit ? text + t("。まだ送信していません", ". Nothing was sent yet") : text
    }
}
