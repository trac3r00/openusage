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

    static func cardID(forPiProvider provider: String) -> String? {
        providerToCard[provider]
    }
}
