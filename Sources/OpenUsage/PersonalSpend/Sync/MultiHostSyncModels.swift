import Foundation

struct HostSyncedAccount: Codable, Hashable, Sendable {
    var cardID: String
    var kind: ProviderKind
    var label: String

    var matchKey: String {
        Self.makeMatchKey(kind: kind, label: label)
    }

    static func makeMatchKey(kind: ProviderKind, label: String) -> String {
        "\(kind.rawValue)|\(label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())"
    }
}

struct HostAccountTombstone: Codable, Hashable, Sendable {
    var matchKey: String
    var deletedAt: Date
}

struct HostSyncedSettings: Codable, Equatable, Sendable {
    var updatedAt: Date
    var appearance: String
    var timeFormat: String
    var defaultDashboardTab: String
    var meterStyle: String
    var resetDisplayMode: String
    var showsPaceMarks: Bool
    var menuBarLimit: String
    var menuBarPriorityOnly: Bool
    var unifiedProviderKinds: [String]
    var totalSpendEnabled: Bool
    var totalSpendPeriod: String
    var totalSpendMetric: String
    var criticalAlert: Bool
    var warningAlert: Bool
    var burningFastAlert: Bool
    var useItOrLoseIt: Bool
    var hideUsageWhileScreenSharing: Bool
}

struct HostSpendPayload: Codable, Equatable, Sendable {
    static let currentSchemaVersion = 1

    var schemaVersion: Int
    var hostID: String
    var hostName: String
    var generatedAt: Date
    var scans: [String: LogUsageScan]
    var accounts: [HostSyncedAccount]?
    var snapshots: [ProviderSnapshot]?
    var deletedAccounts: [HostAccountTombstone]?
    var settings: HostSyncedSettings?

    init(
        schemaVersion: Int = Self.currentSchemaVersion,
        hostID: String,
        hostName: String,
        generatedAt: Date,
        scans: [String: LogUsageScan],
        accounts: [HostSyncedAccount]? = nil,
        snapshots: [ProviderSnapshot]? = nil,
        deletedAccounts: [HostAccountTombstone]? = nil,
        settings: HostSyncedSettings? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.hostID = hostID
        self.hostName = hostName
        self.generatedAt = generatedAt
        self.scans = scans
        self.accounts = accounts
        self.snapshots = snapshots
        self.deletedAccounts = deletedAccounts
        self.settings = settings
    }

    init(
        hostID: String,
        hostName: String,
        generatedAt: Date,
        providerScans: [ProviderKind: LogUsageScan],
        accounts: [HostSyncedAccount]? = nil,
        snapshots: [ProviderSnapshot]? = nil,
        deletedAccounts: [HostAccountTombstone]? = nil,
        settings: HostSyncedSettings? = nil
    ) {
        var encoded: [String: LogUsageScan] = [:]
        for (kind, scan) in providerScans where TotalSpendAggregator.localLogKinds.contains(kind) {
            encoded[kind.rawValue] = scan
        }
        self.init(
            hostID: hostID,
            hostName: hostName,
            generatedAt: generatedAt,
            scans: encoded,
            accounts: accounts,
            snapshots: snapshots,
            deletedAccounts: deletedAccounts,
            settings: settings
        )
    }
}

struct MultiHostPeerStatus: Equatable, Sendable, Identifiable {
    var id: String { endpoint }
    var endpoint: String
    var hostID: String?
    var hostName: String?
    var lastSyncedAt: Date?
    var error: String?

    var isOnline: Bool { error == nil && hostID != nil }
}

enum MultiHostSyncSettings {
    static let enabledKey = "personalSpend.multiHostSyncEnabled"
    static let portKey = "personalSpend.multiHostSyncPort"
    static let peersKey = "personalSpend.multiHostSyncPeers"
    static let hostIDKey = "personalSpend.multiHostSyncHostID"
    static let tombstonesKey = "personalSpend.multiHostSyncTombstones"
    static let settingsUpdatedAtKey = "personalSpend.multiHostSyncSettingsUpdatedAt"
    static let defaultPort: UInt16 = 19471

    static func tombstones(in defaults: UserDefaults = .standard) -> [HostAccountTombstone] {
        guard let data = defaults.data(forKey: tombstonesKey),
              let decoded = try? JSONDecoder().decode([HostAccountTombstone].self, from: data)
        else { return [] }
        return decoded
    }

    static func saveTombstones(_ tombstones: [HostAccountTombstone], in defaults: UserDefaults = .standard) {
        if let data = try? JSONEncoder().encode(tombstones) {
            defaults.set(data, forKey: tombstonesKey)
        }
    }

