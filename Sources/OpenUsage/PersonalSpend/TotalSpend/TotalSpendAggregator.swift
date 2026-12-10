import Foundation

struct TotalSpendAccount: Sendable {
    let id: String
    let kind: ProviderKind
    let label: String
    let snapshot: ProviderSnapshot?

    init(id: String? = nil, kind: ProviderKind, label: String = "", snapshot: ProviderSnapshot?) {
        self.id = id ?? snapshot?.providerID ?? kind.rawValue
        self.kind = kind
        self.label = label
        self.snapshot = snapshot
    }
}

/// Builds the Total Spend card's slices.
///
/// - Claude, Codex, Grok and OpenCode use this Mac's local logs, priced locally (estimated). The logs
///   belong to the Mac, not to an account, so a provider gets one slice however many accounts it has.
/// - Every other provider gets one slice per account, from what that account's API reported for the
///   period (not estimated). A provider with several accounts names each slice after its account.
/// - Codex reports tokens too. When a local estimate exists for the period it wins and the reported
///   figure is dropped, because both count the same requests and adding them would double count.
enum TotalSpendAggregator {
    static let localLogKinds: Set<ProviderKind> = [.claude, .codex, .grok, .opencodeGo, .antigravity]

    static func total(
        for period: TotalSpendPeriod,
        accounts: [TotalSpendAccount],
        localScans: [ProviderKind: LogUsageScan],
        now: Date,
        calendar: Calendar = .current,
        pricing: ModelPricing = .empty,
        localSliceLabel: String = "This Mac",
        includeUnlinkedLocalScans: Bool = false
    ) -> TotalSpend {
        var kinds: [ProviderKind] = []
        var accountsByKind: [ProviderKind: [TotalSpendAccount]] = [:]
        for account in accounts {
            if accountsByKind[account.kind] == nil { kinds.append(account.kind) }
            accountsByKind[account.kind, default: []].append(account)
        }
        if includeUnlinkedLocalScans {
            for kind in ProviderKind.allCases where localLogKinds.contains(kind) && localScans[kind] != nil && accountsByKind[kind] == nil {
                kinds.append(kind)
            }
        }
        let todayKey = DailyUsageAccumulator.dayKey(from: now, calendar: calendar)
        var cachedPeriodDayKeys: Set<String>?
        let resolvedDayKeys: () -> Set<String> = {
            if let cachedPeriodDayKeys { return cachedPeriodDayKeys }
            let computed = Self.dayKeys(for: period, now: now, calendar: calendar)
            cachedPeriodDayKeys = computed
            return computed
        }
        let claudeLocallyPresent = accountsByKind[.claude] != nil && localScans[.claude].flatMap {
            localSlice(kind: .claude, scan: $0, period: period, todayKey: todayKey, dayKeys: resolvedDayKeys)
        } != nil

        let slices = kinds.flatMap { kind -> [TotalSpendSlice] in
            let kindAccounts = accountsByKind[kind] ?? []
            let named = kindAccounts.count > 1
            if localLogKinds.contains(kind), let scan = localScans[kind],
               let local = localSlice(kind: kind, scan: scan, period: period, todayKey: todayKey, dayKeys: resolvedDayKeys) {
                return [local.labeled(named ? localSliceLabel : nil)]
            }
            let claudeCodeCountedLocally = kind == .anthropicAPI && claudeLocallyPresent
            return kindAccounts.compactMap { account in
                let breakdowns = account.snapshot?.usageBreakdowns ?? [:]
                guard let breakdown = breakdowns[ReportedSpendBreakdowns.key(for: period)],
                      breakdown.archivedTitle(at: now) == nil
                else { return nil }
                let excluded = claudeCodeCountedLocally
                    ? breakdowns[ReportedSpendBreakdowns.key(for: period, part: ReportedSpendBreakdowns.claudeCode)] : nil
                let spenders = breakdowns[ReportedSpendBreakdowns.key(for: period, part: ReportedSpendBreakdowns.apiKeys)]
                return reportedSlice(kind: kind, breakdowns: [breakdown], excluding: excluded, spenders: spenders,
                                     dropsClaudeCodeSpender: excluded != nil, pricing: pricing)
                    .map { $0.identified(account.id, label: named ? account.label : nil) }
            }
        }
        return TotalSpend(period: period, slices: slices)
    }

    private static func dayKeys(for period: TotalSpendPeriod, now: Date, calendar: Calendar) -> Set<String> {
        guard let offsets = period.window.dayOffsets else { return [] }
        return DailyUsageAccumulator.dayKeys(offsets: offsets, now: now, calendar: calendar)
    }

    private final class LocalSliceCache: @unchecked Sendable {
        static let shared = LocalSliceCache()
        private struct Key: Hashable {
            let kind: ProviderKind
            let scanToken: UUID
            let period: TotalSpendPeriod
            let todayKey: String
        }
        private let lock = NSLock()
        private var entries: [Key: TotalSpendSlice?] = [:]

