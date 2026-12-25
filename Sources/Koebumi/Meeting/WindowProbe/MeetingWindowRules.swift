import Foundation

/// 会議のウインドウの種類。Zoom・Teams・Meet の、アプリ版と Web 版
struct MeetingWindowKind: Codable, Hashable, Sendable {
    enum Service: String, Codable, CaseIterable, Sendable { case zoom, teams, meet }
    enum Form: String, Codable, CaseIterable, Sendable { case app, web }
    var service: Service
    var form: Form
}

/// ウインドウを見分ける材料。アクセシビリティと画面収録のどちらから読んでも、同じ形にする
struct MeetingWindowFacts: Equatable, Sendable {
    var bundleID: String
    var title: String
    /// ウインドウの AXDocument
    var document: String?
    /// いちばん外側の AXWebArea の AXURL。ページに埋め込まれた別のページは入れない
    var pages: [String] = []
    /// 通話を切るボタンとマイクのボタンの両方があるか
    var hasCallControls = false
}

/// 会議のウインドウと種類を決める。画面も装置も見ないので、テストで確かめられる
enum MeetingWindowRules {
    /// 種類を決めた理由
    enum Reason: String, Codable, CaseIterable, Sendable {
        case document, webArea
        /// URL が読めず、題名だけで決めた
        case title
        /// 題名では分からず、通話のボタンがあることで決めた
        case controls
    }

    enum Verdict: Equatable, Sendable {
        case meeting(MeetingWindowKind, Reason)
        case unknown
        /// URL が読めて、会議のページではなかった
        case other
    }

    /// 対象のアプリ。名前は報告に出す
    enum App: Equatable, Sendable {
        case zoom, teams
        case browser(String, isChromium: Bool, isWebApp: Bool)

        /// 頼まないとページの中身を出さないアプリ
        var needsAsking: Bool {
            switch self {
            case .zoom: false
            case .teams: true
            case .browser(_, let isChromium, _): isChromium
            }
        }

        var isBrowser: Bool { if case .browser = self { true } else { false } }

        var name: String {
            switch self {
            case .zoom: "Zoom"
            case .teams: "Teams"
            case .browser(let name, _, let isWebApp): isWebApp ? "\(name) の Web アプリ" : name
            }
        }
    }

    private static let chromium = [
        "com.google.Chrome": "Chrome", "com.google.Chrome.beta": "Chrome", "com.google.Chrome.dev": "Chrome", "com.google.Chrome.canary": "Chrome",
        "com.microsoft.edgemac": "Edge", "com.microsoft.edgemac.Beta": "Edge", "com.microsoft.edgemac.Dev": "Edge", "com.microsoft.edgemac.Canary": "Edge",
        "com.brave.Browser": "Brave", "com.brave.Browser.beta": "Brave", "com.brave.Browser.nightly": "Brave",
        "company.thebrowser.Browser": "Arc",
    ]
    /// ブラウザから作った Web アプリの bundle ID は、「ブラウザの ID + これ + ページごとの文字」になる
    private static let webAppMark = ".app."
    private static let safari = "com.apple.Safari", safariWebApp = "com.apple.Safari.WebApp."

    static func app(_ bundleID: String) -> App? {
        switch bundleID {
        case "us.zoom.xos": return .zoom
        case "com.microsoft.teams2": return .teams
        case safari: return .browser("Safari", isChromium: false, isWebApp: false)
        case "org.mozilla.firefox": return .browser("Firefox", isChromium: false, isWebApp: false)
        default: break
        }
        if let name = chromium[bundleID] { return .browser(name, isChromium: true, isWebApp: false) }
        if bundleID.hasPrefix(safariWebApp) { return .browser("Safari", isChromium: false, isWebApp: true) }
        return chromium.first { bundleID.hasPrefix($0.key + webAppMark) }.map { .browser($0.value, isChromium: true, isWebApp: true) }
    }

    /// マイクを使っているアプリ（users）のウインドウを持つアプリか。
    /// Chrome などの Web アプリでは、マイクは元のブラウザが使い、ウインドウは別の bundle ID のアプリが持つ
    static func owns(_ bundleID: String, windowsOf users: Set<String>) -> Bool {
        guard app(bundleID) != nil else { return false }
        return users.contains(bundleID) || users.contains { chromium[$0] != nil && bundleID.hasPrefix($0 + webAppMark) }
    }

    static func verdict(_ facts: MeetingWindowFacts) -> Verdict {
        guard let app = app(facts.bundleID) else { return .unknown }
        guard app.isBrowser else {
            // アプリの中のページの URL では決めない。Teams は、会議でないウインドウも同じホストのページで出来ている
            let service: MeetingWindowKind.Service = app == .zoom ? .zoom : .teams
            let kind = MeetingWindowKind(service: service, form: .app)
            if service == .zoom ? isZoomTitle(facts.title) : isTeamsMeetingTitle(facts.title) { return .meeting(kind, .title) }
            return facts.hasCallControls ? .meeting(kind, .controls) : .unknown
        }
        if let document = facts.document, let isPage = webService(document) {
            return isPage.map { .meeting(.init(service: $0, form: .web), .document) } ?? .other
        }
        let pages = facts.pages.compactMap(webService)
        if let service = pages.compactMap({ $0 }).first { return .meeting(.init(service: service, form: .web), .webArea) }
        if !pages.isEmpty { return .other }
        return webTitle(facts.title).map { .meeting(.init(service: $0, form: .web), .title) } ?? .unknown
    }

