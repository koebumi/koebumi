import Foundation
import Testing
@testable import Koebumi

/// テスト用の時計を進められる HotkeyEngine
private final class Harness {
    let engine = HotkeyEngine()
    var clock = Date(timeIntervalSince1970: 1000)
    var state: EngineState = .idle
    var penIsOut = false

    init() {
        engine.bindings = [(.dictate, .fn), (.translate, .fnLeftShift), (.ask, .fnSpace)]
        engine.pasteBindings = [.commandOptionV]
        engine.revertBindings = [.commandOptionZ]
        engine.penBindings = [.fnS]
        engine.now = { [unowned self] in clock }
    }

    @discardableResult
    func send(_ e: HotkeyEvent) -> HotkeyResult {
        let r = engine.handle(e, state: state, penIsOut: penIsOut)
        for c in r.commands {
            switch c {
            case .begin(let m): state = .recording(m)
            case .switchMode(let m): state = .recording(m)
            case .finish: state = .busy
            case .cancel, .abort: state = .idle
            case .togglePen: penIsOut.toggle()
            case .pasteLast, .revertLast, .penEscape: break
            }
        }
        return r
    }

    func wait(_ s: TimeInterval) { clock += s }
}

@Suite struct HotkeyEngineTests {
    @Test func tapStartsHandsFreeAndSecondTapFinishes() {
        let h = Harness()
        #expect(h.send(.flags([.fn])).commands == [.begin(.dictate)])
        h.wait(0.1)
        #expect(h.send(.flags([])).commands.isEmpty)  // 短く押しただけ → ハンズフリーで録音継続
        h.wait(3)
        #expect(h.send(.flags([.fn])).commands.isEmpty)  // 録音中の押下は離した時点で判定
        #expect(h.send(.flags([])).commands == [.finish])
    }

    @Test func holdIsPushToTalk() {
        let h = Harness()
        h.send(.flags([.fn]))
        h.wait(2)
        #expect(h.send(.flags([])).commands == [.finish])
    }

    @Test func addingShiftSwitchesToTranslate() {
        let h = Harness()
        #expect(h.send(.flags([.fn])).commands == [.begin(.dictate)])
        #expect(h.send(.flags([.fn, .leftShift])).commands == [.switchMode(.translate)])
        h.wait(0.2)
        h.send(.flags([.fn]))
        #expect(h.send(.flags([])).commands.isEmpty)  // 翻訳は押して離すとハンズフリー
        #expect(h.state == .recording(.translate))
        // Fn を押して確定
        h.send(.flags([.fn]))
        #expect(h.send(.flags([])).commands == [.finish])
    }

    @Test func fnSpaceStartsAskAndSwallowsSpace() {
        let h = Harness()
        h.send(.flags([.fn]))
        let down = h.send(.keyDown(KeyNames.space, isRepeat: false))
        #expect(down.commands == [.switchMode(.ask)])
        #expect(down.swallow)
        #expect(h.send(.keyDown(KeyNames.space, isRepeat: true)).swallow)
        #expect(h.send(.keyUp(KeyNames.space)).swallow)
        h.send(.flags([]))
        #expect(h.state == .recording(.ask))
    }

    @Test func fnWithArrowAbortsSilently() {
        let h = Harness()
        h.send(.flags([.fn]))
        let r = h.send(.keyDown(123, isRepeat: false))  // ←
        #expect(r.commands == [.abort])
        #expect(!r.swallow)
        h.send(.keyUp(123))
        #expect(h.send(.flags([])).commands.isEmpty)
    }

    @Test func escapeCancelsWhileRecordingOnly() {
        let h = Harness()
        #expect(!h.send(.keyDown(KeyNames.escape, isRepeat: false)).swallow)
        h.send(.flags([.fn]))
        h.send(.flags([]))
        let r = h.send(.keyDown(KeyNames.escape, isRepeat: false))
        #expect(r.commands == [.cancel])
        #expect(r.swallow)
        #expect(h.send(.keyUp(KeyNames.escape)).swallow)  // keyUp も入力先に届けない
    }

