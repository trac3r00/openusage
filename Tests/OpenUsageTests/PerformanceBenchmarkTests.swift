import XCTest
@testable import OpenUsage

/// Locked benchmark workload for max-fast before/after comparison.
/// Exercises the real startup + Total Spend aggregation + dayKey hot paths.
final class PerformanceBenchmarkTests: XCTestCase {
    @MainActor
    func testTotalSpendAndStartupHotPathBenchmark() {
        let calendar = Calendar(identifier: .gregorian)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var acc = DailyUsageAccumulator()
        for dayOffset in 0..<30 {
            let date = now.addingTimeInterval(Double(-dayOffset * 86_400))
            let key = DailyUsageAccumulator.dayKey(from: date, calendar: calendar)
            for m in 0..<6 {
                acc.add(day: key, tokens: 120_000 + m * 5_000, cost: 1.25 + Double(m) * 0.4, model: "claude-sonnet-4-\(m)")
            }
        }
        let scan = acc.build()
        let localScans: [ProviderKind: LogUsageScan] = [
            .claude: scan, .codex: scan, .grok: scan, .opencodeGo: scan, .antigravity: scan
        ]
        let accounts: [TotalSpendAccount] = [
            TotalSpendAccount(id: "claude@1", kind: .claude, label: "Personal", snapshot: nil),
            TotalSpendAccount(id: "claude@2", kind: .claude, label: "Work", snapshot: nil),
            TotalSpendAccount(id: "codex@1", kind: .codex, label: "Main", snapshot: nil),
            TotalSpendAccount(id: "grok@1", kind: .grok, label: "Main", snapshot: nil),
            TotalSpendAccount(id: "opencode@1", kind: .opencodeGo, label: "Main", snapshot: nil),
            TotalSpendAccount(id: "antigravity@1", kind: .antigravity, label: "Main", snapshot: nil),
        ]

        let t0 = CFAbsoluteTimeGetCurrent()
        // 1. Cold LocalSpendStore init (runs on MainActor during AppContainer.init)
        let store = LocalSpendStore(defaults: UserDefaults(suiteName: "bench.\(UUID().uuidString)")!, readsLocalLogs: false)
        _ = store.pricing

        // 2. 40,000 dayKey conversions (representative of scanning a 30-day multi-provider log tree)
        var dayKeyCount = 0
        for i in 0..<40_000 {
            let d = now.addingTimeInterval(Double(-(i % 2_592_000)))
            let k = DailyUsageAccumulator.dayKey(from: d, calendar: calendar)
            if k.count == 10 { dayKeyCount += 1 }
        }
        XCTAssertEqual(dayKeyCount, 40_000)

        // 3. 150 UI render passes of Total Spend across all periods
        var totalUSD = 0.0
        for _ in 0..<150 {
            for period in TotalSpendPeriod.allCases {
                let total = TotalSpendAggregator.total(
                    for: period, accounts: accounts, localScans: localScans, now: now, calendar: calendar
                )
                totalUSD += total.projection(for: .cost).centerValue
            }
        }
        let elapsedMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
        XCTAssertGreaterThan(totalUSD, 0)
        print(String(format: "BENCH_MS=%.3f", elapsedMs))
    }
}
