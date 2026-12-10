import Foundation

public struct LimitsQuery: Equatable, Sendable {
    public var providerFilter: String?
    public var resources: Set<String>
    public var freshOnly: Bool
    public var availableOnly: Bool

    public init(
        providerFilter: String? = nil,
        resources: Set<String> = [],
        freshOnly: Bool = false,
        availableOnly: Bool = false
    ) {
        self.providerFilter = providerFilter
        self.resources = resources
        self.freshOnly = freshOnly
        self.availableOnly = availableOnly
    }
}

public struct ExportedResource: Encodable, Equatable, Sendable {
    public let kind: LimitResourceDescriptor.Kind
    public var unit: String
    public var used: Double?
    public var available: Double?
    public var limit: Double?
    public var remaining: Double?
    public var utilization: Double?
    public var resetsAt: String?
    public var windowSeconds: Double?
    public var expiresAt: [String]?

    public var isAvailable: Bool {
        switch kind {
        case .consumption:
            if let utilization { return utilization < 1.0 }
            if let remaining, limit != nil { return remaining > 0 }
            return true
        case .balance:
            if let available { return available > 0 }
            return true
        }
    }

    public var remainingFraction: Double? {
        if let utilization {
            return max(0, min(1, 1.0 - utilization))
        }
        if let remaining, let limit, limit > 0 {
            return max(0, min(1, remaining / limit))
        }
        return nil
    }

    public init?(resource: LimitResourceDescriptor, line: MetricLine) {
        kind = resource.kind
        unit = Self.progressUnit(line) ?? resource.unit

        switch (resource.source, line) {
        case (.progress, .progress(_, let rawUsed, let rawLimit, _, let reset, let periodMs)),
             (.progressOrValue, .progress(_, let rawUsed, let rawLimit, _, let reset, let periodMs)):
            let boundedLimit = max(0, rawLimit)
            let boundedUsed = max(0, rawUsed)
            used = resource.kind == .consumption ? boundedUsed : nil
            available = resource.kind == .balance ? boundedUsed : nil
            limit = boundedLimit
            remaining = max(0, boundedLimit - boundedUsed)
            utilization = boundedLimit > 0 ? boundedUsed / boundedLimit : nil
            resetsAt = reset.map(FastISO8601.string(from:))
            windowSeconds = periodMs.map { Double($0) / 1_000 }

        case (.value, .values(_, let values, let expiries)),
             (.progressOrValue, .values(_, let values, let expiries)):
            guard let metric = resource.value(in: values) else { return nil }
            unit = metric.currencyCode?.lowercased() ?? unit
            if resource.kind == .balance {
                available = metric.number
            } else {
                used = metric.number
            }
            expiresAt = expiries.isEmpty ? nil : expiries.sorted().map(FastISO8601.string(from:))

        default:
            return nil
        }
    }

    private static func progressUnit(_ line: MetricLine) -> String? {
        guard case .progress(_, _, _, let format, _, _) = line else { return nil }
        switch format {
        case .percent:
            return "percent"
        case .dollars:
            return "usd"
        case .currency(let code):
            return code.lowercased()
        case .count(let suffix):
            let trimmed = suffix.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
    }
}

public struct ExportedAccountSummary: Equatable, Sendable {
    public let id: String
    public let kind: String
    public let displayName: String
    public let hasSnapshot: Bool
    public let plan: String?
    public let fetchedAt: String?
    public let expiresAt: String?
    public let stale: Bool?
}

public struct ExportedProviderEntry: Equatable, Sendable {
    public let id: String
    public let kind: String
    public let displayName: String
    public let plan: String?
    public let fetchedAt: String
    public let expiresAt: String
    public let stale: Bool
    public let resources: [String: ExportedResource]
    public let resourceOrder: [String]
}

public struct LimitsReport: Equatable, Sendable {
    public let generatedAt: String
    public let accounts: [ExportedAccountSummary]
    public let providers: [ExportedProviderEntry]
    public let fetchedSnapshotCount: Int