    @discardableResult
    static func recordTombstone(matchKey: String, deletedAt: Date = Date(), in defaults: UserDefaults = .standard) -> [HostAccountTombstone] {
        var map = Dictionary(tombstones(in: defaults).map { ($0.matchKey, $0.deletedAt) }, uniquingKeysWith: max)
        map[matchKey] = max(map[matchKey] ?? .distantPast, deletedAt)
        let merged = map.map { HostAccountTombstone(matchKey: $0.key, deletedAt: $0.value) }
            .sorted { $0.matchKey < $1.matchKey }
        saveTombstones(merged, in: defaults)
        return merged
    }

    static func clearTombstone(matchKey: String, in defaults: UserDefaults = .standard) {
        let filtered = tombstones(in: defaults).filter { $0.matchKey != matchKey }
        saveTombstones(filtered, in: defaults)
    }

    @discardableResult
    static func mergeTombstones(_ incoming: [HostAccountTombstone], in defaults: UserDefaults = .standard) -> [HostAccountTombstone] {
        guard !incoming.isEmpty else { return tombstones(in: defaults) }
        var map = Dictionary(tombstones(in: defaults).map { ($0.matchKey, $0.deletedAt) }, uniquingKeysWith: max)
        for item in incoming where !item.matchKey.isEmpty {
            map[item.matchKey] = max(map[item.matchKey] ?? .distantPast, item.deletedAt)
        }
        let merged = map.map { HostAccountTombstone(matchKey: $0.key, deletedAt: $0.value) }
            .sorted { $0.matchKey < $1.matchKey }
        saveTombstones(merged, in: defaults)
        return merged
    }

    static func settingsUpdatedAt(in defaults: UserDefaults = .standard) -> Date {
        let ts = defaults.double(forKey: settingsUpdatedAtKey)
        return ts > 0 ? Date(timeIntervalSince1970: ts) : .distantPast
    }

    static func setSettingsUpdatedAt(_ date: Date, in defaults: UserDefaults = .standard) {
        defaults.set(date.timeIntervalSince1970, forKey: settingsUpdatedAtKey)
    }

    @MainActor
    static func captureSettings(
        defaults: UserDefaults,
        menuBarLimit: MenuBarLimit,
        menuBarPriorityOnly: Bool,
        unifiedProviderKinds: Set<ProviderKind>
    ) -> HostSyncedSettings {
        HostSyncedSettings(
            updatedAt: settingsUpdatedAt(in: defaults),
            appearance: defaults.string(forKey: AppearanceSetting.key) ?? AppearanceSetting.system.rawValue,
            timeFormat: defaults.string(forKey: TimeFormatSetting.key) ?? TimeFormatSetting.auto.rawValue,
            defaultDashboardTab: defaults.string(forKey: DashboardTab.defaultKey) ?? DashboardTab.priority.rawValue,
            meterStyle: defaults.string(forKey: "meterStyle") ?? WidgetDisplayMode.used.rawValue,
            resetDisplayMode: defaults.string(forKey: "resetDisplayMode") ?? ResetDisplayMode.relative.rawValue,
            showsPaceMarks: defaults.object(forKey: "paceMarks") as? Bool ?? true,
            menuBarLimit: menuBarLimit.rawValue,
            menuBarPriorityOnly: menuBarPriorityOnly,
            unifiedProviderKinds: unifiedProviderKinds.map(\.rawValue).sorted(),
            totalSpendEnabled: TotalSpendSetting.isEnabled(in: defaults),
            totalSpendPeriod: defaults.string(forKey: TotalSpendSetting.periodKey) ?? TotalSpendPeriod.today.rawValue,
            totalSpendMetric: defaults.string(forKey: TotalSpendSetting.metricKey) ?? TotalSpendMetric.cost.rawValue,
            criticalAlert: defaults.bool(forKey: PaceMilestone.critical.settingKey),
            warningAlert: defaults.bool(forKey: PaceMilestone.warning.settingKey),
            burningFastAlert: defaults.bool(forKey: PaceMilestone.burningFast.settingKey),
            useItOrLoseIt: defaults.bool(forKey: PaceMilestone.useItOrLoseIt.settingKey),
            hideUsageWhileScreenSharing: defaults.bool(forKey: HideFromScreenShareSetting.key)
        )
    }

