import Foundation

/// 履歴の一覧に並べるもの。日付の見出しと行を 1 列に平らにし、見えている所だけを描けるようにする
enum HistoryListEntry: Identifiable, Equatable {
    case day(Date, count: Int)
    case row(HistoryItem, first: Bool, last: Bool)

    var id: AnyHashable {
        switch self {
        case .day(let day, _): return AnyHashable(day)
        case .row(let item, _, _): return AnyHashable(item.id)
        }
    }
}

enum HistoryList {
    /// 絞り込み、新しい順に並べ、日ごとにまとめる
    static func entries(_ items: [HistoryItem], filter: HistoryFilter = .all, query: String = "", calendar: Calendar = .current) -> [HistoryListEntry] {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let shown = items
            .filter { filter.includes($0) && matches($0, query) }
            .sorted { $0.date > $1.date }
        var out: [HistoryListEntry] = []
        out.reserveCapacity(shown.count + 32)
        var start = 0
        while start < shown.count {
            let day = calendar.startOfDay(for: shown[start].date)
            var end = start + 1
            while end < shown.count, shown[end].date >= day { end += 1 }
            out.append(.day(day, count: end - start))
            for i in start..<end { out.append(.row(shown[i], first: i == start, last: i == end - 1)) }
            start = end
        }
        return out
    }

    private static func matches(_ item: HistoryItem, _ query: String) -> Bool {
        query.isEmpty || [item.output, item.rawTranscript, item.appName].contains { $0.localizedCaseInsensitiveContains(query) }
    }
}
