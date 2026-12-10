import XCTest
@testable import OpenUsage

/// Generated-case campaign over the hovered reset's "about how much it gives back" line. The oracle is
/// Anthropic's published reset rules, written out independently: a named reset gives back everything used
/// in the limits it names, and a Weekly reset also Fable's (Fable's use is part of the weekly limit); a
/// Fable reset gives back Fable's use, the matching part of Weekly (Fable can use at most half of it),
/// and a five-hour Session where the plan still has one; an unnamed reset gives back every time-windowed
/// limit. Figures are percent of each limit, within half a point, between 0 and 100.
final class ResetRestoreEstimatePropertiesTests: XCTestCase {
    private static let seed: UInt64 = 0x2E5E_7B4C_2026
    private static let labels = ["Session", "Weekly", "Fable", "Sonnet", "Credit Limit"]

    func testUltraAccountFromNovember2026() {
        let lines: [MetricLine] = [
            .percent("Weekly", 100, resetsAt: nil, periodMs: 7 * 86_400_000),
            .percent("Fable", 80, resetsAt: nil, periodMs: 7 * 86_400_000)
        ]
        XCTAssertEqual(ResetRestoreEstimate.summary(scope: ResetPreview.scope(windowTitle: "Fable"), lines: lines),
                       "~40% Weekly · ~80% Fable back", "a Fable reset gives back only Fable's half of Weekly; Ultra has no Session")
        XCTAssertEqual(ResetRestoreEstimate.summary(scope: ResetPreview.scope(windowTitle: "Weekly"), lines: lines),
                       "~100% Weekly · ~80% Fable back")
        XCTAssertEqual(ResetRestoreEstimate.summary(scope: .line("Fable"), lines: lines), "~80% Fable back")
        XCTAssertNil(ResetRestoreEstimate.summary(scope: ResetPreview.scope(windowTitle: "Opus"), lines: lines))
    }

    func testOracleRejectsAWholeWeeklyForAFableReset() {
        let lines: [MetricLine] = [
            .percent("Weekly", 100, resetsAt: nil, periodMs: 1),
            .percent("Fable", 80, resetsAt: nil, periodMs: 1)
        ]
        let fable = ResetPreview.Scope.windows(["Fable"])
        XCTAssertNotNil(violation(of: "~100% Weekly · ~80% Fable back", scope: fable, lines: lines))
        XCTAssertNotNil(violation(of: "~80% Fable back", scope: fable, lines: lines), "Weekly dropped")
        XCTAssertNil(violation(of: "~40% Weekly · ~80% Fable back", scope: fable, lines: lines))
    }

    func testGeneratedCases() {
        var rng = SeededRandom(seed: Self.seed)
        var executed = 0
        var fableResets = 0
        var weeklyResets = 0
        var empty = 0
        for index in 0..<3_000 {
            let lines = Self.labels.shuffled(using: &rng).prefix(Int.random(in: 0...5, using: &rng)).map { line($0, &rng) }
            let scope = scope(&rng)
            let summary = ResetRestoreEstimate.summary(scope: scope, lines: lines)
            if let failure = violation(of: summary, scope: scope, lines: lines) {
                return XCTFail("case \(index) seed \(Self.seed): \(failure); scope \(scope), lines \(lines), got \(summary ?? "nil")")
            }
            executed += 1
            if summary == nil { empty += 1 } else if scope == .windows(["Fable"]) { fableResets += 1 }
            if summary != nil, case .windows(let names) = scope, names.contains("Weekly") { weeklyResets += 1 }
        }
        XCTAssertEqual(executed, 3_000)
        XCTAssertGreaterThan(fableResets, 100)
        XCTAssertGreaterThan(weeklyResets, 100)
        XCTAssertGreaterThan(empty, 100)
    }

    private func scope(_ rng: inout SeededRandom) -> ResetPreview.Scope {
        switch Int.random(in: 0..<5, using: &rng) {
        case 0: .windows(["Fable"])
        case 1: .windows(["Weekly"])
        case 2: .windows(Set(Self.labels.filter { _ in Bool.random(using: &rng) }))
        case 3: .line(Self.labels.randomElement(using: &rng)!)
        default: .everyWindowed
        }
    }

    private func line(_ label: String, _ rng: inout SeededRandom) -> MetricLine {
        let limit = [0, 100, 250, .nan, Double.random(in: 1...1_000, using: &rng)].randomElement(using: &rng)!
        let used = [0, -3, limit, limit * 1.5, Double.random(in: 0...max(limit.isFinite ? limit : 1, 1), using: &rng)]
            .randomElement(using: &rng)!
        return label == "Credit Limit" || Bool.random(using: &rng) && label == "Sonnet"
            ? .progress(label: label, used: used, limit: limit, format: .count(suffix: "credits"))
            : .percent(label, used, resetsAt: nil, periodMs: 3_600_000)
    }

    /// Percent of each limit the published rules give back, in the account's line order.
    private func expectedBack(scope: ResetPreview.Scope, lines: [MetricLine]) -> [(label: String, percent: Double)] {
        var limits: [(label: String, used: Double, limit: Double, windowed: Bool)] = []
        for line in lines {
            guard case .progress(let label, let used, let limit, _, _, let period) = line,
                  used.isFinite, limit.isFinite, limit > 0 else { continue }
            limits.append((label, used, limit, period != nil))
        }
        func share(_ label: String) -> Double? {
            limits.first { $0.label == label }.map { min(max($0.used / $0.limit, 0), 1) }
        }
        var back: [String: Double] = [:]
        switch scope {
        case .line(let label):
            back[label] = share(label)
        case .everyWindowed:
            for limit in limits where limit.windowed { back[limit.label] = share(limit.label) }
        case .windows(let names) where names == ["Fable"]:
            if let fable = share("Fable") {
                back["Fable"] = fable
                if let weekly = share("Weekly") { back["Weekly"] = min(fable * 0.5, weekly) }
            }
            back["Session"] = share("Session")
        case .windows(let names):
            for name in names { back[name] = share(name) }
            if names.contains("Weekly") { back["Fable"] = share("Fable") }
        }
        return limits.compactMap { limit in back[limit.label].map { (limit.label, $0 * 100) } }
    }

    private func violation(of summary: String?, scope: ResetPreview.Scope, lines: [MetricLine]) -> String? {
        let expected = expectedBack(scope: scope, lines: lines)
        guard let summary else { return expected.isEmpty ? nil : "no reading for \(expected.map(\.label))" }
        guard !expected.isEmpty else { return "a reading with nothing to give back" }
        guard summary.hasSuffix(" back") else { return "missing ' back'" }
        let parts = summary.dropLast(" back".count).components(separatedBy: " · ")
        guard parts.count == expected.count else { return "\(parts.count) figures for \(expected.map(\.label))" }
        for (part, want) in zip(parts, expected) {
            guard part.hasPrefix("~"), let space = part.firstIndex(of: " "),
                  let percent = Double(part[part.index(after: part.startIndex)..<space].dropLast()),
                  part[space...].dropFirst() == want.label
            else { return "unreadable figure '\(part)' for \(want.label)" }
            guard (0...100).contains(percent), abs(percent - want.percent) <= 0.5 + 1e-9 else {
                return "\(want.label) reads \(percent)% back, want \(want.percent)%"
            }
        }
        return nil
    }
}

private struct SeededRandom: RandomNumberGenerator {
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
