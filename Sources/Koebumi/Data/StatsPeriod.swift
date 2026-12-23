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

    /// 棒が表す日の書き方。記録が 1 年を超えると同じ月日が 2 回出るので、年を入れる
    func label(showsYear: Bool, english: Bool, calendar: Calendar = .current) -> String {
        func text(_ date: Date, year: Bool) -> String {
            var style = Date.FormatStyle(locale: Locale(identifier: english ? "en_US" : "ja_JP"), calendar: calendar, timeZone: calendar.timeZone)
                .month(.abbreviated).day()
            if year { style = style.year() }
            return date.formatted(style)
        }
        guard end != start else { return text(start, year: showsYear) }
        // 同じ年なら年は 1 回だけ書く。日本語は前、英語は後ろに付く
        let sameYear = calendar.component(.year, from: start) == calendar.component(.year, from: end)
        return text(start, year: showsYear && !(sameYear && english)) + (english ? " – " : "〜") + text(end, year: showsYear && !(sameYear && !english))
    }
}

struct StatsSummary: Equatable {
    enum Unit { case day, week, month }

    var unit: Unit
    var bars: [StatsBar]
    /// 1 語でも入力した日の数
    var activeDays: Int

    var total: Int { bars.reduce(0) { $0 + $1.words } }

    /// 最初の棒から最後の棒までが 1 年を超えるか
    var spansYears: Bool {
        guard let first = bars.first, let last = bars.last else { return false }
        return last.end.timeIntervalSince(first.start) >= 365 * 86400
    }

    /// これより前の記録は、時計が狂っていたときのものなので数えない（最初の版は 2026-10-20。その月から数える）
    static let firstPossibleDay = "2026-10-01"

    /// 日ごとの単語数を、期間に合わせて棒にまとめる。全期間は記録が始まった日から今日までで、長くなったら週・月ごとにする
    static func make(daily: [String: Int], period: StatsPeriod, now: Date = Date(), calendar: Calendar = .current,
                     since earliest: String = firstPossibleDay) -> StatsSummary {
        let today = calendar.startOfDay(for: now)
        let days: Int
        switch period {
        case .week: days = 7
        case .month: days = 30
        case .all:
            // キーは yyyy-MM-dd なので、文字の順が日付の順になる
            let first = daily.filter { $0.value > 0 && $0.key >= earliest }.keys
                .compactMap { date($0, calendar: calendar) }.filter { $0 <= today }.min() ?? today
            // 始めたばかりでも棒が太くなりすぎないよう、少なくとも 7 日分を並べる
            days = max(7, (calendar.dateComponents([.day], from: first, to: today).day ?? 0) + 1)
        }
        let unit: Unit = days <= 62 ? .day : (days <= 7 * 60 ? .week : .month)
        var bars: [StatsBar] = []
        var active = 0
        var group: DateInterval?
        for offset in (0..<days).reversed() {
            guard let day = calendar.date(byAdding: .day, value: -offset, to: today) else { continue }
            let key = StatsStore.dayKey(day, calendar: calendar)
            let words = key >= earliest ? daily[key] ?? 0 : 0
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

/// 最後に作った集計を覚えておき、記録・期間・日付が変わったときだけ作り直す
@MainActor
final class StatsSummaryCache {
    private var key: (daily: [String: Int], period: StatsPeriod, day: String)?
    private var summary: StatsSummary?
    /// 作り直した回数
    private(set) var computed = 0

    func summary(daily: [String: Int], period: StatsPeriod, now: Date = Date()) -> StatsSummary {
        let day = StatsStore.dayKey(now)
        if let summary, let key, key.period == period, key.day == day, key.daily == daily { return summary }
        let new = StatsSummary.make(daily: daily, period: period, now: now)
        key = (daily, period, day)
        summary = new
        computed += 1
        return new
    }
}
