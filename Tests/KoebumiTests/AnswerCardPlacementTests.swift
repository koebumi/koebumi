import AppKit
import Testing
@testable import Koebumi

/// 実物のカードを画面に出し、動いている途中で大きさや高さが変わっても、下の端が決めた高さに落ち着くことを確かめる
@MainActor @Suite(.serialized, .enabled(if: !NSScreen.screens.isEmpty, "画面のない環境では、ウインドウの位置を測れない"))
struct AnswerCardPlacementTests {
    enum Scene: String, CaseIterable {
        case longFollowUp = "続きの長い回答が一度に届く", shortFollowUp = "続きの短い回答が一度に届く"
        case twoMoreLines = "書いている途中から 2 行増えて完成", cut = "途中で切れて知らせが付く", redirected = "動きの途中でまた高さが変わる"
    }

    private static let long = String(repeating: "二番目に高い山は北岳で、標高は 3,193 m です。", count: 8)
    private static let short = AnswerCardContent(question: "一番高い山は", answer: "富士山です")

    private static func contents(_ scene: Scene) -> (AnswerCardContent, AnswerCardContent) {
        let writing = AnswerCardContent(question: "q", answer: long, isStreaming: true)
        switch scene {
        case .longFollowUp, .redirected: return (short, AnswerCardContent(question: "2 番目は", answer: long, previous: short.turns))
        case .shortFollowUp: return (short, AnswerCardContent(question: "2 番目は", answer: "北岳です", previous: short.turns))
        case .twoMoreLines: return (writing, AnswerCardContent(question: "q", answer: long + "\n\n以上です。"))
        case .cut: return (writing, AnswerCardContent(question: "q", answer: long, interruption: DictationController.interruption(LLMError.interrupted)))
        }
    }

    @Test(arguments: Scene.allCases, [false, true]) func theCardSettlesAtItsHeight(scene: Scene, reducesMotion: Bool) async throws {
        let c = DictationController()
        c.history = HistoryStore(preview: [])
        let card = AnswerCardController(controller: c), panel = card.panel
        card.reducesMotion = { reducesMotion }
        defer { panel.orderOut(nil) }
        var live = LiveTranscript()
        live.receive(.partial("二番目は"), at: Date())
        let (from, to) = Self.contents(scene)

        c.answer = from
        c.setPreviewState(.processing, mode: .ask, live: live)
        try await Task.sleep(for: .milliseconds(700))
        panel.alphaValue = 0
        let bottom = try #require(panel.screen).visibleFrame.minY
        #expect(panel.frame.minY - bottom == 150)
        let before = panel.frame.height

        // 動いている間の、一番低い位置
        var lowest = CGFloat.infinity
        let observers = [NSWindow.didMoveNotification, NSWindow.didResizeNotification].map { name in
            NotificationCenter.default.addObserver(forName: name, object: panel, queue: nil) { _ in
                MainActor.assumeIsolated { lowest = min(lowest, panel.frame.minY - bottom) }
            }
        }
        defer { observers.forEach(NotificationCenter.default.removeObserver) }
        c.answer = to
        c.setPreviewState(.idle, mode: .ask)
        if scene == .redirected {
            try await Task.sleep(for: .milliseconds(80))
            c.setPreviewState(.recording, mode: .ask, live: live)
            try await Task.sleep(for: .milliseconds(80))
            c.answer = AnswerCardContent(question: "2 番目は", answer: Self.long + "\n\n以上です。", previous: Self.short.turns)
            c.setPreviewState(.idle, mode: .ask)
        }
        // Mac が混んでいると動きも遅れるので、落ち着くまで待ち、その後も動かないことを確かめる
        let content = try #require(panel.contentView), limit = Date() + 20
        while Date() < limit, panel.frame.minY - bottom != 84 || panel.frame.height == before || panel.frame.size != content.fittingSize {
            try await Task.sleep(for: .milliseconds(20))
        }
        try await Task.sleep(for: .milliseconds(400))
        let size = content.fittingSize
        print("カードの位置（\(scene.rawValue)、動きを減らす: \(reducesMotion)）: 高さ \(before) → \(panel.frame.height)、下の端 \(panel.frame.minY - bottom)、途中の一番低い位置 \(lowest)")
        #expect(panel.frame.minY - bottom == 84)
        #expect(panel.frame.size == size && panel.frame.height > before)
        #expect(lowest >= 84)
    }

    /// 外したディスプレイに出していたカードは、残っている画面に置き直す
    @Test func theCardComesBackWhenItsScreenIsGone() async throws {
        let c = DictationController()
        c.history = HistoryStore(preview: [])
        let card = AnswerCardController(controller: c), panel = card.panel
        defer { panel.orderOut(nil) }
        c.answer = Self.short
        try await Task.sleep(for: .milliseconds(500))
        panel.place(NSRect(origin: NSPoint(x: 90_000, y: 90_000), size: panel.frame.size))
        #expect(panel.screen == nil)
        NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
        let limit = Date() + 5
        while Date() < limit, panel.screen == nil { try await Task.sleep(for: .milliseconds(20)) }
        #expect(panel.frame.minY - (try #require(panel.screen)).visibleFrame.minY == 84)
    }
}
