import Foundation

enum PiProviderMapping {
    static let providerToCard: [String: String] = [
        "anthropic": "claude",
        "anthropic-subscription": "claude",
        // No "claude-agent-sdk": the Agent SDK runs Claude Code, whose own logs already count that use.
        "openai-codex": "codex",
        "chatgpt-subscription": "codex",
        "cursor": "cursor",
        "zai": "zai",
        "zhipu": "zai",
        "google-antigravity": "antigravity",
        "antigravity": "antigravity",
        "github-copilot": "copilot",
        "opencode-go": "opencode",
        "opencode": "opencode",
        "mistral": "mistral"
    ]

    static func cardID(forPiProvider provider: String, model: String? = nil) -> String? {
        if let direct = providerToCard[provider] { return direct }
        let normalized = provider.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let direct = providerToCard[normalized] { return direct }
        if normalized == "cpa" || normalized == "cliproxy" || normalized == "cliproxyapi" {
            let lowerModel = (model ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if lowerModel.contains("claude") || lowerModel.contains("opus") || lowerModel.contains("sonnet") || lowerModel.contains("haiku") || lowerModel.contains("fable") {
                return "claude"
            }
            if lowerModel.contains("gpt") || lowerModel.contains("codex") || lowerModel.hasPrefix("o1") || lowerModel.hasPrefix("o3") || lowerModel.hasPrefix("o4") {
                return "codex"
            }
            if lowerModel.contains("gemini") || lowerModel.contains("argon") {
                return "antigravity"
            }
            if lowerModel.contains("grok") {
                return "grok"
            }
            if lowerModel.contains("mistral") || lowerModel.contains("devstral") {
                return "mistral"
            }
            return "claude"
        }
        return nil
    }
}