        func value(
            kind: ProviderKind, scanToken: UUID, period: TotalSpendPeriod, todayKey: String,
            compute: () -> TotalSpendSlice?
        ) -> TotalSpendSlice? {
            let key = Key(kind: kind, scanToken: scanToken, period: period, todayKey: todayKey)
            lock.lock()
            if let hit = entries[key] {
                lock.unlock()
                return hit
            }
            lock.unlock()
            let computed = compute()
            lock.lock()
            if entries.count > 128 { entries.removeAll(keepingCapacity: true) }
            entries[key] = computed
            lock.unlock()
            return computed
        }
    }

    static func localSlice(
        kind: ProviderKind, scan: LogUsageScan, period: TotalSpendPeriod, now: Date, calendar: Calendar
    ) -> TotalSpendSlice? {
        let todayKey = DailyUsageAccumulator.dayKey(from: now, calendar: calendar)
        return LocalSliceCache.shared.value(kind: kind, scanToken: scan.cacheToken, period: period, todayKey: todayKey) {
            localSliceUncached(kind: kind, scan: scan, dayKeys: dayKeys(for: period, now: now, calendar: calendar))
        }
    }

    private static func localSlice(
        kind: ProviderKind, scan: LogUsageScan, period: TotalSpendPeriod, todayKey: String, dayKeys: () -> Set<String>
    ) -> TotalSpendSlice? {
        LocalSliceCache.shared.value(kind: kind, scanToken: scan.cacheToken, period: period, todayKey: todayKey) {
            localSliceUncached(kind: kind, scan: scan, dayKeys: dayKeys())
        }
    }

    private static func localSliceUncached(
        kind: ProviderKind, scan: LogUsageScan, dayKeys: Set<String>
    ) -> TotalSpendSlice? {
        guard !dayKeys.isEmpty else { return nil }
        var dollars = 0.0
        var tokens = 0
        for day in scan.series.daily where dayKeys.contains(day.date) {
            if let cost = day.costUSD, cost.isFinite, cost > 0 { dollars += cost }
            if day.totalTokens > 0 { tokens += day.totalTokens }
        }
        guard dollars > 0 || tokens > 0 else { return nil }

        var models = ModelMerger()
        for day in scan.modelUsage?.daily ?? [] where dayKeys.contains(day.date) {
            for model in day.models {
                let safeDollars = model.costUSD.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
                models.add(TotalSpendModel(name: model.model, dollars: safeDollars, tokens: Double(max(model.totalTokens, 0))))
            }
        }
        return TotalSpendSlice(id: "\(kind.rawValue).local", kind: kind, amountUSD: dollars, tokenCount: Double(tokens),
                               estimated: true, models: models.result)
    }

    static func reportedSlice(
        kind: ProviderKind, breakdowns: [UsageBreakdown], excluding excluded: UsageBreakdown? = nil,
        spenders: UsageBreakdown? = nil, dropsClaudeCodeSpender: Bool = false,
        pricing: ModelPricing = .empty
    ) -> TotalSpendSlice? {
        var dollars = 0.0
        var tokens = 0.0
        var estimated = false
        var models = ModelMerger()
        for breakdown in breakdowns {
            dollars += amount(breakdown)
            tokens += max(breakdown.totals[.tokens] ?? 0, 0)
            models.addRanked(breakdown)
        }
        if let excluded {
            dollars = max(dollars - amount(excluded), 0)
            tokens = max(tokens - max(excluded.totals[.tokens] ?? 0, 0), 0)
            models.subtractRanked(excluded)
        }
        if kind == .cursor, dollars == 0, tokens > 0 {
            let imputed = Self.imputeCursorModels(models.result, breakdowns: breakdowns, pricing: pricing)
            if imputed.dollars > 0 {
                dollars = imputed.dollars
                estimated = true
                models = imputed.models
            }
        }
        guard dollars > 0 || tokens > 0 else { return nil }
        var keys = ModelMerger()
        if let spenders { keys.addRanked(spenders) }
        let keyResult = keys.result.filter { !(dropsClaudeCodeSpender && $0.name == AnthropicAPIUsageMapper.claudeCodeName) }
        return TotalSpendSlice(kind: kind, amountUSD: dollars, tokenCount: tokens, estimated: estimated,
                               models: models.result, spenders: keyResult)
    }

