import XCTest
@testable import OpenUsage

/// Generated-case campaign over the Anthropic reset-grant decoder. The oracle is an independent model
/// of the documented contract: `clears` tokens name the windows a grant refills, a grant's kind is read
/// as Claude Code reads it (`gives_back_weekly`, then `type`, then `clears`), an expired or zero-count
/// grant is unavailable, and only `next_grant_id` can be spent.
final class ClaudeResetGrantPropertiesTests: XCTestCase {
    private static let seed: UInt64 = 0x5EED_2026_1111
    private static let now = Date(timeIntervalSince1970: 1_800_000_000)
    private static let day: TimeInterval = 86_400

    private enum Window: Equatable {
        case session, weekly, sonnet, fable, opus

        var title: String {
            switch self {
            case .session: "Session"
            case .weekly: "Weekly"
            case .sonnet: "Sonnet"
            case .fable: "Fable"
            case .opus: "Opus"
            }
        }

        var sentenceName: String {
            switch self {
            case .session: "session"
            case .weekly: "weekly"
            case .sonnet: "Sonnet"
            case .fable: "Fable"
            case .opus: "Opus"
            }
        }
    }

    private struct ModelGrant {
        let id: String
        let left: Int
        let endsAt: Date?
        let windows: [Window]
        var type: String? = nil
        var givesBackWeekly = false

        var kindTitle: String {
            if givesBackWeekly { return "Fable" }
            switch type {
            case "session": return "5-Hour"
            case "weekly": return "Weekly"
            case "full": return "Full"
            default: break
            }
            let session = windows.contains(.session)
            let other = windows.contains { $0 != .session }
            return session && !other ? "5-Hour" : other && !session ? "Weekly" : "Full"
        }

        var shown: [Window] {
            !givesBackWeekly && windows.contains(.weekly) ? windows.filter { $0 != .fable } : windows
        }
    }

    private struct Expected {
        let count: Int
        let expiries: [Date]
        let credits: [ResetCredit]
        let claimableID: String?
        let confirmDetail: String?
    }

    private struct CaseInput {
        let label: String
        let block: Any
        let expected: Expected?
    }

    func testGeneratedResetGrantsMatchTheContractModel() {
        var rng = SplitMix64(seed: Self.seed)
        var cases: [CaseInput] = []
        cases += (0..<140).map { validCase(index: $0, rng: &rng) }
        cases += (0..<80).map { boundaryCase(index: $0, rng: &rng) }
        cases += invalidCases()

        var executed = 0
        var rejected = 0
        var failures = 0

        func checkEqual<T: Equatable>(_ actual: T, _ expected: T, _ message: String) {
            guard actual != expected else { return }
            failures += 1
            XCTFail("\(message): \(actual) != \(expected)")
        }

        for (index, input) in cases.enumerated() {
            let status = ClaudeResetGrantStatus.parse(input.block)
            guard let expected = input.expected else {
                rejected += 1
                if status != nil {
                    failures += 1
                    XCTFail("case \(index) [\(input.label)] seed \(Self.seed) input \(input.block) parsed as non-nil")
                }
                continue
            }
            guard let status else {
                failures += 1
                XCTFail("case \(index) [\(input.label)] seed \(Self.seed) input \(input.block) parsed as nil")
                continue
            }
            executed += 1
            let line = status.line(now: Self.now)
            guard case .values(_, let values, let expiries) = line else {
                failures += 1
                XCTFail("case \(index) [\(input.label)] seed \(Self.seed): expected a values row")
                continue
            }
            checkEqual(values.first?.number, Double(expected.count), "case \(index) [\(input.label)] count")
            checkEqual(expiries, expected.expiries, "case \(index) [\(input.label)] expiries")
            checkEqual(status.credits(now: Self.now), expected.credits, "case \(index) [\(input.label)] credits")
            checkEqual(status.claimableGrantID(now: Self.now), expected.claimableID,
                       "case \(index) [\(input.label)] claimable grant")
            checkEqual(status.confirmDetail(now: Self.now), expected.confirmDetail,
                       "case \(index) [\(input.label)] confirm detail")
        }

        print("FDD reset-grants seed=\(Self.seed) attempted=\(cases.count) executed=\(executed) discarded=0 rejected=\(rejected) failing=\(failures)")
        XCTAssertEqual(executed + rejected, cases.count)
        XCTAssertGreaterThan(executed, 0, "no valid case executed")
        XCTAssertGreaterThan(rejected, 0, "no rejection case executed")
    }

