import Foundation

/// 統計を見る期間。日ごとに保存しているのは単語数だけなので（StatsStore.dailyWords）、期間で絞れるのも単語数だけ
enum StatsPeriod: String, CaseIterable, Identifiable {
    case week, month, all
    var id: String { rawValue }

    var title: String {
        switch self {
        case .week: return t("7 日", "7 days")
        case .month: return t("30 日", "30 days")
        case .all: return t("全期間", "All time")
        }
    }
}

/// グラフの棒 1 本
struct StatsBar: Equatable, Identifiable {
    var start: Date
    /// この棒が表す最後の日（日ごとの棒なら start と同じ）
    var end: Date
    var words: Int
    var id: Date { start }
}

struct StatsSummary: Equatable {
    enum Unit { case day, week, month }

    var unit: Unit
    var bars: [StatsBar]
    /// 1 語でも入力した日の数
    var activeDays: Int

    var total: Int { bars.reduce(0) { $0 + $1.words } }

    /// 日ごとの単語数を、期間に合わせて棒にまとめる。全期間は記録が始まった日から今日までで、長くなったら週・月ごとにする
    static func make(daily: [String: Int], period: StatsPeriod, now: Date = Date(), calendar: Calendar = .current) -> StatsSummary {
        let today = calendar.startOfDay(for: now)
        let days: Int
        switch period {
        case .week: days = 7
        case .month: days = 30
        case .all:
            let first = daily.filter { $0.value > 0 }.keys.compactMap { date($0, calendar: calendar) }.filter { $0 <= today }.min() ?? today
            // 始めたばかりでも棒が太くなりすぎないよう、少なくとも 7 日分を並べる
            days = max(7, (calendar.dateComponents([.day], from: first, to: today).day ?? 0) + 1)
        }
        let unit: Unit = days <= 62 ? .day : (days <= 7 * 60 ? .week : .month)
        var bars: [StatsBar] = []
        var active = 0
        var group: DateInterval?
        for offset in (0..<days).reversed() {
            guard let day = calendar.date(byAdding: .day, value: -offset, to: today) else { continue }
            let words = daily[StatsStore.dayKey(day, calendar: calendar)] ?? 0
            if words > 0 { active += 1 }
            if unit != .day, let current = group, current.contains(day), day < current.end, !bars.isEmpty {
                bars[bars.count - 1].end = day
                bars[bars.count - 1].words += words
            } else {
                bars.append(StatsBar(start: day, end: day, words: words))
                if unit != .day { group = calendar.dateInterval(of: unit == .week ? .weekOfYear : .month, for: day) }
            }
        }
        return StatsSummary(unit: unit, bars: bars, activeDays: active)
    }

    /// yyyy-MM-dd → その日の始まり
    private static func date(_ key: String, calendar: Calendar) -> Date? {
        let parts = key.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        var gregorian = Calendar(identifier: .gregorian)
        gregorian.timeZone = calendar.timeZone
        return gregorian.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2]))
    }
}