    private static func imputeCursorModels(
        _ existing: [TotalSpendModel], breakdowns: [UsageBreakdown], pricing: ModelPricing
    ) -> (dollars: Double, models: ModelMerger) {
        let totalTokens = breakdowns.reduce(0) { $0 + max($1.totals[.tokens] ?? 0, 0) }
        let totalInput = breakdowns.reduce(0) { $0 + max($1.totals[.inputTokens] ?? 0, 0) }
        let totalCacheRead = breakdowns.reduce(0) { $0 + max($1.totals[.cacheReadTokens] ?? 0, 0) }
        let totalCacheWrite = breakdowns.reduce(0) { $0 + max($1.totals[.cacheWriteTokens] ?? 0, 0) }
        let totalOutput = breakdowns.reduce(0) { $0 + max($1.totals[.outputTokens] ?? 0, 0) }

        var remerged = ModelMerger()
        var totalImputed = 0.0
        for model in existing {
            let modelTokens = model.tokens ?? 0
            let family = pricing.familyName(for: model.name, stripping: ["-fast"])
            if modelTokens > 0, totalTokens > 0, let rates = pricing.resolve(model: model.name) {
                let share = modelTokens / totalTokens
                let breakdownTokens = TokenBreakdown(
                    input: Int((totalInput * share).rounded()),
                    cacheWrite5m: Int((totalCacheWrite * share).rounded()),
                    cacheRead: Int((totalCacheRead * share).rounded()),
                    output: Int((totalOutput * share).rounded())
                )
                let cost = (rates.costDollars(for: breakdownTokens, applyLongContextRates: false) * 100).rounded() / 100
                totalImputed += cost
                remerged.add(TotalSpendModel(name: family, dollars: cost, tokens: modelTokens))
            } else {
                remerged.add(TotalSpendModel(name: family, dollars: model.dollars, tokens: model.tokens))
            }
        }
        return (totalImputed, remerged)
    }

    private static func amount(_ breakdown: UsageBreakdown) -> Double {
        max(breakdown.totals[.spend] ?? breakdown.totals[.usageValue] ?? 0, 0)
    }

    /// Adds models up by name. A reported breakdown lists a model under both its cost and its token
    /// ranking, so `once` keeps one copy per source; "Other" lumps unnamed models and never ranks.
    private struct ModelMerger {
        private var merged: [String: TotalSpendModel] = [:]
        private var order: [String] = []
        private var seenInSource: Set<String> = []

        var result: [TotalSpendModel] { order.compactMap { merged[$0] } }

        mutating func add(_ model: TotalSpendModel, once: Bool = false) {
            guard model.name != UsageBreakdownOther.name, !model.name.isEmpty else { return }
            if once, !seenInSource.insert(model.name).inserted { return }
            let cleanDollars = model.dollars.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
            let cleanTokens = model.tokens.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
            guard var existing = merged[model.name] else {
                merged[model.name] = TotalSpendModel(name: model.name, dollars: cleanDollars, tokens: cleanTokens)
                order.append(model.name)
                return
            }
            existing.dollars = Self.sum(existing.dollars, cleanDollars)
            existing.tokens = Self.sum(existing.tokens, cleanTokens)
            merged[model.name] = existing
        }

        mutating func finishSource() { seenInSource = [] }

        /// A reported breakdown lists each model under both its cost and its token ranking.
        mutating func addRanked(_ breakdown: UsageBreakdown) {
            for model in breakdown.models(by: .cost) + breakdown.models(by: .tokens) {
                add(TotalSpendModel(name: model.name, dollars: model.dollars, tokens: model.tokens), once: true)
            }
            finishSource()
        }

        /// Takes another breakdown's models back out, dropping any left with nothing.
        mutating func subtractRanked(_ breakdown: UsageBreakdown) {
            var removed = ModelMerger()
            removed.addRanked(breakdown)
            for model in removed.result {
                guard var existing = merged[model.name] else { continue }
                existing.dollars = existing.dollars.map { max($0 - (model.dollars ?? 0), 0) }
                existing.tokens = existing.tokens.map { max($0 - (model.tokens ?? 0), 0) }
                if (existing.dollars ?? 0) <= 0, (existing.tokens ?? 0) <= 0 {
                    merged[model.name] = nil
                    order.removeAll { $0 == model.name }
                } else {
                    merged[model.name] = existing
                }
            }
        }

        private static func sum(_ lhs: Double?, _ rhs: Double?) -> Double? {
            guard lhs != nil || rhs != nil else { return nil }
            return (lhs ?? 0) + (rhs ?? 0)
        }
    }
}

private enum UsageBreakdownOther {
    static let name = "Other"
}

/// Keeps each account's reported totals for the Total Spend periods with its snapshot, so the card
/// can read Today / Yesterday / 30 Days for providers whose own rows show other windows.
enum ReportedSpendBreakdowns {
    /// Anthropic API's Claude Code rows alone.
    static let claudeCode = "claudeCode"
    /// Anthropic API's spend by API key, with key names in place of model names.
    static let apiKeys = "apiKeys"

    static func key(for period: TotalSpendPeriod, part: String? = nil) -> String {
        "personalSpend.\(period.rawValue)" + (part.map { ".\($0)" } ?? "")
    }

    static func append(to snapshot: inout ProviderSnapshot, in history: UsageHistory?, parts: [String: UsageHistory] = [:]) {
        guard let history else { return }
        var breakdowns = snapshot.usageBreakdowns ?? [:]
        for period in TotalSpendPeriod.allCases {
            breakdowns[key(for: period)] = UsageBreakdown(period.window, in: history)
            for (part, partHistory) in parts {
                breakdowns[key(for: period, part: part)] = UsageBreakdown(period.window, in: partHistory)
            }
        }
        snapshot.usageBreakdowns = breakdowns
    }
}
