import Foundation

public enum CLIOutputFormat: String, CaseIterable, Equatable, Sendable {
    case json
    case pretty
    case ndjson
    case tsv
    case summary
}

public enum CLIErrorFormat: String, CaseIterable, Equatable, Sendable {
    case text
    case json
}

public struct RankedAccount: Encodable, Equatable, Sendable {
    public let accountId: String
    public let kind: String
    public let displayName: String
    public let plan: String?
    public let stale: Bool
    public let fetchedAt: String
    public let expiresAt: String
    public let maxUtilization: Double?
    public let minRemainingFraction: Double?
    public let bottleneckResource: String?
    public let bottleneckResetsAt: String?
    public let resources: [String: ExportedResource]
}

public enum LimitsFormatter {
    public static let limitsSchema = "openusage.limits.v2"
    public static let accountsSchema = "openusage.accounts.v1"
    public static let bestSchema = "openusage.best.v1"
    public static let schemaDescriptionSchema = "openusage.schema.v1"
    public static let errorSchema = "openusage.error.v1"

    public static func renderLimits(_ report: LimitsReport, format: CLIOutputFormat) -> Data {
        switch format {
        case .json:
            return encodeJSON(LimitsEnvelopeV2(report: report), pretty: false)
        case .pretty:
            return encodeJSON(LimitsEnvelopeV2(report: report), pretty: true)
        case .ndjson:
            return renderLimitsNDJSON(report)
        case .tsv:
            return renderLimitsTSV(report)
        case .summary:
            return renderLimitsSummary(report)
        }
    }

    public static func renderAccounts(_ report: LimitsReport, format: CLIOutputFormat) -> Data {
        switch format {
        case .json:
            return encodeJSON(AccountsEnvelopeV1(report: report), pretty: false)
        case .pretty:
            return encodeJSON(AccountsEnvelopeV1(report: report), pretty: true)
        case .ndjson:
            var lines: [String] = []
            lines.reserveCapacity(report.accounts.count)
            for account in report.accounts {
                let data = encodeJSON(AccountsEnvelopeV1.WireAccount(account: account), pretty: false)
                lines.append(String(decoding: data, as: UTF8.self))
            }
            return Data(lines.joined(separator: "\n").utf8)
        case .tsv:
            var lines = ["account_id\tkind\tdisplay_name\tplan\thas_snapshot\tstale\tfetched_at"]
            for account in report.accounts {
                lines.append([
                    sanitizeTSV(account.id),
                    sanitizeTSV(account.kind),
                    sanitizeTSV(account.displayName),
                    sanitizeTSV(account.plan ?? ""),
                    account.hasSnapshot ? "true" : "false",
                    account.stale.map { $0 ? "true" : "false" } ?? "",
                    account.fetchedAt ?? ""
                ].joined(separator: "\t"))
            }
            return Data(lines.joined(separator: "\n").utf8)
        case .summary:
            if report.accounts.isEmpty {
                return Data("No accounts configured.".utf8)
            }
            let lines = report.accounts.map { account -> String in
                let status: String
                if !account.hasSnapshot {
                    status = "unfetched"
                } else if account.stale == true {
                    status = "stale"
                } else {
                    status = "fresh"
                }
                let planPart = account.plan.map { " | \($0)" } ?? ""
                return "\(account.id) [\(account.displayName)\(planPart) | \(status)]"
            }
            return Data(lines.joined(separator: "\n").utf8)
        }
    }