    @Test func pressingTranslateWhileDictatingSwitchesOnRelease() {
        let h = Harness()
        h.send(.flags([.fn]))
        h.send(.flags([]))
        h.wait(2)
        h.send(.flags([.fn]))
        h.send(.flags([.fn, .leftShift]))
        h.send(.flags([.fn]))
        #expect(h.send(.flags([])).commands == [.switchMode(.translate)])
    }

    @Test func ignoresShortcutsWhileBusy() {
        let h = Harness()
        h.state = .busy
        #expect(h.send(.flags([.fn])).commands.isEmpty)
        #expect(h.send(.flags([])).commands.isEmpty)
    }

    @Test func commandOptionVPastesAfterAllKeysAreReleased() {
        let h = Harness()
        h.send(.flags([.leftCommand]))
        h.send(.flags([.leftCommand, .leftOption]))
        let down = h.send(.keyDown(KeyNames.vKey, isRepeat: false))
        #expect(down.commands.isEmpty)
        #expect(down.swallow)  // 入力先のアプリには ⌘⌥V を届けない
        #expect(h.send(.keyUp(KeyNames.vKey)).swallow)
        #expect(h.send(.flags([.leftCommand])).commands.isEmpty)
        #expect(h.send(.flags([])).commands == [.pasteLast])
        #expect(h.state == .idle)
    }

    @Test func commandOptionZRevertsAfterAllKeysAreReleased() {
        let h = Harness()
        h.send(.flags([.leftCommand, .leftOption]))
        let down = h.send(.keyDown(KeyNames.zKey, isRepeat: false))
        #expect(down.commands.isEmpty)
        #expect(down.swallow)
        h.send(.keyUp(KeyNames.zKey))
        #expect(h.send(.flags([])).commands == [.revertLast])
        // ⌘Z（入力先のアプリの取り消し）はそのまま届ける
        h.send(.flags([.leftCommand]))
        #expect(!h.send(.keyDown(KeyNames.zKey, isRepeat: false)).swallow)
        h.send(.keyUp(KeyNames.zKey))
        #expect(h.send(.flags([])).commands.isEmpty)
    }

    @Test func pasteWithFnDiscardsTheRecordingItStarted() {
        let h = Harness()
        h.engine.pasteBindings = [Shortcut(mods: [.fn], keyCode: KeyNames.vKey)]
        #expect(h.send(.flags([.fn])).commands == [.begin(.dictate)])
        let down = h.send(.keyDown(KeyNames.vKey, isRepeat: false))
        #expect(down.commands == [.abort])
        #expect(down.swallow)
        h.send(.flags([]))
        #expect(h.send(.keyUp(KeyNames.vKey)).commands == [.pasteLast])
    }

    @Test func pasteShortcutIsPassedThroughWhileRecording() {
        let h = Harness()
        h.send(.flags([.fn]))
        h.send(.flags([]))  // ハンズフリーで録音中
        h.send(.flags([.leftCommand, .leftOption]))
        let down = h.send(.keyDown(KeyNames.vKey, isRepeat: false))
        #expect(down.commands.isEmpty)
        #expect(!down.swallow)
        h.send(.keyUp(KeyNames.vKey))
        #expect(h.send(.flags([])).commands.isEmpty)
        #expect(h.state == .recording(.dictate))
    }

    // MARK: - ペン

