import Foundation

public struct ProviderResourceMapping: Hashable, Sendable {
    public let metricLabel: String
    public let descriptor: LimitResourceDescriptor

    public init(metricLabel: String, descriptor: LimitResourceDescriptor) {
        self.metricLabel = metricLabel
        self.descriptor = descriptor
    }
}

public struct ProviderKindSpec: Hashable, Sendable {
    public let kind: String
    public let displayName: String
    public let formerName: String?
    public let resources: [ProviderResourceMapping]
    public let organizationResources: [ProviderResourceMapping]?

    public var defaultAccountName: String { "\(displayName) Account" }

    public func storedFullName(accountLabel: String?) -> String {
        guard let label = accountLabel, !label.isEmpty,
              label.caseInsensitiveCompare(displayName) != .orderedSame else {
            return displayName
        }
        let resolvedLabel = (label == defaultAccountName || label == formerName.map { "\($0) Account" })
            ? defaultAccountName
            : label
        return "\(displayName) · \(resolvedLabel)"
    }
}

public enum ProviderLimitCatalog {
    public static let stalenessThreshold: TimeInterval = 10 * 60

    private static let rateLimitResets = ProviderResourceMapping(
        metricLabel: MetricLine.resetsLabel,
        descriptor: LimitResourceDescriptor(
            "rateLimitResets",
            kind: .balance,
            unit: "resets",
            source: .value(kind: .count, label: "available")
        )
    )

    private static func percent(_ label: String, key: String) -> ProviderResourceMapping {
        ProviderResourceMapping(metricLabel: label, descriptor: LimitResourceDescriptor(key, unit: "percent"))
    }

