import Foundation

/// The command line's JSON: each of `providers` with a reading in `snapshots`, and what its metrics export.
struct LimitsEnvelope: Encodable {
    private let schema = "openusage.limits.v2"
    private let generatedAt: String
    private var providers: [String: WireProvider] = [:]

    init(providers: [Provider], snapshots: [String: ProviderSnapshot], generatedAt: Date = Date()) {
        self.generatedAt = OpenUsageISO8601.string(from: generatedAt)
        for provider in providers {
            guard let snapshot = snapshots[provider.id] else { continue }
            self.providers[provider.id] = WireProvider(provider: provider, snapshot: snapshot, generatedAt: generatedAt)
        }
    }

    var data: Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return (try? encoder.encode(self)) ?? Data(#"{"providers":{},"schema":"\#(schema)"}"#.utf8)
    }

    private struct WireProvider: Encodable {
        let displayName: String
        let plan: String?
        let fetchedAt: String
        let expiresAt: String
        let stale: Bool
        let resources: [String: ExportedResource]

        init(provider: Provider, snapshot: ProviderSnapshot, generatedAt: Date) {
            displayName = provider.storedFullName
            plan = snapshot.plan
            fetchedAt = OpenUsageISO8601.string(from: snapshot.refreshedAt)
            expiresAt = OpenUsageISO8601.string(from: snapshot.staleAt)
            stale = snapshot.isStale(at: generatedAt)

            var resources: [String: ExportedResource] = [:]
            for descriptor in provider.widgetDescriptors {
                guard let resource = descriptor.limitResource, let line = snapshot.line(label: descriptor.metricLabel),
                      let value = ExportedResource(resource: resource, line: line) else { continue }
                resources[resource.key] = value
            }
            self.resources = resources
        }
    }
}
