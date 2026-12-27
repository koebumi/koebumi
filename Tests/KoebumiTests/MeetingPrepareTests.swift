import AppKit
import SwiftUI
import Testing
@testable import Koebumi

/// 録音を始める前の、質問に答える準備
@MainActor @Suite(.serialized) struct MeetingPrepareTests {
    init() { TestHome.use() }

    private typealias Samples = SnapshotCues

    /// 書き換えられるキーの置き場所。本物のキーチェーンには触らない
    @MainActor private final class Keys {
        var saved: [String: String] = [:]
        var reads = 0
        func store(_ settings: AppSettings) -> SettingsStore {
            SettingsStore(preview: settings, readKey: { self.reads += 1; return self.saved[$0] ?? "" }, writeKey: { self.saved[$1] = $0 })
        }
    }

    private func prepare(_ settings: SettingsStore, _ materials: CueMaterialStore) -> CueOutlook {
        CueOutlook(MeetingCues(.init(settings: settings, materials: materials, announce: { _ in })))
    }

    private func isOpenAI(_ settings: inout AppSettings) { (settings.minutesProvider, settings.minutesCompatService) = (.openAICompatible, .openai) }

    // MARK: 行の文

    @Test func 行の文は状態で決まる() {
        let set = t("準備する", "Set up"), change = t("変える", "Change")
        let ready = CueMaterialStore(preview: [("a.md", .ready(tokens: 10)), ("b.md", .ready(tokens: 10))])
        let cases: [(MeetingCues, MeetingCues.Preparation, String, String)] = [
            (Samples.beforeRecording(isOn: false), .none, t("オフ", "Off"), set),
            (Samples.beforeRecording(isOn: false, materials: Samples.noMaterials, key: nil), .none, t("オフ", "Off"), set),
            (Samples.beforeRecording(materials: ready), .ready, t("オン・資料 2 件", "On · 2 documents"), change),
            (Samples.beforeRecording(), .ready, t("オン・資料 2 件（ほかの 1 件は読めません）", "On · 2 documents (can’t read 1 more)"), change),
            (Samples.beforeRecording(isGeneral: true, materials: Samples.noMaterials), .ready, t("オン・一般的な知識と会話から答えます", "On · Answers from general knowledge and the conversation"), change),
            (Samples.beforeRecording(isGeneral: true, materials: Samples.unreadable), .ready,
             t("オン・一般的な知識と会話から答えます（資料 1 件は読めません）", "On · Answers from general knowledge and the conversation (can’t read 1 document)"), change),
            (Samples.beforeRecording(materials: Samples.unread), .reading, t("オン・資料を読んでいます…", "On · Reading your documents…"), change),
            (Samples.beforeRecording(materials: Samples.noMaterials), .noMaterials, t("資料がないので、まだ答えられません", "Can’t answer yet: no documents"), set),
            (Samples.beforeRecording(materials: Samples.unreadable), .noMaterials, t("資料を読めないので、まだ答えられません", "Can’t answer yet: documents can’t be read"), set),
            (Samples.beforeRecording(key: nil), .noKey(.shared), t("OpenAI の API キーがないので、まだ答えられません", "Can’t answer yet: no OpenAI API key"), set),
            (Samples.beforeRecording(key: nil, change: isOpenAI), .noKey(.minutes), t("OpenAI の API キーがないので、まだ答えられません", "Can’t answer yet: no OpenAI API key"), set),
            // 資料もキーもなければ、録音を始めたときと同じく、先に資料を言う
            (Samples.beforeRecording(materials: Samples.noMaterials, key: nil), .noMaterials, t("資料がないので、まだ答えられません", "Can’t answer yet: no documents"), set),
        ]
        for (cues, preparation, text, action) in cases {
            let outlook = CueOutlook(cues)
            #expect(outlook.preparation == preparation && outlook.text == text && outlook.action == action, "\(text)")
        }
        let many = CueOutlook(Samples.beforeRecording(materials: Samples.many(tokens: CueMaterials.limit)))
        #expect(many.preparation.isBlocked && many.text == t("資料が多すぎるので、まだ答えられません", "Can’t answer yet: too many documents") && many.action == set)
    }