    /// This oracle rejects the pre-fix behavior, so a passing campaign is evidence about the fix
    /// rather than about the harness merely running.
    func testTheOracleRejectsTheOldWindowMappingAndExpiryRule() throws {
        let fableStatus = try XCTUnwrap(ClaudeResetGrantStatus.parse([
            "eligible": true,
            "grants": [["id": "g", "resets_left": 1, "ends_at": "2099-01-01T00:00:00Z", "clears": ["seven_day_fable"]]],
            "next_grant_id": "g"
        ]))
        XCTAssertEqual(fableStatus.credits(now: Self.now).first?.windowTitle, "Fable")

        func legacyTitles(_ clears: [String]) -> [String] {
            clears.compactMap {
                switch $0 {
                case "five_hour": "Session"
                case "seven_day": "Weekly"
                default: nil
                }
            }
        }
        XCTAssertNotEqual(legacyTitles(["seven_day_fable"]), ["Fable"],
                          "the pre-fix map dropped the Fable token")

        let expiredStatus = try XCTUnwrap(ClaudeResetGrantStatus.parse([
            "eligible": true,
            "grants": [["id": "g", "resets_left": 1, "ends_at": "2026-01-01T00:00:00Z"]],
            "next_grant_id": "g"
        ]))
        XCTAssertNil(expiredStatus.claimableGrantID(now: Self.now))

        func legacyClaimable(_ status: ClaudeResetGrantStatus) -> String? {
            guard status.eligible, let id = status.nextGrantID,
                  status.grants.contains(where: { $0.id == id && $0.resetsLeft > 0 })
            else { return nil }
            return id
        }
        XCTAssertEqual(legacyClaimable(expiredStatus), "g",
                       "the pre-fix rule offered a grant whose deadline had passed")
    }

    private func validCase(index: Int, rng: inout SplitMix64) -> CaseInput {
        var models: [ModelGrant] = []
        var grants: [[String: Any]] = []
        let grantCount = Int.random(in: 1...5, using: &rng)
        for grantIndex in 0..<grantCount {
            let grant = validGrant(id: "grant-\(index)-\(grantIndex)", rng: &rng)
            models.append(grant.model)
            grants.append(grant.raw)
        }
        let eligible = Bool.random(using: &rng)
        var nextCandidates: [String?] = [nil]
        nextCandidates += models.map(\.id)
        let next = pick(nextCandidates, &rng)
        var block: [String: Any] = ["eligible": eligible, "grants": grants]
        if let next { block["next_grant_id"] = next }
        return CaseInput(
            label: "valid",
            block: block,
            expected: expected(grants: models, eligible: eligible, nextID: next)
        )
    }

