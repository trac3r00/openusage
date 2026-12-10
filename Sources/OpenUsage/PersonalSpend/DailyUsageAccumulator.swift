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

    private final class DayKeyFastCache: @unchecked Sendable {
        static let shared = DayKeyFastCache()
        private let lock = NSLock()
        private var cachedTZ: TimeZone?
        private var tzOffset: Int64 = 0
        private var tzValidFrom: TimeInterval = .infinity
        private var tzValidUntil: TimeInterval = -.infinity
        private var dayStrings: [Int64: String] = [:]

        func dayIndex(for date: Date, timeZone: TimeZone) -> Int64 {
            let epoch = date.timeIntervalSince1970
            lock.lock()
            if cachedTZ == timeZone && epoch >= tzValidFrom && epoch < tzValidUntil {
                let offset = tzOffset
                lock.unlock()
                let localSeconds = Int64(floor(epoch)) + offset
                return localSeconds >= 0 ? localSeconds / 86_400 : (localSeconds - 86_399) / 86_400
            }
            lock.unlock()

            let resolvedOffset = Int64(timeZone.secondsFromGMT(for: date))
            let nextTransition = timeZone.nextDaylightSavingTimeTransition(after: date)?.timeIntervalSince1970 ?? .infinity
            let windowStart = epoch - 86_400 * 35
            let prevTransition = timeZone.nextDaylightSavingTimeTransition(after: Date(timeIntervalSince1970: windowStart))?.timeIntervalSince1970
            let safeStart: TimeInterval = if let prevTransition, prevTransition <= epoch { prevTransition } else { windowStart }

            lock.lock()
            cachedTZ = timeZone
            tzOffset = resolvedOffset
            tzValidFrom = safeStart
            tzValidUntil = nextTransition
            lock.unlock()

            let localSeconds = Int64(floor(epoch)) + resolvedOffset
            return localSeconds >= 0 ? localSeconds / 86_400 : (localSeconds - 86_399) / 86_400
        }

        func key(forDayIndex dayIndex: Int64) -> String? {
            lock.lock()
            if let cached = dayStrings[dayIndex] {
                lock.unlock()
                return cached
            }
            lock.unlock()
            guard let formatted = formatDayIndex(dayIndex) else { return nil }
            lock.lock()
            if dayStrings.count > 4096 { dayStrings.removeAll(keepingCapacity: true) }
            dayStrings[dayIndex] = formatted
            lock.unlock()
            return formatted
        }

        func key(for date: Date, timeZone: TimeZone) -> String? {
            let epoch = date.timeIntervalSince1970
            lock.lock()
            if cachedTZ == timeZone && epoch >= tzValidFrom && epoch < tzValidUntil {
                let localSeconds = Int64(floor(epoch)) + tzOffset
                let dayIndex = localSeconds >= 0 ? localSeconds / 86_400 : (localSeconds - 86_399) / 86_400
                if let cached = dayStrings[dayIndex] {
                    lock.unlock()
                    return cached
                }
                let formatted = formatDayIndex(dayIndex)
                if let formatted {
                    if dayStrings.count > 4096 { dayStrings.removeAll(keepingCapacity: true) }
                    dayStrings[dayIndex] = formatted
                }
                lock.unlock()
                return formatted
            }
            lock.unlock()
            return key(forDayIndex: dayIndex(for: date, timeZone: timeZone))
        }

        private func formatDayIndex(_ dayIndex: Int64) -> String? {
            let z = dayIndex + 719_468
            let era = (z >= 0 ? z : z - 146_096) / 146_097
            let doe = z - era * 146_097
            let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365
            let yBase = yoe + era * 400
            let doy = doe - (365 * yoe + yoe / 4 - yoe / 100)
            let mp = (5 * doy + 2) / 153
            let d = Int(doy - (153 * mp + 2) / 5 + 1)
            let m = Int(mp < 10 ? mp + 3 : mp - 9)
            let y = Int(yBase + (m <= 2 ? 1 : 0))
            guard y >= 0 && y <= 9999 else { return nil }
            let bytes: [UInt8] = [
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
    }

    static func dayKeys(offsets: ClosedRange<Int>, now: Date, calendar: Calendar = .current) -> Set<String> {
        if calendar.identifier == .gregorian {
            let todayIndex = DayKeyFastCache.shared.dayIndex(for: now, timeZone: calendar.timeZone)
            var keys: Set<String> = []
            keys.reserveCapacity(offsets.count)
            for offset in offsets {
                if let key = DayKeyFastCache.shared.key(forDayIndex: todayIndex - Int64(offset)) {
                    keys.insert(key)
                }
            }
            return keys
        }
        return Set(UsageHistory.dayStarts(offsets, now: now, calendar: calendar)
            .map { dayKey(from: $0, calendar: calendar) })
    }

    static func dayKey(from date: Date, calendar: Calendar = .current) -> String {
        if calendar.identifier == .gregorian, let fast = DayKeyFastCache.shared.key(for: date, timeZone: calendar.timeZone) {
            return fast
        }
        let components = calendar.dateComponents([.year, .month, .day], from: date)
        let y = max(0, min(9999, components.year ?? 0))
        let m = max(0, min(99, components.month ?? 0))
        let d = max(0, min(99, components.day ?? 0))
        let bytes: [UInt8] = [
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

