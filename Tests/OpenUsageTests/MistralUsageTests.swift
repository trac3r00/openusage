import XCTest
@testable import OpenUsage

final class MistralUsageTests: XCTestCase {
    private let resetDate = OpenUsageISO8601.date(from: "2026-12-01T00:00:00Z")!

    func testMapsVibeAndAPIBudgetsInDeclaredOrder() throws {
        let budget = Data(#"""
        {
          "vibe_budget": {
            "usage_percentage": 12.5,
            "initial_budget": 150.0,
            "currency": "USD",
            "reset_at": "2026-12-01T00:00:00Z",
            "payg_enabled": false
          },
          "api_budget": {
            "usage_percentage": 34.2,
            "initial_budget": 15.0,
            "currency": "USD",
            "reset_at": "2026-12-01T00:00:00Z",
            "payg_enabled": true
          },
          "usage_percentage": 34.2,
          "initial_budget": 15.0,
          "currency": "USD",
          "reset_at": "2026-12-01T00:00:00Z"
        }
        """#.utf8)
        let subscription = Data(#"{"plan_name":"EDU","payg_enabled":false,"vibe_payg_enabled":false,"enterprise":false}"#.utf8)

        let usage = try MistralUsageMapper.map(budgetBody: budget, subscriptionBody: subscription)

        XCTAssertEqual(usage.plan, "Student")
        XCTAssertEqual(usage.lines, [
            .percent("Vibe", 12.5, resetsAt: resetDate, periodMs: MetricPeriod.monthMs),
            .percent("API", 34.2, resetsAt: resetDate, periodMs: MetricPeriod.monthMs),
            .badge(label: "Pay as you go", text: "Enabled")
        ])
    }

    func testMapsTopLevelAPIBudgetWhenNestedBucketsAreOmitted() throws {
        let budget = Data(#"""
        {
          "usage_percentage": 80,
          "initial_budget": 50.0,
          "currency": "USD",
          "reset_at": "2026-12-01T00:00:00Z"
        }
        """#.utf8)
        let whoami = Data(#"{"plan_type":"CHAT","plan_name":"INDIVIDUAL"}"#.utf8)

        let usage = try MistralUsageMapper.map(budgetBody: budget, subscriptionBody: nil, whoamiBody: whoami)

        XCTAssertEqual(usage.plan, "Pro")
        XCTAssertEqual(usage.lines, [
            .percent("API", 80, resetsAt: resetDate, periodMs: MetricPeriod.monthMs)
        ])
    }

    func testThrowsUnavailableWhenAllBudgetsHaveZeroAllowance() {
        let budget = Data(#"""
        {
          "vibe_budget": {
            "usage_percentage": 0,
            "initial_budget": 0
          },
          "api_budget": {
            "usage_percentage": 0,
            "initial_budget": 0
          }
        }
        """#.utf8)

        XCTAssertThrowsError(try MistralUsageMapper.map(budgetBody: budget, subscriptionBody: nil)) { error in
            XCTAssertEqual(error as? ProviderError, .unavailable("Mistral reports no active quota for this account."))
        }
    }

    func testRejectsMalformedBudgetPayload() {
        let invalid = Data(#"{"unexpected":true}"#.utf8)

        XCTAssertThrowsError(try MistralUsageMapper.map(budgetBody: invalid, subscriptionBody: nil)) { error in
            XCTAssertEqual(error as? ProviderError, .invalidResponse)
        }
    }

    @MainActor
    func testMistralBrowserLoginExchangesPKCEAndReadsProfileEmail() async throws {
        let http = RoutingHTTPClient { request in
            switch request.url.path {
            case "/api/vibe/sign-in":
                return HTTPResponse(statusCode: 200, headers: [:], body: Data(#"""
                {
                  "process_id": "proc-123",
                  "sign_in_url": "https://console.mistral.ai/authenticate?process=proc-123",
                  "poll_url": "https://console.mistral.ai/api/vibe/sign-in/proc-123/poll"
                }
                """#.utf8))
            case "/api/vibe/sign-in/proc-123/poll":
                return HTTPResponse(statusCode: 200, headers: [:], body: Data(#"{"status":"completed","exchange_token":"ex-456"}"#.utf8))
            case "/api/vibe/sign-in/proc-123/exchange":
                return HTTPResponse(statusCode: 200, headers: [:], body: Data(#"{"api_key":"mistral-plan-key"}"#.utf8))
            case "/v1/users/me":
                return HTTPResponse(statusCode: 200, headers: [:], body: Data(#"{"id":"u-1","email":"user@mistral.ai"}"#.utf8))
            default:
                return HTTPResponse(statusCode: 404, headers: [:], body: Data())
            }
        }

        let login = MistralLogin(http: http)
        let ( stream, _ ) = AsyncStream.makeStream(of: String.self)
        let result = try await login.login(prompt: { _ in }, pastedCode: stream)

        XCTAssertEqual(result.label, "user@mistral.ai")
        XCTAssertEqual(result.credential, .oauth(OAuthTokens(
            accessToken: "mistral-plan-key",
            extras: [OAuthTokens.identityKey: "mistral:u-1"]
        )))
    }
}