    private func boundaryCase(index: Int, rng: inout SplitMix64) -> CaseInput {
        switch index % 6 {
        case 0:
            let eligible = Bool.random(using: &rng)
            return CaseInput(
                label: "empty grants",
                block: ["eligible": eligible, "grants": [Any](), "next_grant_id": "missing"],
                expected: expected(grants: [], eligible: eligible, nextID: "missing")
            )
        case 1:
            let leftText = pick(["2", " 3.9 ", "-1"], &rng)
            let left = max(0, Int(Double(leftText.trimmingCharacters(in: .whitespaces))!.rounded(.down)))
            let model = ModelGrant(id: "string-left", left: left,
                                   endsAt: Self.now.addingTimeInterval(Self.day), windows: [.weekly])
            return CaseInput(
                label: "numeric string resets_left",
                block: [
                    "eligible": true,
                    "grants": [[
                        "id": "string-left", "resets_left": leftText,
                        "ends_at": OpenUsageISO8601.string(from: model.endsAt!),
                        "clears": ["seven_day"]
                    ]],
                    "next_grant_id": "string-left"
                ],
                expected: expected(grants: [model], eligible: true, nextID: "string-left")
            )
        case 2:
            let model = ModelGrant(id: "mixed", left: 1,
                                   endsAt: Self.now.addingTimeInterval(Self.day), windows: [.session, .fable])
            return CaseInput(
                label: "mixed clears",
                block: [
                    "eligible": true,
                    "grants": [[
                        "id": "mixed", "resets_left": 1,
                        "ends_at": OpenUsageISO8601.string(from: model.endsAt!),
                        "clears": ["five_hour", 7, NSNull(), "seven_day_fable"] as [Any]
                    ]],
                    "next_grant_id": "mixed"
                ],
                expected: expected(grants: [model], eligible: true, nextID: "mixed")
            )
        case 3:
            let seconds: Double = 1_900_000_000
            let millis: Double = 1_900_000_100_000
            let models = [
                ModelGrant(id: "seconds", left: 1, endsAt: Date(timeIntervalSince1970: seconds), windows: [.weekly]),
                ModelGrant(id: "millis", left: 2, endsAt: Date(timeIntervalSince1970: millis / 1000), windows: [.fable])
            ]
            return CaseInput(
                label: "numeric expiry",
                block: [
                    "eligible": true,
                    "grants": [
                        ["id": "seconds", "resets_left": 1, "ends_at": seconds, "clears": ["seven_day"]],
                        ["id": "millis", "resets_left": 2, "ends_at": millis, "clears": ["seven_day_fable"]]
                    ],
                    "next_grant_id": "millis"
                ],
                expected: expected(grants: models, eligible: true, nextID: "millis")
            )
        case 4:
            let model = ModelGrant(id: "bad-date", left: 1, endsAt: nil, windows: [.weekly])
            return CaseInput(
                label: "unreadable expiry",
                block: [
                    "eligible": true,
                    "grants": [["id": "bad-date", "resets_left": 1, "ends_at": "soon", "clears": ["seven_day"]]],
                    "next_grant_id": "bad-date"
                ],
                expected: expected(grants: [model], eligible: true, nextID: "bad-date")
            )
        default:
            let model = ModelGrant(id: "ineligible", left: 1,
                                   endsAt: Self.now.addingTimeInterval(Self.day), windows: [.weekly])
            return CaseInput(
                label: "ineligible",
                block: [
                    "eligible": false,
                    "grants": [[
                        "id": "ineligible", "resets_left": 1,
                        "ends_at": OpenUsageISO8601.string(from: model.endsAt!)
                    ]],
                    "next_grant_id": "ineligible"
                ],
                expected: expected(grants: [model], eligible: false, nextID: "ineligible")
            )
        }
    }

    private func invalidCases() -> [CaseInput] {
        let malformedGrants: [Any] = [
            ["resets_left": 1],
            ["id": "", "resets_left": 1],
            ["id": "g"],
            ["id": 7, "resets_left": 1],
            ["id": "g", "resets_left": 1e300],
            ["id": "g", "resets_left": 1e18],
            ["id": "g", "resets_left": 1_001],
            ["id": "g", "resets_left": true],
            ["id": "g", "resets_left": Double.nan],
            ["id": "g", "resets_left": Double.infinity],
            "g"
        ]
        var cases: [CaseInput] = [
            CaseInput(label: "non-object block", block: "not a dict", expected: nil)
        ]
        for grant in malformedGrants {
            cases.append(CaseInput(
                label: "malformed grant",
                block: ["eligible": true, "grants": [grant], "next_grant_id": "g"],
                expected: nil
            ))
        }
        return cases
    }

