import Foundation

/// One entry per chart, owned by the SwiftUI view. No observable writes from
/// body, no cross-window data and no retained history of past accounts.
@MainActor
final class QuotaDayCache<Key: Equatable, Value> {
    private var entry: (key: Key, zone: TimeZone, locale: String, day: DateInterval, value: Value)?

    func resolve(_ key: Key, at now: Date = Date(), timeZone: TimeZone = .current,
                 build: (Calendar, Date) -> Value) -> Value {
        let locale = Locale.current.identifier
        if let entry, entry.zone == timeZone, entry.locale == locale,
           entry.day.start <= now, now < entry.day.end, entry.key == key {
            return entry.value
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        calendar.firstWeekday = 2
        let day = calendar.dateInterval(of: .day, for: now)
        let value = build(calendar, day?.start ?? calendar.startOfDay(for: now))
        if let day { entry = (key, timeZone, locale, day, value) }
        return value
    }
}

extension AgentDailyUsagePoint {
    /// Several providers may report more than one model or session for a day.
    /// Preserve unknown costs (nil) instead of turning them into a zero bill.
    static func groupedByDay(_ points: [Self]) -> [String: Self] {
        Dictionary(points.lazy.map { ($0.dayKey, $0) }, uniquingKeysWith: { first, next in
            let cost = first.costUSD == nil && next.costUSD == nil
                ? nil : (first.costUSD ?? 0) + (next.costUSD ?? 0)
            return Self(dayKey: first.dayKey, tokens: first.tokens + next.tokens, costUSD: cost)
        })
    }
}

/// Pure chart data shared by the five KPI cards, activity grid and trend.
@MainActor
final class QuotaAnalyticsStore {
    typealias Point = (label: String, formatted: String, value: Double)
    typealias Share = (provider: AgentProviderUsage, tokens: Int, cost: Double, share: Double)
    struct Day: Identifiable {
        var id: String { dayKey }
        let dayKey: String
        let date: Date
        let label: String
        let totalTokens: Int
        let totalCostUSD: Double
        let byProvider: [(id: String, tokens: Int, cost: Double)]
    }

    private struct Input: Equatable {
        let providers: [AgentProviderUsage]
        let selection: String?
    }

    struct Year {
        let series: [Day]
        let grid: [[Day?]]
        let activeDays: Int
        let average: Int
        let peak: Day?
        let streaks: (current: Int, longest: Int)
    }

    struct Snapshot {
        let year: Year
        let series: [Day]
        let totalTokens: Int
        let totalCost: Double
        let activeDays: Int
        let peakDay: Day?
        let providerShares: [Share]
        let tokenPoints: [Point]
        let costPoints: [Point]
        let activePoints: [Point]
    }

    private struct YearProvider: Equatable {
        let id: String
        let activity: [AgentDailyUsagePoint]
    }
    private let yearCache = QuotaDayCache<[YearProvider], Year>()
    private struct RangeKey: Equatable { let input: Input; let days: Int }
    private let rangeCache = QuotaDayCache<RangeKey, Snapshot>()

    func snapshot(providers: [AgentProviderUsage], selection: String?, days: Int,
                  now: Date = Date(), timeZone: TimeZone = .current) -> Snapshot {
        let input = Input(providers: providers, selection: selection)
        let days = min(365, max(1, days))
        return rangeCache.resolve(RangeKey(input: input, days: days), at: now, timeZone: timeZone) { _, _ in
            let focused = selection.map { id in
                providers.filter { AgentProviderUsage.matchesProviderID($0.id, query: id) }
            } ?? []
            let yearProviders = focused.isEmpty ? providers : focused
            let yearKey = yearProviders.map { YearProvider(id: $0.id, activity: $0.dailyActivity ?? []) }
            let year = yearCache.resolve(yearKey, at: now, timeZone: timeZone) { calendar, today in
                Self.makeYear(providers: yearProviders, calendar: calendar, today: today)
            }
            let series = Array(year.series.suffix(days))
            // The provider breakdown always compares the same range across all providers.
            let dayKeys = Set(series.map(\.dayKey))
            var rows: [Share] = providers.map { provider in
                var total = 0, cost = 0.0
                for pt in provider.dailyActivity ?? [] where dayKeys.contains(pt.dayKey) {
                    total += pt.tokens
                    cost += pt.costUSD ?? 0
                }
                return (provider, total, cost, 0)
            }
            let sum = Double(max(1, rows.reduce(0) { $0 + $1.tokens }))
            for i in rows.indices { rows[i].share = Double(rows[i].tokens) / sum }
            rows.sort { $0.tokens > $1.tokens }
            return Snapshot(
                year: year, series: series, totalTokens: series.reduce(0) { $0 + $1.totalTokens },
                totalCost: series.reduce(0) { $0 + $1.totalCostUSD },
                activeDays: series.reduce(0) { $0 + ($1.totalTokens > 0 ? 1 : 0) },
                peakDay: series.max(by: { $0.totalTokens < $1.totalTokens }), providerShares: rows,
                tokenPoints: series.map { ($0.label, Self.tokens($0.totalTokens), Double($0.totalTokens)) },
                costPoints: series.map { ($0.label, Self.money($0.totalCostUSD), $0.totalCostUSD) },
                activePoints: series.map { ($0.label, $0.totalTokens > 0 ? "活跃" : "无记录", $0.totalTokens > 0 ? 1 : 0) }
            )
        }
    }

