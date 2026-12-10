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
}

extension MultiHostSyncMerger {
    static func mergeProviders(
        localHostID: String,
        localAccounts: [HostSyncedAccount],
        localSnapshots: [String: ProviderSnapshot],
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

        let localByMatchKey = Dictionary(
            localAccounts.map { ($0.matchKey, $0.cardID) },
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
                guard var snapshot = snapshotsByID[account.cardID] else { continue }
                let key = account.matchKey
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
            remoteOnlyAccounts: remoteOnly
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
            hubHost: synced.hostName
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