    static func isEnabled(in defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: enabledKey) as? Bool ?? true
    }

    static func port(in defaults: UserDefaults = .standard) -> UInt16 {
        let raw = defaults.integer(forKey: portKey)
        if raw > 0 && raw <= Int(UInt16.max) { return UInt16(raw) }
        return defaultPort
    }

    static func rawPeers(in defaults: UserDefaults = .standard) -> String {
        defaults.string(forKey: peersKey) ?? ""
    }

    static func peers(in defaults: UserDefaults = .standard) -> [String] {
        parsePeers(rawPeers(in: defaults))
    }

    static func parsePeers(_ raw: String) -> [String] {
        var seen: Set<String> = []
        var result: [String] = []
        for piece in raw.components(separatedBy: CharacterSet(charactersIn: ",\n; ")) {
            let trimmed = piece.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, let normalized = normalizeEndpoint(trimmed) else { continue }
            if seen.insert(normalized).inserted { result.append(normalized) }
        }
        return result
    }

    static func normalizeEndpoint(_ raw: String, defaultPort: UInt16 = defaultPort) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let withScheme = trimmed.contains("://") ? trimmed : "http://\(trimmed)"
        guard var components = URLComponents(string: withScheme),
              let host = components.host?.trimmingCharacters(in: .whitespacesAndNewlines),
              !host.isEmpty
        else { return nil }
        let scheme = (components.scheme ?? "http").lowercased()
        guard scheme == "http" || scheme == "https" || scheme == "ssh" else { return nil }
        let port = components.port ?? Int(defaultPort)
        guard port > 0 && port <= Int(UInt16.max) else { return nil }
        components.scheme = scheme
        components.host = host.lowercased()
        components.port = port
        components.path = ""
        components.query = nil
        components.fragment = nil
        return components.string
    }

    static func spendURL(for normalizedEndpoint: String) -> URL? {
        guard let base = URL(string: normalizedEndpoint), base.scheme == "http" || base.scheme == "https" else { return nil }
        return base.appendingPathComponent("v1").appendingPathComponent("spend")
    }

    static func sshTarget(for normalizedEndpoint: String) -> (target: String, port: Int)? {
        guard let components = URLComponents(string: normalizedEndpoint),
              components.scheme == "ssh",
              let host = components.host, !host.isEmpty
        else { return nil }
        let port = components.port ?? Int(defaultPort)
        let target = components.user.map { "\($0)@\(host)" } ?? host
        return (target, port)
    }

    static func hostID(in defaults: UserDefaults = .standard) -> String {
        if let existing = defaults.string(forKey: hostIDKey), !existing.isEmpty {
            return existing
        }
        let created = UUID().uuidString.lowercased()
        defaults.set(created, forKey: hostIDKey)
        return created
    }

    static func localHostName() -> String {
        var buffer = [CChar](repeating: 0, count: 256)
        let raw: String
        if gethostname(&buffer, buffer.count) == 0 {
            let bytes = buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
            raw = String(decoding: bytes, as: UTF8.self)
        } else {
            raw = "This Mac"
        }
        let stripped = raw.hasSuffix(".local") ? String(raw.dropLast(".local".count)) : raw
        let trimmed = stripped.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "This Mac" : trimmed
    }

    static func isAllowedPeerAddress(_ host: String) -> Bool {
        let cleaned = host
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: "%", maxSplits: 1)
            .first
            .map(String.init) ?? host
        if cleaned == "127.0.0.1" || cleaned == "::1" || cleaned == "localhost" { return true }
        let ipv4String = cleaned.hasPrefix("::ffff:") ? String(cleaned.dropFirst("::ffff:".count)) : cleaned
        let parts = ipv4String.split(separator: ".").compactMap { UInt8($0) }
        if parts.count == 4 {
            let (a, b) = (parts[0], parts[1])
            if a == 127 || a == 10 { return true }
            if a == 172 && (16...31).contains(b) { return true }
            if a == 192 && b == 168 { return true }
            if a == 169 && b == 254 { return true }
            if a == 100 && (64...127).contains(b) { return true }
            return false
        }
        let lower = cleaned.lowercased()
        if lower.hasPrefix("fe80:") || lower.hasPrefix("fc") || lower.hasPrefix("fd") { return true }
        return false
    }
}

enum MultiHostSyncMerger {
    static func combine(
        localHostID: String,
        localScans: [ProviderKind: LogUsageScan],
        peerPayloads: [HostSpendPayload]
    ) -> [ProviderKind: LogUsageScan] {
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

        let orderedPeers = dedupedPeers.values.sorted { $0.hostID < $1.hostID }
        var combined: [ProviderKind: LogUsageScan] = [:]
        for kind in TotalSpendAggregator.localLogKinds {
            var inputs: [LogUsageScan?] = [localScans[kind]]
            for peer in orderedPeers {
                inputs.append(peer.scans[kind.rawValue])
            }
            if let merged = DailyUsageAccumulator.merged(inputs) {
                combined[kind] = merged
            }
        }
        return combined
    }

    static func syncedHostNames(
        localHostID: String,
        localHostName: String,
        peerPayloads: [HostSpendPayload]
    ) -> [String] {
        var byID: [String: HostSpendPayload] = [:]
        for payload in peerPayloads where payload.hostID != localHostID && !payload.hostID.isEmpty {
            if let existing = byID[payload.hostID], existing.generatedAt > payload.generatedAt { continue }
            byID[payload.hostID] = payload
        }
        let remoteNames = byID.values
            .map { $0.hostName.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
        guard !remoteNames.isEmpty else { return [] }
        return [localHostName] + remoteNames
    }
}
