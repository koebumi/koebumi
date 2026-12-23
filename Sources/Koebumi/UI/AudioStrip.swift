import SwiftUI

/// 履歴の音声を聞く欄。波形を押すか引きずると、その位置に移る
struct AudioStrip: View {
    @ObservedObject var playback: AudioPlayback

    var body: some View {
        HStack(spacing: 12) {
            switch playback.state {
            case .loading:
                ProgressView().controlSize(.small).frame(width: 28)
                Text(t("音声を読み込んでいます…", "Loading audio…")).foregroundStyle(Palette.textSecondary)
                Spacer(minLength: 0)
            case .ready(let waveform):
                Button { playback.toggle() } label: {
                    SymbolBadge(symbol: playback.isPlaying ? "pause.fill" : "play.fill", size: 28)
                }
                .buttonStyle(.plain)
                .help(playback.isPlaying ? t("一時停止", "Pause") : t("再生", "Play"))
                .accessibilityLabel(playback.isPlaying ? t("一時停止", "Pause") : t("再生", "Play"))
                // 鳴っている間だけ描き直す
                TimelineView(.animation(minimumInterval: 1 / 30, paused: !playback.isPlaying)) { _ in
                    let time = playback.currentTime
                    HStack(spacing: 12) {
                        WaveformView(waveform: waveform, time: time, onSeek: { playback.seek(to: $0) }, onToggle: { playback.toggle() })
                        Text("\(Self.clock(time)) / \(Self.clock(waveform.duration))")
                            .font(.ui(11.5).monospacedDigit())
                            .foregroundStyle(Palette.textSecondary)
                            .fixedSize()
                            .accessibilityHidden(true)
                    }
                }
            case .failed(let failure):
                SymbolBadge(symbol: "exclamationmark", size: 20)
                Text(failure == .missing
                    ? t("音声ファイルが見つかりません。書き起こした文は残っています。", "The audio file is missing. The transcript is still here.")
                    : t("音声ファイルが壊れていて再生できません。書き起こした文は残っています。", "The audio file is damaged and can’t be played. The transcript is still here."))
                    .foregroundStyle(Palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            IconButton(symbol: "xmark", help: t("音声を閉じる", "Close audio"), size: 24) { withMotion(.reveal) { playback.close() } }
        }
        .font(.ui(12.5))
        .padding(.leading, 10)
        .padding(.trailing, 8)
        .frame(minHeight: 48)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Palette.hover))
    }

    /// 75 秒 → 1:15
    static func clock(_ seconds: TimeInterval) -> String {
        let s = max(0, Int(seconds.rounded(.down)))
        return String(format: "%d:%02d", s / 60, s % 60)
    }

    /// ←→ を 1 回押したときに動く秒数。短い音声は細かく動かす
    static func step(_ duration: TimeInterval) -> TimeInterval { duration < 60 ? 1 : 5 }
}

private struct WaveformView: View {
    var waveform: Waveform
    var time: TimeInterval
    var onSeek: (TimeInterval) -> Void
    var onToggle: () -> Void
    @FocusState private var focused: Bool

    var body: some View {
        GeometryReader { geo in
            Canvas { context, size in
                let pitch = size.width / CGFloat(waveform.peaks.count)
                let progress = waveform.duration > 0 ? size.width * time / waveform.duration : 0
                var played = Path(), rest = Path()
                for (i, peak) in waveform.peaks.enumerated() {
                    let height = max(2, CGFloat(peak) * size.height)
                    let x = CGFloat(i) * pitch
                    let bar = CGRect(x: x, y: (size.height - height) / 2, width: max(1.5, pitch * 0.58), height: height)
                    if x + bar.width / 2 <= progress {
                        played.addRoundedRect(in: bar, cornerSize: CGSize(width: 1, height: 1))
                    } else {
                        rest.addRoundedRect(in: bar, cornerSize: CGSize(width: 1, height: 1))
                    }
                }
                context.fill(rest, with: .color(Palette.textTertiary.opacity(0.6)))
                context.fill(played, with: .color(Palette.text))
                let head = CGRect(x: min(max(0, progress - 0.75), size.width - 1.5), y: 0, width: 1.5, height: size.height)
                context.fill(Path(head), with: .color(Palette.text))
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { value in
                guard geo.size.width > 0 else { return }
                onSeek(waveform.duration * min(max(0, value.location.x / geo.size.width), 1))
            })
        }
        .frame(height: 28)
        // Tab で移れるようにし、←→ で位置を動かす。スペースで再生と一時停止
        .focusable(interactions: .edit)
        .focused($focused)
        .focusEffectDisabled()
        .overlay {
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .strokeBorder(Palette.inverse.opacity(focused ? 0.6 : 0), lineWidth: 1.5)
                .padding(-4)
        }
        .onKeyPress(keys: [.leftArrow, .rightArrow], phases: [.down, .repeat]) { press in
            onSeek(time + AudioStrip.step(waveform.duration) * (press.key == .leftArrow ? -1 : 1))
            return .handled
        }
        .onKeyPress(.space) {
            onToggle()
            return .handled
        }
        .help(t("←→ で位置を動かせます", "Use ← → to move"))
        .accessibilityElement()
        .accessibilityLabel(t("再生位置", "Playback position"))
        .accessibilityValue("\(AudioStrip.clock(time)) / \(AudioStrip.clock(waveform.duration))")
        .accessibilityAdjustableAction { direction in
            onSeek(time + AudioStrip.step(waveform.duration) * (direction == .increment ? 1 : -1))
        }
    }
}