    @Test func penWhileHoldingFnSwitchesToHandsFree() {
        let h = Harness()
        h.send(.flags([.fn]))
        h.wait(1)
        let down = h.send(.keyDown(KeyNames.sKey, isRepeat: false))
        #expect(down.commands == [.togglePen] && down.swallow)
        #expect(h.send(.keyDown(KeyNames.sKey, isRepeat: true)) == HotkeyResult(swallow: true))  // 押し続けても 1 回だけ
        #expect(h.send(.keyUp(KeyNames.sKey)) == HotkeyResult(swallow: true))
        #expect(h.send(.flags([])).commands.isEmpty)
        #expect(h.state == .recording(.dictate) && h.penIsOut)
        #expect(h.send(.flags([.fn])).commands.isEmpty)
        #expect(h.send(.flags([])).commands == [.finish])
    }

    @Test func penWhileHandsFreeDoesNotFinish() {
        let h = Harness()
        h.send(.flags([.fn]))
        h.send(.flags([]))
        h.wait(2)
        for _ in 0..<2 {  // 出してしまう
            h.send(.flags([.fn]))
            #expect(h.send(.keyDown(KeyNames.sKey, isRepeat: false)).commands == [.togglePen])
            h.send(.keyUp(KeyNames.sKey))
            #expect(h.send(.flags([])).commands.isEmpty)
            #expect(h.state == .recording(.dictate))
        }
        #expect(!h.penIsOut)
        // Fn だけなら確定する
        h.send(.flags([.fn]))
        #expect(h.send(.flags([])).commands == [.finish])
    }

    @Test func penFromIdleStartsDictationHandsFree() {
        let h = Harness()
        #expect(h.send(.flags([.fn])).commands == [.begin(.dictate)])
        h.wait(0.1)
        #expect(h.send(.keyDown(KeyNames.sKey, isRepeat: false)).commands == [.togglePen])
        #expect(h.send(.flags([])).commands.isEmpty)  // Fn を先に離す
        #expect(h.send(.keyUp(KeyNames.sKey)).commands.isEmpty)
        #expect(h.state == .recording(.dictate) && h.penIsOut)
    }

    @Test(arguments: [true, false])
    func holdingPenShortcutFromIdleKeepsRecordingHandsFree(releaseFnFirst: Bool) {
        let h = Harness()
        h.send(.flags([.fn]))
        #expect(h.send(.keyDown(KeyNames.sKey, isRepeat: false)).commands == [.togglePen])
        h.wait(1)
        if releaseFnFirst {
            #expect(h.send(.flags([])).commands.isEmpty)
            #expect(h.send(.keyUp(KeyNames.sKey)).commands.isEmpty)
        } else {
            #expect(h.send(.keyUp(KeyNames.sKey)).commands.isEmpty)
            #expect(h.send(.flags([])).commands.isEmpty)
        }
        #expect(h.state == .recording(.dictate) && h.penIsOut)
    }

    @Test func arrowAfterPenShortcutDoesNotAbortRecording() {
        let h = Harness()
        h.send(.flags([.fn]))
        h.send(.keyDown(KeyNames.sKey, isRepeat: false))
        h.send(.keyUp(KeyNames.sKey))
        #expect(h.send(.keyDown(123, isRepeat: false)) == HotkeyResult())  // ←
        h.send(.keyUp(123))
        #expect(h.send(.flags([])).commands.isEmpty)
        #expect(h.state == .recording(.dictate) && h.penIsOut)
    }

    @Test func escapeGoesToThePenWhileItIsOut() {
        let h = Harness()
        h.send(.flags([.fn]))
        h.send(.flags([]))
        h.penIsOut = true
        #expect(h.send(.keyDown(KeyNames.escape, isRepeat: false)) == HotkeyResult(commands: [.penEscape], swallow: true))
        h.send(.keyUp(KeyNames.escape))
        #expect(h.state == .recording(.dictate))
        h.penIsOut = false
        #expect(h.send(.keyDown(KeyNames.escape, isRepeat: false)).commands == [.cancel])
    }