    public static let allSpecs: [ProviderKindSpec] = [
        ProviderKindSpec(
            kind: "claude",
            displayName: "Claude",
            formerName: nil,
            resources: [
                percent("Session", key: "session"),
                percent("Weekly", key: "weekly"),
                percent("Sonnet", key: "sonnet"),
                percent("Fable", key: "fable"),
                ProviderResourceMapping(
                    metricLabel: "Extra usage spent",
                    descriptor: LimitResourceDescriptor("extraUsage", unit: "usd", source: .progressOrValue(kind: .dollars))
                ),
                rateLimitResets
            ],
            organizationResources: nil
        ),
        ProviderKindSpec(
            kind: "codex",
            displayName: "ChatGPT",
            formerName: nil,
            resources: [
                percent("Session", key: "session"),
                percent("Weekly", key: "weekly"),
                percent("Spark", key: "spark"),
                percent("Spark Weekly", key: "sparkWeekly"),
                ProviderResourceMapping(
                    metricLabel: "Credits",
                    descriptor: LimitResourceDescriptor("credits", kind: .balance, unit: "credits", source: .value(kind: .count, label: "credits"))
                ),
                rateLimitResets
            ],
            organizationResources: nil
        ),
        ProviderKindSpec(
            kind: "cursor",
            displayName: "Grok Build",
            formerName: "Cursor",
            resources: [
                percent("Total usage", key: "totalUsage"),
                percent("Cursor Models", key: "autoUsage"),
                percent("Other Models", key: "apiUsage"),
                ProviderResourceMapping(
                    metricLabel: "On-demand",
                    descriptor: LimitResourceDescriptor("onDemand", unit: "usd", source: .progressOrValue(kind: .dollars))
                ),
                percent("Grok Bot usage", key: "grokBot"),
                ProviderResourceMapping(
                    metricLabel: "Requests",
                    descriptor: LimitResourceDescriptor("requests", unit: "requests")
                ),
                ProviderResourceMapping(
                    metricLabel: "Credits",
                    descriptor: LimitResourceDescriptor("credits", kind: .balance, unit: "usd", source: .value(kind: .dollars))
                )
            ],
            organizationResources: nil
        ),
        ProviderKindSpec(
            kind: "amp",
            displayName: "Amp",
            formerName: nil,
            resources: [
                ProviderResourceMapping(
                    metricLabel: "Agent Usage",
                    descriptor: LimitResourceDescriptor("agentUsage", unit: "usd")
                ),
                ProviderResourceMapping(
                    metricLabel: "Orb Hours",
                    descriptor: LimitResourceDescriptor("orbHours", unit: "hours")
                ),
                percent("Amp Free", key: "free"),
                ProviderResourceMapping(
                    metricLabel: "Individual Credits",
                    descriptor: LimitResourceDescriptor("credits", kind: .balance, unit: "usd", source: .value(kind: .dollars))
                )
            ],
            organizationResources: nil
        ),
        ProviderKindSpec(
            kind: "antigravity",
            displayName: "Antigravity",
            formerName: nil,
            resources: [
                percent("Session", key: "geminiSession"),
                percent("Weekly", key: "geminiWeekly"),
                percent("Argon Weekly", key: "argonWeekly"),
                percent("Claude", key: "nonGeminiSession"),
                percent("Claude Weekly", key: "nonGeminiWeekly")
            ],
            organizationResources: nil
        ),
        ProviderKindSpec(
            kind: "copilot",
            displayName: "Copilot",
            formerName: nil,
            resources: [
                ProviderResourceMapping(
                    metricLabel: "Credits",
                    descriptor: LimitResourceDescriptor("premiumCredits", unit: "credits", source: .progressOrValue(kind: .count))
                ),
                ProviderResourceMapping(
                    metricLabel: "Extra Usage",
                    descriptor: LimitResourceDescriptor("extraUsage", unit: "count", source: .value(kind: .count))
                ),
                ProviderResourceMapping(
                    metricLabel: "Chat",
                    descriptor: LimitResourceDescriptor("chat", unit: "percent")
                ),
                ProviderResourceMapping(
                    metricLabel: "Completions",
                    descriptor: LimitResourceDescriptor("completions", unit: "percent")
                )
            ],
            organizationResources: [
                ProviderResourceMapping(
                    metricLabel: "Org Credits",
                    descriptor: LimitResourceDescriptor("orgCredits", unit: "credits", source: .value(kind: .count, label: "credits"))
                ),
                ProviderResourceMapping(
                    metricLabel: "Org Spend",
                    descriptor: LimitResourceDescriptor("orgSpend", unit: "usd", source: .value(kind: .dollars))
                )
            ]
        ),
        ProviderKindSpec(
            kind: "devin",
            displayName: "Devin",
            formerName: nil,
            resources: [
                percent("Daily quota", key: "daily"),
                percent("Weekly quota", key: "weekly"),
                ProviderResourceMapping(
                    metricLabel: "Extra usage balance",
                    descriptor: LimitResourceDescriptor("extraUsageBalance", kind: .balance, unit: "usd", source: .value(kind: .dollars))
                )
            ],
            organizationResources: nil
        ),
        ProviderKindSpec(
            kind: "grok",
            displayName: "Grok",
            formerName: nil,
            resources: [
                percent("Weekly limit", key: "weekly")
            ],
            organizationResources: nil
        ),
        ProviderKindSpec(
            kind: "muse",
            displayName: "Muse Code",
            formerName: nil,
            resources: [
                percent("Session", key: "session"),
                percent("Weekly", key: "weekly")
            ],
            organizationResources: nil
        ),
        ProviderKindSpec(
            kind: "ollama",
            displayName: "Ollama",
            formerName: nil,
            resources: [
                percent("Session", key: "session"),
                percent("Weekly", key: "weekly"),
                percent("Monthly", key: "monthly"),
                ProviderResourceMapping(
                    metricLabel: "Purchased Credits",
                    descriptor: LimitResourceDescriptor("purchasedCredits", kind: .balance, unit: "usd", source: .value(kind: .dollars))
                )
            ],
            organizationResources: nil
        ),
        ProviderKindSpec(
            kind: "opencode",
            displayName: "OpenCode",
            formerName: nil,
            resources: [
                percent("Session", key: "session"),
                percent("Weekly", key: "weekly"),
                percent("Monthly", key: "monthly")
            ],
            organizationResources: nil
        ),
        ProviderKindSpec(
            kind: "openrouter",
            displayName: "OpenRouter",
            formerName: nil,
            resources: [
                ProviderResourceMapping(
                    metricLabel: "Balance",
                    descriptor: LimitResourceDescriptor("balance", kind: .balance, unit: "usd", source: .value(kind: .dollars))
                ),
                ProviderResourceMapping(
                    metricLabel: "Key Limit",
                    descriptor: LimitResourceDescriptor("keyLimit", unit: "usd")
                )
            ],
            organizationResources: nil
        ),
        ProviderKindSpec(
            kind: "anthropic-api",
            displayName: "Anthropic API",
            formerName: nil,
            resources: [],
            organizationResources: nil
        ),
        ProviderKindSpec(
            kind: "mistral",
            displayName: "Mistral",
            formerName: nil,
            resources: [
                percent("Vibe", key: "vibe"),
                percent("API", key: "api")
            ],
            organizationResources: nil
        ),
        ProviderKindSpec(
            kind: "zai",
            displayName: "Z.ai",
            formerName: nil,
            resources: [
                percent("Session", key: "session"),
                percent("Weekly", key: "weekly"),
                ProviderResourceMapping(
                    metricLabel: "Web Searches",
                    descriptor: LimitResourceDescriptor("webSearches", unit: "searches")
                ),
                rateLimitResets
            ],
            organizationResources: nil
        )
    ]

    public static let specsByKind: [String: ProviderKindSpec] = Dictionary(
        uniqueKeysWithValues: allSpecs.map { ($0.kind, $0) }
    )

    public static let knownAliases: [String: String] = [
        "chatgpt": "codex",
        "openai": "codex",
        "anthropic": "claude",
        "grok-build": "cursor",
        "grokbuild": "cursor",
        "github": "copilot",
        "github-copilot": "copilot",
        "muse-code": "muse",
        "musecode": "muse",
        "z.ai": "zai",
        "z-ai": "zai",
        "agy": "antigravity"
    ]

    public static func spec(for kind: String) -> ProviderKindSpec? {
        specsByKind[kind]
    }

    public static func resources(for kind: String, isOrganization: Bool) -> [ProviderResourceMapping] {
        guard let spec = specsByKind[kind] else { return [] }
        if isOrganization, let orgResources = spec.organizationResources {
            return orgResources
        }
        return spec.resources
    }

    public static func suggestedKind(for token: String) -> String? {
        let normalized = token.lowercased()
        if let mapped = knownAliases[normalized] {
            return mapped
        }
        for spec in allSpecs {
            if spec.displayName.lowercased() == normalized {
                return spec.kind
            }
            if let former = spec.formerName?.lowercased(), former == normalized {
                return spec.kind
            }
        }
        return nil
    }
}
