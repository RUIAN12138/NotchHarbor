"""Offline tests for real menu quota models, alias selection, time zones and invalidation."""
from pathlib import Path
import subprocess
import tempfile

root = Path(__file__).resolve().parents[1]
unified = (root / "boringNotch/components/Notch/UnifiedActivities.swift").read_text()
model = root / "boringNotch/private/AgentWatch/QuotaAnalyticsSnapshot.swift"
providers = unified[unified.index("struct AgentUsageWindow:"):unified.index("    enum CodingKeys:", unified.index("struct AgentProviderUsage:"))]
matches = unified[unified.index("    static func matchesProviderID("):unified.index("    func window(minutes:")]
support = "import Foundation\n" + providers + matches + "}\n"

checks = r'''
@main
struct Checks {
    @MainActor static func main() {
        let zone = TimeZone(identifier: "America/New_York")!
        let utc = TimeZone(secondsFromGMT: 0)!
        let iso = ISO8601DateFormatter()
        func instant(_ isoString: String) -> Date { iso.date(from: isoString)! }
        typealias Point = AgentDailyUsagePoint
        func point(_ day: String, _ n: Int, _ cost: Double? = nil) -> Point {
            Point(dayKey: day, tokens: n, costUSD: cost)
        }
        let sunday = instant("2026-03-08T05:01:00Z")
        let monday = instant("2026-03-09T04:00:00Z")
        let cache = QuotaDayCache<[Point], Date>()
        var builds = 0
        func sample(_ points: [Point], _ t: Date, _ tz: TimeZone) -> Date {
            cache.resolve(points, at: t, timeZone: tz) { _, today in
                builds += 1
                return today
            }
        }
        let points = [point("2026-03-06", 40), point("2026-03-07", 2, 0.5),
                      point("2026-03-07", 7, 0.1)]
        let grouped = Point.groupedByDay(points)
        precondition(grouped["2026-03-06"]?.costUSD == nil)
        precondition(grouped["2026-03-07"]?.tokens == 9)
        precondition(grouped["2026-03-07"]?.costUSD == 0.6)
        let start = sample(points, sunday, zone)
        precondition(sample(points, monday.addingTimeInterval(-1), zone) == start && builds == 1)
        precondition(sample(points, monday, zone) == monday && builds == 2)
        precondition(monday.timeIntervalSince(start) == 23 * 3600)
        _ = sample(points, monday, utc)
        precondition(builds == 3)
        var edited = points
        edited[0] = point("2026-03-06", 40, 1.9)
        _ = sample(edited, monday, utc)
        precondition(builds == 4)
        _ = sample(edited, sunday, utc)
        precondition(builds == 5)
        let fall = instant("2026-11-01T04:00:00Z")
        precondition(sample(edited, fall, zone) == fall)
        precondition(sample(edited, fall.addingTimeInterval(24*3600), zone) == fall && builds == 6)

        func provider(_ id: String, _ pts: [Point]) -> AgentProviderUsage {
            AgentProviderUsage(id: id, updatedAt: sunday.timeIntervalSince1970,
                               windows: [], billing: nil, localTokens30Days: nil, dailyActivity: pts)
        }
        let store = QuotaAnalyticsStore()
        let codex = provider("codex", points)
        let gemini = provider("gemini", [point("2026-03-08", 51, 1.4)])
        let both = [codex, gemini]
        let ids = ["gemini", "openai", "codex", "deepseek"]
        precondition(QuotaAnalyticsStore.enabled(ids, from: both) == [gemini, codex])
        precondition(QuotaAnalyticsStore.enabled(ids, from: [gemini]) == [gemini])
        let year = store.snapshot(providers: both, selection: nil, days: 365, now: sunday, timeZone: zone)
        precondition(year.year.series.count == 365 && year.year.grid.count == 53)
        precondition(year.year.grid.allSatisfy { $0.count == 7 })
        precondition(year.year.grid[52][6]?.totalTokens == 51)
        precondition(year.year.grid[52][5]?.totalTokens == 9)
        precondition(year.totalTokens == 100 && year.totalCost == 2.0)
        precondition(year.year.streaks == (3,3) && year.peakDay?.totalTokens == 51)
        let focused = store.snapshot(providers: both, selection: "openai", days: 7, now: sunday, timeZone: zone)
        precondition(focused.totalTokens == 49 && focused.year.streaks == (2,2))
        precondition(focused.providerShares.first?.provider.id == "gemini")
        precondition(focused.providerShares.first?.share == 0.51)
        let changed = store.snapshot(providers: [provider("codex", edited), gemini],
                                      selection: "openai", days: 7, now: sunday, timeZone: zone)
        precondition(changed.totalCost == 2.5 && changed.totalTokens == focused.totalTokens)
        let short = store.snapshot(providers: both, selection: nil, days: 1, now: sunday, timeZone: zone)
        precondition(short.totalTokens == 51 && short.tokenPoints[0].label == "3月8日")
        let rollover = store.snapshot(providers: both, selection: nil, days: 1, now: monday, timeZone: zone)
        precondition(rollover.totalTokens == 0 && rollover.year.streaks == (3, 3))
        precondition(rollover.year.grid[52][0]?.dayKey == "2026-03-09" && rollover.year.grid[52][1] == nil)
        let empty = store.snapshot(providers: [], selection: nil, days: 30, now: monday, timeZone: zone)
        precondition(empty.activeDays == 0 && empty.year.average == 0 && empty.providerShares.isEmpty)
        print("quota analytics snapshots, account changes, duplicate days, ranges and DST passed")
    }
}
'''
with tempfile.TemporaryDirectory() as temp:
    src = Path(temp, "Checks.swift")
    exe = Path(temp, "quota-checks")
    src.write_text(support + checks)
    subprocess.run(["xcrun", "swiftc", "-parse-as-library", "-O", str(model), str(src), "-o", str(exe)], check=True)
    subprocess.run([str(exe)], check=True)