    public static func rankAccounts(_ report: LimitsReport) -> [RankedAccount] {
        let scored: [(index: Int, ranked: RankedAccount)] = report.providers.enumerated().map { index, entry in
            var maxUtil: Double?
            var bottleneckKey: String?
            var bottleneckResetsAt: String?

            for key in entry.resourceOrder {
                guard let res = entry.resources[key] else { continue }
                let util: Double?
                if let u = res.utilization {
                    util = u
                } else if let remaining = res.remaining, let limit = res.limit, limit > 0 {
                    util = max(0, (limit - remaining) / limit)
                } else if res.kind == .balance, let available = res.available {
                    util = available <= 0 ? 1.0 : nil
                } else {
                    util = nil
                }
                if let util {
                    if maxUtil == nil || util > maxUtil! {
                        maxUtil = util
                        bottleneckKey = key
                        bottleneckResetsAt = res.resetsAt
                    }
                }
            }

            let minRemaining = maxUtil.map { max(0, min(1, 1.0 - $0)) }
            let ranked = RankedAccount(
                accountId: entry.id,
                kind: entry.kind,
                displayName: entry.displayName,
                plan: entry.plan,
                stale: entry.stale,
                fetchedAt: entry.fetchedAt,
                expiresAt: entry.expiresAt,
                maxUtilization: maxUtil,
                minRemainingFraction: minRemaining,
                bottleneckResource: bottleneckKey,
                bottleneckResetsAt: bottleneckResetsAt,
                resources: entry.resources
            )
            return (index, ranked)
        }

        return scored.sorted { lhs, rhs in
            let l = lhs.ranked
            let r = rhs.ranked
            if l.stale != r.stale {
                return !l.stale
            }
            let lUtil = l.maxUtilization ?? 0.0
            let rUtil = r.maxUtilization ?? 0.0
            if lUtil != rUtil {
                return lUtil < rUtil
            }
            let lReset = l.bottleneckResetsAt ?? "~"
            let rReset = r.bottleneckResetsAt ?? "~"
            if lReset != rReset {
                return lReset < rReset
            }
            return lhs.index < rhs.index
        }.map(\.ranked)
    }

    public static func renderBest(_ report: LimitsReport, format: CLIOutputFormat) -> Data {
        let ranked = rankAccounts(report)
        switch format {
        case .json:
            return encodeJSON(BestEnvelopeV1(generatedAt: report.generatedAt, ranked: ranked), pretty: false)
        case .pretty:
            return encodeJSON(BestEnvelopeV1(generatedAt: report.generatedAt, ranked: ranked), pretty: true)
        case .ndjson:
            let lines = ranked.map { String(decoding: encodeJSON($0, pretty: false), as: UTF8.self) }
            return Data(lines.joined(separator: "\n").utf8)
        case .tsv:
            var lines = ["rank\taccount_id\tkind\tdisplay_name\tplan\tstale\tmax_utilization\tmin_remaining\tbottleneck\tresets_at"]
            for (idx, item) in ranked.enumerated() {
                lines.append([
                    String(idx + 1),
                    sanitizeTSV(item.accountId),
                    sanitizeTSV(item.kind),
                    sanitizeTSV(item.displayName),
                    sanitizeTSV(item.plan ?? ""),
                    item.stale ? "true" : "false",
                    item.maxUtilization.map(formatNumber) ?? "",
                    item.minRemainingFraction.map(formatNumber) ?? "",
                    sanitizeTSV(item.bottleneckResource ?? ""),
                    item.bottleneckResetsAt ?? ""
                ].joined(separator: "\t"))
            }
            return Data(lines.joined(separator: "\n").utf8)
        case .summary:
            if ranked.isEmpty {
                return Data("No matching accounts with snapshots.".utf8)
            }
            let lines = ranked.enumerated().map { idx, item -> String in
                let utilText = item.maxUtilization.map { "\(Int(($0 * 100).rounded()))% max used" } ?? "unbounded"
                let bottleneck = item.bottleneckResource.map { " (\($0))" } ?? ""
                let freshness = item.stale ? "stale" : "fresh"
                return "#\(idx + 1) \(item.accountId) [\(item.displayName) | \(freshness)] \(utilText)\(bottleneck)"
            }
            return Data(lines.joined(separator: "\n").utf8)
        }
    }

    public static func renderSchema(version: String?, bundleIdentifier: String, pretty: Bool) -> Data {
        let payload = SchemaEnvelopeV1(
            cliVersion: version ?? "development",
            bundleIdentifier: bundleIdentifier,
            schemas: [
                "limits": limitsSchema,
                "accounts": accountsSchema,
                "best": bestSchema,
                "schema": schemaDescriptionSchema,
                "error": errorSchema
            ],
            formats: CLIOutputFormat.allCases.map(\.rawValue),
            errorFormats: CLIErrorFormat.allCases.map(\.rawValue),
            exitCodes: [
                "0": "Success",
                "2": "Invalid arguments or unknown provider",
                "3": "Stale snapshots detected (--check-fresh)",
                "4": "Nothing fetched yet or settings domain unavailable"
            ],
            options: [
                "--accounts",
                "--best",
                "--schema",
                "--format",
                "--resource",
                "--fresh-only",
                "--available-only",
                "--check-fresh",
                "--errors",
                "--bundle-id",
                "--quiet",
                "--version",
                "--help"
            ],
            providers: ProviderLimitCatalog.allSpecs.map { spec in
                SchemaEnvelopeV1.ProviderSpec(
                    kind: spec.kind,
                    displayName: spec.displayName,
                    resources: spec.resources.map(\.descriptor.key),
                    organizationResources: spec.organizationResources?.map(\.descriptor.key)
                )
            }
        )
        return encodeJSON(payload, pretty: pretty)
    }

