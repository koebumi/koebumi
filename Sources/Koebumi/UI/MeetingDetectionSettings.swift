import SwiftUI

/// 会議の検知の設定。オン・オフと、「聞かない」にしたアプリ
struct MeetingDetectionSettings: View {
    @EnvironmentObject var settingsStore: SettingsStore

    /// 名前の順。名前が分からないものは最後
    private var silenced: [(id: String, name: String)] {
        settingsStore.settings.silencedMeetingApps.map { (id: $0.key, name: $0.value) }
            .sorted { ($0.name.isEmpty ? 1 : 0, $0.name, $0.id) < ($1.name.isEmpty ? 1 : 0, $1.name, $1.id) }
    }

    var body: some View {
        SectionLabel(t("会議の検知", "Meeting detection"))
        SettingsGroup {
            ToggleRow(title: t("会議の始まりと終わりを知らせる", "Tell me when meetings start and end"),
                      subtitle: t("アプリがマイクと音の出力を同時に使い始めたら、記録するかを聞きます。録音中に会議のアプリが音を使わなくなったら、知らせてから 60 秒後に録音を止めます。その前から音を使っているほかのアプリがあれば、それが終わるまで止めません。調べるのは、どのアプリが音を使っているかだけです。この Mac の中で判断し、どこにも送りません。",
                                  "When an app uses the microphone and plays sound at the same time, Koebumi asks whether to record. When the meeting app stops using audio during a recording, Koebumi tells you and stops recording 60 seconds later. If another app was already using audio, recording continues until that app is done too. It only checks which apps are using audio. This happens on this Mac, and nothing is sent anywhere."),
                      isOn: $settingsStore.settings.detectMeetings)
            if settingsStore.settings.detectMeetings, !silenced.isEmpty {
                RowContent {
                    Text(t("記録するかを聞かないアプリ", "Apps Koebumi doesn’t ask about"))
                        .font(.ui(13.5, .medium))
                        .foregroundStyle(Palette.text)
                    Text(t("これらのアプリの会議は、録音しても自動では止めません。", "Recordings of meetings in these apps don’t stop automatically."))
                        .font(.ui(12.5))
                        .foregroundStyle(Palette.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, -7)
                    ForEach(silenced, id: \.id) { app in
                        let name = app.name.isEmpty ? t("名前の分からないアプリ", "Unknown app") : app.name
                        HStack(spacing: 12) {
                            AppIcon(bundleID: app.id, size: 24)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(name).font(.ui(13)).foregroundStyle(Palette.text).lineLimit(1)
                                if app.name.isEmpty { Text(app.id).font(.ui(11.5)).foregroundStyle(Palette.textTertiary).lineLimit(1) }
                            }
                            Spacer(minLength: 8)
                            Button(t("また聞く", "Ask again")) { settingsStore.settings.silencedMeetingApps[app.id] = nil }
                                .buttonStyle(.aside(compact: true))
                                .accessibilityLabel(t("\(name) でまた聞く", "Ask again for \(name)"))
                        }
                    }
                }
            }
        }
    }
}
