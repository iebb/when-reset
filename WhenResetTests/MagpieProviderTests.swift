import XCTest
@testable import WhenReset

final class MagpieProviderTests: XCTestCase {
    func testCachedQuotaRequest() throws {
        for suffix in ["", "/", "/v1/", "/v1/magpie/quotas"] {
            let request = try MagpieProvider.request(endpoint: "https://example.org/proxy" + suffix, key: "key")
            XCTAssertEqual(request.url?.absoluteString, "https://example.org/proxy/v1/magpie/quotas?kept=1")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer key")
            XCTAssertEqual(request.httpMethod, "GET")
        }
        let local = try MagpieProvider.request(endpoint: "http://127.0.0.1:3425", key: "")
        XCTAssertNil(local.value(forHTTPHeaderField: "Authorization"))
        XCTAssertThrowsError(try MagpieProvider.request(endpoint: "http://example.org", key: "key"))
        XCTAssertThrowsError(try MagpieProvider.request(endpoint: "https://example.org", key: "one\r\ntwo"))
    }

    func testWindowAndCreditSnapshot() throws {
        let report = Data(#"""
        {"data":[{"provider":"codex","kind":"subscription","name":"Codex","user":"work","plan":"pro",
          "readAt":"2030-01-01T00:00:00.123456789Z","windows":[
          {"name":"5 hours","used":0,"remaining":100,"resetsAt":"2030-01-01T05:00:00Z"},
          {"name":"7 days","used":82,"resetsAt":"2030-01-07T00:00:00Z"},
          {"name":"Image generation","used":14,"resetsAt":"2030-01-04T00:00:00Z"},
          {"name":"No clock","used":99},
          {"name":"Unlimited","unlimited":true,"used":0,"resetsAt":"2030-01-01T05:00:00Z"}],
          "resets":{"count":2,"each":[{"id":"one","until":"2030-01-09T00:00:00Z"},{"id":"two"}]}},
          {"provider":"codex","kind":"subscription","name":"Codex","user":"other","error":"unavailable"}]}
        """#.utf8)
        let cards = try MagpieProvider.parse(report)
        let card = try XCTUnwrap(cards.first)
        XCTAssertEqual(cards.count, 1)
        let account = MonitoredAccount(id: UUID(), providerID: .magpie, displayName: "Work",
                                       workspaceID: "work", plan: nil, addedAt: .now)
        let snapshot = card.snapshot(for: account)
        XCTAssertEqual(snapshot.primary?.usedPercent, 0)
        XCTAssertEqual(snapshot.secondary?.remainingPercent, 18)
        XCTAssertEqual(snapshot.extraWindows?.map(\.title), ["Image generation"])
        XCTAssertEqual(snapshot.plan, "pro")
        XCTAssertEqual(snapshot.availableResetCount, 2)
        XCTAssertEqual(snapshot.resetCredits.compactMap(\.expiresAt).count, 1)
        XCTAssertEqual(snapshot.fetchedAt.timeIntervalSince1970, 1_893_456_000.123, accuracy: 0.001)
    }

    func testIdentitiesSeparateSourcesAndSurviveKeyRotation() throws {
        let report = Data(#"""
        {"data":[{"provider":"codex","kind":"subscription","user":"work","resets":{"count":1}},
                 {"provider":"codex","kind":"subscription","user":"work","from":"remote","resets":{"count":1}}]}
        """#.utf8)
        let cards = try MagpieProvider.parse(report)
        XCTAssertEqual(Set(cards.map(\.id)).count, 2)
        let card = try XCTUnwrap(cards.first)
        let first = try MagpieProvider.identity(endpoint: "https://example.org", key: "old", card: card)
        let second = try MagpieProvider.identity(endpoint: "https://example.org/v1", key: "new", card: card)
        XCTAssertEqual(first.workspaceID, second.workspaceID)
        XCTAssertEqual(first.credentials.magpieCardID, card.id)
        XCTAssertFalse(ProviderID.magpie.supportsOffDeviceMonitoring)
        XCTAssertThrowsError(try MagpieProvider.parse(Data("{}".utf8)))
    }

    func testLiveGatewayWhenConfigured() async throws {
        guard let endpoint = ProcessInfo.processInfo.environment["WHENRESET_MAGPIE_URL"] else {
            throw XCTSkip("Set WHENRESET_MAGPIE_URL to test a local gateway with cached quotas.")
        }
        let provider = MagpieProvider()
        let cards = try await provider.discover(endpoint: endpoint, key: "")
        let card = try XCTUnwrap(cards.first)
        let identity = try MagpieProvider.identity(endpoint: endpoint, key: "", card: card)
        let account = MonitoredAccount(id: UUID(), providerID: .magpie, displayName: identity.displayName,
                                       workspaceID: identity.workspaceID, plan: identity.plan, addedAt: .now)
        let snapshot = try await provider.fetchUsage(account: account, credentials: identity.credentials)
        XCTAssertEqual(snapshot.accountID, account.id)
        XCTAssertTrue(!snapshot.usageWindows.isEmpty || snapshot.availableResetCount > 0)
    }
}
