import Foundation

/// The limit window a reset grant's `clears` tokens name.
enum ClaudeResetWindow: CaseIterable, Equatable, Sendable {
    case session
    case weekly
    case sonnet
    case fable
    case opus

    /// Anthropic names the five-hour window `five_hour`, the weekly window `seven_day`, and a
    /// model-scoped weekly window after the model (`seven_day_fable`). Like Claude Code,
    /// `seven_day_overage_included` is the Fable limit only on a reset that gives Fable's use back to the
    /// weekly limit (`gives_back_weekly`); on any other reset it's part of the weekly limit.
    static func windows(from tokens: [String], givesBackWeekly: Bool = false) -> [ClaudeResetWindow] {
        var windows: [ClaudeResetWindow] = givesBackWeekly ? [.fable] : []
        for token in tokens {
            guard let window = window(for: token, givesBackWeekly: givesBackWeekly), !windows.contains(window) else { continue }
            windows.append(window)
        }
        return windows
    }

    private static func window(for token: String, givesBackWeekly: Bool) -> ClaudeResetWindow? {
        let token = token.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if token == "five_hour" { return .session }
        if token == "seven_day_overage_included" { return givesBackWeekly ? .fable : .weekly }
        if token.contains("fable") { return .fable }
        if token.contains("sonnet") { return .sonnet }
        if token.contains("opus") { return .opus }
        if token.contains("seven_day") || token == "weekly" { return .weekly }
        return nil
    }

    var title: String {
        switch self {
        case .session: "Session"
        case .weekly: "Weekly"
        case .sonnet: "Sonnet"
        case .fable: "Fable"
        case .opus: "Opus"
        }
    }

    var sentenceName: String {
        switch self {
        case .session: "session"
        case .weekly: "weekly"
        case .sonnet: "Sonnet"
        case .fable: "Fable"
        case .opus: "Opus"
        }
    }

    static func list(_ names: [String]) -> String {
        switch names.count {
        case 0: return ""
        case 1: return names[0]
        case 2: return "\(names[0]) and \(names[1])"
        default: return names.dropLast().joined(separator: ", ") + ", and " + names[names.count - 1]
        }
    }
}

/// A reset grant's kind, as Claude Code names it: a 5-hour, weekly, Fable, or full reset.
enum ClaudeResetKind: String, Equatable, Sendable {
    case session
    case weekly
    case fable
    case full

    var title: String {
        switch self {
        case .session: "5-Hour"
        case .weekly: "Weekly"
        case .fable: "Fable"
        case .full: "Full"
        }
    }
}

/// A typed read of the usage body's `cedar_ember` block (Anthropic's one-off usage-limit reset grants).
/// Both the Rate Limit Resets row and the claim read this one model.
struct ClaudeResetGrantStatus: Equatable, Sendable {
    struct Grant: Equatable, Sendable {
        var id: String
        var resetsLeft: Int
        var endsAt: Date?
        var clears: [String]
        /// Anthropic's own kind for the reset (`session`, `weekly` or `full`); nil when it names none.
        var type: String? = nil
        /// The reset gives what Fable used back to the weekly limit: Claude Code's Fable reset.
        var givesBackWeekly = false

        var windows: [ClaudeResetWindow] { ClaudeResetWindow.windows(from: clears, givesBackWeekly: givesBackWeekly) }

        /// Fable's use is part of the weekly limit, so a reset that refills Weekly is a Weekly reset; the
        /// Fable token it also clears isn't a second limit. A Fable reset names Fable.
        var shownWindows: [ClaudeResetWindow] {
            !givesBackWeekly && windows.contains(.weekly) ? windows.filter { $0 != .fable } : windows
        }

        /// Claude Code's reading: `gives_back_weekly` makes a Fable reset, then Anthropic's `type`, and
        /// only a grant naming neither is read from what it clears.
        var kind: ClaudeResetKind {
            if givesBackWeekly { return .fable }
            if let type, let kind = ClaudeResetKind(rawValue: type), kind != .fable { return kind }
            let session = windows.contains(.session)
            let other = windows.contains { $0 != .session }
            return session && !other ? .session : other && !session ? .weekly : .full
        }

        var isFableOnly: Bool { kind == .fable }