    /// 録音を始めたときの決め方と、同じ答えになる
    @Test func 録音を始めたときと同じ理由になる() async throws {
        for (hasMaterials, isGeneral, key) in [(true, false, "sk"), (true, false, nil), (false, false, "sk"), (false, true, "sk"), (false, true, nil), (false, false, nil)] as [(Bool, Bool, String?)] {
            let stage = try await MeetingCuesTests.Stage(hasMaterials: hasMaterials, isGeneral: isGeneral)
            stage.key = key
            await stage.materials.load()
            let before = stage.cues.foresee()
            await stage.begin()
            #expect(before == stage.cues.preparation, "資料 \(hasMaterials) 一般 \(isGeneral) キー \(key ?? "なし")")
            #expect(stage.answers.requests.isEmpty && stage.answers.warms.value == 0)
        }
    }

    @Test func 資料とキーと設定を直すと行も変わる() async throws {
        let keys = Keys(), settings = keys.store(Samples.settings(isOn: false)), materials = CueMaterialStore(file: nil, reader: MeetingCuesTests.Stage.read)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("prepare-\(UUID().uuidString)"), file = folder.appendingPathComponent("a.md")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try "月額は 1,200 円。".write(to: file, atomically: true, encoding: .utf8)
        let outlook = prepare(settings, materials)
        func reaches(_ preparation: MeetingCues.Preparation) async -> Bool {
            await MeetingCuesTests.wait(10) { outlook.preparation == preparation }
            return outlook.preparation == preparation
        }
        #expect(outlook.preparation == .none)
        settings.settings.meetingCueOn = true
        #expect(await reaches(.noMaterials))
        #expect(keys.reads == 0, "資料が足りないうちは、キーを読まない")
        await materials.add([file]).value
        #expect(await reaches(.reading), "読み終わるまで、使えるとは言わない")
        await materials.load()
        #expect(await reaches(.noKey(.shared)))
        settings.setAPIKey("sk-fake", for: CompatService.openai.keyAccount)
        #expect(await reaches(.ready))
        settings.setAPIKey("", for: CompatService.openai.keyAccount)
        #expect(await reaches(.noKey(.shared)))
        isOpenAI(&settings.settings)
        #expect(await reaches(.noKey(.minutes)))
        materials.remove(try #require(materials.items.first).id)
        #expect(await reaches(.noMaterials))
        settings.settings.meetingCueGeneral = true
        #expect(await reaches(.noKey(.minutes)))
        settings.settings.meetingCueOn = false
        #expect(await reaches(.none))
    }

    @Test func オフか読んでいる間はキーを読まない() {
        let keys = Keys()
        #expect(prepare(keys.store(Samples.settings(isOn: false)), Samples.materials()).preparation == .none)
        #expect(prepare(keys.store(Samples.settings(isOn: true)), Samples.unread).preparation == .reading)
        #expect(keys.reads == 0)
    }

    // MARK: キーの案内

    private let proxy = "https://proxy.example/v1"

    @Test func 直す所は設定で決まる() {
        func place(_ change: (inout AppSettings) -> Void) -> CueKey.Place {
            var settings = AppSettings()
            change(&settings)
            return CueKey.place(settings)
        }
        let openai = CompatService.openai.rawValue
        #expect(place { _ in } == .shared && place { $0.minutesProvider = .claudeCode } == .shared && place(isOpenAI) == .minutes)
        // 議事録の接続先が OpenAI でなければ、議事録のキーは使わない
        #expect(place { isOpenAI(&$0); $0.minutesCompatBaseURLs[openai] = proxy } == .shared)
        // 共通のキーを別の接続先に使っているときは、ここで入れてもらわない
        #expect(place { $0.sttBaseURLs = [STTProvider.openai.rawValue: proxy] } == .choosesMinutes)
        #expect(place { $0.compatBaseURLs[openai] = proxy } == .choosesMinutes)
        #expect(place { $0.apiKeyOrigins[CueKey.shared] = AppSettings.origin(proxy) } == .choosesMinutes)
        #expect(place { $0.sttBaseURLs = [STTProvider.openai.rawValue: proxy]; isOpenAI(&$0) } == .minutes)
        // どの案内も「会議」の、欄がある行の名前を書く
        let minutes = t("議事録を書く AI", "minutes"), row = t("OpenAI の API キー」に", "“OpenAI API key”")
        for text in [CueKey.missing, CueKey.rejected] {
            for place in [CueKey.Place.minutes, .shared, .choosesMinutes] {
                #expect(text(place).contains(SidebarItem.meetingSettings.title) && !text(place).contains(SidebarItem.engines.title))
                #expect(text(place).contains(row) == (place == .shared) && text(place).contains(minutes) == (place != .shared))
            }
        }
    }

    /// 直す所に出る欄で入れたキーは、答えに使え、別の接続先には送られない
    @Test func 案内のとおりに入れるとキーを使える() {
        let shared = Keys(), first = shared.store(AppSettings())
        first.setAPIKey("sk-shared", for: CueKey.shared)
        #expect(CueKey.resolve(first.settings, read: first.apiKey) == "sk-shared")

        var other = AppSettings()
        other.compatBaseURLs[CompatService.openai.rawValue] = proxy
        let keys = Keys(), settings = keys.store(other)
        settings.setAPIKey("proxy-key", for: CueKey.shared)
        #expect(CueKey.resolve(settings.settings, read: settings.apiKey) == nil && CueKey.place(settings.settings) == .choosesMinutes)
        isOpenAI(&settings.settings)
        settings.settings.minutesCompatBaseURLs[CompatService.openai.rawValue] = ""
        #expect(CueKey.place(settings.settings) == .minutes)
        settings.setAPIKey("sk-minutes", for: AppSettings.minutesAccount(.openai))
        #expect(CueKey.resolve(settings.settings, read: settings.apiKey) == "sk-minutes" && keys.saved[CueKey.shared] == "proxy-key")
    }

    @Test(arguments: [CueKey.Place.minutes, .shared, .choosesMinutes]) func キーのボタンは欄のある行へ移る(place: CueKey.Place) async throws {
        readsAloud(true)
        defer { readsAloud(false); Navigation.shared.go(.home) }
        Navigation.shared.go(.meetings)
        let window = window(CueKeyButton(place: place), cues: nil)
        defer { window.orderOut(nil) }
        try await Task.sleep(for: .milliseconds(200))
        try #require(parts(window).first { $0.role == "AXButton" && $0.label == t("会議の設定を開く", "Open Meeting settings") }).press()
        let row = place == .shared ? t("OpenAI の API キー", "OpenAI API key") : t("議事録を書く AI", "AI for meeting minutes")
        #expect(Navigation.shared.selection == .meetingSettings && Navigation.shared.target?.place == .setting(row))
    }

    // MARK: 読み直し

    /// 画面を開いたときと、ほかのアプリから戻ったときに、消えたか書き直した資料に気付く。オフの間は読まない
    @Test func 開いたときと戻ったときに資料を読み直す() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("prepare-\(UUID().uuidString)"), file = folder.appendingPathComponent("a.md")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        func write() throws { try "月額は 1,200 円。".write(to: file, atomically: true, encoding: .utf8) }
        func comesBack() { NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp) }
        try write()
        let keys = Keys(), settings = keys.store(Samples.settings(isOn: true)), materials = CueMaterialStore(file: folder.appendingPathComponent("list.json"), reader: MeetingCuesTests.Stage.read)
        await materials.add([file]).value
        await materials.load()
        #expect(materials.usableCount == 1)