    public init(
        generatedAt: String,
        accounts: [ExportedAccountSummary],
        providers: [ExportedProviderEntry],
        fetchedSnapshotCount: Int? = nil
    ) {
        self.generatedAt = generatedAt
        self.accounts = accounts
        self.providers = providers
        self.fetchedSnapshotCount = fetchedSnapshotCount ?? providers.count
    }

    public var hasSnapshots: Bool { !providers.isEmpty }
    public var hasAnyFetchedSnapshots: Bool { fetchedSnapshotCount > 0 }
    public var hasStaleSnapshots: Bool { providers.contains(where: \.stale) }
}

public struct UnknownProviderDetail: Error, Equatable, Sendable {
    public let requested: String
    public let availableKinds: [String]
    public let availableAccounts: [String]
    public let suggestedKind: String?
}

public struct StoredAccountSnapshotContext: Sendable {
    public let accounts: [StoredAccountRecord]
    public let availableKinds: [String]
    public let availableAccounts: [String]
}

public struct StoredAccountRecord: Sendable {
    public let id: UUID
    public let kind: String
    public let label: String
    public let organization: String?
    public let hasHub: Bool
    public var antigravityProfileID: UUID?
    public let addedAt: Date

    public var cardID: String {
        "\(kind)@\(id.uuidString.lowercased().prefix(8))"
    }

    public var needsAntigravitySignIn: Bool {
        kind == "antigravity" && antigravityProfileID == nil && !hasHub
    }

    public var storedFullName: String {
        ProviderLimitCatalog.spec(for: kind)?.storedFullName(accountLabel: label) ?? label
    }
}

public enum LimitsReader {
    public static let accountsStorageKey = "accounts.v1"
    public static let snapshotsStorageKey = "openusage.providerSnapshots.v12"

    public static func read(
        bundleIdentifier: String,
        query: LimitsQuery = LimitsQuery(),
        generatedAt: Date = Date()
    ) throws -> LimitsReport {
        let appID = bundleIdentifier as CFString
        let keys = [accountsStorageKey as CFString, snapshotsStorageKey as CFString] as CFArray
        let values = CFPreferencesCopyMultiple(
            keys,
            appID,
            kCFPreferencesCurrentUser,
            kCFPreferencesAnyHost
        ) as? [String: Any]
        let accountsData = values?[accountsStorageKey] as? Data
        let snapshotsData = values?[snapshotsStorageKey] as? Data
        return try read(
            accountsData: accountsData,
            snapshotsData: snapshotsData,
            query: query,
            generatedAt: generatedAt
        )
    }

    public static func read(
        defaults: UserDefaults,
        query: LimitsQuery = LimitsQuery(),
        generatedAt: Date = Date()
    ) throws -> LimitsReport {
        try read(
            accountsData: defaults.data(forKey: accountsStorageKey),
            snapshotsData: defaults.data(forKey: snapshotsStorageKey),
            query: query,
            generatedAt: generatedAt
        )
    }

