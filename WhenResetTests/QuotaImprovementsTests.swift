import XCTest
@testable import WhenReset

final class QuotaImprovementsTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    func testProxyURLNormalizationPreservesReverseProxyPrefix() throws {
        for path in ["", "/", "/v1/", "/v0/management", "/v0/management/auth-files", "/management.html"] {
            XCTAssertEqual(try CLIProxyAPIProvider.managementURL("https://example.com/proxy" + path).absoluteString,
                           "https://example.com/proxy/v0/management")
        }
        XCTAssertEqual(try CLIProxyAPIProvider.managementURL("http://[::1]:8317").absoluteString,
                       "http://[::1]:8317/v0/management")
        for url in ["http://example.com", "https://user:password@example.com", "https://example.com?key=private", "https://example.com/#token"] {
            XCTAssertThrowsError(try CLIProxyAPIProvider.managementURL(url))
        }
        XCTAssertThrowsError(try CLIProxyAPIProvider.managementKey("key\r\nInjected: header"))
    }

    func testProxyDiscoveryAllowsOnlyActiveSupportedRuntimeAccounts() throws {
        let data = Data(#"""
        {"files":[
          {"auth_index":"a", "provider":"codex", "label":"Work", "id_token":{"chatgpt_account_id":"workspace"}, "access_token":"must-not-decode"},
          {"auth_index":"a", "provider":"codex", "label":"Duplicate"},
          {"authIndex":"b", "type":"claude", "label":"Claude"},
          {"auth_index":"c", "provider":"antigravity", "label":"Google", "metadata":{"project_id":"project"}},
          {"auth_index":"d", "provider":"codex", "disabled":true},
          {"auth_index":"e", "provider":"unknown"},
          {"name":"legacy-no-runtime-index.json", "type":"codex"}
        ]}
        """#.utf8)
        let accounts = try CLIProxyAPIProvider.parseAccounts(data)
        XCTAssertEqual(accounts.count, 3)
        XCTAssertEqual(accounts.first { $0.provider == .codex }?.accountID, "workspace")
        XCTAssertEqual(accounts.first { $0.provider == .antigravity }?.projectID, "project")
        let saved = String(decoding: try JSONEncoder().encode(accounts), as: UTF8.self)
        XCTAssertFalse(saved.contains("must-not-decode"))
        XCTAssertFalse(saved.contains("access_token"))
    }

    func testProxyUpstreamErrorsDoNotLeakResponseBodies() throws {
        for status in [401, 403, 429, 503] {
            let data = try JSONSerialization.data(withJSONObject: ["status_code": status, "body": "private-provider-detail"])
            XCTAssertThrowsError(try CLIProxyAPIProvider.unwrapQuotaResponse(data)) { error in
                XCTAssertFalse(error.localizedDescription.contains("private-provider-detail"))
                XCTAssertTrue(error.localizedDescription.contains(String(status)))
            }
        }
        XCTAssertThrowsError(try CLIProxyAPIProvider.unwrapQuotaResponse(Data("{}".utf8)))
        let body = try CLIProxyAPIProvider.unwrapQuotaResponse(Data(#"{"status_code":200,"body":"{\"ok\":true}"}"#.utf8))
        XCTAssertEqual(String(decoding: body, as: UTF8.self), "{\"ok\":true}")
    }

    func testProxyClaudeKeepsModelSpecificWeeklyWindows() throws {
        let data = Data(#"""
        {"five_hour":{"utilization":25,"resets_at":"2030-01-01T00:00:00Z"},
         "seven_day":{"utilization":70,"resets_at":"2030-01-07T00:00:00Z"},
         "seven_day_sonnet":{"utilization":95,"resets_at":"2030-01-07T00:00:00Z"}}
        """#.utf8)
        let snapshot = try CLIProxyAPIProvider.claudeSnapshot(account: account("Proxy"), data: data, now: now)
        XCTAssertEqual(snapshot.primary?.usedPercent, 25)
        XCTAssertEqual(snapshot.secondary?.usedPercent, 70)
        XCTAssertEqual(snapshot.extraWindows?.first?.usedPercent, 95)
        XCTAssertEqual(Set(snapshot.usageWindows.map(\.metricID)).count, 3)
    }

    func testProxyAntigravityRetainsDistinctGroupsAndBuckets() throws {
        let data = Data(#"""
        {"groups":[
          {"displayName":"Gemini", "buckets":[
            {"bucketId":"fast","window":"5h","remainingFraction":0.75,"resetTime":"2030-01-01T00:00:00Z"},
            {"bucketId":"pro","window":"5h","remainingFraction":0.25,"resetTime":"2030-01-01T00:00:00Z"}]},
          {"displayName":"Claude", "buckets":[
            {"window":"weekly","remainingFraction":0,"resetTime":"2030-01-07T00:00:00Z"}]}]}
        """#.utf8)
        let snapshot = try CLIProxyAPIProvider.antigravitySnapshot(account: account("Proxy"), data: data, now: now)
        XCTAssertEqual(snapshot.usageWindows.count, 3)
        XCTAssertEqual(Set(snapshot.usageWindows.map(\.metricID)).count, 3)
        XCTAssertEqual(snapshot.usageWindows.map(\.usedPercent).sorted(), [25, 75, 100])
    }

    func testCompatibleUnnamedArrayWindowsNoLongerCollapse() throws {
        let first = ["title": "Session", "used_percent": 10, "resets_at": 1_900_000_000] as [String: Any]
        let second = ["title": "Weekly", "used_percent": 30, "resets_at": 1_900_100_000] as [String: Any]
        let original = try CompatibleAPIProvider.parseUsage(account: account("Gateway"),
            data: JSONSerialization.data(withJSONObject: ["windows": [first, second]]), now: now)
        let reordered = try CompatibleAPIProvider.parseUsage(account: account("Gateway"),
            data: JSONSerialization.data(withJSONObject: ["windows": [second, first]]), now: now)
        XCTAssertEqual(original.usageWindows.count, 2)
        XCTAssertEqual(Set(original.usageWindows.map(\.metricID)), Set(reordered.usageWindows.map(\.metricID)))
    }

    func testNumericParsingRejectsNonFiniteBooleanAndOverflowValues() {
        for value: Any in [true, false, "NaN", "Infinity", Double.infinity, Double.nan] {
            XCTAssertNil(AdditionalProviderParsing.number(value))
            XCTAssertNil(AdditionalProviderParsing.integer(value))
        }
        XCTAssertNil(AdditionalProviderParsing.integer("1e100"))
        XCTAssertNil(AdditionalProviderParsing.date("1e100"))
        XCTAssertEqual(AdditionalProviderParsing.integer("300"), 300)
    }

    func testHealthUsesBottleneckAndDoesNotInventPostResetQuota() {
        var sample = snapshot(account: account("Work"), used: 40)
        sample.secondary = UsageWindow(title: "Weekly", usedPercent: 95, resetsAt: now.addingTimeInterval(1000), windowMinutes: 10_080)
        let health = AccountQuotaHealth(snapshot: sample, hasFailure: false, now: now)
        XCTAssertEqual(health.remainingPercent, 5)
        XCTAssertFalse(health.needsAttention)
        sample.primary?.resetsAt = now.addingTimeInterval(-1)
        sample.secondary = nil
        let pending = AccountQuotaHealth(snapshot: sample, hasFailure: false, now: now)
        XCTAssertNil(pending.remainingPercent)
        XCTAssertNil(pending.nextReset)
        XCTAssertTrue(pending.resetPending)
        sample.fetchedAt = now.addingTimeInterval(-3601)
        XCTAssertTrue(AccountQuotaHealth(snapshot: sample, hasFailure: false, now: now).isStale)
        XCTAssertTrue(AccountQuotaHealth(snapshot: nil, hasFailure: false, now: now).needsAttention)
    }

    func testSearchCombinesWordsProviderAndPlanWithoutChangingAccountOrder() {
        let work = account("Work", provider: .claude)
        let proxy = account("Proxy", provider: .cliProxyAPI)
        var sample = snapshot(account: work, used: 90)
        sample.plan = "Max"
        let snapshots = [work.id: sample, proxy.id: snapshot(account: proxy, used: 100)]
        func results(query: String = "", provider: ProviderID? = nil,
                     filter: AccountQuotaFilter = .all, sort: AccountQuotaSort = .added) -> [UUID] {
            QuotaDashboard.accounts([work, proxy], snapshots: snapshots, failures: [work.id],
                query: query, provider: provider, filter: filter, sort: sort, now: now).map(\.id)
        }
        XCTAssertEqual(results(query: "work MAX claude"), [work.id])
        XCTAssertEqual(results(provider: .cliProxyAPI), [proxy.id])
        XCTAssertEqual(results(filter: .attention), [work.id])
        XCTAssertEqual(results(filter: .low), [work.id, proxy.id])
        XCTAssertEqual(results(filter: .exhausted), [proxy.id])
        XCTAssertEqual(results(sort: .remaining), [proxy.id, work.id])
        XCTAssertEqual(results(), [work.id, proxy.id])
        XCTAssertTrue(QuotaDashboard.providerMatches(.cliProxyAPI, query: "proxy codex"))
    }

    @MainActor
    func testOverlappingRefreshesShareOneRequestAndRelinkMakesANewRequest() async {
        let coordinator = AccountRefreshCoordinator()
        let id = UUID()
        var calls = 0
        var continuation: CheckedContinuation<Void, Never>?
        var joined = false
        let first = Task { @MainActor in
            await coordinator.run(for: id) {
                calls += 1
                await withCheckedContinuation { continuation = $0 }
                return true
            }
        }
        while continuation == nil { await Task.yield() }
        let second = Task { @MainActor in
            joined = true
            return await coordinator.run(for: id) { calls += 1; return false }
        }
        while !joined { await Task.yield() }
        continuation?.resume()
        let firstResult = await first.value
        let secondResult = await second.value
        XCTAssertTrue(firstResult)
        XCTAssertTrue(secondResult)
        XCTAssertEqual(calls, 1)
        let relinkResult = await coordinator.run(for: id, forceNew: true) { calls += 1; return true }
        XCTAssertTrue(relinkResult)
        XCTAssertEqual(calls, 2)
    }

    @MainActor
    func testBatchBoundsConcurrencyAndContinuesAfterOneFailure() async {
        let accounts = (0..<12).map { account("Account \($0)") }
        var active = 0
        var maximum = 0
        var completed = Set<UUID>()
        let result = await AccountRefreshBatch.run(accounts) { account in
            active += 1
            maximum = max(maximum, active)
            try? await Task.sleep(for: .milliseconds(5))
            active -= 1
            completed.insert(account.id)
            return account.id != accounts[3].id
        }
        XCTAssertFalse(result)
        XCTAssertEqual(completed.count, 12)
        XCTAssertGreaterThan(maximum, 1)
        XCTAssertLessThanOrEqual(maximum, 4)
    }

    @MainActor
    func testRelinkWaitsForAnOlderRefreshThenRunsItsOwnValidation() async {
        let coordinator = AccountRefreshCoordinator()
        let id = UUID()
        var continuation: CheckedContinuation<Void, Never>?
        var calls = 0
        var relinkStarted = false
        let first = Task { @MainActor in
            await coordinator.run(for: id) {
                calls += 1
                await withCheckedContinuation { continuation = $0 }
                return true
            }
        }
        while continuation == nil { await Task.yield() }
        let relink = Task { @MainActor in
            relinkStarted = true
            return await coordinator.run(for: id, forceNew: true) { calls += 1; return true }
        }
        while !relinkStarted { await Task.yield() }
        XCTAssertEqual(calls, 1)
        continuation?.resume()
        let firstResult = await first.value
        let relinkResult = await relink.value
        XCTAssertTrue(firstResult)
        XCTAssertTrue(relinkResult)
        XCTAssertEqual(calls, 2)
    }

    func testCompatibleRepeatedIDsStayDistinctAndStableAcrossReordering() throws {
        let windows: [[String: Any]] = [
            ["id": "weekly", "title": "Model A", "used_percent": 10, "resets_at": 1_900_000_000],
            ["id": "weekly", "title": "Model B", "used_percent": 30, "resets_at": 1_900_000_000],
        ]
        func parse(_ windows: [[String: Any]]) throws -> [UsageWindow] {
            try CompatibleAPIProvider.parseUsage(account: account("Gateway"),
                data: JSONSerialization.data(withJSONObject: ["windows": windows]), now: now).usageWindows
        }
        let original = try parse(windows)
        let reordered = try parse(windows.reversed())
        XCTAssertEqual(original.count, 2)
        XCTAssertEqual(Set(original.map(\.metricID)), Set(reordered.map(\.metricID)))
    }

    private func account(_ name: String, provider: ProviderID = .cliProxyAPI) -> MonitoredAccount {
        MonitoredAccount(id: UUID(), providerID: provider, displayName: name, workspaceID: "test", plan: nil, addedAt: now)
    }

    func testProxyOverRealHTTPAgainstLocalSimulation() async throws {
        guard let endpoint = ProcessInfo.processInfo.environment["WHENRESET_PROXY_SIMULATION_URL"] else {
            throw XCTSkip("Run the local CLIProxyAPI simulation and set WHENRESET_PROXY_SIMULATION_URL.")
        }
        let provider = CLIProxyAPIProvider()
        let accounts = try await provider.discover(endpoint: endpoint, key: "fixture-management-key")
        XCTAssertEqual(accounts.count, 3)
        for selected in accounts {
            let identity = try await provider.link(endpoint: endpoint, key: "fixture-management-key", selected: selected)
            XCTAssertTrue(identity.workspaceID.hasPrefix("cliproxy:"))
            XCTAssertEqual(identity.credentials.proxyAccount?.authIndex, selected.authIndex)
            let sample = try await provider.fetchUsage(account: account(selected.label), credentials: identity.credentials)
            XCTAssertFalse(sample.usageWindows.isEmpty)
            XCTAssertEqual(sample.accountProviderID, .cliProxyAPI)
        }
        for key in ["fixture-denied", "fixture-forbidden", "fixture-missing", "fixture-html", "fixture-redirect", "fixture-oversize"] {
            do {
                _ = try await provider.discover(endpoint: endpoint, key: key)
                XCTFail("Expected connection failure for \(key)")
            } catch {
                XCTAssertFalse(error.localizedDescription.contains("private-provider-detail"))
            }
        }
    }

    private func snapshot(account: MonitoredAccount, used: Double) -> UsageSnapshot {
        UsageSnapshot(accountID: account.id, providerName: account.providerDisplayName, accountName: account.displayName,
            plan: nil, primary: UsageWindow(title: "Session", usedPercent: used, resetsAt: now.addingTimeInterval(500), windowMinutes: 300),
            secondary: nil, availableResetCount: 0, resetCredits: [], fetchedAt: now)
    }
}
