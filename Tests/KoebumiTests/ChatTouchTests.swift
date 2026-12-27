import AppKit
import SwiftUI
import Testing
@testable import Koebumi

/// 本物のホイールとトラックパッドのできごとを窓に流し、その前後に届いた答えと発言の見え方を確かめる
@MainActor
@Suite(.serialized) struct ChatTouchTests {
    init() { TestHome.use() }

    private typealias Rig = ChatReadingTests.Rig
    enum Device: String, CaseIterable { case ホイール, トラックパッド }

    /// いちばん下で、上下に小さく動かす。動かした分は、差し引きで 0 か、少しだけ上
    nonisolated static let nudges: [[Int32]] = [[3, 4, 4, 3, 2, -3, -4, -4, -3, -2], [4, 5, 5, 4]]

    /// 動かしている間に during、離して after ミリ秒後に then を呼ぶ
    private func scroll(_ rig: Rig, _ device: Device, _ moves: [Int32], during: () -> Void = {}, after: Int = 0, then: () -> Void = {}) async throws {
        for (i, dy) in moves.enumerated() {
            try rig.wheel(dy, phase: device == .ホイール ? nil : i == 0 ? 1 : 2)
            if i == moves.count - 2 { during() }
            try await Task.sleep(for: .milliseconds(16))
        }
        if device == .トラックパッド { try rig.wheel(0, phase: 4) }
        try await Task.sleep(for: .milliseconds(after))
        then()
    }

    private func isWhole(_ rig: Rig) -> Bool {
        rig.place.map { $0.top >= ChatFollow.leastFade - 0.51 && $0.below >= ChatFollow.below - 0.51 } ?? false
    }