    public static func read(
        accountsData: Data?,
        snapshotsData: Data?,
        query: LimitsQuery = LimitsQuery(),
        generatedAt: Date = Date()
    ) throws -> LimitsReport {
        let allAccounts = loadAccounts(from: accountsData)
        let matchingAccounts: [StoredAccountRecord]

        if let rawFilter = query.providerFilter?.lowercased() {
            let filtered = allAccounts.filter { $0.cardID == rawFilter || $0.kind == rawFilter }
            guard !filtered.isEmpty else {
                let kinds = uniquePreservingOrder(allAccounts.map(\.kind))
                let accountIDs = allAccounts.map(\.cardID)
                throw UnknownProviderDetail(
                    requested: rawFilter,
                    availableKinds: kinds,
                    availableAccounts: accountIDs,
                    suggestedKind: ProviderLimitCatalog.suggestedKind(for: rawFilter)
                )
            }
            matchingAccounts = filtered
        } else {
            matchingAccounts = allAccounts
        }

        let neededIDs = Set(matchingAccounts.lazy.filter { !$0.needsAntigravitySignIn }.map(\.cardID))
        let snapshots = neededIDs.isEmpty ? [:] : loadSnapshots(from: snapshotsData, matchingIDs: neededIDs)
        let generatedAtString = FastISO8601.string(from: generatedAt)

        var accountSummaries: [ExportedAccountSummary] = []
        accountSummaries.reserveCapacity(matchingAccounts.count)

        var entries: [ExportedProviderEntry] = []
        entries.reserveCapacity(matchingAccounts.count)

        var fetchedCount = 0
        let resourceFilter = query.resources
        let filterResources = !resourceFilter.isEmpty

        for account in matchingAccounts {
            let rawSnapshot: StoredSnapshotRecord? = if !account.needsAntigravitySignIn,
                let snap = snapshots[account.cardID],
                snap.antigravityProfileID == account.antigravityProfileID {
                snap
            } else {
                nil
            }

            guard let snapshot = rawSnapshot else {
                accountSummaries.append(ExportedAccountSummary(
                    id: account.cardID,
                    kind: account.kind,
                    displayName: account.storedFullName,
                    hasSnapshot: false,
                    plan: nil,
                    fetchedAt: nil,
                    expiresAt: nil,
                    stale: nil
                ))
                continue
            }

            fetchedCount += 1
            let expiresAtDate = snapshot.refreshedAt.addingTimeInterval(ProviderLimitCatalog.stalenessThreshold)
            let isStale = generatedAt >= expiresAtDate
            let fetchedAtString = FastISO8601.string(from: snapshot.refreshedAt)
            let expiresAtString = FastISO8601.string(from: expiresAtDate)

            accountSummaries.append(ExportedAccountSummary(
                id: account.cardID,
                kind: account.kind,
                displayName: account.storedFullName,
                hasSnapshot: true,
                plan: snapshot.plan,
                fetchedAt: fetchedAtString,
                expiresAt: expiresAtString,
                stale: isStale
            ))

            if query.freshOnly && isStale {
                continue
            }

            let mappings = ProviderLimitCatalog.resources(
                for: account.kind,
                isOrganization: account.organization != nil
            )
            var resources: [String: ExportedResource] = [:]
            var order: [String] = []
            for mapping in mappings {
                if filterResources && !resourceFilter.contains(mapping.descriptor.key) {
                    continue
                }
                guard let line = snapshot.line(label: mapping.metricLabel),
                      let exported = ExportedResource(resource: mapping.descriptor, line: line) else {
                    continue
                }
                if query.availableOnly && !exported.isAvailable {
                    continue
                }
                resources[mapping.descriptor.key] = exported
                order.append(mapping.descriptor.key)
            }

            if (filterResources || query.availableOnly) && resources.isEmpty {
                continue
            }

            entries.append(ExportedProviderEntry(
                id: account.cardID,
                kind: account.kind,
                displayName: account.storedFullName,
                plan: snapshot.plan,
                fetchedAt: fetchedAtString,
                expiresAt: expiresAtString,
                stale: isStale,
                resources: resources,
                resourceOrder: order
            ))
        }

        return LimitsReport(
            generatedAt: generatedAtString,
            accounts: accountSummaries,
            providers: entries,
            fetchedSnapshotCount: fetchedCount
        )
    }

    public static func loadAccounts(from defaults: UserDefaults) -> [StoredAccountRecord] {
        loadAccounts(from: defaults.data(forKey: accountsStorageKey))
    }

