import Foundation

extension RateLimitResetsDetail {
    enum Content: Equatable {
        case timeline([Entry])
        case unknownExpiries(count: Int)
        case empty

        var entries: [Entry] {
            if case .timeline(let entries) = self { entries } else { [] }
        }
    }

    nonisolated static func content(count: Int, expiries: [Date], now: Date = Date()) -> Content {
        let entries = entries(from: expiries, now: now)
        if !entries.isEmpty { return .timeline(entries) }
        if count > 0 { return .unknownExpiries(count: count) }
        return .empty
    }

    nonisolated static func content(credits: [ResetCredit], now: Date = Date()) -> Content {
        let entries = entries(from: credits, now: now)
        return entries.isEmpty ? .empty : .timeline(entries)
    }

    /// The expiries still on the timeline once `claimed` resets have been used: one occurrence of a
    /// date per claim, since a login that repeats one expiry per reset left shares it between nodes.
    nonisolated static func visibleExpiries(_ expiries: [Date], claimed: [Date: Int]) -> [Date] {
        var remaining = claimed
        return expiries.filter { date in
            guard let left = remaining[date], left > 0 else { return true }
            remaining[date] = left - 1
            return false
        }
    }

    struct Entry: Identifiable, Equatable {
        let id: Int
        let number: Int
        let date: Date
        let key: Key
        let severity: WidgetData.MeterSeverity
        let time: String
        let countdown: String?
        let windowTitle: String?
        let isClaimable: Bool

        struct Key: Hashable {
            let date: Date
            let ordinal: Int
            /// The exact record a window entry claims; nil on the flat timeline, which claims by date.
            var reset: ZAIReset?
            /// The section a grouped credit sits in, so equal dates in two sections stay apart.
            var group: String?
        }

        var accessibilityLabel: String {
            let window = windowTitle.map { "\($0), " } ?? ""
            return "Reset \(number), \(window)\(time)" + (countdown.map { ", expires in \($0)" } ?? "")
        }
    }

    struct Window: Equatable {
        let window: ZAIResetWindow
        let entries: [Entry]
    }

    struct CreditSection: Equatable {
        let title: String
        let entries: [Entry]
    }

    /// Credits that name their kind, one timeline per kind, the kind expiring soonest first. Empty when
    /// no credit names one, so they stay on a single timeline.
    nonisolated static func sections(credits: [ResetCredit], now: Date = Date()) -> [CreditSection] {
        guard credits.contains(where: { $0.group != nil }) else { return [] }
        let sorted = credits.enumerated().sorted { lhs, rhs in
            (lhs.element.expiresAt, lhs.offset) < (rhs.element.expiresAt, rhs.offset)
        }.map(\.element)
        var titles: [String] = []
        for credit in sorted where !titles.contains(credit.group ?? otherGroup) { titles.append(credit.group ?? otherGroup) }
        return titles.map { title in
            let members = sorted.filter { ($0.group ?? otherGroup) == title }
            return CreditSection(title: title, entries: entries(
                from: members.map { (date: $0.expiresAt, reset: nil, windowTitle: $0.windowTitle, isClaimable: $0.isClaimable) },
                now: now,
                group: title
            ))
        }
    }

    private nonisolated static let otherGroup = "Other"

    /// Each window's resets on its own timeline, in the given earliest-first order.
    nonisolated static func windows(_ resets: [ZAIReset], now: Date = Date()) -> [Window] {
        ZAIResetWindow.allCases.compactMap { window in
            let resets = resets.filter { $0.window == window }
            guard !resets.isEmpty else { return nil }
            return Window(window: window, entries: entries(from: resets.map { ($0.expiresAt, $0) }, now: now))
        }
    }

    nonisolated static func entries(from expiries: [Date], now: Date = Date()) -> [Entry] {
        entries(from: expiries.map { ($0, nil) }, now: now)
    }

    /// Each expiry travels with the record it claims, so sorting can never pair a date with another record.
    nonisolated static func entries(from items: [(date: Date, reset: ZAIReset?)], now: Date = Date()) -> [Entry] {
        let sorted = items.sorted { ($0.date, $0.reset?.recordID ?? 0) < ($1.date, $1.reset?.recordID ?? 0) }
        return entries(
            from: sorted.map { (date: $0.date, reset: $0.reset, windowTitle: nil, isClaimable: true) },
            now: now
        )
    }

    nonisolated static func entries(from credits: [ResetCredit], now: Date = Date()) -> [Entry] {
        let sorted = credits.enumerated().sorted { lhs, rhs in
            (lhs.element.expiresAt, lhs.offset) < (rhs.element.expiresAt, rhs.offset)
        }.map(\.element)
        return entries(
            from: sorted.map {
                (date: $0.expiresAt, reset: nil, windowTitle: $0.windowTitle, isClaimable: $0.isClaimable)
            },
            now: now
        )
    }

    private nonisolated static func entries(
        from items: [(date: Date, reset: ZAIReset?, windowTitle: String?, isClaimable: Bool)],
        now: Date,
        group: String? = nil
    ) -> [Entry] {
        var seen: [Date: Int] = [:]
        return items.enumerated().map { index, item in
            let ordinal = seen[item.date, default: 0]
            seen[item.date] = ordinal + 1
            let relative = Formatters.whenLabel(at: item.date, mode: .relative, now: now)
            let absolute = Formatters.whenLabel(at: item.date, mode: .absolute, now: now)
            let imminent = (relative == nil || relative == Formatters.imminent)
            return Entry(
                id: index,
                number: index + 1,
                date: item.date,
                key: Entry.Key(date: item.date, ordinal: ordinal, reset: item.reset, group: group),
                severity: WidgetData.expirySeverity(secondsRemaining: item.date.timeIntervalSince(now)),
                time: (imminent || absolute == nil) ? "Expiring soon" : absolute!,
                countdown: imminent ? nil : relative,
                windowTitle: item.windowTitle,
                isClaimable: item.isClaimable
            )
        }
    }
}
