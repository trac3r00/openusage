import Foundation
import XCTest
@testable import OpenUsageCLI
@testable import OpenUsageLimits

final class AgentFriendlyCLITests: XCTestCase {
    private let fetchedAt = FastISO8601.date(from: "2026-07-13T01:39:30.000Z")!
    private let generatedAt = FastISO8601.date(from: "2026-07-13T01:40:00.000Z")!

    func testParsesAgentFriendlyFlagsAndFormats() throws {
        let parsed = try CLIArguments.parse([
            "--best",
            "-f", "summary",
            "--resource", "session,weekly",
            "-r", "weekly,credits",
            "--fresh-only",
            "--available-only",
            "--check-fresh",
            "--errors=json",
            "--bundle-id", "com.robinebers.openusage.dev",
            "-q",
            "Claude"
        ])

        XCTAssertEqual(parsed.mode, .best)
        XCTAssertEqual(parsed.format, .summary)
        XCTAssertEqual(parsed.resources, ["session", "weekly", "credits"])
        XCTAssertTrue(parsed.freshOnly)
        XCTAssertTrue(parsed.availableOnly)
        XCTAssertTrue(parsed.checkFresh)
        XCTAssertEqual(parsed.errorFormat, .json)
        XCTAssertEqual(parsed.bundleID, "com.robinebers.openusage.dev")
        XCTAssertTrue(parsed.quiet)
        XCTAssertEqual(parsed.providerID, "claude")
    }

    func testRejectsConflictingModesAndInvalidOptionValues() {
        XCTAssertThrowsError(try CLIArguments.parse(["--accounts", "--best"]))
        XCTAssertThrowsError(try CLIArguments.parse(["--schema", "--accounts"]))
        XCTAssertThrowsError(try CLIArguments.parse(["--format", "yaml"]))
        XCTAssertThrowsError(try CLIArguments.parse(["--errors", "xml"]))
        XCTAssertThrowsError(try CLIArguments.parse(["--resource"]))
        XCTAssertThrowsError(try CLIArguments.parse(["--resource="]))
        XCTAssertThrowsError(try CLIArguments.parse(["--bundle-id", ""]))
    }

    func testBundleLocatorRespectsExplicitAndEnvironmentOverrides() throws {
        let explicit = AppBundleLocator.locate(
            executableURL: URL(fileURLWithPath: "/tmp/openusage"),
            explicitBundleID: "com.example.explicit",
            environment: ["OPENUSAGE_BUNDLE_ID": "com.example.env"],
            needsVersion: false
        )
        XCTAssertEqual(explicit.bundleIdentifier, "com.example.explicit")
        XCTAssertNil(explicit.version)

        let fromEnv = AppBundleLocator.locate(
            executableURL: URL(fileURLWithPath: "/tmp/openusage"),
            explicitBundleID: nil,
            environment: ["OPENUSAGE_BUNDLE_ID": "com.example.env"],
            needsVersion: false
        )
        XCTAssertEqual(fromEnv.bundleIdentifier, "com.example.env")
    }

    func testFastISO8601MatchesFoundationAcrossDatesAndOffsets() {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]

        let timestamps: [TimeInterval] = [
            0,
            86_400 * 365 * 30 + 0.123,
            951_782_400,
            1_709_251_199.999,
            1_783_906_800.456,
            2_524_607_999.005
        ]
        for ts in timestamps {
            let date = Date(timeIntervalSince1970: ts)
            let fast = FastISO8601.string(from: date)
            let foundation = formatter.string(from: date)
            XCTAssertEqual(fast, foundation)
            let parsed = FastISO8601.date(from: fast)
            XCTAssertNotNil(parsed)
            XCTAssertEqual(parsed!.timeIntervalSince1970, date.timeIntervalSince1970, accuracy: 0.001)
        }

