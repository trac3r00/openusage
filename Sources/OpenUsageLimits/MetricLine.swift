import Foundation

public enum ProgressFormat: Hashable, Sendable, Codable {
    case percent
    case dollars
    case currency(code: String)
    case count(suffix: String)

    public var metricKind: MetricKind {
        switch self {
        case .percent:
            return .percent
        case .dollars, .currency:
            return .dollars
        case .count:
            return .count
        }
    }

    public var currencyCode: String? {
        guard case .currency(let code) = self else { return nil }
        return code
    }
}

public enum MetricLine: Hashable, Sendable, Codable {
    public static let resetsLabel = "Rate Limit Resets"

    case values(label: String, values: [MetricValue], expiriesAt: [Date] = [])
    case progress(
        label: String,
        used: Double,
        limit: Double,
        format: ProgressFormat,
        resetsAt: Date? = nil,
        periodDurationMs: Int? = nil
    )
    case badge(label: String, text: String)

    public var label: String {
        switch self {
        case .progress(let label, _, _, _, _, _),
             .values(let label, _, _),
             .badge(let label, _):
            return label
        }
    }
}
