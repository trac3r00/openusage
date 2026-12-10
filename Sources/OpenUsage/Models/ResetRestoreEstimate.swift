import Foundation

/// About how much of each limit a reset gives back, read from the same effect its bar preview draws.
/// Usage keeps moving until the reset is used, so the figures are approximate.
enum ResetRestoreEstimate {
    /// Nil when the reset touches none of the account's limits.
    static func summary(scope: ResetPreview.Scope, lines: [MetricLine]) -> String? {
        let after = ResetPreview.usedAfter(scope, lines: lines)
        var seen: Set<String> = []
        let parts = lines.compactMap { line -> String? in
            guard case .progress(let label, let used, let limit, _, _, _) = line,
                  let usedAfter = after[label], seen.insert(label).inserted
            else { return nil }
            let percent = Int((min(max((used - usedAfter) / limit, 0), 1) * 100).rounded())
            return "~\(percent)% \(label)"
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ") + " back"
    }
}
