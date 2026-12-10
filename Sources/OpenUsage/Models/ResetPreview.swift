import Foundation

/// The reset the pointer rests on, so the limits it would refill draw how far their bars would drop.
struct ResetPreview: Equatable {
    enum Scope: Equatable {
        /// The limits a banked reset names, by their line labels ("Weekly", "Fable").
        case windows(Set<String>)
        /// A banked reset that doesn't say which limits it refills: every time-windowed limit.
        case everyWindowed
        /// One limit's own scheduled reset.
        case line(String)
    }

    let accountID: String
    let scope: Scope

    /// Fable models can use at most half of Claude's weekly limit, so the Fable row reads Fable's use
    /// against that half: a full Fable row is half the Weekly row.
    static let fableShareOfWeekly = 0.5

    private static let session = ClaudeResetWindow.session.title
    private static let weekly = ClaudeResetWindow.weekly.title
    private static let fable = ClaudeResetWindow.fable.title

    /// `windowTitle` lists a reset's windows as "Session, Weekly"; nil when the provider named none.
    static func scope(windowTitle: String?) -> Scope {
        windowTitle.map { .windows(Set($0.components(separatedBy: ", "))) } ?? .everyWindowed
    }

    /// What each limit the reset touches reads once it lands, by line label, in the limit's own units.
    static func usedAfter(_ scope: Scope, lines: [MetricLine]) -> [String: Double] {
        var limits: [String: (used: Double, limit: Double, isWindowed: Bool)] = [:]
        for line in lines {
            guard case .progress(let label, let used, let limit, _, _, let period) = line,
                  used.isFinite, limit.isFinite, limit > 0, limits[label] == nil
            else { continue }
            limits[label] = (used, limit, period != nil)
        }
        var after: [String: Double] = [:]
        switch scope {
        case .line(let label):
            if limits[label] != nil { after[label] = 0 }
        case .everyWindowed:
            for (label, limit) in limits where limit.isWindowed { after[label] = 0 }
        case .windows(let names) where names == [fable]:
            // A Fable reset gives back only Fable's part of the weekly limit, and refills a five-hour
            // limit on plans that still have one.
            if let fableLimit = limits[fable] {
                after[fable] = 0
                if let weeklyLimit = limits[weekly] {
                    let fablePart = min(max(fableLimit.used / fableLimit.limit, 0), 1) * fableShareOfWeekly * weeklyLimit.limit
                    after[weekly] = max(0, weeklyLimit.used - fablePart)
                }
            }
            if limits[session] != nil { after[session] = 0 }
        case .windows(let names):
            for name in names where limits[name] != nil { after[name] = 0 }
            // Fable's use is part of the weekly limit, so refilling Weekly refills Fable too.
            if names.contains(weekly), limits[fable] != nil { after[fable] = 0 }
        }
        return after
    }
}

extension WidgetData {
    /// Where the bar sits once `used` drops to `usedAfter`, measured the way it fills. Nil for a reading
    /// with no bar.
    func fill(afterUsed usedAfter: Double) -> Double? {
        guard hasData, isBounded, let limit, limit > 0 else { return nil }
        let used = min(max(usedAfter, 0), limit)
        return displayMode == .remaining ? (limit - used) / limit : used / limit
    }

    /// The row's reading once `used` drops to `usedAfter`, written the way the row writes it. Nil for a
    /// reading with no bar or one the provider words itself.
    func previewValueText(afterUsed usedAfter: Double) -> String? {
        guard hasData, isBounded, valueTextOverride == nil, values.isEmpty, let limit, limit > 0 else { return nil }
        let used = min(max(usedAfter, 0), limit)
        return MetricFormatter.number(displayMode == .remaining ? limit - used : used, kind: kind, style: .row,
                                      currencyCode: currencyCode)
    }
}
