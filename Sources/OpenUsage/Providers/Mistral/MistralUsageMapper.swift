import Foundation

enum MistralUsageMapper {
    private static let chatPlanTitles: [String: String] = [
        "FREE": "Free",
        "INDIVIDUAL": "Pro",
        "EDU": "Student",
        "TEAM": "Team"
    ]

    private static let mistralCodeTitles: [String: String] = [
        "F": "Free Codestral",
        "E": "Code Enterprise"
    ]

    static func map(budgetBody: Data, subscriptionBody: Data?, whoamiBody: Data? = nil) throws -> ProviderUsage {
        guard let root = ProviderParse.jsonObject(budgetBody) else {
            throw ProviderError.invalidResponse
        }

        let subscription = subscriptionBody.flatMap(ProviderParse.jsonObject)
        let whoami = whoamiBody.flatMap(ProviderParse.jsonObject)

        var lines: [MetricLine] = []
        var sawRecognizedBudget = false

        if let rawVibe = root["vibe_budget"] {
            sawRecognizedBudget = true
            if let line = try budgetLine(rawVibe, label: "Vibe") {
                lines.append(line)
            }
        }

        if let rawAPI = root["api_budget"] {
            sawRecognizedBudget = true
            if let line = try budgetLine(rawAPI, label: "API") {
                lines.append(line)
            }
        } else if root["usage_percentage"] != nil || root["initial_budget"] != nil {
            sawRecognizedBudget = true
            if let line = try budgetLine(root, label: "API") {
                lines.append(line)
            }
        }

        let vibePayg = ((root["vibe_budget"] as? [String: Any]).flatMap { ProviderParse.bool($0["payg_enabled"]) })
            ?? (subscription.flatMap { ProviderParse.bool($0["vibe_payg_enabled"]) })
            ?? false
        let apiPayg = ((root["api_budget"] as? [String: Any]).flatMap { ProviderParse.bool($0["payg_enabled"]) })
            ?? (subscription.flatMap { ProviderParse.bool($0["payg_enabled"]) })
            ?? false
        if vibePayg || apiPayg {
            lines.append(.badge(label: "Pay as you go", text: "Enabled"))
        }

        if !sawRecognizedBudget {
            throw ProviderError.invalidResponse
        }
        guard !lines.isEmpty else {
            throw ProviderError.unavailable("Mistral reports no active quota for this account.")
        }

        let plan = planLabel(subscription: subscription, whoami: whoami)
        return ProviderUsage(plan: plan, lines: lines)
    }

    static func planLabel(subscription: [String: Any]?, whoami: [String: Any]?) -> String? {
        if let subName = (subscription?["plan_name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty {
            let upper = subName.uppercased()
            if let mapped = chatPlanTitles[upper] { return mapped }
            if subscription?["enterprise"] as? Bool == true { return "Enterprise" }
            return subName.titleCased(separator: \.isWhitespace)
        }
        guard let whoami else { return nil }
        let rawType = (whoami["plan_type"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let rawName = (whoami["plan_name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let name = rawName?.nilIfEmpty else { return nil }
        let upperName = name.uppercased()
        switch rawType {
        case "CHAT":
            return chatPlanTitles[upperName] ?? name.titleCased(separator: \.isWhitespace)
        case "MISTRAL_CODE":
            return mistralCodeTitles[upperName] ?? name.titleCased(separator: \.isWhitespace)
        case "API":
            return upperName.contains("FREE") ? "Free API" : "Scale"
        default:
            return chatPlanTitles[upperName] ?? name.titleCased(separator: \.isWhitespace)
        }
    }

    static func profileLabel(from data: Data) -> (label: String?, identity: String?) {
        guard let body = ProviderParse.jsonObject(data) else { return (nil, nil) }
        let email = (body["email"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        let orgName = ((body["organization"] as? [String: Any])?["name"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        let userID = (body["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        let orgID = ((body["organization"] as? [String: Any])?["id"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        let identity = (userID ?? orgID ?? email).map { "mistral:\($0)" }
        return (email ?? orgName, identity)
    }

    private static func budgetLine(_ raw: Any, label: String) throws -> MetricLine? {
        if raw is NSNull { return nil }
        guard let object = raw as? [String: Any],
              let usagePercentage = ProviderParse.number(object["usage_percentage"]),
              let initialBudget = ProviderParse.number(object["initial_budget"])
        else {
            throw ProviderError.invalidResponse
        }
        guard initialBudget > 0 else { return nil }
        let resetsAt = (object["reset_at"] as? String).flatMap(OpenUsageISO8601.date(from:))
        return .percent(
            label,
            ProviderParse.clampPercent(usagePercentage),
            resetsAt: resetsAt,
            periodMs: MetricPeriod.monthMs
        )
    }
}
