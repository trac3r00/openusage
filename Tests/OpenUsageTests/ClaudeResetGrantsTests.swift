import XCTest
@testable import OpenUsage

/// The Claude "Rate Limit Resets" row, read from the reset-grants response's `cedar_ember` block
/// (Anthropic's one-off usage-limit reset grants).
final class ClaudeResetGrantsTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_790_000_000)

    private func resetsLine(_ json: String) throws -> MetricLine? {
        try ClaudeUsageMapper.mapResetGrantStatus(.json(json))?.line(now: now)
    }

    private func countAndExpiries(_ line: MetricLine?) -> (Double?, [Date])? {
        guard case .values(_, let values, let expiries) = line else { return nil }
        return (values.first?.number, expiries)
    }

    func testMapsEachRemainingResetWithItsGrantDeadline() throws {
        let line = try resetsLine("""
        { "cedar_ember": {
            "eligible": true, "at_limit": false, "exhausted": [],
            "grants": [
              { "id": "opus55-launch-promax-20260921", "resets_total": 1, "resets_left": 1,
                "starts_at": "2026-09-22T16:00:00+00:00", "ends_at": "2026-10-22T16:00:00+00:00",
                "clears": ["five_hour", "seven_day"], "paused": false, "usable_now": true },
              { "id": "other", "resets_total": 2, "resets_left": 2, "ends_at": "2026-10-01T00:00:00+00:00" },
              { "id": "spent", "resets_total": 1, "resets_left": 0, "ends_at": "2026-10-05T00:00:00+00:00" },
              { "id": "lapsed", "resets_total": 1, "resets_left": 1, "ends_at": "2026-09-01T00:00:00+00:00" }
            ],
            "next_grant_id": "opus55-launch-promax-20260921" } }
        """)

        let (count, expiries) = try XCTUnwrap(countAndExpiries(line))
        XCTAssertEqual(count, 3)
        XCTAssertEqual(expiries, [
            OpenUsageISO8601.date(from: "2026-10-01T00:00:00+00:00")!,
            OpenUsageISO8601.date(from: "2026-10-01T00:00:00+00:00")!,
            OpenUsageISO8601.date(from: "2026-10-22T16:00:00+00:00")!
        ])
    }

    func testAFableOnlyGrantSaysItGivesBackOnlyFableUse() throws {
        let status = try XCTUnwrap(ClaudeResetGrantStatus.parse([
            "eligible": true,
            "grants": [["id": "g", "resets_left": 1, "clears": ["seven_day_overage_included"], "gives_back_weekly": true]],
            "next_grant_id": "g"
        ]))
        XCTAssertEqual(status.confirmDetail(now: now), "Gives back the Fable use on your weekly limit now. This can't be undone.")
    }

    func testAWeeklyGrantThatAlsoClearsFableIsAWeeklyReset() throws {
        let status = try XCTUnwrap(ClaudeResetGrantStatus.parse([
            "eligible": true,
            "grants": [[
                "id": "g", "resets_left": 1, "ends_at": "2026-10-01T00:00:00Z",
                "clears": ["seven_day", "seven_day_fable"]
            ]],
            "next_grant_id": "g"
        ]))
        XCTAssertEqual(status.confirmDetail(now: now), "Refills your weekly limit now. This can't be undone.")
        XCTAssertEqual(status.credits(now: now).first?.windowTitle, "Weekly")
    }

    /// The grants a Max account was offered in November 2026: the monthly full resets clear Weekly and
    /// `seven_day_overage_included`, whose `percent_used` matched the Fable row; the Fable launch resets
    /// clear that window alone.
    func testFableLaunchResetsAreFableOnlyAndFullResetsAreWeekly() throws {
        let status = try XCTUnwrap(ClaudeResetGrantStatus.parse([
            "eligible": true,
            "grants": [
                ["id": "full-reset-2611", "type": "weekly", "resets_left": 1, "ends_at": "2026-12-10T22:00:00Z",
                 "clears": ["seven_day", "seven_day_overage_included"], "gives_back_weekly": false],
                ["id": "launch-2610-fable", "type": "full", "resets_left": 1, "ends_at": "2026-12-01T00:00:00Z",
                 "clears": ["seven_day_overage_included"], "gives_back_weekly": true]
            ],
            "next_grant_id": "launch-2610-fable"
        ]))
        let credits = status.credits(now: now)
        XCTAssertEqual(credits.map(\.windowTitle), ["Weekly", "Fable"])
        XCTAssertEqual(credits.map(\.group), ["Weekly", "Fable"])
        XCTAssertEqual(status.confirmDetail(now: now), "Gives back the Fable use on your weekly limit now. This can't be undone.")
        XCTAssertEqual(RateLimitResetsDetail.sections(credits: credits, now: now).map(\.title), ["Fable", "Weekly"])
    }

    func testMixedClearsKeepsItsStringTokens() throws {
        let status = try XCTUnwrap(ClaudeResetGrantStatus.parse([
            "eligible": true,
            "grants": [[
                "id": "g", "resets_left": 1, "ends_at": "2026-10-01T00:00:00Z",
                "clears": ["five_hour", 7, NSNull()] as [Any]
            ]],
            "next_grant_id": "g"
        ]))
        XCTAssertEqual(status.credits(now: now).first?.windowTitle, "Session")
    }

    func testOnlyTheNextGrantsCreditsAreUsable() throws {
        let status = try XCTUnwrap(ClaudeResetGrantStatus.parse([
            "eligible": true,
            "grants": [
                ["id": "a", "resets_left": 1, "ends_at": "2026-10-01T00:00:00Z", "clears": ["seven_day"]],
                ["id": "b", "resets_left": 2, "ends_at": "2026-10-05T00:00:00Z", "clears": ["seven_day_fable"]]
            ],
            "next_grant_id": "b"
        ]))
        let credits = status.credits(now: now)
        XCTAssertEqual(credits.map(\.windowTitle), ["Weekly", "Fable", "Fable"])
        XCTAssertEqual(credits.map(\.isClaimable), [false, true, true])
        let entries = RateLimitResetsDetail.entries(from: credits, now: now)
        XCTAssertEqual(entries.map(\.windowTitle), ["Weekly", "Fable", "Fable"])
        XCTAssertEqual(entries.map(\.isClaimable), [false, true, true])
    }

    func testAnExpiredNextGrantIsNotClaimable() throws {
        let status = try XCTUnwrap(ClaudeResetGrantStatus.parse([
            "eligible": true,
            "grants": [["id": "g", "resets_left": 1, "ends_at": "2026-01-01T00:00:00Z"]],
            "next_grant_id": "g"
        ]))
        XCTAssertNil(status.claimableGrantID(now: now))
        XCTAssertNil(status.confirmDetail(now: now))
        XCTAssertEqual(status.credits(now: now), [])
    }

    func testAGrantCountTooLargeForTheRowDropsTheBlock() {
        XCTAssertNil(ClaudeResetGrantStatus.parse(["eligible": true, "grants": [["id": "g", "resets_left": 1e18]]]))
        XCTAssertNil(ClaudeResetGrantStatus.parse(["eligible": true, "grants": [["id": "g", "resets_left": 1_001]]]))
        XCTAssertNotNil(ClaudeResetGrantStatus.parse(["eligible": true, "grants": [["id": "g", "resets_left": 1_000]]]))
    }

    func testGrantWithoutDeadlineCountsWithNoExpiry() throws {
        let line = try resetsLine(#"{"cedar_ember":{"eligible":true,"grants":[{"id":"g","resets_left":1,"ends_at":null}]}}"#)
        let (count, expiries) = try XCTUnwrap(countAndExpiries(line))
        XCTAssertEqual(count, 1)
        XCTAssertEqual(expiries, [])
    }

    func testIneligibleAccountReadsZeroAvailable() throws {
        let line = try resetsLine(#"{"cedar_ember":{"eligible":false,"ineligible_reason":"tier","grants":[{"id":"g","resets_left":1}]}}"#)
        let (count, expiries) = try XCTUnwrap(countAndExpiries(line))
        XCTAssertEqual(count, 0)
        XCTAssertEqual(expiries, [])
    }

    func testMissingOrNullBlockEmitsNoRow() throws {
        XCTAssertNil(try resetsLine(#"{"cedar_ember":null}"#))
        XCTAssertNil(try resetsLine(#"{"five_hour":{"utilization":3}}"#))
    }

    func testAGrantCountTooLargeForAnIntDropsTheBlock() {
        XCTAssertNil(ClaudeResetGrantStatus.parse(["eligible": true, "grants": [["id": "g", "resets_left": 1e300]]]))
    }

    func testAnUnreadableCheckThrows() {
        XCTAssertThrowsError(try resetsLine("not json")) { error in
            XCTAssertEqual(error as? ProviderError, .invalidResponse)
        }
    }

    func testResetGrantsRequestIdentifiesAsClaudeCode() async throws {
        // Anthropic gates reset grants by client surface: an unrecognized User-Agent comes back
        // `eligible: false, ineligible_reason: "surface"` with no grants.
        let http = RoutingHTTPClient { _ in .json("{}") }
        _ = try await ClaudeUsageClient(httpClient: http)
            .fetchResetGrants(accessToken: "token")
        let request = try XCTUnwrap(http.requests.first)
        XCTAssertEqual(request.url.absoluteString, "https://api.anthropic.com/api/oauth/usage?cedar_ember=1&skip_spend=1")
        XCTAssertEqual(request.headers["Authorization"], "Bearer token")
        let userAgent = try XCTUnwrap(request.headers["User-Agent"])
        XCTAssertTrue(userAgent.hasPrefix("claude-cli/"), userAgent)
        XCTAssertTrue(userAgent.hasSuffix("(external, cli)"), userAgent)
    }

    func testPopoverEntriesStayDistinctWhenResetsShareADeadline() {
        let deadline = now.addingTimeInterval(10 * 86_400)
        let entries = RateLimitResetsDetail.entries(from: [deadline, deadline], now: now)
        XCTAssertEqual(entries.map(\.number), [1, 2])
        XCTAssertEqual(Set(entries.map(\.key)).count, 2)
    }
}