    public static func renderError(
        code: String,
        message: String,
        exitCode: Int32,
        hint: String? = nil,
        availableKinds: [String]? = nil,
        availableAccounts: [String]? = nil,
        format: CLIErrorFormat
    ) -> Data {
        switch format {
        case .json:
            let payload = ErrorEnvelopeV1(
                code: code,
                message: message,
                exitCode: exitCode,
                hint: hint,
                availableKinds: availableKinds,
                availableAccounts: availableAccounts
            )
            return encodeJSON(payload, pretty: false)
        case .text:
            var parts = ["openusage: \(message)"]
            if let hint, !hint.isEmpty {
                parts.append(hint)
            }
            return Data(parts.joined(separator: "\n").utf8)
        }
    }

    private static func renderLimitsNDJSON(_ report: LimitsReport) -> Data {
        var lines: [String] = []
        for entry in report.providers {
            for key in entry.resourceOrder {
                guard let resource = entry.resources[key] else { continue }
                let row = NDJSONResourceRow(
                    generatedAt: report.generatedAt,
                    accountId: entry.id,
                    kind: entry.kind,
                    displayName: entry.displayName,
                    plan: entry.plan,
                    fetchedAt: entry.fetchedAt,
                    expiresAt: entry.expiresAt,
                    stale: entry.stale,
                    resource: key,
                    resourceKind: resource.kind,
                    unit: resource.unit,
                    used: resource.used,
                    available: resource.available,
                    limit: resource.limit,
                    remaining: resource.remaining,
                    utilization: resource.utilization,
                    resetsAt: resource.resetsAt,
                    windowSeconds: resource.windowSeconds,
                    resourceExpiresAt: resource.expiresAt
                )
                lines.append(String(decoding: encodeJSON(row, pretty: false), as: UTF8.self))
            }
        }
        return Data(lines.joined(separator: "\n").utf8)
    }

    private static func renderLimitsTSV(_ report: LimitsReport) -> Data {
        var lines = ["account_id\tkind\tdisplay_name\tplan\tstale\tresource\tresource_kind\tused\tavailable\tlimit\tremaining\tutilization\tunit\tresets_at"]
        for entry in report.providers {
            for key in entry.resourceOrder {
                guard let res = entry.resources[key] else { continue }
                lines.append([
                    sanitizeTSV(entry.id),
                    sanitizeTSV(entry.kind),
                    sanitizeTSV(entry.displayName),
                    sanitizeTSV(entry.plan ?? ""),
                    entry.stale ? "true" : "false",
                    sanitizeTSV(key),
                    res.kind.rawValue,
                    res.used.map(formatNumber) ?? "",
                    res.available.map(formatNumber) ?? "",
                    res.limit.map(formatNumber) ?? "",
                    res.remaining.map(formatNumber) ?? "",
                    res.utilization.map(formatNumber) ?? "",
                    sanitizeTSV(res.unit),
                    res.resetsAt ?? ""
                ].joined(separator: "\t"))
            }
        }
        return Data(lines.joined(separator: "\n").utf8)
    }

    private static func renderLimitsSummary(_ report: LimitsReport) -> Data {
        guard !report.providers.isEmpty else {
            return Data("No cached usage snapshots.".utf8)
        }
        let lines = report.providers.map { entry -> String in
            let freshness = entry.stale ? "stale" : "fresh"
            let planPart = entry.plan.map { " | \($0)" } ?? ""
            let header = "\(entry.id) [\(entry.displayName)\(planPart) | \(freshness)]"
            let metrics = entry.resourceOrder.compactMap { key -> String? in
                guard let res = entry.resources[key] else { return nil }
                return formatCompactResource(key: key, resource: res)
            }
            if metrics.isEmpty {
                return header
            }
            return "\(header) " + metrics.joined(separator: " ")
        }
        return Data(lines.joined(separator: "\n").utf8)
    }

