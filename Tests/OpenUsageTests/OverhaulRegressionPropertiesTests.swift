import XCTest
@testable import OpenUsage

final class OverhaulRegressionPropertiesTests: XCTestCase {
    private struct SeededRNG {
        var state: UInt64
        mutating func next() -> UInt64 {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return state
        }
    }

    func testB1DailyUsageAccumulatorRejectsNonFiniteAndNegativeInputsWithoutPoisoning() {
        var acc = DailyUsageAccumulator()
        acc.add(day: "2026-12-10", tokens: 1000, cost: 1.50, model: "claude-opus-4")
        acc.add(day: "2026-12-10", tokens: 500, cost: .nan, model: "claude-opus-4")
        acc.add(day: "2026-12-10", tokens: 500, cost: .infinity, model: "claude-opus-4")
        acc.add(day: "2026-12-10", tokens: 500, cost: -2.0, model: "claude-opus-4")
        acc.add(day: "2026-12-10", tokens: -100, cost: 2.0, model: "claude-opus-4")
        acc.add(day: "", tokens: 100, cost: 2.0, model: "claude-opus-4")

        let scan = acc.build()
        XCTAssertEqual(scan.series.daily.count, 1)
        XCTAssertEqual(scan.series.daily[0].totalTokens, 1000)
        XCTAssertEqual(scan.series.daily[0].costUSD ?? -1, 1.50, accuracy: 0.0001)
    }

    func testB2FastDayKeyMatchesFoundationCalendarAcrossSeededDatesAndTimeZones() {
        var rng = SeededRNG(state: 0xC0FFEE_2026_1210)
        let tzIDs = ["UTC", "Asia/Seoul", "America/New_York", "Europe/London"]
        for tzID in tzIDs {
            var cal = Calendar(identifier: .gregorian)
            cal.timeZone = TimeZone(identifier: tzID)!
            for _ in 0..<125 {
                let offsetSeconds = Double(Int64(rng.next() % 630_720_000) - 315_360_000)
                let date = Date(timeIntervalSince1970: 1_700_000_000 + offsetSeconds)
                let actual = DailyUsageAccumulator.dayKey(from: date, calendar: cal)
                let comps = cal.dateComponents([.year, .month, .day], from: date)
                let expected = String(format: "%04d-%02d-%02d", comps.year ?? 0, comps.month ?? 0, comps.day ?? 0)
                XCTAssertEqual(actual, expected, "mismatch for tz=\(tzID) epoch=\(date.timeIntervalSince1970)")
            }
        }
    }

    @MainActor
    func testB3ClaudeOrgUUIDFallbackAndCLIVersion() {
        let validOrg = UUID().uuidString
        let acct = UUID().uuidString
        XCTAssertEqual(
            AccountProviderRuntime.organizationUUID(fromIdentity: "\(acct)/\(validOrg)"),
            validOrg
        )
        XCTAssertNil(AccountProviderRuntime.organizationUUID(fromIdentity: "no-slash"))
        XCTAssertNil(AccountProviderRuntime.organizationUUID(fromIdentity: "acct/not-a-uuid"))
        XCTAssertNil(AccountProviderRuntime.organizationUUID(fromIdentity: nil))
        XCTAssertGreaterThanOrEqual(ClaudeUsageClient.claudeCodeVersion, "2.1.336")
    }

    func testB4MultiHostMergerExcludesSelfAndRejectsPublicIPs() {
        var localAcc = DailyUsageAccumulator()
        localAcc.add(day: "2026-12-10", tokens: 1000, cost: 2.0, model: "claude-opus-4")
        let localScan = localAcc.build()

        let selfPayload = HostSpendPayload(
            hostID: "host-a",
            hostName: "cms-mbp",
            generatedAt: Date(timeIntervalSince1970: 1_800_000_000),
            providerScans: [.claude: localScan]
        )
        let combined = MultiHostSyncMerger.combine(
            localHostID: "host-a",
            localScans: [.claude: localScan],
            peerPayloads: [selfPayload]
        )
        XCTAssertEqual(combined[.claude]?.series.daily.first?.costUSD ?? 0, 2.0, accuracy: 0.0001)
        XCTAssertFalse(MultiHostSyncSettings.isAllowedPeerAddress("8.8.8.8"))
        XCTAssertTrue(MultiHostSyncSettings.isAllowedPeerAddress("100.76.152.116"))
    }

    func testB5LogUsageScanMutationInvalidatesLocalSliceCache() {
        let cal = Calendar(identifier: .gregorian)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let today = DailyUsageAccumulator.dayKey(from: now, calendar: cal)

        var acc = DailyUsageAccumulator()
        acc.add(day: today, tokens: 1000, cost: 1.0, model: "m1")
        var scan = acc.build()
        let first = TotalSpendAggregator.localSlice(kind: .claude, scan: scan, period: .today, now: now, calendar: cal)
        XCTAssertEqual(first?.amountUSD ?? 0, 1.0, accuracy: 0.0001)

        scan.series.daily[0].costUSD = 9.0
        let second = TotalSpendAggregator.localSlice(kind: .claude, scan: scan, period: .today, now: now, calendar: cal)
        XCTAssertEqual(second?.amountUSD ?? 0, 9.0, accuracy: 0.0001)
    }
}
