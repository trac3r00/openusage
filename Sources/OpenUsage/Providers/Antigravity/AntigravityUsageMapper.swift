import Foundation

struct AntigravityMetric {
    enum Window: String {
        case session = "5h"
        case weekly

        var periodMs: Int { self == .session ? MetricPeriod.sessionMs : MetricPeriod.weekMs }
    }

    let id: String
    let window: Window
    let label: String
    let key: String
    let title: LocalizedStringResource
    let exportKey: String

    static let all = [
        Self(id: "gemini-5h", window: .session, label: "Session", key: "geminiPro",
             title: "Gemini 5h", exportKey: "geminiSession"),
        Self(id: "gemini-weekly", window: .weekly, label: "Weekly", key: "geminiWeekly",
             title: "Gemini Weekly", exportKey: "geminiWeekly"),
        Self(id: "gemini-argon-wtu-weekly", window: .weekly, label: "Argon Weekly", key: "argonWeekly",
             title: "Argon Weekly", exportKey: "argonWeekly"),
        Self(id: "3p-5h", window: .session, label: "Claude", key: "claude",
             title: "Other 5h", exportKey: "nonGeminiSession"),
        Self(id: "3p-weekly", window: .weekly, label: "Claude Weekly", key: "claudeWeekly",
             title: "Other Weekly", exportKey: "nonGeminiWeekly")
    ]
}

enum AntigravityUsageMapper {
    static func map(_ data: Data) throws -> ProviderUsage {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        guard let response = try? decoder.decode(Response.self, from: data),
              response.status == "SUCCESS", response.command.name == "usage" else {
            throw ProviderError.invalidResponse
        }
        let reported = response.command.data.groups.flatMap(\.buckets).compactMap(\.line)
        let lines = AntigravityMetric.all.compactMap { metric in reported.first { $0.label == metric.label } }
        guard !lines.isEmpty, lines.count == reported.count else { throw ProviderError.invalidResponse }
        return ProviderUsage(lines: lines)
    }

    private struct Response: Decodable {
        let status: String
        let command: Command

        struct Command: Decodable {
            let name: String
            let data: Usage
        }

        struct Usage: Decodable { let groups: [Group] }
        struct Group: Decodable { let buckets: [Bucket] }
    }

    private struct Bucket: Decodable {
        let line: MetricLine?

