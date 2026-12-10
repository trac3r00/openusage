import Foundation

struct SyncedRemoteAccount: Equatable, Sendable {
    var syncedCardID: String
    var hostName: String
    var account: HostSyncedAccount
    var snapshot: ProviderSnapshot
}

struct MultiHostRemoteMergeResult: Equatable, Sendable {
    var fresherLocalSnapshots: [String: ProviderSnapshot]
    var remoteOnlyAccounts: [SyncedRemoteAccount]
    var tombstonedMatchKeys: Set<String>
    var newestPeerSettings: HostSyncedSettings?
}

extension MultiHostSyncMerger {
    static func mergeProviders(
        localHostID: String,
        localAccounts: [HostSyncedAccount],
        localSnapshots: [String: ProviderSnapshot],
        localTombstones: [HostAccountTombstone] = [],
        localSettingsUpdatedAt: Date = .distantPast,
        peerPayloads: [HostSpendPayload]
    ) -> MultiHostRemoteMergeResult {
        var dedupedPeers: [String: HostSpendPayload] = [:]
        for payload in peerPayloads {
            guard payload.schemaVersion == HostSpendPayload.currentSchemaVersion,
                  !payload.hostID.isEmpty,
                  payload.hostID != localHostID
            else { continue }
            if let existing = dedupedPeers[payload.hostID], existing.generatedAt > payload.generatedAt {
                continue
            }
            dedupedPeers[payload.hostID] = payload
        }

        var tombstonesByKey = Dictionary(localTombstones.map { ($0.matchKey, $0.deletedAt) }, uniquingKeysWith: max)
        var newestSettings: HostSyncedSettings?
        for peer in dedupedPeers.values {
            for t in peer.deletedAccounts ?? [] where !t.matchKey.isEmpty {
                tombstonesByKey[t.matchKey] = max(tombstonesByKey[t.matchKey] ?? .distantPast, t.deletedAt)
            }
            if let s = peer.settings, s.updatedAt > localSettingsUpdatedAt {
                if newestSettings == nil || s.updatedAt > newestSettings!.updatedAt {
                    newestSettings = s
                }
            }
        }
        let tombstonedKeys = Set(tombstonesByKey.keys)

        let localByMatchKey = Dictionary(
            localAccounts.filter { !tombstonedKeys.contains($0.matchKey) }.map { ($0.matchKey, $0.cardID) },
            uniquingKeysWith: { first, _ in first }
        )

        var fresherLocalSnapshots: [String: ProviderSnapshot] = [:]
        var remoteByMatchKey: [String: SyncedRemoteAccount] = [:]
        var remoteOrder: [String] = []

        for peer in dedupedPeers.values.sorted(by: { $0.hostID < $1.hostID }) {
            let snapshotsByID = Dictionary(
                (peer.snapshots ?? []).map { ($0.providerID, $0) },
                uniquingKeysWith: { _, latest in latest }
            )
            for account in peer.accounts ?? [] {
                let key = account.matchKey
                guard !tombstonedKeys.contains(key) else { continue }
                guard var snapshot = snapshotsByID[account.cardID] else { continue }
                if let localID = localByMatchKey[key] {
                    let currentBest = fresherLocalSnapshots[localID] ?? localSnapshots[localID]
                    if currentBest == nil || snapshot.refreshedAt > currentBest!.refreshedAt {
                        snapshot.providerID = localID
                        fresherLocalSnapshots[localID] = snapshot
                    }
                    continue
                }
                let syncedID = "peer:\(peer.hostID):\(account.cardID)"
                snapshot.providerID = syncedID
                if let existing = remoteByMatchKey[key] {
                    if snapshot.refreshedAt > existing.snapshot.refreshedAt {
                        remoteByMatchKey[key] = SyncedRemoteAccount(
                            syncedCardID: syncedID, hostName: peer.hostName, account: account, snapshot: snapshot
                        )
                    }
                } else {
                    remoteOrder.append(key)
                    remoteByMatchKey[key] = SyncedRemoteAccount(
                        syncedCardID: syncedID, hostName: peer.hostName, account: account, snapshot: snapshot
                    )
                }
            }
        }

        let remoteOnly = remoteOrder.compactMap { remoteByMatchKey[$0] }
        return MultiHostRemoteMergeResult(
            fresherLocalSnapshots: fresherLocalSnapshots,
            remoteOnlyAccounts: remoteOnly,
            tombstonedMatchKeys: tombstonedKeys,
            newestPeerSettings: newestSettings
        )
    }
}

@MainActor
final class RemotePeerProviderRuntime: ProviderRuntime {
    let provider: Provider
    private(set) var latestSnapshot: ProviderSnapshot

    init(synced: SyncedRemoteAccount) {
        self.provider = Provider(
            id: synced.syncedCardID,
            kind: synced.account.kind,
            accountLabel: synced.account.label.isEmpty ? nil : synced.account.label,
            peerHost: synced.hostName
        )
        self.latestSnapshot = synced.snapshot
    }

    func update(snapshot: ProviderSnapshot) {
        latestSnapshot = snapshot
    }

    func refresh() async -> Result<ProviderSnapshot, RefreshFailure> {
        .success(latestSnapshot)
    }
}
