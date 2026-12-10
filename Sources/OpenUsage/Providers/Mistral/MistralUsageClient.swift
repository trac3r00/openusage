import Foundation

struct MistralUsageClient: Sendable {
    static let budgetURL = URL(string: "https://api.mistral.ai/v1/billing/budget")!
    static let subscriptionURL = URL(string: "https://api.mistral.ai/v1/billing/subscription")!
    static let whoamiURL = URL(string: "https://console.mistral.ai/api/vibe/whoami")!
    static let profileURL = URL(string: "https://api.mistral.ai/v1/users/me")!

    var http: any HTTPClient

    func fetchBudget(token: String) async throws -> HTTPResponse {
        try await get(Self.budgetURL, token: token)
    }

    func fetchSubscription(token: String) async throws -> HTTPResponse {
        try await get(Self.subscriptionURL, token: token)
    }

    func fetchWhoAmI(token: String) async throws -> HTTPResponse {
        try await get(Self.whoamiURL, token: token)
    }

    func fetchProfile(token: String) async throws -> HTTPResponse {
        try await get(Self.profileURL, token: token)
    }

    private func get(_ url: URL, token: String) async throws -> HTTPResponse {
        try await http.send(HTTPRequest(
            method: "GET",
            url: url,
            headers: [
                "Authorization": "Bearer \(token)",
                "Accept": "application/json"
            ],
            timeout: 15
        ))
    }
}
