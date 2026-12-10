import XCTest
@testable import OpenUsage

/// Generated-case campaign over the Total Spend card's local Today and Yesterday: a provider's native log
/// scan and its pi/OmO session scan are merged, then read for a period. The oracle is an independent
/// model: every raw row whose local calendar date is that period's date counts once, wherever it was logged.
final class TotalSpendLocalMergePropertiesTests: XCTestCase {
    private static let seed: UInt64 = 0x70_7A15_2026_1113
    private static let models = ["claude-opus-5-5", "claude-haiku-5-5", "gpt-6"]

    private struct Row {
        let timestamp: Date
        let tokens: Int
        let cost: Double
        let model: String
        let fromPi: Bool
    }

    func testPiUseCountsTowardTheClaudeSlice() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        let now = try XCTUnwrap(OpenUsageISO8601.date(from: "2026-11-13T20:00:00-05:00"))
        let rows = [
            Row(timestamp: now.addingTimeInterval(-3600), tokens: 6_000, cost: 1.5, model: "claude-opus-5-5", fromPi: false),
            Row(timestamp: now.addingTimeInterval(-7200), tokens: 4_000, cost: 2.5, model: "claude-opus-5-5", fromPi: true),
            Row(timestamp: now.addingTimeInterval(-86_400), tokens: 9_000, cost: 3, model: "claude-haiku-5-5", fromPi: true)
        ]
        let scan = try XCTUnwrap(merged(rows, calendar: calendar))

        let today = try XCTUnwrap(TotalSpendAggregator.localSlice(kind: .claude, scan: scan, period: .today, now: now, calendar: calendar))
        XCTAssertEqual(today.tokenCount, 10_000, "the native and the pi rows")
        XCTAssertEqual(today.amountUSD, 4, accuracy: 1e-9)
        let yesterday = try XCTUnwrap(
            TotalSpendAggregator.localSlice(kind: .claude, scan: scan, period: .yesterday, now: now, calendar: calendar),
            "a day with only pi use still has a slice"
        )
        XCTAssertEqual(yesterday.tokenCount, 9_000)
    }

    func testAgentSDKUseIsLeftToClaudeCodesLogs() {
        func line(_ provider: String) -> Data {
            Data(#"{"type":"message","id":"m1","timestamp":"2026-11-13T12:00:00Z","message":{"role":"assistant","provider":"\#(provider)","model":"claude-opus-5-5","usage":{"input":10,"output":5,"totalTokens":15}}}"#.utf8)
        }
        XCTAssertEqual(PiUsageScanner.parseLine(line("anthropic-subscription"))?.cardID, "claude")
        XCTAssertEqual(PiUsageScanner.parseLine(line("chatgpt-subscription"))?.cardID, "codex")
        XCTAssertNil(PiUsageScanner.parseLine(line("claude-agent-sdk")), "Claude Code's own logs already hold it")
    }

    func testOracleRejectsADroppedSource() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "UTC"))
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let rows = [
            Row(timestamp: now, tokens: 100, cost: 1, model: "gpt-6", fromPi: false),
            Row(timestamp: now, tokens: 50, cost: 1, model: "gpt-6", fromPi: true)
        ]
        let nativeOnly = merged(rows.filter { !$0.fromPi }, calendar: calendar)
        XCTAssertNotNil(violation(nativeOnly, rows: rows, period: .today, now: now, calendar: calendar))
        XCTAssertNil(violation(merged(rows, calendar: calendar), rows: rows, period: .today, now: now, calendar: calendar))
    }

    func testGeneratedCases() throws {
        var rng = SeededGenerator(seed: Self.seed)
        let zones = ["America/New_York", "Asia/Seoul", "UTC"]
        let anchors = ["2026-11-13T20:00:00Z", "2026-11-01T05:30:00Z", "2026-11-02T04:59:30Z", "2026-11-14T05:00:30Z"]
            .compactMap(OpenUsageISO8601.date(from:))
        var executed = 0
        var periodsWithUse = 0
        var periodsEmpty = 0
        for index in 0..<600 {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = try XCTUnwrap(TimeZone(identifier: zones.randomElement(using: &rng)!))
            let now = anchors.randomElement(using: &rng)!.addingTimeInterval(Double.random(in: -120...120, using: &rng))
            let rows = (0..<Int.random(in: 0...30, using: &rng)).map { _ in
                Row(
                    timestamp: now.addingTimeInterval(-Double.random(in: 0...(3 * 86_400), using: &rng)),
                    tokens: Int.random(in: 1...2_000_000, using: &rng),
                    cost: Double.random(in: 0.01...12, using: &rng),
                    model: Self.models.randomElement(using: &rng)!,
                    fromPi: Bool.random(using: &rng)
                )
            }
            let scan = merged(rows, calendar: calendar)
            for period in [TotalSpendPeriod.today, .yesterday] {
                if let failure = violation(scan, rows: rows, period: period, now: now, calendar: calendar) {
                    return XCTFail("case \(index) seed \(Self.seed) \(period) \(calendar.timeZone.identifier) now \(now): \(failure)")
                }
                executed += 1
                if expected(rows, period: period, now: now, calendar: calendar).tokens > 0 { periodsWithUse += 1 } else { periodsEmpty += 1 }
            }
        }
        XCTAssertEqual(executed, 1_200)
        XCTAssertGreaterThan(periodsWithUse, 300)
        XCTAssertGreaterThan(periodsEmpty, 20)
    }

    private func merged(_ rows: [Row], calendar: Calendar) -> LogUsageScan? {
        func scan(_ rows: [Row]) -> LogUsageScan? {
            guard !rows.isEmpty else { return nil }
            var accumulator = DailyUsageAccumulator()
            for row in rows {
                accumulator.add(day: DailyUsageAccumulator.dayKey(from: row.timestamp, calendar: calendar),
                                tokens: row.tokens, cost: row.cost, model: row.model)
            }
            return accumulator.build()
        }
        return DailyUsageAccumulator.merged([scan(rows.filter { !$0.fromPi }), scan(rows.filter(\.fromPi))])
    }

    private func expected(_ rows: [Row], period: TotalSpendPeriod, now: Date, calendar: Calendar) -> (tokens: Double, dollars: Double) {
        let target = calendar.date(byAdding: .day, value: period == .today ? 0 : -1, to: now)!
        let wanted = calendar.dateComponents([.year, .month, .day], from: target)
        let counted = rows.filter { calendar.dateComponents([.year, .month, .day], from: $0.timestamp) == wanted }
        return (Double(counted.reduce(0) { $0 + $1.tokens }), counted.reduce(0) { $0 + $1.cost })
    }

    private func violation(_ scan: LogUsageScan?, rows: [Row], period: TotalSpendPeriod, now: Date, calendar: Calendar) -> String? {
        let want = expected(rows, period: period, now: now, calendar: calendar)
        let slice = scan.flatMap { TotalSpendAggregator.localSlice(kind: .claude, scan: $0, period: period, now: now, calendar: calendar) }
        guard let slice else { return want.tokens > 0 ? "no slice for \(want.tokens) tokens" : nil }
        guard slice.tokenCount == want.tokens else { return "\(slice.tokenCount) tokens, want \(want.tokens)" }
        guard abs(slice.amountUSD - want.dollars) < 1e-6 else { return "$\(slice.amountUSD), want $\(want.dollars)" }
        return nil
    }
}

private struct SeededGenerator: RandomNumberGenerator {
    private var state: UInt64

    init(seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
