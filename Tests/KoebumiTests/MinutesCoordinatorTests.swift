import Foundation
import Testing
@testable import Koebumi

@Suite @MainActor struct MinutesCoordinatorTests {
    private nonisolated static let good = #"{"title": "t", "topics": [], "decisions": [{"text": "10 月 10 日にする", "sources": [3]}], "actions": [], "openQuestions": [], "summary": []}"#

    /// 返事を、こちらが合図するまで待たせる
    private final class Gate: @unchecked Sendable {
        private let lock = NSLock()
        private var open = 0
        func pass() { lock.withLock { open += 1 } }
        func wait(_ call: Int) async throws {
            while lock.withLock({ open }) <= call { try await Task.sleep(for: .milliseconds(5)) }
        }
    }

    private let meeting = Meeting(kind: .online, stage: .finished)
    private let store: MeetingStore
    private let gate = Gate()
    private let model: FakeMinutesModel
    private let coordinator: MinutesCoordinator
    private let settings: AppSettings

    init() {
        let store = MeetingStore(preview: [(meeting, MeetingContent(utterances: sampleMeeting))]), gate = gate
        let model = FakeMinutesModel { call, _, _ in
            try await gate.wait(call)
            return MinutesReply(text: Self.good)
        }
        (self.store, self.model) = (store, model)
        coordinator = MinutesCoordinator(store: store, dictionary: { [] }, makeModel: { _ in model })
        var settings = AppSettings()
        settings.minutesProvider = .claude
        self.settings = settings
    }

    private func wait(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<1_000 {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return false
    }

    private var minutes: Minutes? { store.content(meeting.id).minutes }

    @Test func nothingIsSentUntilAnAIIsChosen() async {
        var none = settings
        for provider in [nil, LLMProvider.none, .appleOnDevice] {
            none.minutesProvider = provider
            coordinator.writeAfterMeeting(meeting.id, settings: none)
            #expect(coordinator.states.isEmpty)
        }
        coordinator.write(meeting.id, settings: none)
        // Apple を選んだ設定が残っていたら、選んでいないことにせず、使えない理由を出す
        #expect(coordinator.states[meeting.id] == .failed(MinutesCoordinator.appleUnusable))
        none.minutesProvider = nil
        coordinator.write(meeting.id, settings: none)
        #expect(coordinator.states[meeting.id] != .failed(MinutesCoordinator.appleUnusable) && coordinator.states[meeting.id] != nil)
        #expect(model.calls.isEmpty)
    }

    @Test func aSecondRequestDoesNotStartASecondJob() async {
        coordinator.write(meeting.id, settings: settings)
        coordinator.write(meeting.id, settings: settings)
        #expect(coordinator.states[meeting.id] == .writing)
        gate.pass()
        #expect(await wait { coordinator.states.isEmpty })
        #expect(minutes?.decisions.count == 1 && model.calls.count == 1)
    }

    /// 取り消してすぐ作り直したとき、前の仕事の結果が、後の仕事の状態を消さない
    @Test func cancellingThenStartingAgainKeepsThemApart() async {
        coordinator.write(meeting.id, settings: settings)
        #expect(await wait { model.calls.count == 1 })
        coordinator.cancel(meeting.id)
        #expect(coordinator.states.isEmpty)
        coordinator.write(meeting.id, settings: settings)
        gate.pass()
        #expect(await wait { model.calls.count == 2 })
        try? await Task.sleep(for: .milliseconds(50))
        #expect(coordinator.states[meeting.id] == .writing && minutes == nil)
        gate.pass()
        #expect(await wait { coordinator.states.isEmpty })
        #expect(minutes != nil)
    }

    @Test func aMeetingDeletedMeanwhileDoesNotComeBack() async {
        coordinator.write(meeting.id, settings: settings)
        #expect(await wait { model.calls.count == 1 })
        store.delete(meeting.id)
        gate.pass()
        #expect(await wait { coordinator.states.isEmpty })
        #expect(minutes == nil && store.meeting(meeting.id) == nil)
    }

    /// メモが変わったら、できた分を見せたうえで 1 回だけ作り直す。その間にまた変わったら、古いことを残す
    @Test func notesChangedMeanwhileAreWrittenAgainOnce() async {
        coordinator.write(meeting.id, settings: settings)
        #expect(await wait { model.calls.count == 1 })
        store.saveNotes("会場の鍵を返す", for: meeting.id)
        gate.pass()
        #expect(await wait { model.calls.count == 2 })
        #expect(minutes != nil && coordinator.outdated == [meeting.id] && coordinator.states[meeting.id] == .writing)
        #expect(model.calls[1].user.contains("会場の鍵を返す"))
        store.saveNotes("会場の鍵を返す\n名札も", for: meeting.id)
        gate.pass()
        #expect(await wait { coordinator.states.isEmpty })
        #expect(model.calls.count == 2 && coordinator.outdated == [meeting.id])
        // 手で作り直せば、古い印は消える
        gate.pass()
        coordinator.write(meeting.id, settings: settings)
        #expect(await wait { coordinator.states.isEmpty })
        #expect(coordinator.outdated.isEmpty && minutes?.topics.last?.points.contains { $0.text == "名札も" } == true)
    }

    @Test func aFailureSaysWhatToDoNextAndKeepsTheOldMinutes() async {
        store.saveMinutes(Minutes(title: "前の議事録"), for: meeting.id)
        let failing = MinutesCoordinator(store: store, dictionary: { [] }, makeModel: { _ in FakeMinutesModel { _, _, _ in throw LLMError.http(401, "bad key") } })
        failing.write(meeting.id, settings: settings)
        #expect(await wait { failing.states[meeting.id] != .writing })
        guard case .failed(let reason) = failing.states[meeting.id] else {
            Issue.record("expected failure")
            return
        }
        #expect(reason.contains(t("キー", "key")) && minutes?.title == "前の議事録")
    }

    @Test(arguments: [
        (LLMError.http(429, "Rate limit reached"), "数分"), (LLMError.http(429, "You exceeded your current quota"), "支払い"), (LLMError.http(404, "no model"), "モデルの名前"),
        (LLMError.contextTooLong, "長すぎ"), (URLError(.notConnectedToInternet), "インターネット"), (MinutesError.stalled, "もう一度"), (LLMError.missingKey("OpenAI"), "キーを入れて"),
    ] as [(Error, String)]) func everyFailureHasANextStep(error: Error, expected: String) {
        guard L10n.current == .ja else { return }
        #expect(MinutesCoordinator.explain(error, model: "M").contains(expected))
    }
}
