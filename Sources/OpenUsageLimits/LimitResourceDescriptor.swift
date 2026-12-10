import Foundation

public struct LimitResourceDescriptor: Hashable, Sendable {
    public enum Kind: String, Hashable, Sendable, Encodable {
        case consumption
        case balance
    }

    public enum Source: Hashable, Sendable {
        case progress
        case value(kind: MetricKind, label: String? = nil)
        case progressOrValue(kind: MetricKind, label: String? = nil)
    }

    public let key: String
    public let kind: Kind
    public let unit: String
    public let source: Source

    public init(_ key: String, kind: Kind = .consumption, unit: String, source: Source = .progress) {
        self.key = key
        self.kind = kind
        self.unit = unit
        self.source = source
    }

    /// The figure of a values line this resource reads.
    public func value(in values: [MetricValue]) -> MetricValue? {
        switch source {
        case .progress:
            nil
        case .value(let kind, let label), .progressOrValue(let kind, let label):
            values.first { $0.kind == kind && (label == nil || $0.label == label) }
        }
    }
}
