import AVFoundation
import Combine
import Foundation

/// 履歴の音声の再生。同時に鳴るのは 1 つだけ
@MainActor
final class AudioPlayback: NSObject, ObservableObject, AVAudioPlayerDelegate {
    static let shared = AudioPlayback()

    enum State: Equatable {
        case loading
        case ready(Waveform)
        case failed(Waveform.Failure)
    }

    /// 再生の欄を開いている履歴
    @Published private(set) var itemID: UUID?
    @Published private(set) var state: State = .loading
    @Published private(set) var isPlaying = false
    /// 止まっているときの位置。鳴っている間は currentTime を読む
    @Published private(set) var restingTime: TimeInterval = 0

    private var player: AVAudioPlayer?
    private var loading: Task<Void, Never>?

    var currentTime: TimeInterval { isPlaying ? (player?.currentTime ?? restingTime) : restingTime }

    var duration: TimeInterval {
        if case .ready(let w) = state { return w.duration }
        return 0
    }

    /// 欄を開いて再生する。ほかの音声が鳴っていれば止める
    func open(_ id: UUID, url: URL) {
        close()
        itemID = id
        state = .loading
        loading = Task { [weak self] in
            // ヘッダーの確認と波形づくりはメインスレッドの外で行う
            let result = await Task.detached(priority: .userInitiated) { () -> Result<(Waveform, AVAudioPlayer), Waveform.Failure> in
                do throws(Waveform.Failure) {
                    let waveform = try Waveform.load(url)
                    guard let player = try? AVAudioPlayer(contentsOf: url), player.prepareToPlay() else { return .failure(.broken) }
                    return .success((waveform, player))
                } catch {
                    return .failure(error)
                }
            }.value
            guard let self, !Task.isCancelled, itemID == id else { return }
            switch result {
            case .success(let (waveform, player)):
                player.delegate = self
                self.player = player
                state = .ready(waveform)
                resume()
            case .failure(let failure):
                state = .failed(failure)
            }
        }
    }

    func toggle() { isPlaying ? pause() : resume() }

    func seek(to time: TimeInterval) {
        guard let player else { return }
        let target = min(max(0, time), max(0, player.duration - 0.02))
        player.currentTime = target
        restingTime = target
    }

    /// 止めて欄を閉じる。id を渡すと、その履歴を開いているときだけ閉じる
    func close(_ id: UUID? = nil) {
        guard itemID != nil, id == nil || id == itemID else { return }
        loading?.cancel()
        loading = nil
        player?.stop()
        player = nil
        isPlaying = false
        restingTime = 0
        itemID = nil
        state = .loading
    }

    private func resume() {
        guard let player, player.play() else { return }
        isPlaying = true
    }

    private func pause() {
        guard let player else { return }
        restingTime = player.currentTime
        player.pause()
        isPlaying = false
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        let finished = ObjectIdentifier(player)
        Task { @MainActor in
            guard let current = self.player, ObjectIdentifier(current) == finished else { return }
            self.isPlaying = false
            self.restingTime = 0
            current.currentTime = 0
        }
    }

    /// `--snapshot` 用。音を出さずに、途中まで再生した見た目にする
    func setPreview(_ id: UUID, state: State, time: TimeInterval, playing: Bool) {
        close()
        itemID = id
        self.state = state
        restingTime = time
        isPlaying = playing
    }
}
