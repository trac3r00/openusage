import XCTest
@testable import OpenUsage

final class AntigravityArgonQuotaTests: XCTestCase {
    private func summary(groupName: String = "Gemini 4 Argon", buckets: String) -> Data {
        Data("""
        {"groups":[
          {"displayName":"\(groupName)","buckets":[\(buckets)]},
          {"displayName":"Gemini Models","buckets":[
            {"bucketId":"gemini-5h","remainingFraction":0.8},
            {"bucketId":"gemini-weekly","remainingFraction":0.7}
          ]},
          {"displayName":"Claude and GPT models","buckets":[
            {"bucketId":"3p-5h","remainingFraction":0.6},
            {"bucketId":"3p-weekly","remainingFraction":0.5}
          ]}
        ]}
        """.utf8)
    }

    private func assertSharedPoolsOnly(_ data: Data, file: StaticString = #filePath, line: UInt = #line) {
        let lines = AntigravityUsageMapper.parseQuotaSummaries([data])
        XCTAssertEqual(lines?.map(\.label), ["Session", "Weekly", "Claude", "Claude Weekly"], file: file, line: line)
        XCTAssertEqual(lines?.map { metric -> Double? in
            guard case .progress(_, let used, _, _, _, _) = metric else { return nil }
            return used
        }, [20, 30, 40, 50], file: file, line: line)
    }

    func testUnavailableArgonPreservesSharedQuotas() {
        let unavailable = [
            "",
            #"{"bucketId":"test-id","window":"weekly"}"#,
            #"{"bucketId":"test-id","window":"weekly","remainingFraction":"unknown"}"#,
            #"{"bucketId":"test-id","window":"weekly","remainingFraction":1,"disabled":true}"#,
            #"{"bucketId":"test-id","window":"weekly","remainingAmount":100}"#
        ]
        for buckets in unavailable {
            assertSharedPoolsOnly(summary(buckets: buckets))
        }
    }

    func testOnlyExplicitArgonWeeklyGroupCanPopulateTheRow() {
        for group in ["Gemini Models", "Gemini 4 Argon Images", "Future Models"] {
            assertSharedPoolsOnly(summary(
                groupName: group,
                buckets: #"{"bucketId":"test-id","displayName":"Gemini 4 Argon Weekly Limit","window":"weekly","remainingFraction":0.1}"#
            ))
        }
        for buckets in [
            #"{"bucketId":"test-id","displayName":"Gemini 4 Argon Weekly Limit","remainingFraction":0.1}"#,
            #"{"bucketId":"test-id","window":"5h","remainingFraction":0.1}"#,
            #"{"window":"weekly","remainingFraction":0.1}"#,
            #"{"bucketId":"","window":"weekly","remainingFraction":0.1}"#,
            #"{"bucketId":"gemini-weekly","window":"weekly","remainingFraction":0.1}"#
        ] {
            assertSharedPoolsOnly(summary(buckets: buckets))
        }
    }

    func testDisabledFlagRejectsMalformedValuesButAllowsOmissionNullAndFalse() {
        for value in ["true", #""true""#, #""false""#, "1", "0"] {
            assertSharedPoolsOnly(summary(buckets: """
            {"bucketId":"test-id","window":"weekly","remainingFraction":0.5,"disabled":\(value)}
            """))
        }

        for field in ["", #", "disabled":null"#, #", "disabled":false"#] {
            let lines = AntigravityUsageMapper.parseQuotaSummaries([summary(buckets: """
            {"bucketId":"test-id","window":"weekly","remainingFraction":0.5\(field)}
            """)])
            XCTAssertEqual(lines?.first { $0.label == "Argon Weekly" }, .progress(
                label: "Argon Weekly", used: 50, limit: 100, format: .percent,
                resetsAt: nil, periodDurationMs: MetricPeriod.weekMs
            ), "disabled field: \(field)")
        }
    }