    private static func formatCompactResource(key: String, resource: ExportedResource) -> String {
        let resetSuffix = resource.resetsAt.map { " (resets \($0))" } ?? ""
        if resource.kind == .balance, let available = resource.available {
            return "\(key)=\(formatNumber(available)) \(resource.unit)"
        }
        if resource.unit == "percent", let used = resource.used {
            let remainingPart = resource.remaining.map { ", \(formatNumber($0))% left" } ?? ""
            return "\(key)=\(formatNumber(used))%\(remainingPart)\(resetSuffix)"
        }
        if let used = resource.used, let limit = resource.limit {
            return "\(key)=\(formatNumber(used))/\(formatNumber(limit)) \(resource.unit)\(resetSuffix)"
        }
        if let used = resource.used {
            return "\(key)=\(formatNumber(used)) \(resource.unit)\(resetSuffix)"
        }
        return key
    }

    private static func formatNumber(_ value: Double) -> String {
        if value.rounded() == value && value.isFinite && abs(value) < 1e15 {
            return String(Int64(value))
        }
        return String(format: "%.4g", value)
    }

    private static func sanitizeTSV(_ text: String) -> String {
        text.replacingOccurrences(of: "\t", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
    }

    private static func encodeJSON<T: Encodable>(_ value: T, pretty: Bool) -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = pretty ? [.prettyPrinted, .sortedKeys] : [.sortedKeys]
        return (try? encoder.encode(value)) ?? Data("{}".utf8)
    }
}

private struct LimitsEnvelopeV2: Encodable {
    let schema = LimitsFormatter.limitsSchema
    let generatedAt: String
    let providers: [String: WireProvider]

    init(report: LimitsReport) {
        self.generatedAt = report.generatedAt
        var mapped: [String: WireProvider] = [:]
        mapped.reserveCapacity(report.providers.count)
        for entry in report.providers {
            mapped[entry.id] = WireProvider(
                displayName: entry.displayName,
                plan: entry.plan,
                fetchedAt: entry.fetchedAt,
                expiresAt: entry.expiresAt,
                stale: entry.stale,
                resources: entry.resources
            )
        }
        self.providers = mapped
    }

    struct WireProvider: Encodable {
        let displayName: String
        let plan: String?
        let fetchedAt: String
        let expiresAt: String
        let stale: Bool
        let resources: [String: ExportedResource]
    }
}

private struct AccountsEnvelopeV1: Encodable {
    let schema = LimitsFormatter.accountsSchema
    let generatedAt: String
    let accounts: [WireAccount]

    init(report: LimitsReport) {
        self.generatedAt = report.generatedAt
        self.accounts = report.accounts.map(WireAccount.init)
    }

    struct WireAccount: Encodable {
        let id: String
        let kind: String
        let displayName: String
        let hasSnapshot: Bool
        let plan: String?
        let fetchedAt: String?
        let expiresAt: String?
        let stale: Bool?

        init(account: ExportedAccountSummary) {
            self.id = account.id
            self.kind = account.kind
            self.displayName = account.displayName
            self.hasSnapshot = account.hasSnapshot
            self.plan = account.plan
            self.fetchedAt = account.fetchedAt
            self.expiresAt = account.expiresAt
            self.stale = account.stale
        }
    }
}

private struct BestEnvelopeV1: Encodable {
    let schema = LimitsFormatter.bestSchema
    let generatedAt: String
    let best: RankedAccount?
    let ranked: [RankedAccount]

    init(generatedAt: String, ranked: [RankedAccount]) {
        self.generatedAt = generatedAt
        self.best = ranked.first
        self.ranked = ranked
    }
}

private struct SchemaEnvelopeV1: Encodable {
    let schema = LimitsFormatter.schemaDescriptionSchema
    let cliVersion: String
    let bundleIdentifier: String
    let schemas: [String: String]
    let formats: [String]
    let errorFormats: [String]
    let exitCodes: [String: String]
    let options: [String]
    let providers: [ProviderSpec]

    struct ProviderSpec: Encodable {
        let kind: String
        let displayName: String
        let resources: [String]
        let organizationResources: [String]?
    }
}

private struct ErrorEnvelopeV1: Encodable {
    let schema = LimitsFormatter.errorSchema
    let code: String
    let message: String
    let exitCode: Int32
    let hint: String?
    let availableKinds: [String]?
    let availableAccounts: [String]?
}

private struct NDJSONResourceRow: Encodable {
    let generatedAt: String
    let accountId: String
    let kind: String
    let displayName: String
    let plan: String?
    let fetchedAt: String
    let expiresAt: String
    let stale: Bool
    let resource: String
    let resourceKind: LimitResourceDescriptor.Kind
    let unit: String
    let used: Double?
    let available: Double?
    let limit: Double?
    let remaining: Double?
    let utilization: Double?
    let resetsAt: String?
    let windowSeconds: Double?
    let resourceExpiresAt: [String]?
}