        let offsetDate = FastISO8601.date(from: "2026-07-13T10:39:30+09:00")
        XCTAssertEqual(offsetDate.map(FastISO8601.string(from:)), "2026-07-13T01:39:30.000Z")
    }

    func testBestRankingPrefersFreshThenLowestUtilizationThenSoonestReset() throws {
        let accountsData = try makeAccountsJSON([
            (id: "11111111-0000-0000-0000-000000000000", kind: "claude", label: "StaleLow", addedAt: 1),
            (id: "22222222-0000-0000-0000-000000000000", kind: "claude", label: "FreshHighLater", addedAt: 2),
            (id: "33333333-0000-0000-0000-000000000000", kind: "claude", label: "FreshLow", addedAt: 3),
            (id: "44444444-0000-0000-0000-000000000000", kind: "claude", label: "FreshHighSooner", addedAt: 4)
        ])
        let staleDate = generatedAt.addingTimeInterval(-15 * 60)
        let snapshotsData = try makeSnapshotsJSON([
            "claude@11111111": (plan: "Max", refreshedAt: staleDate, lines: [
                .progress(label: "Weekly", used: 10, limit: 100, format: .percent, resetsAt: FastISO8601.date(from: "2026-07-15T00:00:00Z"))
            ]),
            "claude@22222222": (plan: "Max", refreshedAt: fetchedAt, lines: [
                .progress(label: "Weekly", used: 80, limit: 100, format: .percent, resetsAt: FastISO8601.date(from: "2026-07-16T00:00:00Z"))
            ]),
            "claude@33333333": (plan: "Max", refreshedAt: fetchedAt, lines: [
                .progress(label: "Weekly", used: 25, limit: 100, format: .percent, resetsAt: FastISO8601.date(from: "2026-07-17T00:00:00Z"))
            ]),
            "claude@44444444": (plan: "Max", refreshedAt: fetchedAt, lines: [
                .progress(label: "Weekly", used: 80, limit: 100, format: .percent, resetsAt: FastISO8601.date(from: "2026-07-14T00:00:00Z"))
            ])
        ])

        let report = try LimitsReader.read(accountsData: accountsData, snapshotsData: snapshotsData, generatedAt: generatedAt)
        let ranked = LimitsFormatter.rankAccounts(report)

        XCTAssertEqual(ranked.map(\.accountId), [
            "claude@33333333",
            "claude@44444444",
            "claude@22222222",
            "claude@11111111"
        ])
        XCTAssertEqual(ranked.first?.minRemainingFraction ?? -1, 0.75, accuracy: 0.0001)
    }

    func testFilteringAndFormatsDistinguishFilteredEmptyFromUnfetched() throws {
        let accountsData = try makeAccountsJSON([
            (id: "aaaaaaaa-0000-0000-0000-000000000000", kind: "codex", label: "Work", addedAt: 1)
        ])
        let snapshotsData = try makeSnapshotsJSON([
            "codex@aaaaaaaa": (plan: "Pro", refreshedAt: fetchedAt, lines: [
                .progress(label: "Session", used: 100, limit: 100, format: .percent),
                .progress(label: "Weekly", used: 40, limit: 100, format: .percent)
            ])
        ])

        let availableSession = try LimitsReader.read(
            accountsData: accountsData,
            snapshotsData: snapshotsData,
            query: LimitsQuery(resources: ["session"], availableOnly: true),
            generatedAt: generatedAt
        )
        XCTAssertTrue(availableSession.hasAnyFetchedSnapshots)
        XCTAssertFalse(availableSession.hasSnapshots)

        let weeklyOnly = try LimitsReader.read(
            accountsData: accountsData,
            snapshotsData: snapshotsData,
            query: LimitsQuery(resources: ["weekly"], availableOnly: true),
            generatedAt: generatedAt
        )
        XCTAssertEqual(weeklyOnly.providers.count, 1)
        XCTAssertEqual(Array(weeklyOnly.providers[0].resources.keys), ["weekly"])

        let ndjson = String(decoding: LimitsFormatter.renderLimits(weeklyOnly, format: .ndjson), as: UTF8.self)
        let ndjsonRow = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(ndjson.utf8)) as? [String: Any])
        XCTAssertEqual(ndjsonRow["accountId"] as? String, "codex@aaaaaaaa")
        XCTAssertEqual(ndjsonRow["resource"] as? String, "weekly")
        XCTAssertEqual(ndjsonRow["remaining"] as? Double, 60)

        let tsv = String(decoding: LimitsFormatter.renderLimits(weeklyOnly, format: .tsv), as: UTF8.self)
        let tsvLines = tsv.split(separator: "\n")
        XCTAssertEqual(tsvLines.count, 2)
        XCTAssertTrue(tsvLines[1].contains("codex@aaaaaaaa\tcodex\tChatGPT · Work"))

        let summary = String(decoding: LimitsFormatter.renderLimits(weeklyOnly, format: .summary), as: UTF8.self)
        XCTAssertTrue(summary.contains("codex@aaaaaaaa [ChatGPT · Work | Pro | fresh] weekly=40%, 60% left"))
    }

    func testUnknownProviderIncludesHintsAndStructuredErrorJSON() throws {
        let accountsData = try makeAccountsJSON([
            (id: "aaaaaaaa-0000-0000-0000-000000000000", kind: "codex", label: "Work", addedAt: 1)
        ])
        XCTAssertThrowsError(try LimitsReader.read(
            accountsData: accountsData,
            snapshotsData: nil,
            query: LimitsQuery(providerFilter: "chatgpt"),
            generatedAt: generatedAt
        )) { error in
            guard let detail = error as? UnknownProviderDetail else {
                return XCTFail("Expected UnknownProviderDetail, got \(error)")
            }
            XCTAssertEqual(detail.requested, "chatgpt")
            XCTAssertEqual(detail.suggestedKind, "codex")
            XCTAssertEqual(detail.availableKinds, ["codex"])
            XCTAssertEqual(detail.availableAccounts, ["codex@aaaaaaaa"])
        }

        let errData = LimitsFormatter.renderError(
            code: "unknown_provider",
            message: "Unknown provider: chatgpt",
            exitCode: 2,
            hint: "Did you mean 'codex'?",
            availableKinds: ["codex"],
            availableAccounts: ["codex@aaaaaaaa"],
            format: .json
        )
        let errObj = try XCTUnwrap(JSONSerialization.jsonObject(with: errData) as? [String: Any])
        XCTAssertEqual(errObj["schema"] as? String, "openusage.error.v1")
        XCTAssertEqual(errObj["code"] as? String, "unknown_provider")
        XCTAssertEqual(errObj["exitCode"] as? Int, 2)
        XCTAssertEqual(errObj["availableKinds"] as? [String], ["codex"])
    }

    func testSchemaAndAccountsEnvelopesAreValidJSON() throws {
        let schemaData = LimitsFormatter.renderSchema(version: "0.8.0", bundleIdentifier: "com.robinebers.openusage.dev", pretty: false)
        let schemaObj = try XCTUnwrap(JSONSerialization.jsonObject(with: schemaData) as? [String: Any])
        XCTAssertEqual(schemaObj["schema"] as? String, "openusage.schema.v1")
        XCTAssertEqual(schemaObj["bundleIdentifier"] as? String, "com.robinebers.openusage.dev")
        let providers = try XCTUnwrap(schemaObj["providers"] as? [[String: Any]])
        XCTAssertEqual(providers.count, ProviderLimitCatalog.allSpecs.count)

        let accountsData = try makeAccountsJSON([
            (id: "aaaaaaaa-0000-0000-0000-000000000000", kind: "claude", label: "Work", addedAt: 1)
        ])
        let report = try LimitsReader.read(accountsData: accountsData, snapshotsData: nil, generatedAt: generatedAt)
        let out = LimitsFormatter.renderAccounts(report, format: .json)
        let accObj = try XCTUnwrap(JSONSerialization.jsonObject(with: out) as? [String: Any])
        XCTAssertEqual(accObj["schema"] as? String, "openusage.accounts.v1")
        let accounts = try XCTUnwrap(accObj["accounts"] as? [[String: Any]])
        XCTAssertEqual(accounts.count, 1)
        XCTAssertEqual(accounts[0]["id"] as? String, "claude@aaaaaaaa")
        XCTAssertEqual(accounts[0]["hasSnapshot"] as? Bool, false)
    }

    private func makeAccountsJSON(_ items: [(id: String, kind: String, label: String, addedAt: Double)]) throws -> Data {
        let array: [[String: Any]] = items.map { item in
            [
                "id": item.id,
                "kind": item.kind,
                "label": item.label,
                "addedAt": item.addedAt
            ]
        }
        return try JSONSerialization.data(withJSONObject: array)
    }

    private func makeSnapshotsJSON(
        _ entries: [String: (plan: String?, refreshedAt: Date, lines: [MetricLine])]
    ) throws -> Data {
        struct WireSnap: Encodable {
            let providerID: String
            let displayName: String
            let plan: String?
            let lines: [MetricLine]
            let refreshedAt: Date
        }
        struct Payload: Encodable {
            let snapshots: [String: WireSnap]
        }
        let mapped = entries.mapValues { value in
            WireSnap(providerID: "", displayName: "", plan: value.plan, lines: value.lines, refreshedAt: value.refreshedAt)
        }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(Payload(snapshots: mapped))
    }
}