    func testAmbiguousWeeklyBucketsDoNotChooseOrMergeAQuota() {
        assertSharedPoolsOnly(summary(buckets: """
        {"bucketId":"test-first","window":"weekly","remainingFraction":0.9},
        {"bucketId":"test-second","window":"weekly","remainingFraction":0.1}
        """))
    }

    func testArgonFiveHourBucketDoesNotOverrideItsWeeklyQuota() {
        let lines = AntigravityUsageMapper.parseQuotaSummaries([summary(buckets: """
        {"bucketId":"test-session","window":"5h","remainingFraction":0},
        {"bucketId":"test-weekly","window":"weekly","remainingFraction":0.5}
        """)])
        XCTAssertEqual(lines?.map(\.label), ["Session", "Weekly", "Argon Weekly", "Claude", "Claude Weekly"])
        XCTAssertEqual(lines?.first { $0.label == "Argon Weekly" }, .progress(
            label: "Argon Weekly", used: 50, limit: 100, format: .percent,
            resetsAt: nil, periodDurationMs: MetricPeriod.weekMs
        ))
    }

    func testArgonOnlySummaryUsesWeeklyPeriodAndPreservesZeroRemaining() {
        let data = Data(#"{"groups":[{"displayName":"Gemini 4 Argon","buckets":[{"bucketId":"test-id","window":"weekly","remainingFraction":0,"disabled":false}]}]}"#.utf8)
        let lines = AntigravityUsageMapper.parseQuotaSummaries([data])
        XCTAssertEqual(lines?.count, 1)
        XCTAssertEqual(lines?.first, .progress(
            label: "Argon Weekly", used: 100, limit: 100, format: .percent,
            resetsAt: nil, periodDurationMs: MetricPeriod.weekMs
        ))
    }

    func testArgonWTUWeeklyBucketParsesBareAndWrapped() throws {
        let group = """
        {"displayName":"Gemini 4 Argon",
         "description":"For paid Pro plans, Argon quota is separate. Higher Argon quota (included as part of the larger Gemini quota bucket) is available on Ultra plans.",
         "buckets":[{"bucketId":"gemini-argon-wtu-weekly","displayName":"Gemini 4 Argon Weekly Limit",
                     "window":"weekly","remainingFraction":1.0,"resetTime":"2026-10-22T23:24:33Z"}]}
        """
        let reset = try XCTUnwrap(OpenUsageISO8601.date(from: "2026-10-22T23:24:33Z"))
        let expected = MetricLine.progress(
            label: "Argon Weekly", used: 0, limit: 100, format: .percent,
            resetsAt: reset, periodDurationMs: MetricPeriod.weekMs
        )
        for json in ["{\"groups\":[\(group)]}", "{\"response\":{\"groups\":[\(group)]}}", "{\"quotaSummary\":{\"groups\":[\(group)]}}"] {
            XCTAssertEqual(AntigravityUsageMapper.parseQuotaSummaries([Data(json.utf8)]), [expected])
        }
    }

    func testArgonModelsGroupNameAndNestedRemainingParse() throws {
        let reset = try XCTUnwrap(OpenUsageISO8601.date(from: "2026-10-29T00:00:00Z"))
        let data = Data("""
        {"quotaSummary":{"groups":[{"displayName":"Gemini 4 Argon Models","buckets":[
          {"bucketId":"gemini-argon-wtu-weekly","window":"weekly",
           "remaining":{"remainingFraction":0.4,"resetTime":"2026-10-29T00:00:00Z"}}
        ]}]}}
        """.utf8)
        XCTAssertEqual(AntigravityUsageMapper.parseQuotaSummaries([data]), [
            .progress(label: "Argon Weekly", used: 60, limit: 100, format: .percent,
                      resetsAt: reset, periodDurationMs: MetricPeriod.weekMs)
        ])
    }

    @MainActor
    func testDailyEndpointLeadsSoArgonIsNotSkippedBehindProductionSharedPools() async throws {
        let dailyOnlyArgon = """
        {"groups":[
          {"displayName":"Gemini Models","buckets":[
            {"bucketId":"gemini-5h","remainingFraction":0.8},
            {"bucketId":"gemini-weekly","remainingFraction":0.7}
          ]},
          {"displayName":"Claude and GPT models","buckets":[
            {"bucketId":"3p-5h","remainingFraction":0.6},
            {"bucketId":"3p-weekly","remainingFraction":0.5}
          ]},
          {"displayName":"Gemini 4 Argon","buckets":[
            {"bucketId":"gemini-argon-wtu-weekly","window":"weekly","remainingFraction":0.44}
          ]}
        ]}
        """
        let productionWithoutArgon = """
        {"groups":[
          {"displayName":"Gemini Models","buckets":[
            {"bucketId":"gemini-5h","remainingFraction":1.0},
            {"bucketId":"gemini-weekly","remainingFraction":1.0}
          ]},
          {"displayName":"Claude and GPT models","buckets":[
            {"bucketId":"3p-5h","remainingFraction":1.0},
            {"bucketId":"3p-weekly","remainingFraction":1.0}
          ]}
        ]}
        """
        let account = Account(kind: .antigravity, label: "Google Account")
        let vault = InMemoryCredentialVault()
        try vault.save(.oauth(OAuthTokens(accessToken: "access", refreshToken: "refresh", expiresAt: .distantFuture)), for: account.id)
        let http = RoutingHTTPClient { request in
            switch request.url.path {
            case AntigravityUsageClient.loadCodeAssistPath:
                return HTTPResponse(statusCode: 200, headers: [:], body: Data(#"{"cloudaicompanionProject":"proj-1","paidTier":{"id":"g1-pro-tier","name":"Pro"}}"#.utf8))
            case AntigravityUsageClient.quotaSummaryPath:
                let body = request.url.host == "daily-cloudcode-pa.googleapis.com" ? dailyOnlyArgon : productionWithoutArgon
                return HTTPResponse(statusCode: 200, headers: [:], body: Data(body.utf8))
            default:
                return HTTPResponse(statusCode: 404, headers: [:], body: Data())
            }
        }

        let snapshot = try await AccountProviderRuntime(account: account, vault: vault, http: http).refresh().get()

        XCTAssertEqual(snapshot.lines.map(\.label), ["Session", "Weekly", "Argon Weekly", "Claude", "Claude Weekly"])
        XCTAssertEqual(snapshot.lines.compactMap { line -> Double? in
            guard case .progress(_, let used, _, _, _, _) = line else { return nil }
            return used
        }, [20, 30, 56, 40, 50])
        XCTAssertEqual(http.requests.filter { $0.url.path == AntigravityUsageClient.quotaSummaryPath }.map(\.url.host),
                       ["daily-cloudcode-pa.googleapis.com"])
        for request in http.requests {
            XCTAssertEqual(request.headers["User-Agent"], AntigravityUsageClient.clientUserAgent)
            XCTAssertTrue(AntigravityUsageClient.clientUserAgent.hasPrefix("antigravity/hub/2.24.0 (aidev_client; os_type=darwin; arch="))
        }
    }

    @MainActor
    func testAntigravityWeeklyDescriptorsClearlyLabelWeeklyWindows() {
        let descriptors = AccountProviderRuntime.widgetDescriptors(for: Account(kind: .antigravity, label: "Google Account"))
        XCTAssertEqual(descriptors.map(\.title), ["Gemini 5h", "Gemini Weekly", "Argon Weekly", "Claude 5h", "Claude Weekly"])
    }

    func testMalformedGroupNameDoesNotInvalidateSharedBuckets() {
        let data = Data(#"{"groups":[{"displayName":42,"buckets":[{"bucketId":"gemini-5h","remainingFraction":0.8}]}]}"#.utf8)
        let lines = AntigravityUsageMapper.parseQuotaSummaries([data])
        XCTAssertEqual(lines?.map(\.label), ["Session"])
    }
}
