import AppKit
import Combine

/// ペンの線を描く層。テストでは差し替える
@MainActor
protocol PenSurface: AnyObject {
    func show(_ pen: PenSession)
    /// 線か案内が変わった
    func refresh()
    /// 描いている途中の線があれば、そこまでで 1 本にする
    func finishStroke()
    func hide()
    /// 撮った画像に写さないウインドウ
    var excludedWindows: Set<CGWindowID> { get }
}

/// 録音 1 回の間に、ペンで描いた線と、撮った画像。線を描き終えるたびに撮り、話し終えたときにまとめて渡す
@MainActor
final class PenSession: ObservableObject {
    enum Note: Equatable {
        /// 画面収録の許可がない
        case notAllowed
        /// 画像の上限を超える線を描いた
        case full
    }

    /// ペンを出しているか
    @Published private(set) var isOut = false
    /// 画面に出している線
    @Published private(set) var strokes: [PenStroke] = []
    @Published private(set) var note: Note?
    /// 貼り付ける予定の画像の数
    var count: Int { kept.count + current.count }

    var surface: PenSurface
    var isAllowed = { ScreenCapture.isAllowed }
    var requestAccess: () -> Void = { _ = CGRequestScreenCaptureAccess() }
    /// 写さないウインドウは、撮る直前に聞く（ペンをすぐ出し直すと、線を描いたときの一覧には新しい案内の札が入っていない）
    var capture: (PenShot, @escaping @MainActor () -> Set<CGWindowID>) async throws -> Data = { try await ScreenCapture.png($0, excluding: $1) }
    /// 出し入れしたら呼ぶ（Esc の行き先が変わる）
    var onToggle: () -> Void = {}
    /// 許可がないときの知らせを出しておく時間
    var noteDuration: Duration = .seconds(8)

    private typealias Photo = Task<Data?, Never>
    /// いま画面に出ている線の画像。線をまとめ直したら、その範囲だけを撮り直す
    private var current: [(shot: PenShot, photo: Photo)] = []
    /// 一度ペンをしまう前に描いたもの。下の画面が動いているかもしれないので、後から描いた線とはまとめない
    private var kept: [Photo] = []
    private var nextID = 0
    private var noteTask: Task<Void, Never>?

    init(surface: PenSurface? = nil) { self.surface = surface ?? PenOverlay() }

    func toggle() {
        if isOut {
            putAway()
            return
        }
        guard isAllowed() else {
            // 許可の窓を出すのは macOS で、2 回目からは何も出さない。録音はそのまま続ける
            requestAccess()
            show(.notAllowed)
            return
        }
        show(nil)
        isOut = true
        surface.show(self)
        onToggle()
    }

    /// ペンをしまう。描いた画像は残す
    func putAway() {
        guard isOut else { return }
        surface.finishStroke()
        close()
    }

    /// Esc。描いた線があれば消し、なければペンをしまう。しまった後に届いた Esc では何もしない（録音を取り消さない）
    func escape() {
        guard isOut else { return }
        guard !strokes.isEmpty else {
            close()
            return
        }
        current.forEach { $0.photo.cancel() }
        current = []
        strokes = []
        show(nil)
        surface.refresh()
    }

    /// 1 本描き終えた
    func add(_ points: [CGPoint], display: CGDirectDisplayID, screen: CGSize) {
        guard isOut, PenLayout.length(points) >= PenLayout.minimumLength else { return }
        let stroke = PenStroke(id: nextID, display: display, screen: screen, points: points)
        let shots = PenLayout.shots(strokes + [stroke])
        guard kept.count + shots.count <= PenLayout.maximumShots else {
            show(.full)
            surface.refresh()
            return
        }
        nextID += 1
        show(nil)
        let old = current
        current = shots.map { shot in
            if let same = old.first(where: { $0.shot == shot }) { return same }
            return (shot, Task { [capture, surface] in
                do {
                    return try await capture(shot) { surface.excludedWindows }
                } catch {
                    if !Task.isCancelled { NSLog("Koebumi: pen capture failed: \(error)") }
                    return nil
                }
            })
        }
        for item in old where !shots.contains(item.shot) { item.photo.cancel() }
        strokes.append(stroke)
        surface.refresh()
    }

    /// 話し終えた。ペンをしまい、撮った画像を渡す。何も描いていなければ nil
    func finish() -> Task<PenImages, Never>? {
        putAway()
        let photos = kept
        reset()
        guard !photos.isEmpty else { return nil }
        return Task {
            var result = PenImages()
            for photo in photos {
                if let data = await photo.value { result.images.append(data) } else { result.failed += 1 }
            }
            return result
        }
    }

    /// 録音を取り消した。描いたものをすべて捨てる
    func discard() {
        if isOut { close() }
        kept.forEach { $0.cancel() }
        reset()
    }

    private func reset() {
        kept = []
        nextID = 0
        show(nil)
    }

    private func close() {
        kept += current.map(\.photo)
        current = []
        strokes = []
        isOut = false
        show(nil)
        surface.hide()
        onToggle()
    }

    private func show(_ new: Note?) {
        noteTask?.cancel()
        if note != new { note = new }
        guard new == .notAllowed else { return }
        noteTask = Task { [noteDuration] in
            try? await Task.sleep(for: noteDuration)
            if !Task.isCancelled { note = nil }
        }
    }

    /// 開発用（--snapshot）: 見た目を確かめるために状態を直接設定する
    func setPreview(isOut: Bool = false, strokes: [PenStroke] = [], note: Note? = nil) {
        self.isOut = isOut
        self.strokes = strokes
        current = PenLayout.shots(strokes).map { ($0, Task { nil }) }
        self.note = note
    }
}

/// 撮り終えた画像（PNG）
struct PenImages: Equatable, Sendable {
    var images: [Data] = []
    /// 撮れなかった数
    var failed = 0

    var isEmpty: Bool { images.isEmpty }
}