    private static func loadAccounts(from data: Data?) -> [StoredAccountRecord] {
        guard let data else { return [] }
        let decoder = JSONDecoder()
        guard let decoded = try? decoder.decode([LossyAccountEntry].self, from: data) else {
            return []
        }

        var accounts: [StoredAccountRecord] = []
        accounts.reserveCapacity(decoded.count)
        for item in decoded {
            guard var record = item.record else { continue }
            if record.kind != "antigravity" {
                record.antigravityProfileID = nil
            }
            accounts.append(record)
        }

        var profileCounts: [UUID: Int] = [:]
        for account in accounts {
            if let profileID = account.antigravityProfileID {
                profileCounts[profileID, default: 0] += 1
            }
        }
        if !profileCounts.isEmpty {
            for index in accounts.indices {
                if let profileID = accounts[index].antigravityProfileID, profileCounts[profileID] != 1 {
                    accounts[index].antigravityProfileID = nil
                }
            }
        }

        accounts.sort { $0.addedAt < $1.addedAt }
        return accounts
    }

    private static func loadSnapshots(
        from data: Data?,
        matchingIDs: Set<String>
    ) -> [String: StoredSnapshotRecord] {
        guard let data else { return [:] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { dateDecoder in
            let container = try dateDecoder.singleValueContainer()
            let text = try container.decode(String.self)
            if let parsed = FastISO8601.date(from: text) {
                return parsed
            }
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Invalid ISO-8601 date: \(text)")
        }
        decoder.userInfo[FilteredSnapshotsPayload.filterKey] = matchingIDs
        guard let payload = try? decoder.decode(FilteredSnapshotsPayload.self, from: data) else {
            return [:]
        }
        return payload.snapshots
    }

    private static func uniquePreservingOrder(_ values: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for value in values where seen.insert(value).inserted {
            result.append(value)
        }
        return result
    }
}

private struct LossyAccountEntry: Decodable {
    let record: StoredAccountRecord?

    private struct RawHub: Decodable {}
    private struct RawAntigravityProfile: Decodable {
        let id: UUID
    }

    private struct RawAccount: Decodable {
        let id: UUID
        let kind: String
        let label: String
        let organization: String?
        let hub: RawHub?
        let antigravityProfile: RawAntigravityProfile?
        let addedAt: Date
    }

    init(from decoder: Decoder) {
        if let raw = try? RawAccount(from: decoder),
           ProviderLimitCatalog.spec(for: raw.kind) != nil {
            self.record = StoredAccountRecord(
                id: raw.id,
                kind: raw.kind,
                label: raw.label,
                organization: raw.organization,
                hasHub: raw.hub != nil,
                antigravityProfileID: raw.antigravityProfile?.id,
                addedAt: raw.addedAt
            )
        } else {
            self.record = nil
        }
    }
}

private struct StoredSnapshotRecord: Decodable {
    let providerID: String
    let antigravityProfileID: UUID?
    let plan: String?
    let lines: [MetricLine]
    let refreshedAt: Date

    func line(label: String) -> MetricLine? {
        lines.first { $0.label == label }
    }
}

private struct SkipDecodable: Decodable {
    init(from decoder: Decoder) throws {}
}

private struct DynamicCodingKey: CodingKey {
    var stringValue: String
    var intValue: Int?

    init?(stringValue: String) {
        self.stringValue = stringValue
        self.intValue = nil
    }

    init?(intValue: Int) {
        self.stringValue = String(intValue)
        self.intValue = intValue
    }
}

private struct FilteredSnapshotsPayload: Decodable {
    static let filterKey = CodingUserInfoKey(rawValue: "openusage.snapshotFilterIDs")!

    let snapshots: [String: StoredSnapshotRecord]

    private enum RootKeys: String, CodingKey {
        case snapshots
    }

    init(from decoder: Decoder) throws {
        let root = try decoder.container(keyedBy: RootKeys.self)
        let nested = try root.nestedContainer(keyedBy: DynamicCodingKey.self, forKey: .snapshots)
        let allowed = decoder.userInfo[Self.filterKey] as? Set<String>
        var result: [String: StoredSnapshotRecord] = [:]
        for key in nested.allKeys {
            if let allowed, !allowed.contains(key.stringValue) {
                _ = try nested.decode(SkipDecodable.self, forKey: key)
                continue
            }
            result[key.stringValue] = try nested.decode(StoredSnapshotRecord.self, forKey: key)
        }
        self.snapshots = result
    }
}