        private enum Key: CodingKey { case id, disabled, window, remainingFraction, resetTime }

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: Key.self)
            let id = try fields.decode(String.self, forKey: .id)
            guard let metric = AntigravityMetric.all.first(where: { $0.id == id }),
                  try fields.decodeIfPresent(Bool.self, forKey: .disabled) != true else {
                line = nil
                return
            }
            let remaining = try fields.decode(Double.self, forKey: .remainingFraction)
            guard (0...1).contains(remaining), try fields.decode(String.self, forKey: .window) == metric.window.rawValue else {
                throw ProviderError.invalidResponse
            }
            let reset = try fields.decodeIfPresent(String.self, forKey: .resetTime).flatMap(Self.resetDate)
            line = .percent(metric.label, 100 - remaining * 100, resetsAt: reset, periodMs: metric.window.periodMs)
        }

        private static func resetDate(_ text: String) throws -> Date? {
            let timestamp = #/
                ([0-9]{4})-([0-9]{2})-([0-9]{2})T
                (?:[01][0-9]|2[0-3]):[0-5][0-9]:[0-5][0-9](?:\.[0-9]+)?
                (?:Z|[+-](?:[01][0-9]|2[0-3]):[0-5][0-9])
                /#
            guard let match = text.wholeMatch(of: timestamp),
                  DateComponents(year: Int(match.1), month: Int(match.2), day: Int(match.3))
                    .isValidDate(in: Calendar(identifier: .gregorian)),
                  let date = OpenUsageISO8601.date(from: text) else { throw ProviderError.invalidResponse }
            // agy reports the Unix epoch for an unused window.
            return date.timeIntervalSince1970 > 0 ? date : nil
        }
    }

    static let summaryBuckets: [(bucketID: String, label: String, periodMs: Int)] = [
        ("gemini-5h", "Session", MetricPeriod.sessionMs),
        ("gemini-weekly", "Weekly", MetricPeriod.weekMs),
        ("3p-5h", "Claude", MetricPeriod.sessionMs),
        ("3p-weekly", "Claude Weekly", MetricPeriod.weekMs)
    ]

    static func parseQuotaSummaries(_ bodies: [Data]) -> [MetricLine]? {
        let groupLists = bodies.compactMap { data -> [QuotaSummaryGroup]? in
            guard let groups = summaryGroups(data) else { return nil }
            return groups
        }
        guard !groupLists.isEmpty else { return nil }

        var pooled: [String: (fraction: Double, resetTime: Date?)] = [:]
        for bucket in groupLists.joined().filter({ !isArgonGroup($0) }).flatMap({ $0.buckets ?? [] }) {
            guard let id = bucket.bucketId, summaryBuckets.contains(where: { $0.bucketID == id }) else { continue }
            guard pooled[id] == nil else { continue }
            guard let fraction = bucket.remainingFraction, fraction.isFinite else { continue }
            pooled[id] = (fraction, bucket.resetTime.flatMap { OpenUsageISO8601.date(from: $0) })
        }

        var lines: [MetricLine] = summaryBuckets.compactMap { spec in
            guard let entry = pooled[spec.bucketID] else { return nil }
            return line(pool: spec.label, fraction: entry.fraction, resetTime: entry.resetTime, periodMs: spec.periodMs)
        }
        if let argon = groupLists.lazy.compactMap(argonWeeklyLine).first {
            let index = lines.firstIndex { $0.label == "Claude" || $0.label == "Claude Weekly" } ?? lines.endIndex
            lines.insert(argon, at: index)
        }
        return lines
    }

    private static let argonGroupNames: Set<String> = ["Gemini 4 Argon", "Gemini 4 Argon Models"]

    private static func isArgonGroup(_ group: QuotaSummaryGroup) -> Bool {
        guard let name = group.displayName else { return false }
        return argonGroupNames.contains(name)
    }

    private static func argonWeeklyLine(_ groups: [QuotaSummaryGroup]) -> MetricLine? {
        let argonGroups = groups.filter(isArgonGroup)
        guard !argonGroups.isEmpty else { return nil }
        let buckets = argonGroups.flatMap { $0.buckets ?? [] }
        let weekly = buckets.filter { $0.window == "weekly" }
        guard weekly.count == 1, let bucket = weekly.first,
              let id = bucket.bucketId?.nilIfEmpty,
              !summaryBuckets.contains(where: { $0.bucketID == id }),
              !bucket.hasInvalidDisabledFlag,
              bucket.disabled != true,
              let fraction = bucket.remainingFraction, fraction.isFinite else {
            return nil
        }
        return line(
            pool: "Argon Weekly",
            fraction: fraction,
            resetTime: bucket.resetTime.flatMap { OpenUsageISO8601.date(from: $0) },
            periodMs: MetricPeriod.weekMs
        )
    }

    static func isCompleteSummary(_ data: Data) -> Bool {
        guard let groups = summaryGroups(data) else { return false }
        let shared = groups.filter { !isArgonGroup($0) }
        let usable = Set(shared.flatMap { $0.buckets ?? [] }.compactMap { bucket in
            bucket.remainingFraction?.isFinite == true ? bucket.bucketId : nil
        })
        return summaryBuckets.allSatisfy { usable.contains($0.bucketID) }
    }

    private static func summaryGroups(_ data: Data) -> [QuotaSummaryGroup]? {
        guard let envelope = try? JSONDecoder().decode(QuotaSummaryEnvelope.self, from: data) else { return nil }
        return envelope.response?.groups ?? envelope.quotaSummary?.groups ?? envelope.groups
    }

    static let paidTierPlans = [
        "g1-pro-tier": "Google AI Pro",
        "g1-ultra-tier": "Google AI Ultra",
        "g1-ultra-lite-tier": "Google AI Ultra Lite"
    ]

    static func parseLoadCodeAssistPlan(_ data: Data) -> String? {
        guard let envelope = try? JSONDecoder().decode(CCLoadEnvelope.self, from: data) else { return nil }
        if let id = envelope.paidTier?.id, let plan = paidTierPlans[id] { return plan }
        return formatPlan(envelope.paidTier?.name ?? envelope.currentTier?.name)
    }

    static func parseProject(_ data: Data) -> String? {
        (try? JSONDecoder().decode(CCLoadEnvelope.self, from: data))?.cloudaicompanionProject?.nilIfEmpty
    }

    static func line(pool: String, fraction: Double, resetTime: Date?, periodMs: Int) -> MetricLine {
        let clamped = max(0, min(1, fraction))
        let used = ((1 - clamped) * 100).rounded()
        return .percent(pool, used, resetsAt: resetTime, periodMs: periodMs)
    }

    static func formatPlan(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty else { return nil }
        for tier in ["Ultra Lite", "Ultra", "Pro"] where trimmed.lowercased().contains(tier.lowercased()) {
            return "Google AI \(tier)"
        }
        return trimmed.titleCased(separator: \.isWhitespace)
    }
}