        var windowTitle: String? {
            shownWindows.isEmpty ? nil : shownWindows.map(\.title).joined(separator: ", ")
        }

        /// The timeline the popover lists it on, one per kind, as Claude Code names them.
        var group: String? { kind.title }
    }

    var eligible: Bool
    var grants: [Grant]
    var nextGrantID: String?

    /// One grant cannot hold more resets than this; a larger number would only exhaust memory when the
    /// row expands one entry per reset, so the block is rejected as malformed.
    static let maxResetsPerGrant = 1_000

    /// `nil` for a missing or `null` block (plans outside the program) and for a block with a malformed
    /// grant: like Claude Code, a block we can't fully read is rejected rather than half-trusted.
    static func parse(_ value: Any?) -> ClaudeResetGrantStatus? {
        guard let object = value as? [String: Any] else { return nil }
        var grants: [Grant] = []
        for entry in object["grants"] as? [Any] ?? [] {
            guard let grant = entry as? [String: Any],
                  let id = grant["id"] as? String, !id.isEmpty,
                  let left = ProviderParse.number(grant["resets_left"]).flatMap({ ProviderParse.int($0.rounded(.down)) }),
                  left <= Self.maxResetsPerGrant
            else {
                AppLog.warn(LogTag.plugin("claude"), "reset grants block has a malformed grant; ignoring the block")
                return nil
            }
            grants.append(Grant(
                id: id,
                resetsLeft: max(0, left),
                endsAt: ClaudeUsageMapper.resetDate(grant["ends_at"]),
                clears: (grant["clears"] as? [Any])?.compactMap { $0 as? String } ?? [],
                type: grant["type"] as? String,
                givesBackWeekly: grant["gives_back_weekly"] as? Bool == true
            ))
        }
        let nextGrantID = (object["next_grant_id"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        return ClaudeResetGrantStatus(
            eligible: object["eligible"] as? Bool == true,
            grants: grants,
            nextGrantID: nextGrantID
        )
    }

    /// The grants still holding a reset that can be spent at `now`, in response order.
    func availableGrants(now: Date) -> [Grant] {
        guard eligible else { return [] }
        return grants.filter { grant in
            guard grant.resetsLeft > 0 else { return false }
            if let endsAt = grant.endsAt, endsAt <= now { return false }
            return true
        }
    }

    func claimableGrant(now: Date) -> Grant? {
        guard let nextGrantID else { return nil }
        return availableGrants(now: now).first { $0.id == nextGrantID }
    }

    func claimableGrantID(now: Date) -> String? {
        claimableGrant(now: now)?.id
    }

    func confirmDetail(now: Date) -> String? {
        guard let grant = claimableGrant(now: now) else { return nil }
        if grant.isFableOnly { return "Gives back the Fable use on your weekly limit now. This can't be undone." }
        let names = grant.shownWindows.map(\.sentenceName)
        guard !names.isEmpty else { return nil }
        let noun = names.count == 1 ? "limit" : "limits"
        return "Refills your \(ClaudeResetWindow.list(names)) \(noun) now. This can't be undone."
    }

    static let lineLabel = "Rate Limit Resets"

    func line(now: Date) -> MetricLine {
        var count = 0
        var expiries: [Date] = []
        for grant in availableGrants(now: now) {
            count += grant.resetsLeft
            if let endsAt = grant.endsAt { expiries += Array(repeating: endsAt, count: grant.resetsLeft) }
        }
        return .values(
            label: Self.lineLabel,
            values: [MetricValue(number: Double(count), kind: .count, label: "available")],
            expiriesAt: expiries.sorted()
        )
    }

    /// One entry per dated reset, with the windows its grant refills. Only the grant Anthropic
    /// offers next is claimable: a claim always spends `next_grant_id`, whichever entry was clicked.
    func credits(now: Date) -> [ResetCredit] {
        let claimableID = claimableGrantID(now: now)
        return availableGrants(now: now).flatMap { grant -> [ResetCredit] in
            guard let endsAt = grant.endsAt else { return [] }
            return Array(
                repeating: ResetCredit(
                    expiresAt: endsAt,
                    windowTitle: grant.windowTitle,
                    isClaimable: grant.id == claimableID,
                    group: grant.group
                ),
                count: grant.resetsLeft
            )
        }
    }
}
