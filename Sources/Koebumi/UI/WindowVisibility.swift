import AppKit
import SwiftUI

/// この画面のあるウインドウが見えているかを伝える。閉じた・最小化した・ほかの窓に完全に隠れた・画面を離れたときは false。
/// 見えない間に止めてよい仕事に使う
struct WindowVisibility: NSViewRepresentable {
    /// 変わったときだけ呼ぶ。初めは見えていないとみなす
    var onChange: @MainActor (Bool) -> Void

    final class Probe: NSView {
        var onChange: @MainActor (Bool) -> Void = { _ in }
        private var isShown = false
        private var watch: NSObjectProtocol?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stopWatching()
            if let window {
                watch = NotificationCenter.default.addObserver(forName: NSWindow.didChangeOcclusionStateNotification, object: window, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.check() }
                }
            }
            check()
        }

        private func check() { set(window?.occlusionState.contains(.visible) == true) }

        private func set(_ shown: Bool) {
            guard shown != isShown else { return }
            isShown = shown
            onChange(shown)
        }

        private func stopWatching() {
            if let watch { NotificationCenter.default.removeObserver(watch) }
            watch = nil
        }

        func stop() {
            stopWatching()
            set(false)
        }
    }

    func makeNSView(context: Context) -> Probe {
        let view = Probe()
        view.onChange = onChange
        return view
    }

    func updateNSView(_ view: Probe, context: Context) { view.onChange = onChange }

    static func dismantleNSView(_ view: Probe, coordinator: ()) { view.stop() }
}
