import SwiftUI

/// 最新の答え 1 つの札。いつ替えるかは CueGlance が決める。
/// まだどこにも出していない。端の窓（MeetingWindowAnswers）につなぐときに、中身を移して消す
struct MeetingCueGlanceCard: View {
    @ObservedObject var glance: CueGlance
    @ObservedObject var settings: SettingsStore
    var open: @MainActor () -> Void = {}
    var moved: @MainActor () -> Void = {}

    static let width: CGFloat = 340

    var body: some View {
        if settings.settings.meetingCueGlance, let cue = glance.shown, let answer = cue.answer {
            content(cue, answer)
                .frame(width: Self.width, alignment: .leading)
                .modifier(BarSurface(appearance: settings.settings.voiceBarAppearance))
                .background(PointerTracker { if glance.isHovering != $0 { glance.isHovering = $0 } }.accessibilityHidden(true))
                .onDisappear { glance.isHovering = false }
        }
    }

    private func content(_ cue: MeetingCue, _ answer: CueAnswer) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 6) {
                VStack(alignment: .leading, spacing: 5) {
                    Text(t("「\(cue.question)」", "“\(cue.question)”")).font(.ui(12.5)).foregroundStyle(Palette.textSecondary).lineLimit(1)
                    CueAnswerText(answer: answer, isBrief: true)
                    basis(cue, answer)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .overlay(PanelHandle(click: open, moved: moved).accessibilityHidden(true))
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(.isButton)
                .accessibilityHint(t("議事録の画面を開きます", "Opens the meeting"))
                .accessibilityAction { open() }
                IconButton(symbol: "xmark", help: t("この答えを閉じる", "Close this answer"), size: 26) { glance.dismiss() }.padding(.top, -5)
            }
            if glance.hasNext {
                Button { glance.showNext() } label: { Label(t("次の答えがあります", "There’s a newer answer"), systemImage: "arrow.right") }
                    .buttonStyle(.aside(compact: true))
            }
        }
        .padding(.leading, 16)
        .padding(.trailing, 9)
        .padding(.vertical, 13)
    }

    @ViewBuilder
    private func basis(_ cue: MeetingCue, _ answer: CueAnswer) -> some View {
        if !cue.isComplete {
            Text(cue.state == .finished ? t("答えはここまでです", "The answer stops here") : t("続きと出典を待っています…", "Waiting for the rest and its source…"))
                .font(.ui(12)).foregroundStyle(Palette.textSecondary)
        } else if answer.kind == .answer {
            switch cue.outcome.basis {
            case .outside: CueMark(text: CueMark.outside).padding(.top, 2)
            case .conversation: Text(t("この会議で前に話したことから", "From earlier in this meeting")).font(.ui(12)).foregroundStyle(Palette.textSecondary)
            case .materials: Text(t("出典: ", "Source: ") + (cue.outcome.citations.first?.source ?? "")).font(.ui(12)).foregroundStyle(Palette.textSecondary).lineLimit(1)
            }
        }
    }
}
