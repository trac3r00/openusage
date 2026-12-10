import Foundation
import Observation

/// This Mac's local-log usage for the Total Spend card. Scans run off the main actor, reuse the
/// scanners' incremental parse caches, and start with the app's normal refresh cycle.
@MainActor
@Observable
final class LocalSpendStore {
    private(set) var scans: [ProviderKind: LogUsageScan] = [:]
    private(set) var localScans: [ProviderKind: LogUsageScan] = [:]
    private(set) var peerPayloads: [HostSpendPayload] = []
    private(set) var peerStatuses: [MultiHostPeerStatus] = []
    private(set) var syncedHostNames: [String] = []
    private(set) var listeningPort: UInt16?
    private(set) var pricing: ModelPricing = .empty
    private(set) var lastScannedDayKey: String?

    @ObservationIgnored var onPeersUpdated: (([HostSpendPayload]) -> Void)?
    @ObservationIgnored private var scanTask: Task<Void, Never>?
    @ObservationIgnored private var peerSyncTask: Task<Void, Never>?
    @ObservationIgnored private var pendingKinds: Set<ProviderKind>?
    @ObservationIgnored private var localAccountsProvider: () -> [HostSyncedAccount] = { [] }
    @ObservationIgnored private var localSnapshotsProvider: () -> [ProviderSnapshot] = { [] }
    @ObservationIgnored private var localSettingsProvider: () -> HostSyncedSettings? = { nil }
    @ObservationIgnored private var didScheduleLaunchRetry = false
    @ObservationIgnored private let scanner = LocalSpendScanner()
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let readsLocalLogs: Bool
    @ObservationIgnored let hostID: String
    @ObservationIgnored let hostName: String
    @ObservationIgnored private var syncServer: MultiHostSyncServer?
    @ObservationIgnored private let syncClient: MultiHostSyncClient

    init(
        defaults: UserDefaults = .standard,
        readsLocalLogs: Bool = !AppNotifications.isRunningUnderTests,
        syncClient: MultiHostSyncClient = MultiHostSyncClient()
    ) {
        self.defaults = defaults
        self.readsLocalLogs = readsLocalLogs
        self.hostID = MultiHostSyncSettings.hostID(in: defaults)
        self.hostName = MultiHostSyncSettings.localHostName()
        self.syncClient = syncClient
        if readsLocalLogs {
            configureSyncServer()
        }
    }

    func bindHostData(
        accounts: @escaping () -> [HostSyncedAccount],
        snapshots: @escaping () -> [ProviderSnapshot],
        settings: @escaping () -> HostSyncedSettings? = { nil }
    ) {
        localAccountsProvider = accounts
        localSnapshotsProvider = snapshots
        localSettingsProvider = settings
        publishCurrentHostPayload()
    }

    func publishCurrentHostPayload(at now: Date = Date()) {
        syncServer?.updatePayload(currentHostPayload(at: now))
    }

    func reconfigureSync() {
        configureSyncServer()
        syncPeersNow()
    }

    private func configureSyncServer() {
        guard MultiHostSyncSettings.isEnabled(in: defaults) else {
            syncServer?.stop()
            syncServer = nil
            listeningPort = nil
            peerPayloads = []
            peerStatuses = []
            rebuildCombinedScans()
            onPeersUpdated?([])
            return
        }
        let port = MultiHostSyncSettings.port(in: defaults)
        if let server = syncServer, server.listeningPort == port {
            return
        }
        let payload = currentHostPayload(at: Date())
        let server = syncServer ?? MultiHostSyncServer(initialPayload: payload)
        server.updatePayload(payload)
        syncServer = server
        server.startAsync(port: port) { [weak self] boundPort in
            Task { @MainActor [weak self] in
                self?.listeningPort = boundPort
                if let boundPort {
                    AppLog.info(.refresh, "multi-host sync server listening on :\(boundPort)")
                }
            }
        }
    }

    func syncPeersNow() {
        guard MultiHostSyncSettings.isEnabled(in: defaults) else {
            peerPayloads = []
            peerStatuses = []
            rebuildCombinedScans()
            onPeersUpdated?([])
            return
        }
        let endpoints = MultiHostSyncSettings.peers(in: defaults)
        guard !endpoints.isEmpty else {
            peerPayloads = []
            peerStatuses = []
            rebuildCombinedScans()
            onPeersUpdated?([])
            return
        }
        peerSyncTask?.cancel()
        let client = syncClient
        let hostID = hostID
        peerSyncTask = Task { [weak self] in
            let result = await client.fetchPeers(endpoints, selfHostID: hostID, now: Date())
            guard let self, !Task.isCancelled else { return }
            self.peerPayloads = result.payloads
            self.peerStatuses = result.statuses
            for status in result.statuses {
                if status.isOnline {
                    AppLog.info(.refresh, "multi-host sync ok: \(status.hostName ?? status.endpoint) (\(status.endpoint))")
                } else if let error = status.error {
                    AppLog.warn(.refresh, "multi-host sync failed for \(status.endpoint): \(error)")
                }
            }
            self.rebuildCombinedScans()
            self.onPeersUpdated?(result.payloads)
            if !self.didScheduleLaunchRetry && result.statuses.contains(where: { !$0.isOnline }) {
                self.didScheduleLaunchRetry = true
                Task { [weak self] in
                    try? await Task.sleep(for: .seconds(6))
                    await MainActor.run { self?.syncPeersNow() }
                }
            }
        }
    }

