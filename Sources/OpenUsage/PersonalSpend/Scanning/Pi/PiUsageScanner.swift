import Foundation

actor PiUsageScanner {
    typealias CostEstimator = @Sendable (String, TokenBreakdown, Date) -> Double?

    static let shared = PiUsageScanner()

    private let environment: EnvironmentReading
    private let homeDirectory: @Sendable () -> URL
    private let scanner: IncrementalJSONLScanner<Entry>

    private static let sharedScanner = IncrementalJSONLScanner<Entry>(
        logTag: LogTag.plugin("pi"),
        persistence: JSONLScanCachePersistence(namespace: "pi", schemaVersion: 4)
    )

    static func flushPersistentCacheWrites() async {
        await sharedScanner.flushPendingWrites()
    }

    init(
        environment: EnvironmentReading = ProcessEnvironmentReader(),
        homeDirectory: @escaping @Sendable () -> URL = { FileManager.default.homeDirectoryForCurrentUser },
        incrementalScanner: IncrementalJSONLScanner<Entry>? = nil
    ) {
        self.environment = environment
        self.homeDirectory = homeDirectory
        self.scanner = incrementalScanner ?? Self.sharedScanner
    }

    struct Entry: Codable, Sendable, Equatable {
        var id: String?
        var timestamp: Date
        var cardID: String
        var model: String
        var carriedCost: Double?
        var tokens: TokenBreakdown
        var reportedTotalTokens: Int
    }

    func scan(
        cardID: String, daysBack: Int = 30, now: Date = Date(), pricing: ModelPricing,
        estimateCost: CostEstimator? = nil
    ) async -> LogUsageScan? {
        guard let deduped = await loadDedupedEntries(daysBack: daysBack, now: now) else { return nil }
        let since = JSONLScanning.sinceDate(daysBack: daysBack, now: now)
        return Self.aggregate(
            entries: deduped, cardID: cardID, since: since, pricing: pricing,
            estimateCost: estimateCost
        )
    }

    func scanAll(
        cardIDs: Set<String>, daysBack: Int = 30, now: Date = Date(), pricing: ModelPricing
    ) async -> [String: LogUsageScan] {
        guard !cardIDs.isEmpty, let deduped = await loadDedupedEntries(daysBack: daysBack, now: now) else { return [:] }
        let since = JSONLScanning.sinceDate(daysBack: daysBack, now: now)
        var result: [String: LogUsageScan] = [:]
        for cardID in cardIDs {
            result[cardID] = Self.aggregate(entries: deduped, cardID: cardID, since: since, pricing: pricing)
        }
        return result
    }

    private func loadDedupedEntries(daysBack: Int, now: Date) async -> [Entry]? {
        let directories = PiPaths.sessionsDirectories(environment: environment, homeDirectory: homeDirectory())
        let since = JSONLScanning.sinceDate(daysBack: daysBack, now: now)
        let cacheIdentity = directories.map { $0.resolvingSymlinksInPath().path }.joined(separator: "\n")
        var seenPaths: Set<String> = []
        let files = directories
            .flatMap { JSONLScanning.jsonlFiles(under: $0) }
            .filter { seenPaths.insert($0.path).inserted }
            .sorted { $0.path < $1.path }
        guard !files.isEmpty else {
            _ = await scanner.items(
                from: [], since: since, cacheIdentity: cacheIdentity, parse: Self.parseFile
            )
            return nil
        }

        guard let entries = await scanner.items(
            from: files,
            since: since,
            cacheIdentity: cacheIdentity,
            parse: Self.parseFile
        ), !Task.isCancelled else { return nil }
        return Self.dedup(entries)
    }

    static func parseFile(_ data: Data) -> [Entry] {
        let marker = Data(#""usage":{"#.utf8)
        var entries: [Entry] = []
        for line in data.split(separator: UInt8(ascii: "\n")) {
            guard line.range(of: marker) != nil, let entry = parseLine(Data(line)) else { continue }
            entries.append(entry)
        }
        return entries
    }

    static func parseLine(_ data: Data) -> Entry? {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              object["type"] as? String == "message",
              let timestampRaw = object["timestamp"] as? String,
              let timestamp = OpenUsageISO8601.date(from: timestampRaw),
              let message = object["message"] as? [String: Any],
              message["role"] as? String == "assistant",
              let providerID = message["provider"] as? String,
              let cardID = PiProviderMapping.cardID(forPiProvider: providerID, model: message["model"] as? String),
              let usage = message["usage"] as? [String: Any]
        else { return nil }

        let cacheWrite = Int(ProviderParse.number(usage["cacheWrite"]) ?? 0)
        let cacheWrite1h = Int(ProviderParse.number(usage["cacheWrite1h"]) ?? 0)
        let tokens = TokenBreakdown(
            input: Int(ProviderParse.number(usage["input"]) ?? 0),
            cacheWrite5m: max(cacheWrite - cacheWrite1h, 0),
            cacheWrite1h: cacheWrite1h,
            cacheRead: Int(ProviderParse.number(usage["cacheRead"]) ?? 0),
            output: Int(ProviderParse.number(usage["output"]) ?? 0)
        )

        let reported = Int(ProviderParse.number(usage["totalTokens"]) ?? ProviderParse.number(usage["total"]) ?? 0)
        let totalTokens = reported > 0 ? reported : tokens.totalTokens
        let carriedCost = (usage["cost"] as? [String: Any]).flatMap { ProviderParse.number($0["total"]) }
        return Entry(
            id: object["id"] as? String,
            timestamp: timestamp,
            cardID: cardID,
            model: (message["model"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "",
            carriedCost: carriedCost,
            tokens: tokens,
            reportedTotalTokens: totalTokens
        )
    }

    static func dedup(_ entries: [Entry]) -> [Entry] {
        var seen: Set<String> = []
        var out: [Entry] = []
        out.reserveCapacity(entries.count)
        for entry in entries {
            if let id = entry.id, !seen.insert(id).inserted { continue }
            out.append(entry)
        }
        return out
    }

    static func aggregate(
        entries: [Entry], cardID: String, since: Date, pricing: ModelPricing,
        estimateCost: CostEstimator? = nil
    ) -> LogUsageScan {
        let estimate = estimateCost ?? { model, tokens, _ in pricing.estimatedCostDollars(model: model, tokens: tokens) }
        var accumulator = DailyUsageAccumulator()
        for entry in entries where entry.cardID == cardID && entry.timestamp >= since {
            let day = DailyUsageAccumulator.dayKey(from: entry.timestamp)
            let rawModel = entry.model.nilIfEmpty
            let strippedModel = rawModel.map {
                $0.hasSuffix("-tiered") ? String($0.dropLast("-tiered".count)) : $0
            }
            let modelName = strippedModel.map {
                pricing.familyName(for: $0, stripping: ["-preview", "-fast"])
            } ?? ModelUsageEntry.unattributedModelName

            let cost: Double
            if cardID == "codex", CodexUsagePricing.isFreeAutoReview(model: modelName, at: entry.timestamp) {
                cost = 0
            } else if let carried = entry.carriedCost, carried > 0 {
                cost = carried
            } else if let model = strippedModel, let estimated = estimate(model, entry.tokens, entry.timestamp) {
                cost = estimated
            } else {
                if let model = strippedModel, entry.reportedTotalTokens > 0 {
                    accumulator.addUnknownModel(day: day, model: model)
                }
                continue
            }
            accumulator.add(day: day, tokens: entry.reportedTotalTokens, cost: cost, model: modelName)
        }
        return accumulator.build()
    }
}
