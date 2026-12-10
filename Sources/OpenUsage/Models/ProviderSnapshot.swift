import Foundation

struct ProviderSnapshot: Hashable, Sendable, Codable {
    let providerID: String
    let displayName: String
    var plan: String?
    var lines: [MetricLine]
    /// Range details read with these lines, keyed by descriptor key. Older snapshots carry only lines.
    var usageBreakdowns: [String: UsageBreakdown]?
    /// Row titles this reading renames, keyed by line label. Older snapshots carry none.
    var lineTitles: [String: String]?
    /// The resets the Limit Resets popover lists, so a relaunch keeps their kinds and windows until the
    /// next grants read. Older snapshots carry none.
    var resetCredits: [ResetCredit]?
    var notice: String?
    var refreshedAt: Date

    init(
        providerID: String,
        displayName: String,
        plan: String? = nil,
        lines: [MetricLine],
        notice: String? = nil,
        refreshedAt: Date = Date()
    ) {
        self.providerID = providerID
        self.displayName = displayName
        self.plan = plan
        self.lines = lines
        self.notice = notice
        self.refreshedAt = refreshedAt
    }

    func line(label: String) -> MetricLine? {
        lines.first { $0.label == label }
    }

    var staleAt: Date { refreshedAt.addingTimeInterval(RefreshSetting.stalenessThreshold) }

    func isStale(at date: Date) -> Bool { date >= staleAt }

    init(provider: Provider, plan: String?, lines: [MetricLine], notice: String? = nil, refreshedAt: Date = Date()) {
        self.init(providerID: provider.id, displayName: provider.displayName, plan: plan, lines: lines, notice: notice,
                  refreshedAt: refreshedAt)
    }
}

struct RefreshFailure: Error, Hashable, Sendable {
    enum Kind: Hashable, Sendable {
        case rateLimited(retryAfter: TimeInterval?)
        case unreachable
        case refused
    }

    var message: String
    var kind: Kind
    /// The provider refused the sign-in itself, so only signing in again brings the account back.
    var needsSignIn = false
}

extension RefreshFailure {
    init(error: Error) {
        let kind: Kind = switch error {
        case ProviderError.rateLimited(let retryAfter): .rateLimited(retryAfter: retryAfter)
        case is URLError, ProviderError.connectionFailed, ProviderError.unreachable: .unreachable
        default: .refused
        }
        let needsSignIn = if case ProviderError.signInExpired = error { true } else { false }
        self.init(message: error.localizedDescription, kind: kind, needsSignIn: needsSignIn)
    }
}