        try FileManager.default.removeItem(at: file)
        let window = window(MeetingPrepareRow(), cues: MeetingCues(.init(settings: settings, materials: materials, announce: { _ in })))
        defer { window.orderOut(nil) }
        await MeetingCuesTests.wait(10) { materials.usableCount == 0 }
        #expect(materials.usableCount == 0, "画面を開いたときに読み直していない")

        try write()
        comesBack()
        await MeetingCuesTests.wait(10) { materials.usableCount == 1 }
        #expect(materials.usableCount == 1, "アプリに戻ったときに読み直していない")

        settings.settings.meetingCueOn = false
        try await Task.sleep(for: .milliseconds(200))
        try FileManager.default.removeItem(at: file)
        comesBack()
        try await Task.sleep(for: .milliseconds(400))
        #expect(materials.usableCount == 1, "オフの間は読まない")
        settings.settings.meetingCueOn = true
        await MeetingCuesTests.wait(10) { materials.usableCount == 0 }
        #expect(materials.usableCount == 0, "オンにしたときに読み直していない")
    }

    // MARK: 画面

    /// VoiceOver に渡す部品。SwiftUI の部品は NSAccessibilityProtocol を名乗らないので、名前で読む
    private struct Part {
        var object: NSObject
        private func read(_ key: String) -> Any? { object.responds(to: NSSelectorFromString(key)) ? object.value(forKey: key) : nil }
        var role: String? { read("accessibilityRole") as? String }
        var label: String? { read("accessibilityLabel") as? String }
        var value: Any? { read("accessibilityValue") }
        var help: String? { read("accessibilityHelp") as? String }
        var all: [Part] { [self] + ((read("accessibilityChildren") as? [Any]) ?? []).compactMap { $0 as? NSObject }.flatMap { Part(object: $0).all } }
        func press() { _ = object.perform(NSSelectorFromString("accessibilityPerformPress")) }
    }

    /// SwiftUI は、読み上げを使っているときだけ部品を作る。このプロセスの中だけで、使っていることにする
    private func readsAloud(_ isOn: Bool) {
        _ = NSApplication.shared.perform(NSSelectorFromString("accessibilitySetValue:forAttribute:"), with: isOn as NSNumber, with: "AXEnhancedUserInterface")
    }

    private func parts(_ window: NSWindow) -> [Part] {
        window.contentView?.layoutSubtreeIfNeeded()
        return window.contentView.map { Part(object: $0).all } ?? []
    }

    private func window(_ view: some View, cues: MeetingCues?) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: -30000, y: -30000, width: 860, height: 900), styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: view.environment(\.meetingCues, cues).environmentObject(cues?.settings ?? Samples.store(AppSettings())).environmentObject(Navigation.shared)
            .frame(width: 860, height: 900))
        window.orderBack(nil)
        return window
    }

    private func rows(_ window: NSWindow) -> [Part] {
        parts(window).filter { $0.role == "AXButton" && $0.label == t("質問への答え", "Answers") }
    }

    private func page(_ phase: MeetingController, isEmpty: Bool, cues: MeetingCues?) -> NSWindow {
        window(MeetingsView().environment(\.meetingsPreview, MeetingsPreview(store: MeetingStore(preview: isEmpty ? [] : SnapshotSamples.Meetings.list), controller: phase, minutes: MinutesCoordinator(preview: [:])))
            .environment(\.isSnapshot, true), cues: cues)
    }

    @Test(arguments: [true, false]) func 行は録音していない間だけ出る(isEmpty: Bool) async {
        readsAloud(true)
        defer { readsAloud(false) }
        let cues = Samples.beforeRecording(key: nil)
        func count(_ controller: MeetingController, _ cues: MeetingCues?) async -> [Part] {
            let window = page(controller, isEmpty: isEmpty, cues: cues)
            defer { window.orderOut(nil) }
            try? await Task.sleep(for: .milliseconds(200))
            return rows(window)
        }
        let idle = await count(MeetingController(preview: .idle), cues)
        #expect(idle.count == 1, "1 つのボタンとして読む")
        #expect(idle.first?.value as? String == t("OpenAI の API キーがないので、まだ答えられません", "Can’t answer yet: no OpenAI API key"))
        #expect(idle.first?.help?.isEmpty == false)
        #expect(await count(MeetingController(preview: .starting), cues).count == 1)
        #expect(await count(MeetingController(preview: .recording, meetingID: UUID(), startedAt: Date()), cues).isEmpty)
        #expect(await count(MeetingController(preview: .idle), nil).isEmpty)
    }

    /// 行を押すとシートが出る。開いただけでは何もオンにならず、キーのボタンはシートを閉じて移る
    @Test func シートはキーの場所へ移ると閉じる() async throws {
        readsAloud(true)
        defer { readsAloud(false) }
        for change in [isOpenAI, { $0.sttBaseURLs = [STTProvider.openai.rawValue: self.proxy] }] as [(inout AppSettings) -> Void] {
            let cues = Samples.beforeRecording(key: nil, change: change), before = cues.settings.settings
            Navigation.shared.go(.meetings)
            let window = window(MeetingPrepareRow(), cues: cues)
            defer { window.orderOut(nil) }
            try await Task.sleep(for: .milliseconds(200))
            try #require(rows(window).first).press()
            await MeetingCuesTests.wait(10) { window.attachedSheet != nil }
            let sheet = try #require(window.attachedSheet)
            try await Task.sleep(for: .milliseconds(200))
            #expect(cues.settings.settings == before)
            #expect(field(sheet) == nil, "ここで入れても使えない欄は出さない")
            try #require(parts(sheet).first { $0.role == "AXButton" && $0.label == t("会議の設定を開く", "Open Meeting settings") }).press()
            await MeetingCuesTests.wait(10) { window.attachedSheet == nil }
            #expect(window.attachedSheet == nil && Navigation.shared.selection == .meetingSettings)
        }
        Navigation.shared.go(.home)
    }

    /// キーを入れる欄
    private func field(_ window: NSWindow) -> NSSecureTextField? {
        func find(_ view: NSView) -> NSSecureTextField? { view as? NSSecureTextField ?? view.subviews.lazy.compactMap(find).first }
        return window.contentView.flatMap(find)
    }

    /// 共通のキーは、画面を移らずにシートの中で入れられる
    @Test func シートの中でキーを入れると使えるようになる() async throws {
        readsAloud(true)
        defer { readsAloud(false) }
        let keys = Keys(), outlook = prepare(keys.store(Samples.settings(isOn: true)), Samples.materials()), sheet = window(MeetingPrepareSheet(outlook: outlook), cues: outlook.cues)
        defer { sheet.orderOut(nil) }
        try await Task.sleep(for: .milliseconds(200))
        #expect(outlook.preparation == .noKey(.shared))
        let field = try #require(field(sheet))
        #expect(sheet.makeFirstResponder(field))
        try #require(sheet.fieldEditor(false, for: field) as? NSTextView).insertText("sk-typed", replacementRange: NSRange(location: 0, length: 0))
        func save() -> Part? { parts(sheet).first { $0.role == "AXButton" && $0.label == t("保存", "Save") } }
        try await Task.sleep(for: .milliseconds(100))
        try #require(save()).press()
        await MeetingCuesTests.wait(10) { outlook.preparation == .ready }
        #expect(outlook.preparation == .ready && keys.saved == [CueKey.shared: "sk-typed"])
        await MeetingCuesTests.wait(10) { self.field(sheet) == nil }
        #expect(self.field(sheet) == nil)
    }

    @Test func Escと完了でシートを閉じる() async throws {
        readsAloud(true)
        defer { readsAloud(false) }
        let cues = Samples.beforeRecording(isOn: false), window = window(MeetingPrepareRow(), cues: cues)
        defer { window.orderOut(nil) }
        for key in ["\u{1b}", "\r"] {
            try await Task.sleep(for: .milliseconds(200))
            try #require(rows(window).first).press()
            await MeetingCuesTests.wait(10) { window.attachedSheet != nil }
            let sheet = try #require(window.attachedSheet)
            try await Task.sleep(for: .milliseconds(200))
            let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: sheet.windowNumber, context: nil,
                                                      characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: key == "\r" ? 36 : 53))
            #expect(sheet.performKeyEquivalent(with: event))
            await MeetingCuesTests.wait(10) { window.attachedSheet == nil }
            #expect(window.attachedSheet == nil)
            #expect(!cues.settings.settings.meetingCueOn)
        }
    }

    @Test func シートの切り替えは設定と同じ値を変える() async throws {
        readsAloud(true)
        defer { readsAloud(false) }
        let cues = Samples.beforeRecording(isOn: false, materials: Samples.noMaterials), outlook = CueOutlook(cues)
        let sheet = window(MeetingPrepareSheet(outlook: outlook), cues: cues), settings = window(MeetingCueSettings(), cues: cues)
        defer { sheet.orderOut(nil); settings.orderOut(nil) }
        try await Task.sleep(for: .milliseconds(200))
        let title = t("会議で出た質問に答える", "Answer questions asked in meetings")
        func toggle(_ window: NSWindow) -> Part? { parts(window).first { $0.role == "AXButton" && $0.label == title } }
        func isOn(_ window: NSWindow) -> Bool? { (toggle(window)?.value as? String).map { $0 == t("オン", "On") } }
        #expect(isOn(sheet) == false && isOn(settings) == false)
        try #require(toggle(sheet)).press()
        await MeetingCuesTests.wait(5) { isOn(settings) == true }
        #expect(cues.settings.settings.meetingCueOn && isOn(sheet) == true && isOn(settings) == true && outlook.preparation == .noMaterials)
        cues.settings.settings.meetingCueOn = false
        await MeetingCuesTests.wait(5) { isOn(sheet) == false }
        #expect(isOn(sheet) == false && outlook.preparation == .none)
    }

    /// 画面の高さが 700pt でも、「資料を足す」と「完了」が見える。メニューバーと、シートの上の窓の枠の分を引いた高さに収める
    @Test func 資料が多くても足すと完了が見える() async throws {
        func height(_ cues: MeetingCues) -> CGFloat { NSHostingView(rootView: MeetingPrepareSheet(outlook: CueOutlook(cues))).fittingSize.height }
        func many(_ name: String, tokens: Int) -> CueMaterialStore { CueMaterialStore(preview: (1...CueMaterialStore.maxItems).map { ("\($0) " + name + ".docx", .ready(tokens: tokens)) }) }
        let plain = String(repeating: "展示会の議事録", count: 4), endless = String(repeating: "展示会の議事録", count: 20), over = CueMaterials.limit / 5
        let cases: [(String, MeetingCues)] = [
            ("少し", Samples.beforeRecording()), ("多い", Samples.beforeRecording(materials: Samples.many())), ("50 件", Samples.beforeRecording(materials: many(plain, tokens: 100))),
            ("上限を超える", Samples.beforeRecording(materials: many(plain, tokens: over))), ("名前がとても長い", Samples.beforeRecording(materials: many(endless, tokens: over))),
            ("キーがない", Samples.beforeRecording(materials: many(plain, tokens: 100), key: nil)), ("議事録のキーがない", Samples.beforeRecording(materials: many(plain, tokens: 100), key: nil, change: isOpenAI)),
            ("共通のキーは別の接続先", Samples.beforeRecording(materials: many(plain, tokens: 100), key: nil) { $0.sttBaseURLs = [STTProvider.openai.rawValue: self.proxy] }),
        ]
        for (name, cues) in cases {
            let height = height(cues)
            #expect(height <= 625, "\(name): \(height)")
        }
    }

    /// 資料が多すぎるときは、外す資料から見せる。それ以外は、始めから見せる
    @Test func 多すぎるときは資料の一覧から見せる() async throws {
        for (tokens, moves) in [(100, false), (CueMaterials.limit / 5, true)] {
            let cues = Samples.beforeRecording(materials: Samples.many(tokens: tokens)), sheet = window(MeetingPrepareSheet(outlook: CueOutlook(cues)), cues: cues)
            defer { sheet.orderOut(nil) }
            func offset(_ view: NSView) -> CGFloat? { (view as? NSScrollView)?.contentView.bounds.minY ?? view.subviews.lazy.compactMap(offset).first }
            await MeetingCuesTests.wait(3) { sheet.contentView.flatMap(offset).map { $0 > 100 } == moves }
            #expect(sheet.contentView.flatMap(offset).map { $0 > 100 } == moves, "\(tokens)")
        }
    }
}
