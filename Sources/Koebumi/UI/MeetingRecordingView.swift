import SwiftUI

/// 録音中の会議。左に書き起こし、右に自分のメモ
struct MeetingRecordingView: View {
    var meeting: Meeting
    let document: MeetingDocument
    @ObservedObject var controller: MeetingController
    @EnvironmentObject var navigation: Navigation
    var title: MeetingTitle

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 10) {
                MeetingBackButton()
                title
            }
            controls
            ForEach(Array(controller.warnings.enumerated()), id: \.offset) { _, warning in
                Callout(symbol: "exclamationmark", text: warning.message) { fix(warning) }
                    .transition(.entrance())
            }
            HStack(alignment: .top, spacing: 0) {
                VStack(alignment: .leading, spacing: 4) {
                    columnTitle(t("書き起こし", "Transcript"))
                    LiveTranscriptView(document: document, drafts: controller.drafts, missed: meeting.missed)
                }
                .frame(maxWidth: .infinity)
                Rectangle().fill(Palette.divider).frame(width: 1)
                VStack(alignment: .leading, spacing: 12) {
                    columnTitle(t("メモ", "Notes"))
                    MeetingNotesEditor(draft: document.notes).frame(maxHeight: .infinity)
                }
                .padding(.leading, 20)
                .frame(minWidth: 210, idealWidth: 280, maxWidth: 300)
            }
            .frame(maxHeight: .infinity)
        }
        .padding(.horizontal, 32)
        .padding(.top, 22)
        .padding(.bottom, 20)
        .motion(.reveal, value: controller.warnings)
        .onChange(of: controller.warnings) { old, new in
            for warning in new where !old.contains(warning) { MeetingAnnouncement.post(warning.message) }
        }
    }

    private var controls: some View {
        HStack(spacing: 18) {
            let start = controller.startedAt ?? meeting.start
            HStack(spacing: 9) {
                StatusDot(color: Palette.inverse, pulsing: true)
                ElapsedTime(start: start)
                    .font(.ui(20, .medium))
                    .foregroundStyle(Palette.text)
            }
            .modifier(ElapsedAccessibility(label: t("録音中", "Recording"), start: start))
            MeetingLevels(levels: controller.levels, kind: meeting.kind)
            Spacer(minLength: 0)
            Button { controller.stop() } label: { Label(t("記録を止める", "Stop"), systemImage: "stop.fill") }
                .buttonStyle(.aside(.primary))
                .help(t("録音を止めて、残りを書き起こします", "Stops recording and transcribes the rest"))
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(RoundedRectangle(cornerRadius: Metrics.cardRadius, style: .continuous).fill(Palette.card))
    }

    private func columnTitle(_ text: String) -> some View {
        Text(text).font(.ui(12.5, .medium)).foregroundStyle(Palette.textSecondary).accessibilityAddTraits(.isHeader)
    }

    @ViewBuilder
    private func fix(_ warning: MeetingController.Warning) -> some View {
        switch warning {
        case .noMicrophone: Button(t("設定を開く", "Open settings")) { Permissions.openMicrophoneSettings() }.buttonStyle(.aside(compact: true))
        // 「画面収録とシステムオーディオ録音」は、画面収録と同じ場所にある
        case .noSystemAudio: Button(t("設定を開く", "Open settings")) { Permissions.openScreenCaptureSettings() }.buttonStyle(.aside(compact: true))
        case .transcription: Button(t("AI エンジンを開く", "Open AI engines")) { navigation.go(.engines) }.buttonStyle(.aside(compact: true))
        case .lowDisk: EmptyView()
        }
    }
}

/// 自分と相手の音の大きさ。1 秒に何度も変わるので、ここだけを描き直す
struct MeetingLevels: View {
    @ObservedObject var levels: MeetingController.Levels
    var kind: Meeting.Kind

    var body: some View {
        HStack(spacing: 18) {
            if kind == .online {
                meter(Utterance.Speaker.me.title, levels.me)
                meter(Utterance.Speaker.others.title, levels.others)
            } else {
                meter(t("マイク", "Microphone"), levels.me)
            }
        }
    }

    private func meter(_ name: String, _ level: Float) -> some View {
        HStack(spacing: 8) {
            Text(name).font(.ui(12.5)).foregroundStyle(Palette.textSecondary).fixedSize()
            LevelBars(level: level)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(t("\(name)の音", "Sound: \(name)"))
        .accessibilityValue(level > 0.02 ? t("届いています", "Coming in") : t("届いていません", "Silent"))
    }
}

struct MeetingBackButton: View {
    @EnvironmentObject var navigation: Navigation

    var body: some View {
        Button { navigation.go(.meetings) } label: { Label(t("会議の一覧", "All meetings"), systemImage: "chevron.left") }
            .buttonStyle(.aside(.ghost, compact: true))
            .padding(.leading, -9)
    }
}