    @Test(arguments: [Mode.translate, .ask])
    func penDoesNothingInOtherModes(_ mode: Mode) {
        let h = Harness()
        h.state = .recording(mode)
        h.send(.flags([.fn]))
        // 録音を止めず、入力先に「p」も打たない
        #expect(h.send(.keyDown(KeyNames.sKey, isRepeat: false)) == HotkeyResult(swallow: true))
        h.send(.keyUp(KeyNames.sKey))
        #expect(h.send(.flags([])).commands.isEmpty)
        #expect(h.state == .recording(mode))
    }

    @Test func penShortcutWhileHoldingAskStillFinishesOnRelease() {
        let h = Harness()
        h.send(.flags([.fn]))
        #expect(h.send(.keyDown(KeyNames.space, isRepeat: false)).commands == [.switchMode(.ask)])
        h.send(.keyUp(KeyNames.space))
        #expect(h.send(.keyDown(KeyNames.sKey, isRepeat: false)) == HotkeyResult(swallow: true))
        h.send(.keyUp(KeyNames.sKey))
        h.wait(1.2)
        #expect(h.send(.flags([])).commands == [.finish])
    }

    @Test func switchingToAskAfterPenRestoresPushToTalk() {
        let h = Harness()
        h.send(.flags([.fn]))
        #expect(h.send(.keyDown(KeyNames.sKey, isRepeat: false)).commands == [.togglePen])
        h.send(.keyUp(KeyNames.sKey))
        #expect(h.send(.keyDown(KeyNames.space, isRepeat: false)).commands == [.switchMode(.ask)])
        h.send(.keyUp(KeyNames.space))
        h.wait(1.2)
        #expect(h.send(.flags([])).commands == [.finish])
    }

    @Test func arrowAfterPenDoesNotBlockAskPushToTalk() {
        let h = Harness()
        h.send(.flags([.fn]))
        #expect(h.send(.keyDown(KeyNames.sKey, isRepeat: false)).commands == [.togglePen])
        h.send(.keyUp(KeyNames.sKey))
        #expect(h.send(.keyDown(123, isRepeat: false)) == HotkeyResult())  // ←
        h.send(.keyUp(123))
        #expect(h.send(.keyDown(KeyNames.space, isRepeat: false)).commands == [.switchMode(.ask)])
        h.send(.keyUp(KeyNames.space))
        h.wait(1.2)
        #expect(h.send(.flags([])).commands == [.finish])
    }

    @Test func penKeyWithoutRecordingReachesTheApp() {
        let h = Harness()
        h.engine.penBindings = [Shortcut(mods: [.rightOption], keyCode: KeyNames.sKey)]
        h.send(.flags([.rightOption]))
        #expect(h.send(.keyDown(KeyNames.sKey, isRepeat: false)) == HotkeyResult())
    }

    @Test func penCanBeModifiersOnly() {
        let h = Harness()
        h.engine.penBindings = [Shortcut(mods: [.rightCommand], keyCode: nil)]
        h.send(.flags([.fn]))
        h.send(.flags([]))
        #expect(h.send(.flags([.rightCommand])).commands == [.togglePen])
        #expect(h.send(.flags([])).commands.isEmpty)
        #expect(h.state == .recording(.dictate))
    }

    @Test func defaultShortcutsDoNotCollide() {
        let s = AppSettings()
        let all = Mode.allCases.flatMap(s.shortcuts(for:)) + s.pasteLastShortcuts + s.revertLastShortcuts + s.penShortcuts
        #expect(Set(all).count == all.count)
        #expect(s.penShortcuts == [.fnS] && Shortcut.fnS.display == "Fn + S")
    }

    @Test func modifierFlagsDecodeLeftAndRight() {
        let flags: UInt64 = 0x0080_0000 | 0x2 | 0x40
        #expect(ModKey.from(flags: flags) == [.fn, .leftShift, .rightOption])
        #expect(Shortcut.fnSpace.display == "Fn + Space")
        #expect(Shortcut.fnLeftShift.display == "Fn + Left ⇧")
    }
}