    private func each<T: Sendable>(_ values: [T], _ body: @escaping @MainActor (T) async throws -> Void) async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            for value in values { group.addTask { @MainActor in try await body(value) } }
            try await group.waitForAll()
        }
    }

    /// 動かしている間と、動かした直後に届いた答え。wait が nil なら、動かしている間に届く
    @Test(arguments: Device.allCases, nudges) func 動かした直後に届いた答えも見せて最新へ戻る(device: Device, moves: [Int32]) async throws {
        try await each([nil, 0, 40, 100, 250] as [Int?]) { wait in
            for distance in [0, 6] {
                let rig = try await Rig(), name = "\(wait.map { "\($0) ミリ秒後" } ?? "動かしている間") \(distance) 件後"
                defer { rig.dock.removeFromScreen() }
                try await rig.open()
                rig.show(1, after: 58 - distance, nil)
                try await rig.settle(0.3)
                @MainActor func arrive() { rig.show(1, after: 58 - distance, ChatReadingTests.short); rig.answers.reading = 1 }
                try await self.scroll(rig, device, moves, during: { if wait == nil { arrive() } }, after: wait ?? 0) { if wait != nil { arrive() } }
                try await rig.settle(1)
                #expect(self.isWhole(rig), "\(name): 答えが見えない \(String(describing: rig.place))")
                rig.answers.reading = nil
                try await rig.settle(0.8)
                #expect(abs(rig.space - ChatFollow.rest) < 1, "\(name): 最新へ戻らない \(rig.space)")
                try await rig.say()
                #expect(abs(rig.space - ChatFollow.rest) < 1, "\(name): 次の発言について行かない \(rig.space)")
            }
        }
    }

    @Test(arguments: Device.allCases, nudges) func 動かした直後に届いた発言について行く(device: Device, moves: [Int32]) async throws {
        try await each([nil, 0, 60, 150, 400] as [Int?]) { wait in
            let rig = try await Rig()
            defer { rig.dock.removeFromScreen() }
            try await rig.open()
            try await rig.settle(0.3)
            @MainActor func arrive() { rig.add() }
            try await self.scroll(rig, device, moves, during: { if wait == nil { arrive() } }, after: wait ?? 0) { if wait != nil { arrive() } }
            try await rig.settle(1)
            #expect(abs(rig.space - ChatFollow.rest) < 1, "\(wait.map { "\($0) ミリ秒後" } ?? "動かしている間"): \(rig.space)")
        }
    }

    /// 上へ読み返しているときは、答えが届いても、発言が届いても動かさない
    @Test(arguments: Device.allCases) func 読み返しているときは動かさない(device: Device) async throws {
        try await each([nil, 0, 100, 400] as [Int?]) { wait in
            let rig = try await Rig()
            defer { rig.dock.removeFromScreen() }
            try await rig.open()
            rig.show(1, after: 56, nil)
            try await rig.settle(0.3)
            @MainActor func arrive() { rig.show(1, after: 56, ChatReadingTests.short); rig.answers.reading = 1 }
            try await self.scroll(rig, device, Array(repeating: 60, count: 12), during: { if wait == nil { arrive() } }, after: wait ?? 0) { if wait != nil { arrive() } }
            let start = rig.offset
            try await rig.settle(0.8)
            try await rig.say()
            #expect(abs(rig.offset - start) < 1 && rig.space < -300, "\(String(describing: wait)): \(start) \(rig.offset) \(rig.space)")
        }
    }

    /// 自分で答えへ動いている途中に触ったら、すぐ止め、動かし終えてから見せる
    @Test(arguments: Device.allCases) func 答えへ動いている途中に触っても見せる(device: Device) async throws {
        try await each([40, 70, 90, 110, 140, 180, 230]) { wait in
            let rig = try await Rig()
            defer { rig.dock.removeFromScreen() }
            try await rig.open()
            rig.show(1, after: 49, nil)
            try await rig.settle(0.3)
            rig.show(1, after: 49, ChatReadingTests.short)
            rig.answers.reading = 1
            try await Task.sleep(for: .milliseconds(wait))
            try await self.scroll(rig, device, [3, -3, 3, -3])
            try await rig.settle(1)
            #expect(self.isWhole(rig), "\(wait) ミリ秒後 \(String(describing: rig.place))")
        }
    }

    /// 動かした直後に届いた答えを読んでいる間に、知らせが出ても、消えても、字は動かない
    @Test(arguments: Device.allCases) func 知らせが出ても読んでいる字は動かない(device: Device) async throws {
        try await each([0, 1, 2, 3, 4, 6, 9]) { distance in
            let rig = try await Rig()
            defer { rig.dock.removeFromScreen() }
            try await rig.open()
            rig.show(1, after: 58 - distance, nil)
            try await rig.settle(0.3)
            try await self.scroll(rig, device, [3, -3], after: 40) { rig.show(1, after: 58 - distance, ChatReadingTests.short); rig.answers.reading = 1 }
            try await rig.settle(1)
            let before = try #require(rig.place).top
            for i in 0..<4 {
                rig.answers.notice = i % 2 == 0 ? .init(text: "3 件が順番を待っています") : nil
                var tops: [CGFloat] = []
                try await eachFrame(for: 0.4) { if let place = rig.place { tops.append(place.top) } }
                #expect(!tops.isEmpty && tops.allSatisfy { abs($0 - before) <= 0.51 }, "\(distance) 件後 \(before) \(Set(tops))")
            }
        }
    }

    /// 低い画面でも、答えだけの窓から開いて字が動かない。開いた後に動かしても、最新までは戻れる
    @Test(arguments: [800.0, 340, 300, 260, 230], [ChatReadingTests.short, ChatReadingTests.long]) func 低い画面で答えだけの窓から開いても字は動かない(visible: Double, text: String) async throws {
        try await each([0, 3]) { after in
            let rig = try await Rig(visible: visible)
            defer { rig.dock.removeFromScreen() }
            rig.show(1, after: 58 - after, text)
            try await rig.peek(1)
            let before = try #require(rig.bubble)
            rig.answers.reading = 1
            rig.dock.setPinned(true)
            let tops = try await rig.tops(for: 0.9)
            #expect(!tops.isEmpty && tops.allSatisfy { abs($0 - before.upperBound) <= 0.51 }, "\(after) 件後 \(before) \(Set(tops))")
            rig.answers.reading = nil
            try await rig.settle(0.8)
            if after == 0 {
                let below = try #require(rig.place).below
                #expect(below >= ChatFollow.rest - 0.51 && below <= ChatFollow.rest + 6, "読み終えたら最新へ戻る \(below)")
            }
            // 開いたときに足した空きがあっても、動かした後の発言について行く
            try await self.scroll(rig, .ホイール, [3, -3])
            try await rig.settle()
            let (offset, height) = (rig.offset, rig.height)
            try await rig.say()
            #expect(rig.height > height && abs(rig.offset - offset - (rig.height - height)) < 1, "\(after) 件後 \(rig.offset - offset) \(rig.height - height)")
        }
    }

    /// 最後が答えの会話も、画面に出た初めのコマから、いちばん下にある。その後の動きにも、発言にもついて行く
    @Test(arguments: Device.allCases, [ChatReadingTests.short, ChatReadingTests.long]) func 最後が答えの会話は開いた初めからいちばん下にある(device: Device, text: String) async throws {
        let rig = try await Rig()
        defer { rig.dock.removeFromScreen() }
        rig.show(1, after: 58, text)
        rig.dock.setPinned(true)
        var spaces: [CGFloat] = []
        try await eachFrame(for: 0.6) { if rig.dock.windowPanel.isVisible { spaces.append(rig.space) } }
        #expect(!spaces.isEmpty && spaces.allSatisfy { abs($0 - ChatFollow.rest) < 1 }, "\(Set(spaces))")
        try await scroll(rig, device, [3, -3], after: 40) { rig.add() }
        try await rig.settle(1)
        #expect(abs(rig.space - ChatFollow.rest) < 1, "\(rig.space)")
    }

    enum Way: String, CaseIterable { case 固定した窓に届く, 届いてから開く }

    /// 下に発言がない答えは、短くても長くても、会話が短くても、下に同じだけ空ける
    @Test(arguments: Way.allCases, ["500 部の予定です。", ChatReadingTests.short, ChatReadingTests.long]) func 答えの下の空きは長さによらない(way: Way, text: String) async throws {
        try await each([1, 2, 5, 8, 14, 59]) { count in
            let rig = try await Rig(count)
            defer { rig.dock.removeFromScreen() }
            if way == .固定した窓に届く { try await rig.open(); try await rig.settle() }
            rig.show(1, after: count - 1, text)
            rig.answers.reading = 1
            if way == .届いてから開く { try await rig.open() }
            try await rig.settle(0.8)
            let place = try #require(rig.place)
            #expect(abs(place.below - ChatFollow.below) <= 0.51, "全部で \(count) 件 \(place)")
        }
    }
}

private extension ChatReadingTests.Rig {
    /// 画面の外にある窓では、ホイールが効かない。画面には出さないまま、置き場所だけを画面の中へ移す
    func wheel(_ dy: Int32, phase: Int64?) throws {
        let panel = dock.windowPanel
        if panel.isVisible { panel.orderOut(nil) }
        if panel.frame.minX < -20000 { panel.setFrameOrigin(.zero) }
        let event = try #require(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: dy, wheel2: 0, wheel3: 0))
        if let phase {
            event.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase)
            event.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
        }
        try #require(chat).scrollWheel(with: #require(NSEvent(cgEvent: event)))
    }
    /// 止まるのを待たずに、発言を足す
    func add() { store.append(Self.utterance(next), to: meeting.id); next += 1 }
    var height: CGFloat { chat?.documentView?.frame.height ?? 0 }
    /// 窓の上の端から答えの上の端までと、答えの下の端から窓の下の端まで
    var place: (top: CGFloat, below: CGFloat)? {
        let top = dock.windowPanel.frame.maxY
        return bubble.map { (top - $0.upperBound, $0.lowerBound - (top - dock.windowFrame.height)) }
    }
}
