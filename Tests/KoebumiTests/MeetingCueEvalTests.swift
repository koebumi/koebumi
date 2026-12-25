import AppKit
import SwiftUI
import Testing
@testable import Koebumi

/// `--meeting-cue-eval` の、引数・例・費用の上限・資料の読み方
@Suite struct MeetingCueEvalTests {
    private typealias Command = MeetingCueCommand

    private static let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    @Test func 引数を読み間違いは始める前に断る() throws {
        let options = try Command.Options(["Koebumi", "--meeting-cue-eval", "--materials", "/a.md", "/b", "--cases", "/c.json", "--general", "--max-cost", "0.2", "--concurrency", "99"])
        #expect(options.materials.map(\.path) == ["/a.md", "/b"] && options.cases.path == "/c.json")
        #expect(options.isGeneral && options.maxCost == 0.2 && options.concurrency == 16 && options.out == nil)
        #expect(try Command.Options(["--cases", "/c.json"]).materials.isEmpty, "資料なしでも測れる")
        for wrong in [[], ["--cases"], ["--cases", "/c", "--materials"], ["--cases", "/c", "--max-cost", "abc"], ["--cases", "/c", "--max-cost", "0"], ["--cases", "/c", "--max-cost", "nan"], ["--cases", "/c", "--out"]] {
            #expect(throws: Command.Failure.self, "\(wrong)") { try Command.Options(wrong) }
        }
    }

    @Test func 何を答えても合格になる例を断る() throws {
        func load(_ json: [String: Any]) throws -> Command.Case { try Command.Case(["id": "a", "utterance": "質問"].merging(json) { $1 }) }
        #expect(try load(["kind": "in_doc", "expect": ["1200\\s*円"]]).expect.count == 1)
        #expect(try load(["kind": "not_question"]).expect.isEmpty && load(["kind": "not_in_doc", "expect": [String]()]).expect.isEmpty)
        for wrong in [["kind": "in_doc"], ["kind": "partial", "expect": [String]()], ["kind": "in_doc", "expect": "文字列"], ["kind": "in_doc", "expect": ["(閉じない"]], ["kind": "in_doc", "expect": [""]],
                      ["kind": "知らない種類", "expect": ["a"]]] as [[String: Any]] {
            #expect(throws: Command.Failure.self, "\(wrong)") { try load(wrong) }
        }
    }

    @Test func 用意した例と資料を読める() throws {
        let folder = Self.root.appendingPathComponent("scripts/meeting-cue")
        let cases = try Command.Case.load(folder.appendingPathComponent("fake-cases.json"))
        #expect(cases.count == 25 && Set(cases.map(\.id)).count == cases.count && cases.filter { $0.id.hasPrefix("ng-") }.count == 9)
        let materials = try Command.load([folder.appendingPathComponent("materials")])
        #expect(materials.documents.map(\.title) == ["faq.md"])
        #expect(throws: Command.Failure.self) { try Command.load([folder.appendingPathComponent("ない.md")]) }
    }

    @Test func 走っている分も含めて費用の上限を超えない() {
        var budget = Command.Budget(limit: 1, each: 0.4)
        let first = (0..<3).map { _ in budget.begin() }
        #expect(first == [true, true, false], "3 件めは、どれも見積もりどおりなら上限を超える")
        budget.end(0.1)
        let again = budget.begin()
        #expect(again, "安く済んだので始められる")
        budget.end(0.1)
        budget.end(0.6)
        let last = budget.begin()
        #expect(!last && budget.running == 0 && abs(budget.spent - 0.8) < 1e-9, "高くついたら、見積もりを引き上げる")
    }

    @Test func キーは環境変数からだけ読む() async {
        let cases = Self.root.appendingPathComponent("scripts/meeting-cue/fake-cases.json").path
        #expect(await Command.run(["--cases", cases], environment: [:]) == 1)
        #expect(await Command.run(["--cases", cases], environment: ["OPENAI_API_KEY": "fake", "OPENAI_BASE_URL": "::"]) == 1)
    }
}

/// 質問への答えの画面
@MainActor @Suite struct MeetingCueScreenTests {
    private final class Box { var found: [String: Bool] = [:] }

    private func anchors(_ view: some View) -> [String: Bool] {
        let box = Box()
        let hosting = NSHostingView(rootView: VStack { view }.onPreferenceChange(SettingAnchorsKey.self) { value in MainActor.assumeIsolated { box.found = value } }
            .environmentObject(SettingsStore(preview: AppSettings())).environmentObject(Navigation.shared).environment(\.isSnapshot, true).frame(width: 700, height: 900))
        hosting.frame = NSRect(x: 0, y: 0, width: 700, height: 900)
        hosting.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        return box.found
    }

    @Test func 設定の行は渡したときだけ出て検索の候補と一致する() {
        let settings = SettingsStore(preview: AppSettings()), materials = CueMaterialStore(preview: [("a.md", .ready(tokens: 100))])
        #expect(anchors(MeetingCueSettings()).isEmpty)
        let rows = Set(anchors(MeetingCueSettings().environment(\.meetingCues, MeetingCues(preview: [], settings: settings, materials: materials))).filter(\.value).keys)
        let hidden = SettingsScreenState(), shown = SettingsScreenState(answersInMeetings: true)
        let added = Set(SettingEntry.shown(shown).map(\.anchor)).subtracting(SettingEntry.shown(hidden).map(\.anchor))
        #expect(rows.count == 3 && rows == added)
    }

    @Test func オフのときの右の列は今までと同じ見た目にする() {
        func size(_ cues: MeetingCues?, _ width: CGFloat?) -> CGSize {
            NSHostingView(rootView: MeetingSideColumn(meeting: cues?.meetingID ?? UUID()) { Color.clear }.environment(\.meetingCues, cues).environmentObject(Navigation.shared).environment(\.isSnapshot, true)
                .fixedSize(horizontal: width == nil, vertical: false).frame(width: width, height: 500)).fittingSize
        }
        var app = AppSettings()
        let id = UUID(), materials = CueMaterialStore(preview: [])
        let off = MeetingCues(preview: [], settings: SettingsStore(preview: app), materials: materials, meeting: id)
        app.meetingCueOn = true
        let on = MeetingCues(preview: [], settings: SettingsStore(preview: app), materials: materials, meeting: id)
        #expect(size(nil, nil).width == 280 && size(off, nil).width == 280 && size(on, nil).width == 340, "\(size(nil, nil)) \(size(off, nil)) \(size(on, nil))")
    }

    @Test func 小さな窓は答えがあるときだけ札を足す() {
        let settings = SettingsStore(preview: AppSettings()), controller = MeetingController(preview: .recording, meetingID: UUID(), startedAt: Date())
        func size(_ glance: CueGlance?) -> CGSize {
            NSHostingView(rootView: MeetingIndicatorView(controller: controller, settings: settings, notice: MeetingIndicatorNotice(), glance: glance).environment(\.isSnapshot, true)).fittingSize
        }
        func glance(_ list: [MeetingCue]) -> CueGlance { CueGlance(MeetingCues(preview: list, settings: settings, materials: CueMaterialStore(file: nil))) }
        let bar = size(nil)
        #expect(size(glance([])) == bar && size(glance([SnapshotCues.thinking])) == bar)
        let card = size(glance([SnapshotCues.brochures]))
        #expect(card.width == MeetingCueGlanceCard.width + VoiceBarView.margin * 2 && card.height > bar.height + 60)
        settings.settings.meetingCueGlance = false
        #expect(size(glance([SnapshotCues.brochures])) == bar, "設定で消せる")
    }
}
