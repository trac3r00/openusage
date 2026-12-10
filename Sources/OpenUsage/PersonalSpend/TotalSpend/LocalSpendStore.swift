import Foundation
import Observation

/// This Mac's local-log usage for the Total Spend card. Scans run off the main actor, reuse the
/// scanners' incremental parse caches, and start with the app's normal refresh cycle.
@MainActor
@Observable
final class LocalSpendStore {
    private(set) var scans: [ProviderKind: LogUsageScan] = [:]
    private(set) var pricing: ModelPricing = .empty
    private(set) var lastScannedDayKey: String?

    @ObservationIgnored private var scanTask: Task<Void, Never>?
    @ObservationIgnored private var pendingKinds: Set<ProviderKind>?
    @ObservationIgnored private let scanner = LocalSpendScanner()
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let readsLocalLogs: Bool

    init(defaults: UserDefaults = .standard, readsLocalLogs: Bool = !AppNotifications.isRunningUnderTests) {
        self.defaults = defaults
        self.readsLocalLogs = readsLocalLogs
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
        let kinds = accountKinds.intersection(TotalSpendAggregator.localLogKinds)
        guard readsLocalLogs, TotalSpendSetting.isEnabled(in: defaults), !kinds.isEmpty else {
            if !scans.isEmpty { scans = [:] }
            return
        }
        let scanner = scanner
        let startedAt = Date()
        scanTask = Task { [weak self] in
            let (result, pricing) = await scanner.scan(kinds, now: startedAt)
            guard let self else { return }
            self.scanTask = nil
            guard TotalSpendSetting.isEnabled(in: self.defaults) else {
                self.pendingKinds = nil
                if !self.scans.isEmpty { self.scans = [:] }
                return
            }
            self.pricing = pricing
            self.scans = result
            self.lastScannedDayKey = DailyUsageAccumulator.dayKey(from: startedAt)
            if let pending = self.pendingKinds {
                self.pendingKinds = nil
                self.refresh(accountKinds: pending)
            }
        }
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