    private func validGrant(id: String, rng: inout SplitMix64) -> (raw: [String: Any], model: ModelGrant) {
        let left = pick([0, 1, 1, 2, 3, 5], &rng)
        let endsAt: Date? = pick([
            nil,
            Self.now.addingTimeInterval(-60),
            Self.now.addingTimeInterval(3_600),
            Self.now.addingTimeInterval(10 * Self.day)
        ], &rng)
        let clears = pick([
            [String](),
            ["five_hour"],
            ["seven_day"],
            ["seven_day_fable"],
            ["five_hour", "seven_day"],
            ["seven_day", "seven_day_fable"],
            ["seven_day_sonnet", "seven_day_fable"],
            ["seven_day_overage_included"],
            ["seven_day", "seven_day_overage_included"],
            ["fable"],
            ["weekly_fable", "five_hour", "five_hour"],
            ["unknown_window"]
        ], &rng)
        let type: String? = pick([nil, nil, "session", "weekly", "full", "monthly"], &rng)
        let givesBackWeekly: Bool? = pick([nil, nil, false, true], &rng)
        var raw: [String: Any] = ["id": id, "resets_left": left, "clears": clears]
        if let endsAt { raw["ends_at"] = OpenUsageISO8601.string(from: endsAt) }
        if let type { raw["type"] = type }
        if let givesBackWeekly { raw["gives_back_weekly"] = givesBackWeekly }
        let gives = givesBackWeekly == true
        return (raw, ModelGrant(id: id, left: left, endsAt: endsAt, windows: windows(for: clears, givesBackWeekly: gives),
                                type: type, givesBackWeekly: gives))
    }

    private func windows(for clears: [String], givesBackWeekly: Bool = false) -> [Window] {
        var result: [Window] = givesBackWeekly ? [.fable] : []
        for token in clears {
            let token = token.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let window: Window?
            if token == "five_hour" {
                window = .session
            } else if token == "seven_day_overage_included" {
                window = givesBackWeekly ? .fable : .weekly
            } else if token.contains("fable") {
                window = .fable
            } else if token.contains("sonnet") {
                window = .sonnet
            } else if token.contains("opus") {
                window = .opus
            } else if token.contains("seven_day") || token == "weekly" {
                window = .weekly
            } else {
                window = nil
            }
            if let window, !result.contains(window) { result.append(window) }
        }
        return result
    }

    private func expected(grants: [ModelGrant], eligible: Bool, nextID: String?) -> Expected {
        let available = eligible ? grants.filter {
            $0.left > 0 && ($0.endsAt.map { $0 > Self.now } ?? true)
        } : []
        let count = available.reduce(0) { $0 + $1.left }
        let expiries = available.flatMap { grant in
            grant.endsAt.map { Array(repeating: $0, count: grant.left) } ?? []
        }
        let claimable = nextID.flatMap { id in available.first { $0.id == id } }
        let credits = available.flatMap { grant -> [ResetCredit] in
            guard let endsAt = grant.endsAt else { return [] }
            // Fable's use is part of the weekly limit: a reset that refills Weekly lists Weekly, not Fable.
            let shown = grant.shown
            let title = shown.isEmpty ? nil : shown.map(\.title).joined(separator: ", ")
            return Array(
                repeating: ResetCredit(expiresAt: endsAt, windowTitle: title, isClaimable: grant.id == claimable?.id,
                                       group: grant.kindTitle),
                count: grant.left
            )
        }
        let detail = claimable.flatMap { grant -> String? in
            if grant.givesBackWeekly { return "Gives back the Fable use on your weekly limit now. This can't be undone." }
            let shown = grant.shown
            guard !shown.isEmpty else { return nil }
            let names = shown.map(\.sentenceName)
            let noun = names.count == 1 ? "limit" : "limits"
            return "Refills your \(list(names)) \(noun) now. This can't be undone."
        }
        return Expected(
            count: count,
            expiries: expiries.sorted(),
            credits: credits,
            claimableID: claimable?.id,
            confirmDetail: detail
        )
    }

    private func list(_ names: [String]) -> String {
        switch names.count {
        case 0: return ""
        case 1: return names[0]
        case 2: return "\(names[0]) and \(names[1])"
        default: return names.dropLast().joined(separator: ", ") + ", and " + names[names.count - 1]
        }
    }

    private func pick<T>(_ values: [T], _ rng: inout SplitMix64) -> T {
        values[Int.random(in: 0..<values.count, using: &rng)]
    }
}

private struct SplitMix64: RandomNumberGenerator {
    private var state: UInt64

    init(seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var value = state
        value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
        value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
        return value ^ (value >> 31)
    }
}