private struct CCLoadEnvelope: Decodable {
    struct Tier: Decodable {
        let id: String?
        let name: String?
    }
    let paidTier: Tier?
    let currentTier: Tier?
    let cloudaicompanionProject: String?
}

private struct QuotaSummaryEnvelope: Decodable {
    let response: QuotaSummaryRoot?
    let quotaSummary: QuotaSummaryRoot?
    let groups: [QuotaSummaryGroup]?
}

private struct QuotaSummaryRoot: Decodable {
    let groups: [QuotaSummaryGroup]?
}

private struct QuotaSummaryGroup: Decodable {
    let displayName: String?
    let buckets: [QuotaSummaryBucket]?

    private enum CodingKeys: String, CodingKey { case displayName, buckets }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        displayName = (try? container.decodeIfPresent(String.self, forKey: .displayName)) ?? nil
        buckets = try container.decodeIfPresent([QuotaSummaryBucket].self, forKey: .buckets)
    }
}

private struct QuotaSummaryBucket: Decodable {
    let bucketId: String?
    let remainingFraction: Double?
    let resetTime: String?
    let window: String?
    let disabled: Bool?
    let hasInvalidDisabledFlag: Bool

    private struct Remaining: Decodable {
        let remainingFraction: Double?
        let resetTime: String?
    }

    private enum CodingKeys: String, CodingKey { case bucketId, remainingFraction, resetTime, remaining, window, disabled }

    init(from decoder: Decoder) {
        let container = try? decoder.container(keyedBy: CodingKeys.self)
        bucketId = container.flatMap { (try? $0.decodeIfPresent(String.self, forKey: .bucketId)) ?? nil }
        let nested = container.flatMap { (try? $0.decodeIfPresent(Remaining.self, forKey: .remaining)) ?? nil }
        if let container, container.contains(.remainingFraction) {
            remainingFraction = (try? container.decodeIfPresent(Double.self, forKey: .remainingFraction)) ?? nil
        } else {
            remainingFraction = nested?.remainingFraction
        }
        if let container, container.contains(.resetTime) {
            resetTime = (try? container.decodeIfPresent(String.self, forKey: .resetTime)) ?? nil
        } else {
            resetTime = nested?.resetTime
        }
        window = container.flatMap { (try? $0.decodeIfPresent(String.self, forKey: .window)) ?? nil }
        do {
            disabled = try container?.decodeIfPresent(Bool.self, forKey: .disabled)
            hasInvalidDisabledFlag = false
        } catch {
            disabled = nil
            hasInvalidDisabledFlag = true
        }
    }
}