    func refreshIfDayChanged(accountKinds: Set<ProviderKind>, now: Date = Date()) {
        let todayKey = DailyUsageAccumulator.dayKey(from: now)
        guard lastScannedDayKey != nil, lastScannedDayKey != todayKey else { return }
        refresh(accountKinds: accountKinds)
    }

    func refresh(accountKinds: Set<ProviderKind>) {
        guard scanTask == nil else {
            pendingKinds = accountKinds
            return
        }
        guard readsLocalLogs, TotalSpendSetting.isEnabled(in: defaults) else {
            if !localScans.isEmpty || !scans.isEmpty {
                localScans = [:]
                scans = [:]
            }
            return
        }
        let kinds = TotalSpendAggregator.localLogKinds
        let scanner = scanner
        let startedAt = Date()
        syncPeersNow()
        scanTask = Task { [weak self] in
            let (result, pricing) = await scanner.scan(kinds, now: startedAt)
            guard let self else { return }
            self.scanTask = nil
            guard TotalSpendSetting.isEnabled(in: self.defaults) else {
                self.pendingKinds = nil
                self.localScans = [:]
                self.scans = [:]
                return
            }
            self.pricing = pricing
            self.localScans = result
            self.lastScannedDayKey = DailyUsageAccumulator.dayKey(from: startedAt)
            self.publishCurrentHostPayload(at: startedAt)
            self.rebuildCombinedScans()
            if let pending = self.pendingKinds {
                self.pendingKinds = nil
                self.refresh(accountKinds: pending)
            }
        }
    }

    private func currentHostPayload(at now: Date) -> HostSpendPayload {
        HostSpendPayload(
            hostID: hostID,
            hostName: hostName,
            generatedAt: now,
            providerScans: localScans,
            accounts: localAccountsProvider(),
            snapshots: localSnapshotsProvider(),
            deletedAccounts: MultiHostSyncSettings.tombstones(in: defaults),
            settings: localSettingsProvider()
        )
    }

    private func rebuildCombinedScans() {
        scans = MultiHostSyncMerger.combine(
            localHostID: hostID,
            localScans: localScans,
            peerPayloads: peerPayloads
        )
        syncedHostNames = MultiHostSyncMerger.syncedHostNames(
            localHostID: hostID,
            localHostName: hostName,
            peerPayloads: peerPayloads
        )
    }
}

private struct LocalSpendScanner: Sendable {
    private let openCode = OpenCodeUsageScanner()
    private let antigravity = AntigravityDbUsageScanner()

    func scan(_ kinds: Set<ProviderKind>, now: Date) async -> ([ProviderKind: LogUsageScan], ModelPricing) {
        let pricing = await ModelPricingStore.shared.current()
        let piKinds = kinds.intersection([.claude, .codex, .opencodeGo, .antigravity])
        async let piAll = PiUsageScanner.shared.scanAll(
            cardIDs: Set(piKinds.map(\.rawValue)), now: now, pricing: pricing
        )
        async let claudeNative = kinds.contains(.claude) ? ClaudeLogUsageScanner().scan(now: now, pricing: pricing) : nil
        async let codexNative = kinds.contains(.codex) ? CodexLogUsageScanner().scan(now: now, pricing: pricing) : nil
        async let grok = kinds.contains(.grok) ? GrokLogUsageScanner().scan(now: now, pricing: pricing) : nil
        async let openCodeNative = kinds.contains(.opencodeGo) ? scanOpenCodeNative(now: now) : nil
        async let antigravityNative = kinds.contains(.antigravity) ? antigravity.scan(now: now, pricing: pricing) : nil

        let pi = await piAll
        var scans: [ProviderKind: LogUsageScan] = [:]
        if kinds.contains(.claude) {
            scans[.claude] = DailyUsageAccumulator.merged([await claudeNative, pi[ProviderKind.claude.rawValue]])
        }
        if kinds.contains(.codex) {
            scans[.codex] = DailyUsageAccumulator.merged([await codexNative, pi[ProviderKind.codex.rawValue]])
        }
        scans[.grok] = await grok
        if kinds.contains(.opencodeGo) {
            scans[.opencodeGo] = DailyUsageAccumulator.merged([await openCodeNative, pi[ProviderKind.opencodeGo.rawValue]])
        }
        if kinds.contains(.antigravity) {
            scans[.antigravity] = DailyUsageAccumulator.merged([await antigravityNative, pi[ProviderKind.antigravity.rawValue]])
        }
        return (scans, pricing)
    }

    private func scanOpenCodeNative(now: Date) async -> LogUsageScan? {
        do {
            return try await openCode.scan(now: now)?.logScan
        } catch {
            AppLog.warn(LogTag.plugin("opencode"), "Total Spend skipped OpenCode: \(error.localizedDescription)")
            return nil
        }
    }
}
