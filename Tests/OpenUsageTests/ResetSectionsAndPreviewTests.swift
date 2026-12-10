import XCTest
@testable import OpenUsage

final class ResetSectionsAndPreviewTests: XCTestCase {
    private static let now = Date(timeIntervalSince1970: 1_800_000_000)
    private static let day: TimeInterval = 86_400

    private func status(
        _ grants: [(id: String, left: Int, days: Double, clears: [String], givesBackWeekly: Bool)]
    ) throws -> ClaudeResetGrantStatus {
        try XCTUnwrap(ClaudeResetGrantStatus.parse([
            "eligible": true,
            "grants": grants.map { grant -> [String: Any] in
                ["id": grant.id, "resets_left": grant.left, "clears": grant.clears, "gives_back_weekly": grant.givesBackWeekly,
                 "ends_at": OpenUsageISO8601.string(from: Self.now.addingTimeInterval(grant.days * Self.day))]
            },
            "next_grant_id": grants.first?.id ?? ""
        ]))
    }

    func testWeeklyAndFableOnlyResetsGetTheirOwnTimelines() throws {
        let credits = try status([
            (id: "fable", left: 2, days: 1, clears: ["seven_day_overage_included"], givesBackWeekly: true),
            (id: "weekly", left: 1, days: 1, clears: ["seven_day"], givesBackWeekly: false),
            (id: "weekly-fable", left: 1, days: 3, clears: ["seven_day", "seven_day_overage_included"], givesBackWeekly: false)
        ]).credits(now: Self.now)

        let sections = RateLimitResetsDetail.sections(credits: credits, now: Self.now)

        XCTAssertEqual(sections.map(\.title), ["Fable", "Weekly"], "the kind expiring soonest first")
        XCTAssertEqual(sections[0].entries.map(\.windowTitle), ["Fable", "Fable"])
        XCTAssertEqual(sections[1].entries.map(\.windowTitle), ["Weekly", "Weekly"], "a Weekly reset isn't also a Fable reset")
        XCTAssertEqual(sections.map { $0.entries.map(\.number) }, [[1, 2], [1, 2]], "each timeline counts its own")
        let keys = sections.flatMap { $0.entries.map(\.key) }
        XCTAssertEqual(Set(keys).count, keys.count, "a Fable and a Weekly reset ending together stay two resets")
        XCTAssertEqual(sections[0].entries.map(\.isClaimable), [true, true], "only next_grant_id is claimable")
        XCTAssertEqual(sections[1].entries.map(\.isClaimable), [false, false])
    }

    func testResetsThatDontNameTheirKindStayOnOneTimeline() {
        let credits = [ResetCredit(expiresAt: Self.now.addingTimeInterval(Self.day), windowTitle: nil, isClaimable: true)]
        XCTAssertTrue(RateLimitResetsDetail.sections(credits: credits, now: Self.now).isEmpty)
    }

    func testAFableResetLowersOnlyFablesPartOfWeeklyAndHasNoSessionOnUltra() {
        let ultra: [MetricLine] = [
            .percent("Weekly", 100, resetsAt: nil, periodMs: 7 * 86_400_000),
            .percent("Fable", 80, resetsAt: nil, periodMs: 7 * 86_400_000)
        ]
        XCTAssertEqual(ResetPreview.usedAfter(ResetPreview.scope(windowTitle: "Fable"), lines: ultra), ["Fable": 0, "Weekly": 60],
                       "80% of Fable's half of the weekly limit is 40% of Weekly")
        let max = ultra + [.percent("Session", 30, resetsAt: nil, periodMs: 5 * 3_600_000)]
        XCTAssertEqual(ResetPreview.usedAfter(.windows(["Fable"]), lines: max), ["Fable": 0, "Weekly": 60, "Session": 0],
                       "a plan with a five-hour limit gets it refilled")
    }

    func testAWeeklyResetEmptiesFableTooAndARowsOwnResetOnlyItself() {
        let lines: [MetricLine] = [
            .percent("Session", 30, resetsAt: nil, periodMs: 5 * 3_600_000),
            .percent("Weekly", 100, resetsAt: nil, periodMs: 7 * 86_400_000),
            .percent("Fable", 80, resetsAt: nil, periodMs: 7 * 86_400_000),
            .progress(label: "Credit Limit", used: 5, limit: 10, format: .count(suffix: "credits"))
        ]
        XCTAssertEqual(ResetPreview.usedAfter(.windows(["Weekly"]), lines: lines), ["Weekly": 0, "Fable": 0])
        XCTAssertEqual(ResetPreview.usedAfter(.line("Weekly"), lines: lines), ["Weekly": 0])
        XCTAssertEqual(ResetPreview.usedAfter(.everyWindowed, lines: lines), ["Session": 0, "Weekly": 0, "Fable": 0],
                       "a limit with no window isn't a rate limit")
    }

    func testTheBarMovesTheWayItFills() {
        var data = WidgetData(title: "Weekly", kind: .percent, used: 100, limit: 100)
        data.displayMode = .used
        XCTAssertEqual(data.fill(afterUsed: 60), 0.6)
        data.displayMode = .remaining
        XCTAssertEqual(try XCTUnwrap(data.fill(afterUsed: 60)), 0.4, accuracy: 1e-9)
        XCTAssertNil(WidgetData(title: "Credits", kind: .count, used: 4, limit: nil).fill(afterUsed: 0))
    }

    func testTheRowReadsWhereTheResetWouldLeaveIt() {
        var data = WidgetData(title: "Weekly", kind: .percent, used: 93, limit: 100)
        data.displayMode = .used
        XCTAssertEqual(data.previewValueText(afterUsed: 59), WidgetData(title: "Weekly", kind: .percent, used: 59, limit: 100).valueText)
        data.displayMode = .remaining
        var left = WidgetData(title: "Weekly", kind: .percent, used: 59, limit: 100)
        left.displayMode = .remaining
        XCTAssertEqual(data.previewValueText(afterUsed: 59), left.valueText, "read as what's left under Left")
        XCTAssertNil(WidgetData(title: "Credits", kind: .count, used: 4, limit: nil).previewValueText(afterUsed: 0))
    }
}
