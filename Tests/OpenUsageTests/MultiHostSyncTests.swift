import XCTest
@testable import OpenUsage

final class MultiHostSyncTests: XCTestCase {
    private static let now = Date(timeIntervalSince1970: 1_800_000_000)

    func testEndpointNormalizationAndPeerParsing() {
        XCTAssertEqual(
            MultiHostSyncSettings.parsePeers("bob-mini, 100.76.152.116:19471, http://bob-mini:19471, ssh://bob@bob-mini\n10.0.0.5:20000"),
            ["http://bob-mini:19471", "http://100.76.152.116:19471", "ssh://bob@bob-mini:19471", "http://10.0.0.5:20000"]
        )
        let ssh = MultiHostSyncSettings.sshTarget(for: "ssh://bob@bob-mini:19471")
        XCTAssertEqual(ssh?.target, "bob@bob-mini")
        XCTAssertEqual(ssh?.port, 19471)
        XCTAssertNil(MultiHostSyncSettings.normalizeEndpoint("ftp://bob-mini:21"))
        XCTAssertNil(MultiHostSyncSettings.normalizeEndpoint("   "))
    }

    func testAllowedPeerAddressPermitsLoopbackLANAndTailscaleAndRejectsPublicIPs() {
        for allowed in ["127.0.0.1", "::1", "100.110.159.85", "100.76.152.116", "10.10.0.152", "192.168.1.20", "172.16.0.5", "169.254.1.2", "::ffff:100.76.152.116"] {
            XCTAssertTrue(MultiHostSyncSettings.isAllowedPeerAddress(allowed), "\(allowed) should be allowed")
        }
        for rejected in ["8.8.8.8", "1.1.1.1", "100.128.0.1", "172.32.0.1", "192.169.0.1", "203.0.113.5"] {
            XCTAssertFalse(MultiHostSyncSettings.isAllowedPeerAddress(rejected), "\(rejected) should be rejected")
        }
    }

    func testMergerCombinesDistinctHostsAndDeduplicatesSameHostIDAndSelf() {
        var mbpAcc = DailyUsageAccumulator()
        mbpAcc.add(day: "2026-12-10", tokens: 100_000, cost: 2.50, model: "claude-opus-4")
        let mbpClaude = mbpAcc.build()

        var miniOlderAcc = DailyUsageAccumulator()
        miniOlderAcc.add(day: "2026-12-10", tokens: 50_000, cost: 1.00, model: "claude-opus-4")
        let miniOlder = HostSpendPayload(
            hostID: "bob-mini-id",
            hostName: "bob-mini",
            generatedAt: Self.now.addingTimeInterval(-60),
            providerScans: [.claude: miniOlderAcc.build()]
        )

        var miniNewerClaude = DailyUsageAccumulator()
        miniNewerClaude.add(day: "2026-12-10", tokens: 80_000, cost: 1.75, model: "claude-opus-4")
        var miniNewerGrok = DailyUsageAccumulator()
        miniNewerGrok.add(day: "2026-12-10", tokens: 40_000, cost: 0.50, model: "grok-4")
        let miniNewer = HostSpendPayload(
            hostID: "bob-mini-id",
            hostName: "bob-mini",
            generatedAt: Self.now,
            providerScans: [.claude: miniNewerClaude.build(), .grok: miniNewerGrok.build()]
        )

        let selfEcho = HostSpendPayload(
            hostID: "cms-mbp-id",
            hostName: "cms-mbp",
            generatedAt: Self.now,
            providerScans: [.claude: mbpClaude]
        )

        let combined = MultiHostSyncMerger.combine(
            localHostID: "cms-mbp-id",
            localScans: [.claude: mbpClaude],
            peerPayloads: [miniOlder, miniNewer, selfEcho]
        )

        let claudeDay = combined[.claude]?.series.daily.first
        XCTAssertEqual(claudeDay?.totalTokens, 180_000)
        XCTAssertEqual(claudeDay?.costUSD ?? 0, 4.25, accuracy: 0.0001)
        let grokDay = combined[.grok]?.series.daily.first
        XCTAssertEqual(grokDay?.totalTokens, 40_000)
        XCTAssertEqual(grokDay?.costUSD ?? 0, 0.50, accuracy: 0.0001)

        let names = MultiHostSyncMerger.syncedHostNames(
            localHostID: "cms-mbp-id",
            localHostName: "cms-mbp",
            peerPayloads: [miniOlder, miniNewer, selfEcho]
        )
        XCTAssertEqual(names, ["cms-mbp", "bob-mini"])
    }

    func testServerAndClientExchangeSpendPayloadOverLoopbackHTTP() async throws {
        var acc = DailyUsageAccumulator()
        acc.add(day: "2026-12-10", tokens: 250_000, cost: 3.20, model: "claude-sonnet-4")
        let payload = HostSpendPayload(
            hostID: "bob-mini-live-test",
            hostName: "bob-mini",
            generatedAt: Self.now,
            providerScans: [.claude: acc.build()]
        )
        let server = MultiHostSyncServer(initialPayload: payload)
        defer { server.stop() }
        let boundPort = try XCTUnwrap(server.start(port: 0))

        let client = MultiHostSyncClient(timeout: 3)
        let endpoint = "http://127.0.0.1:\(boundPort)"
        let result = await client.fetchPeers([endpoint, "http://127.0.0.1:1"], selfHostID: "cms-mbp-live-test", now: Self.now)

        XCTAssertEqual(result.payloads.count, 1)
        XCTAssertEqual(result.payloads.first?.hostID, "bob-mini-live-test")
        XCTAssertEqual(result.payloads.first?.hostName, "bob-mini")
        XCTAssertEqual(result.payloads.first?.scans["claude"]?.series.daily.first?.costUSD ?? 0, 3.20, accuracy: 0.0001)
        XCTAssertEqual(result.statuses.count, 2)
        XCTAssertTrue(result.statuses[0].isOnline)
        XCTAssertFalse(result.statuses[1].isOnline)
    }

