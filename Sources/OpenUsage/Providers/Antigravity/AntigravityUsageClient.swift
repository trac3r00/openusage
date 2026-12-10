import Foundation

struct AntigravityUsageClient: Sendable {
    static let oauthClientID = "1071006060591-tmhssin2h21lcre235vtolojh4g403ep.apps.googleusercontent.com"
    static let oauthClientSecret = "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"
    static let oauthTokenURL = URL(string: "https://oauth2.googleapis.com/token")!

    static func refreshOAuth(_ refreshToken: String, http: any HTTPClient, now: Date) async throws -> OAuthGrant {
        let form = [
            "client_id=\(oauthClientID.urlFormEncoded)",
            "client_secret=\(oauthClientSecret.urlFormEncoded)",
            "refresh_token=\(refreshToken.urlFormEncoded)",
            "grant_type=refresh_token"
        ].joined(separator: "&")
        let request = HTTPRequest(
            method: "POST",
            url: oauthTokenURL,
            headers: ["Content-Type": "application/x-www-form-urlencoded"],
            body: Data(form.utf8),
            timeout: 15
        )
        let token = try await OAuthTokenResponse(renewal: http.send(request), kind: .antigravity)
        return OAuthGrant(accessToken: token.accessToken, expiresAt: now.addingTimeInterval(token.expiresIn ?? 3600))
    }

    static let unavailableMessage: LocalizedStringResource = "Antigravity usage is temporarily unavailable. Try again shortly."
    static let cloudCodeURLs = [
        "https://daily-cloudcode-pa.googleapis.com",
        "https://cloudcode-pa.googleapis.com"
    ]
    static let loadCodeAssistPath = "/v1internal:loadCodeAssist"
    static let quotaSummaryPath = "/v1internal:retrieveUserQuotaSummary"

    var http: any HTTPClient

    struct TokenRefused: Error {}

    func loadCodeAssist(token: String) async throws -> Data {
        for base in Self.cloudCodeURLs {
            guard let url = URL(string: base + Self.loadCodeAssistPath) else { continue }
            let request = Self.cloudCodeRequest(url: url, token: token, payload: Self.loadCodeAssistPayload)
            guard let response = try? await http.send(request) else { continue }
            if ProviderError.isAuthFailure(response) { throw ProviderError.signInExpired(.antigravity) }
            if (200..<300).contains(response.statusCode) { return response.body }
        }
        throw ProviderError.unavailable(Self.unavailableMessage)
    }

    static let clientUserAgent: String = {
        #if arch(arm64)
        let arch = "arm64"
        #else
        let arch = "amd64"
        #endif
        return "antigravity/hub/2.24.0 (aidev_client; os_type=darwin; arch=\(arch))"
    }()

    static let loadCodeAssistPayload = Data(
        #"{"metadata":{"ideType":"ANTIGRAVITY","platform":"PLATFORM_UNSPECIFIED","pluginType":"GEMINI"}}"#.utf8
    )

    func quotaSummary(token: String, project: String?) async throws -> [Data] {
        let body = project.map { ["project": $0] } ?? [:]
        let payload = (try? JSONSerialization.data(withJSONObject: body)) ?? Data("{}".utf8)
        var responses: [HTTPResponse] = []
        var transportError: Error?
        for (index, base) in Self.cloudCodeURLs.enumerated() {
            guard let url = URL(string: base + Self.quotaSummaryPath) else { continue }
            let request = Self.cloudCodeRequest(url: url, token: token, payload: payload)
            let response: HTTPResponse
            do { response = try await http.send(request) } catch { transportError = error; continue }
            responses.append(response)
            if index == 0, (200..<300).contains(response.statusCode), AntigravityUsageMapper.isCompleteSummary(response.body) { break }
        }
        if responses.isEmpty, let transportError { throw transportError }
        let bodies = responses.filter { (200..<300).contains($0.statusCode) }.map(\.body)
        if !bodies.isEmpty { return bodies }
        if responses.contains(where: { $0.statusCode == 401 }) { throw TokenRefused() }
        if responses.contains(where: Self.requiresSubscription) {
            let message: LocalizedStringResource = project == nil
                ? "Antigravity couldn't find a project with quota access for this account. Try again shortly."
                : "Google reports no Antigravity quota subscription for this project."
            throw ProviderError.unavailable(message)
        }
        if responses.contains(where: ProviderError.isAuthFailure) { throw ProviderError.signInExpired(.antigravity) }
        if let limited = responses.first(where: { $0.statusCode == 429 }) { throw ProviderError.failed(limited) }
        throw ProviderError.unavailable(Self.unavailableMessage)
    }

    private static func requiresSubscription(_ response: HTTPResponse) -> Bool {
        guard response.statusCode == 403,
              let error = ProviderParse.jsonObject(response.body)?["error"] as? [String: Any],
              let details = error["details"] as? [[String: Any]] else { return false }
        return details.contains { $0["reason"] as? String == "SUBSCRIPTION_REQUIRED" }
    }

    private static func cloudCodeRequest(url: URL, token: String, payload: Data) -> HTTPRequest {
        HTTPRequest(
            method: "POST",
            url: url,
            headers: [
                "Accept": "application/json",
                "Content-Type": "application/json",
                "Authorization": "Bearer \(token)",
                "User-Agent": clientUserAgent
            ],
            body: payload,
            timeout: 15
        )
    }
}
