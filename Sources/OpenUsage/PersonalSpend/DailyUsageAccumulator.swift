import Foundation

/// Accumulates priced per-day usage — tokens, cost, and the per-model breakdown — then assembles a
/// `LogUsageScan`. Shared by the log scanners (Claude, Codex, Grok) so the "accumulate then assemble"
/// tail lives in one place instead of a byte-identical copy per provider; each scanner keeps only its
/// format-specific parse/pricing loop.
///
/// Days are keyed by the shared local-calendar `dayKey`, matching `SpendTileMapper`'s Today / Yesterday
/// lookup — the day-key contract is one function, not five copies (drift here is the class of bug behind
/// the ccusage false-zero fix). Only priced rows are added (every scanner skips unpriceable rows before
/// counting), so every counted day carries a real cost; unpriceable models are tracked separately for
/// the tile's warning triangle.
struct DailyUsageAccumulator {
    private var tokensByDay: [String: Int] = [:]
    private var costByDay: [String: Double] = [:]
    private var unknownModelsByDay: [String: Set<String>] = [:]
    private var modelsByDay: [String: [String: ModelAccumulator]] = [:]
    private var fallbackPricingModelsByDay: [String: Set<String>] = [:]

    static func dayKey(from date: Date, calendar: Calendar = .current) -> String {
        let components = calendar.dateComponents([.year, .month, .day], from: date)
        let y = max(0, min(9999, components.year ?? 0))
        let m = max(0, min(99, components.month ?? 0))
        let d = max(0, min(99, components.day ?? 0))
        var bytes: [UInt8] = [
            UInt8(48 + (y / 1000) % 10),
            UInt8(48 + (y / 100) % 10),
            UInt8(48 + (y / 10) % 10),
            UInt8(48 + y % 10),
            45,
            UInt8(48 + m / 10),
            UInt8(48 + m % 10),
            45,
            UInt8(48 + d / 10),
            UInt8(48 + d % 10)
        ]
        return String(decoding: bytes, as: UTF8.self)
    }

    mutating func add(day: String, tokens: Int, cost: Double, model: String, fallbackPricingModel: String? = nil) {
        guard !day.isEmpty, cost.isFinite, cost >= 0, tokens >= 0 else { return }
        tokensByDay[day, default: 0] += tokens
        costByDay[day, default: 0] += cost
        modelsByDay[day, default: [:]][model, default: ModelAccumulator()].add(tokens: tokens, costUSD: cost)
        if let fallbackPricingModel { fallbackPricingModelsByDay[day, default: []].insert(fallbackPricingModel) }
    }

    /// Merge already-built scans (a provider's native log scan plus its pi slice) into one, by replaying
    /// each scan's per-model daily usage through a fresh accumulator so the combined `series`,
    /// `modelUsage`, and unknown-model set stay consistent. Every input must be accumulator-built (its
    /// `series` derived from the same per-model maps), which the native and pi scanners guarantee. Nil
    /// inputs are skipped; returns nil when they are all nil (the provider then folds in nothing).
    static func merged(_ scans: [LogUsageScan?]) -> LogUsageScan? {
        let present = scans.compactMap { $0 }
        guard !present.isEmpty else { return nil }
        var accumulator = DailyUsageAccumulator()
        for scan in present {
            for (day, models) in scan.fallbackPricingModelsByDay ?? [:] {
                accumulator.fallbackPricingModelsByDay[day, default: []].formUnion(models)
            }
            var modelDays: Set<String> = []
            for day in scan.modelUsage?.daily ?? [] {
                for model in day.models {
                    guard let cost = model.costUSD, cost.isFinite, cost >= 0, model.totalTokens >= 0 else { continue }
                    modelDays.insert(day.date)
                    accumulator.add(day: day.date, tokens: model.totalTokens, cost: cost, model: model.model)
                }
            }
            for day in scan.series.daily where !modelDays.contains(day.date) {
                guard let cost = day.costUSD, cost.isFinite, cost >= 0, day.totalTokens >= 0 else { continue }
                accumulator.add(day: day.date, tokens: day.totalTokens, cost: cost, model: ModelUsageEntry.unattributedModelName)
            }
            for (day, models) in scan.unknownModelsByDay {
                for model in models {
                    accumulator.addUnknownModel(day: day, model: model)
                }
            }
        }
        return accumulator.build()
    }

    /// Note a model with no known price that carried tokens. The warning remains even when an
    /// explicitly selected reference lets the caller include a fallback estimate in the totals.
    mutating func addUnknownModel(day: String, model: String) {
        unknownModelsByDay[day, default: []].insert(model)
    }

    /// Assemble the scan: per-day tokens/cost (days sorted newest-first), the per-day model breakdown,
    /// and the unknown-model set. Every counted day is priced, so its `costUSD` is always the real total.
    func build() -> LogUsageScan {
        let days = tokensByDay.keys.sorted(by: >).map { day in
            DailyUsageEntry(date: day, totalTokens: tokensByDay[day] ?? 0, costUSD: costByDay[day] ?? 0)
        }
        let modelUsage = ModelUsageSeries(daily: modelsByDay.keys.sorted(by: >).map { day in
            DailyModelUsageEntry(
                date: day,
                models: modelsByDay[day, default: [:]].map { model, accumulator in accumulator.entry(model: model) }
            )
        })
        return LogUsageScan(
            series: DailyUsageSeries(daily: days),
            modelUsage: modelUsage,
            unknownModelsByDay: unknownModelsByDay,
            fallbackPricingModelsByDay: fallbackPricingModelsByDay.isEmpty ? nil : fallbackPricingModelsByDay
        )
    }

    private struct ModelAccumulator {
        var tokens = 0
        var costUSD: Double?

        mutating func add(tokens: Int, costUSD: Double?) {
            self.tokens += tokens
            if let costUSD {
                self.costUSD = (self.costUSD ?? 0) + costUSD
            }
        }

        func entry(model: String) -> ModelUsageEntry {
            ModelUsageEntry(model: model, totalTokens: tokens, costUSD: costUSD)
        }
    }
}