    func testMergeProvidersUpdatesStaleLocalAndMirrorsRemoteOnlyAccounts() {
        let staleLocal = ProviderSnapshot(
            providerID: "claude@local",
            displayName: "Claude · user@example.com",
            lines: [.percent("Weekly", 90)],
            refreshedAt: Self.now.addingTimeInterval(-3600)
        )
        let freshRemote = ProviderSnapshot(
            providerID: "claude@remote",
            displayName: "Claude · user@example.com",
            lines: [.percent("Weekly", 40)],
            refreshedAt: Self.now
        )
        let remoteOnlySnap = ProviderSnapshot(
            providerID: "anthropic-api@remote",
            displayName: "Anthropic API · org",
            lines: [],
            refreshedAt: Self.now
        )
        let peerPayload = HostSpendPayload(
            hostID: "bob-mini-id",
            hostName: "bob-mini",
            generatedAt: Self.now,
            scans: [:],
            accounts: [
                HostSyncedAccount(cardID: "claude@remote", kind: .claude, label: "user@example.com"),
                HostSyncedAccount(cardID: "anthropic-api@remote", kind: .anthropicAPI, label: "org")
            ],
            snapshots: [freshRemote, remoteOnlySnap]
        )

        let merged = MultiHostSyncMerger.mergeProviders(
            localHostID: "cms-mbp-id",
            localAccounts: [HostSyncedAccount(cardID: "claude@local", kind: .claude, label: "user@example.com")],
            localSnapshots: ["claude@local": staleLocal],
            peerPayloads: [peerPayload]
        )

        XCTAssertEqual(merged.fresherLocalSnapshots["claude@local"]?.refreshedAt, Self.now)
        XCTAssertEqual(merged.remoteOnlyAccounts.count, 1)
        XCTAssertEqual(merged.remoteOnlyAccounts.first?.account.kind, .anthropicAPI)
        XCTAssertEqual(merged.remoteOnlyAccounts.first?.hostName, "bob-mini")
        XCTAssertEqual(PiProviderMapping.cardID(forPiProvider: "cpa", model: "claude-opus-5-5"), "claude")
        XCTAssertEqual(PiProviderMapping.cardID(forPiProvider: "cpa", model: "gpt-6-astra"), "codex")
        XCTAssertEqual(PiProviderMapping.cardID(forPiProvider: "cpa", model: "gemini-4-argon"), "antigravity")
    }

    func testMergeProvidersAppliesTombstonesAndNewerSettings() {
        let oldKey = HostSyncedAccount.makeMatchKey(kind: .opencodeGo, label: "OpenCode Account")
        let peerSettings = HostSyncedSettings(
            updatedAt: Self.now,
            appearance: AppearanceSetting.dark.rawValue,
            timeFormat: TimeFormatSetting.twentyFourHour.rawValue,
            defaultDashboardTab: DashboardTab.allUsage.rawValue,
            meterStyle: WidgetDisplayMode.used.rawValue,
            resetDisplayMode: ResetDisplayMode.relative.rawValue,
            showsPaceMarks: true,
            menuBarLimit: MenuBarLimit.iconOnly.rawValue,
            menuBarPriorityOnly: false,
            unifiedProviderKinds: ["claude"],
            totalSpendEnabled: true,
            totalSpendPeriod: TotalSpendPeriod.last30.rawValue,
            totalSpendMetric: TotalSpendMetric.cost.rawValue,
            criticalAlert: true,
            warningAlert: false,
            burningFastAlert: false,
            useItOrLoseIt: true,
            hideUsageWhileScreenSharing: true
        )
        let snap = ProviderSnapshot(
            providerID: "opencode@1",
            displayName: "OpenCode",
            lines: [],
            refreshedAt: Self.now
        )
        let peerPayload = HostSpendPayload(
            hostID: "bob-mini-id",
            hostName: "bob-mini",
            generatedAt: Self.now,
            scans: [:],
            accounts: [HostSyncedAccount(cardID: "opencode@1", kind: .opencodeGo, label: "OpenCode Account")],
            snapshots: [snap],
            deletedAccounts: [HostAccountTombstone(matchKey: oldKey, deletedAt: Self.now)],
            settings: peerSettings
        )

        let merged = MultiHostSyncMerger.mergeProviders(
            localHostID: "cms-mbp-id",
            localAccounts: [],
            localSnapshots: [:],
            localTombstones: [],
            localSettingsUpdatedAt: Self.now.addingTimeInterval(-60),
            peerPayloads: [peerPayload]
        )

        XCTAssertTrue(merged.remoteOnlyAccounts.isEmpty, "tombstoned account must not appear")
        XCTAssertTrue(merged.tombstonedMatchKeys.contains(oldKey))
        XCTAssertEqual(merged.newestPeerSettings?.menuBarLimit, MenuBarLimit.iconOnly.rawValue)
    }
}