    // MARK: - URL

    /// ページのホストから会議を決める。Web のページでなければ nil、会議でなければ .some(nil)
    static func webService(_ url: String) -> MeetingWindowKind.Service?? {
        // 文字の一部を比べると、meet.google.com.example.com や、ほかのページの ?url=meet.google.com を通してしまう
        guard let parts = URLComponents(string: url.trimmingCharacters(in: .whitespaces)), ["https", "http"].contains(parts.scheme?.lowercased()),
              var host = parts.host?.lowercased(), !host.isEmpty else { return nil }
        if host.hasSuffix(".") { host.removeLast() }
        switch host {
        case "meet.google.com": return .some(.meet)
        case "teams.microsoft.com", "teams.live.com", "teams.cloud.microsoft": return .some(.teams)
        case "zoom.us": return .some(.zoom)
        default: return .some(host.hasSuffix(".zoom.us") ? .zoom : nil)
        }
    }

    // MARK: - 題名

    /// Zoom の会議のウインドウ。後ろに残り時間などが付くことがある
    private static let zoomTitles = ["zoom meeting", "zoom webinar", "zoom ミーティング", "zoomミーティング", "zoom ウェビナー", "zoomウェビナー", "zoom 会議"]
    /// 共有している間に出る、操作の帯や顔の小窓。言語を変えても英語のまま
    private static let zoomShareTitles = ["zoom share", "zoom floating"]

    static func isZoomTitle(_ title: String) -> Bool {
        let title = normalized(title)
        return zoomTitles.contains { title == $0 || title.hasPrefix($0 + " ") } || zoomShareTitles.contains { title.hasPrefix($0 + " ") }
    }

    /// Teams の題名は「会議の名前 | Microsoft Teams」で、別のウインドウにしたチャット（「相手の名前 | Microsoft Teams」）と見分けられない。
    /// 小さい窓と共有の帯だけを題名で決め、ほかは通話のボタンで決める
    static func isTeamsMeetingTitle(_ title: String) -> Bool {
        let parts = normalized(title).components(separatedBy: "|").map { $0.trimmingCharacters(in: .whitespaces) }
        return parts.count >= 2 && parts.last == "microsoft teams" && ["meeting compact view", "sharing control bar"].contains(parts[0])
    }

    /// 題名だけで会議と決めてよいもの。Meet は会議番号、Zoom は決まった題名だけ。
    /// 名前のある Meet と Teams は、会議でないページと同じ形なので決めない
    private static func webTitle(_ title: String) -> MeetingWindowKind.Service? {
        let title = pageTitle(title)
        if title.range(of: #"^meet\s*[-–]\s*[a-z]{3}-[a-z]{4}-[a-z]{3}(?=$|\s)"#, options: .regularExpression) != nil { return .meet }
        return zoomTitles.contains(title) ? .zoom : nil
    }

    /// 会議のページかもしれない題名か。会議とは決めず、URL を読めるようにブラウザに頼むかどうかだけに使う
    static func mayBeMeeting(_ title: String) -> Bool {
        let title = pageTitle(title)
        return webTitle(title) != nil || title.hasPrefix("meet – ") || title.hasSuffix("| microsoft teams")
    }

    /// ブラウザやアプリの名前を除いた、ページの題名
    private static func pageTitle(_ title: String) -> String {
        var title = normalized(title)
        // Web アプリでは、アプリの名前が前に付く
        for name in ["google meet - ", "google meet – "] where title.hasPrefix(name) { title.removeFirst(name.count) }
        // 後ろに「 - Google Chrome」などと、プロファイルの名前が付く
        return title.replacingOccurrences(of: #"\s[-–—]\s(google chrome|microsoft\u200B? edge|brave|mozilla firefox|chromium).*$"#, with: "", options: .regularExpression)
    }

    private static func normalized(_ title: String) -> String {
        title.precomposedStringWithCompatibilityMapping.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - 通話のボタン

    /// Teams の要素の識別子。画面の言語が変わっても同じ
    private static let hangUpIDs: Set = ["hangup-button"], microphoneIDs: Set = ["microphone-button"]
    private static let hangUpWords = ["leave", "hang up", "end meeting", "退出", "ミーティングを退出", "ミーティングから退出", "会議から退出", "通話を終了", "切断"]
    private static let microphoneWords = ["mute", "unmute", "ミュート", "ミュート解除", "ミュートを解除", "マイクをミュート", "マイクのミュートを解除", "オーディオのミュート", "オーディオのミュート解除"]

    /// 通話を切るボタンか、マイクのボタンか
    static func callControl(_ node: ProbeNode) -> (hangsUp: Bool, mutes: Bool) {
        let ids = [node.identifier, node.domID].compactMap { $0?.lowercased() }
        if !hangUpIDs.isDisjoint(with: ids) { return (true, false) }
        if !microphoneIDs.isDisjoint(with: ids) { return (false, true) }
        guard ["AXButton", "AXMenuButton", "AXCheckBox", "AXPopUpButton"].contains(node.role) else { return (false, false) }
        func has(_ words: [String]) -> Bool {
            [node.title, node.label].compactMap { $0 }.map(normalized).contains { text in
                // 「Mute (⌘+Shift+M)」のように、後ろにキーが付く。「Leave a comment」は通さない
                words.contains { text == $0 || text.hasPrefix($0 + " (") || text.hasPrefix($0 + "(") }
            }
        }
        return (has(hangUpWords), has(microphoneWords))
    }
}