    /// Resolve the current list every time the quota feed changes. An account
    /// that was removed must not be reintroduced from the opening snapshot.
    static func enabled(_ ids: [String], from latest: [AgentProviderUsage]) -> [AgentProviderUsage] {
        var seen = Set<String>()
        return ids.compactMap { id in
            guard let match = latest.first(where: { AgentProviderUsage.matchesProviderID($0.id, query: id) }),
                  seen.insert(match.id).inserted else { return nil }
            return match
        }
    }

    private static func makeYear(providers: [AgentProviderUsage], calendar: Calendar, today: Date) -> Year {
        let byDay = providers.map { ($0.id, AgentDailyUsagePoint.groupedByDay($0.dailyActivity ?? [])) }
        var series: [Day] = []
        series.reserveCapacity(365)
        let lastRow = (calendar.component(.weekday, from: today) + 5) % 7
        var grid = Array(repeating: Array<Day?>(repeating: nil, count: 7), count: 53)
        var active = 0, total = 0, run = 0, longest = 0, current = 0
        for offset in (0..<365).reversed() {
            guard let date = calendar.date(byAdding: .day, value: -offset, to: today) else { continue }
            let comps = calendar.dateComponents([.year, .month, .day], from: date)
            let yr = comps.year ?? 0
            let mo = comps.month ?? 0
            let dy = comps.day ?? 0
            let key = "\(yr)-\(mo < 10 ? "0" : "")\(mo)-\(dy < 10 ? "0" : "")\(dy)"
            var segments: [(String, Int, Double)] = []
            var tokens = 0, cost = 0.0
            for (id, map) in byDay {
                guard let value = map[key], value.tokens > 0 || (value.costUSD ?? 0) > 0 else { continue }
                segments.append((id, value.tokens, value.costUSD ?? 0))
                tokens += value.tokens
                cost += value.costUSD ?? 0
            }
            let day = Day(dayKey: key, date: date, label: "\(mo)月\(dy)日",
                          totalTokens: tokens, totalCostUSD: cost, byProvider: segments)
            series.append(day)
            let index = 52 * 7 + lastRow - offset
            grid[index / 7][index % 7] = day
            if tokens > 0 {
                active += 1
                total += tokens
                run += 1
                longest = max(longest, run)
            } else { run = 0 }
            if offset == 1 || (offset == 0 && tokens > 0) { current = run }
        }
        return Year(series: series, grid: grid, activeDays: active,
                    average: active > 0 ? total / active : 0,
                    peak: series.max { $0.totalTokens < $1.totalTokens }, streaks: (current, longest))
    }

    static func tokens(_ value: Int) -> String {
        if value >= 1_000_000_000 { return String(format: "%.1fB", Double(value) / 1_000_000_000) }
        if value >= 1_000_000 { return String(format: "%.1fM", Double(value) / 1_000_000) }
        if value >= 1_000 { return String(format: "%.1fK", Double(value) / 1_000) }
        return "\(value)"
    }

    static func money(_ v: Double) -> String {
        if v >= 100 { return String(format: "$%.0f", v) }
        if v >= 1 { return String(format: "$%.2f", v) }
        if v > 0 { return String(format: "$%.3f", v) }
        return "$0.00"
    }
}
