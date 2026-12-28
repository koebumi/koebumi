import Foundation

/// 会議のウインドウの種類。Zoom・Teams・Meet の、アプリ版と Web 版
struct MeetingWindowKind: Codable, Hashable, Sendable {
    enum Service: String, Codable, CaseIterable, Sendable { case zoom, teams, meet }
    enum Form: String, Codable, CaseIterable, Sendable { case app, web }
    var service: Service
    var form: Form
}

/// 会議のページ。同じ会議の中では変わらない
struct MeetingWebPage: Equatable, Sendable {
    var service: MeetingWindowKind.Service
    var path: String
}

/// 会議のウインドウと種類を決める。画面も装置も見ないので、テストで確かめられる
enum MeetingWindowRules {
    /// 種類を決めた理由
    enum Reason: String, Codable, CaseIterable, Sendable {
        /// ウインドウの URL（AXDocument）
        case document
        /// ウインドウの URL が読めず、いちばん外側のページの URL で決めた
        case webArea
        /// Zoom と Teams のアプリの、決まった題名
        case title
        /// Teams のアプリの、通話のボタン
        case controls
    }

    // MARK: - アプリ

    static let zoomApp = "us.zoom.xos", teamsApp = "com.microsoft.teams2"

    /// 報告に出す名前と、マイクを使うブラウザと Web アプリを結ぶためだけの表。ここにないブラウザの会議も、URL で見分けて記録する
    private static let browsers = [
        "com.google.Chrome": "Chrome", "com.google.Chrome.beta": "Chrome", "com.google.Chrome.dev": "Chrome", "com.google.Chrome.canary": "Chrome",
        "com.microsoft.edgemac": "Edge", "com.microsoft.edgemac.Beta": "Edge", "com.microsoft.edgemac.Dev": "Edge", "com.microsoft.edgemac.Canary": "Edge",
        "com.brave.Browser": "Brave", "com.brave.Browser.beta": "Brave", "com.brave.Browser.nightly": "Brave",
        "company.thebrowser.Browser": "Arc", "company.thebrowser.dia": "Dia", "at.studio.AsideBrowser": "Aside", "net.imput.helium": "Helium",
        "org.mozilla.firefox": "Firefox", "com.apple.Safari": "Safari",
    ]
    /// ブラウザから作った Web アプリの bundle ID は、「ブラウザの ID + これ + ページごとの文字」になる
    private static let webAppMarks = [".app.", ".WebApp."]

    /// 報告に出す名前。表になければ nil
    static func name(_ bundleID: String) -> String? {
        if bundleID == zoomApp { return "Zoom" }
        if bundleID == teamsApp { return "Teams" }
        return browsers[bundleID] ?? browsers.first { isWebApp(bundleID, of: $0.key) }.map { "\($0.value) の Web アプリ" }
    }

    private static func isWebApp(_ bundleID: String, of browser: String) -> Bool { webAppMarks.contains { bundleID.hasPrefix(browser + $0) } }

    /// マイクを使っているアプリ（users）のウインドウを持つアプリか。
    /// Chrome などの Web アプリでは、マイクは元のブラウザが使い、ウインドウは別の bundle ID のアプリが持つ
    static func owns(_ bundleID: String, windowsOf users: Set<String>) -> Bool {
        users.contains(bundleID) || users.contains { browsers[$0] != nil && isWebApp(bundleID, of: $0) }
    }

    // MARK: - URL

    /// 会議のページか。ホストが同じでも、会議の始めの画面や設定のページは通さない。
    /// Teams は通話の間も URL が変わらないので、通話のボタンも見る（呼ぶ側で確かめる）
    static func meetingPage(_ url: String) -> MeetingWebPage? {
        // 途中で切れた ? の後が、読み取りの邪魔をしないようにする
        let address = url.trimmingCharacters(in: .whitespaces).prefix { $0 != "?" && $0 != "#" }
        // 文字の一部を比べると、meet.google.com.example.com を通してしまう
        guard let parts = URLComponents(string: String(address)), ["https", "http"].contains(parts.scheme?.lowercased()), var host = parts.host?.lowercased() else { return nil }
        if host.hasSuffix(".") { host.removeLast() }
        let path = parts.path
        func matches(_ pattern: String) -> Bool { path.range(of: pattern, options: .regularExpression) != nil }
        switch host {
        case "meet.google.com": return matches("^/[a-z]{3}-[a-z]{4}-[a-z]{3}/?$") ? MeetingWebPage(service: .meet, path: path) : nil
        case "teams.microsoft.com", "teams.live.com", "teams.cloud.microsoft": return MeetingWebPage(service: .teams, path: path)
        default:
            // /wc/home などは、会議の外の画面。会議では番号が入る
            guard host == "zoom.us" || host.hasSuffix(".zoom.us"), matches("^/wc/([^/]+/)*[0-9]{9,12}(/|$)") else { return nil }
            return MeetingWebPage(service: .zoom, path: path)
        }
    }

    // MARK: - アプリの題名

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
