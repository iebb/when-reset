import XCTest
@testable import WhenReset

final class QuotaInsightsTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 2_000_000_000)
    private func date(_ seconds: Double) -> Date { now.addingTimeInterval(seconds) }

    private func account(_ name: String) -> MonitoredAccount {
        MonitoredAccount(id: UUID(), providerID: .claude, displayName: name,
                         workspaceID: name, plan: "Pro", addedAt: now)
    }

    private func sample(_ account: MonitoredAccount, remaining: Double = 20) -> UsageSnapshot {
        UsageSnapshot(accountID: account.id, providerName: "Claude", accountName: account.displayName,
                      accountProviderID: account.providerID, plan: account.plan,
                      primary: .init(title: "Session", usedPercent: 100 - remaining,
                                     resetsAt: date(3600), windowMinutes: 300),
                      secondary: nil, availableResetCount: 0, resetCredits: [], fetchedAt: now)
    }

    func testCreditCountSubtractsOnlyKnownExpirations() {
        var snapshot = sample(account("Home"))
        snapshot.availableResetCount = 2
        snapshot.resetCredits = [
            .init(id: "a", expiresAt: date(30), status: "available"),
            .init(id: "b", expiresAt: date(60), status: nil),
            .init(id: "c", expiresAt: date(120), status: "used")
        ]
        XCTAssertEqual(snapshot.remainingResetCount(at: now), 2)
        XCTAssertEqual(snapshot.remainingResetCount(at: date(30)), 1)
        XCTAssertEqual(snapshot.activeCredits(at: date(30)).map(\.id), ["b"])
        XCTAssertEqual(snapshot.nextBankedResetExpiry(after: date(30)), date(60))
        XCTAssertEqual(snapshot.nextChange(after: date(30)), date(60))
        XCTAssertEqual(MacUsagePresentation.availableResetCount(in: snapshot, after: date(60)), 0)
        XCTAssertTrue(snapshot.needsConfirmation(at: date(60)))
        snapshot.availableResetCount = 3
        XCTAssertEqual(snapshot.remainingResetCount(at: date(60)), 1)
        snapshot.resetCredits = [.init(id: "d", expiresAt: nil, status: nil)]
        snapshot.availableResetCount = 0
        XCTAssertEqual(snapshot.remainingResetCount(at: date(60)), 1)
    }

    func testDashboardWakesAtEachBoundaryBeforeNextMinute() {
        let acct = account("Clock")
        var s = sample(acct)
        s.primary?.resetsAt = date(9)
        s.resetCredits = [.init(id: "one", expiresAt: date(10), status: nil)]
        s.fetchedAt = date(-3581)
        let data = [acct.id: s]
        XCTAssertEqual(QuotaDashboard.nextUpdate(in: data, after: now), date(9))
        XCTAssertEqual(QuotaDashboard.nextUpdate(in: data, after: date(9)), date(10))
        XCTAssertEqual(QuotaDashboard.nextUpdate(in: data, after: date(10)), date(20))
        XCTAssertEqual(QuotaDashboard.nextUpdate(in: data, after: date(20)), date(80))
    }

    func testWalletAndPeriodBoundariesDoNotInventAvailability() {
        let acct = account("API")
        var snapshot = sample(acct)
        snapshot.primary = nil
        snapshot.apiBalance = APIBalance(title: "Points", currencyCode: "USD", spent: 0, remaining: 0, kind: .wallet)
        func health() -> AccountQuotaHealth {
            AccountQuotaHealth(snapshot: snapshot, hasFailure: false, now: now)
        }
        XCTAssertEqual(health().remainingPercent, 0)
        XCTAssertEqual(QuotaDashboard.accounts([acct], snapshots: [acct.id: snapshot], failures: [],
            query: "", provider: nil, filter: .exhausted, sort: .added, now: now), [acct])
        snapshot.apiBalance?.remaining = 50
        XCTAssertNil(health().remainingPercent)
        snapshot.apiBalance = .init(title: "Budget", currencyCode: "USD", spent: 80,
                                    limit: 100, remaining: 20, periodEnd: date(90), kind: .budget)
        XCTAssertEqual(health().remainingPercent, 20)
        XCTAssertEqual(health().nextReset, date(90))
        snapshot.apiBalance?.periodEnd = now
        XCTAssertNil(health().remainingPercent)
        XCTAssertTrue(health().resetPending)
        snapshot.apiBalance?.periodEnd = date(100)
        snapshot.apiBalance?.accessExpiresAt = date(-1)
        XCTAssertNil(health().remainingPercent)
        XCTAssertNil(health().nextReset)
        XCTAssertTrue(health().needsAttention)
    }

    func testRankingsRespectSharedCapsWithoutConflatingModelPools() {
        let a = account("Home"), b = account("Work")
        var first = sample(a, remaining: 90)
        first.secondary = .init(title: "Week", usedPercent: 65, resetsAt: date(86400), windowMinutes: 10080)
        first.extraWindows = [.init(title: "Sonnet weekly", usedPercent: 100, resetsAt: date(86400),
                                     windowMinutes: 10080, kind: .additional, quotaPool: "Sonnet")]
        var second = sample(b, remaining: 30)
        second.extraWindows = [.init(title: "Sonnet weekly", usedPercent: 20, resetsAt: date(86400),
                                      windowMinutes: 10080, kind: .additional, quotaPool: "Sonnet")]
        func ranked(_ pool: String? = nil, failures: Set<UUID> = []) -> [AccountRecommendation] {
            AccountRecommendation.ranked(accounts: [a, b], snapshots: [a.id: first, b.id: second],
                                         failures: failures, pool: pool, now: now)
        }
        XCTAssertEqual(ranked().map(\.id), [a.id, b.id])
        XCTAssertEqual(ranked().first?.capacity.remaining, 35)
        XCTAssertEqual(AccountQuotaHealth(snapshot: first, hasFailure: false, now: now).remainingPercent, 35)
        XCTAssertEqual(ranked("Sonnet").map(\.id), [b.id])
        XCTAssertEqual(ranked("Sonnet").first?.capacity.remaining, 30)
        XCTAssertTrue(ranked("Sonnet", failures: [b.id]).isEmpty)
        first.primary?.resetsAt = now
        second.fetchedAt = date(-3601)
        XCTAssertTrue(ranked().isEmpty)
    }

    func testModelOnlyPoolsKeepTheirOwnWeeklyCaps() {
        let acct = account("Pools")
        var s = sample(acct)
        s.primary?.quotaPool = "GPT"
        s.extraWindows = [
            .init(title: "GPT weekly", usedPercent: 99, resetsAt: date(8000),
                  windowMinutes: 10080, quotaPool: "GPT"),
            .init(title: "Other", usedPercent: 35, resetsAt: date(1000),
                  windowMinutes: 300, quotaPool: "Other")
        ]
        let options = QuotaCapacity.options(s.usageWindows)
        XCTAssertEqual(options.map(\.remaining), [65, 1])
        XCTAssertEqual(options.compactMap(\.pool), ["Other", "GPT"])
    }

    func testProxyModelBucketsWithSameWindowStaySeparate() throws {
        let acct = account("Proxy")
        let data = Data(#"""
        {"groups":[{"displayName":"Gemini","buckets":[
          {"bucketId":"fast","window":"5h","remainingFraction":0.75,"resetTime":2000003000},
          {"bucketId":"pro","window":"5h","remainingFraction":0,"resetTime":2000003000}
        ]}]}
        """#.utf8)
        let s = try CLIProxyAPIProvider.antigravitySnapshot(account: acct, data: data, now: now)
        let options = QuotaCapacity.options(s.usageWindows)
        XCTAssertEqual(options.compactMap(\.pool), ["Gemini · fast", "Gemini · pro"])
        XCTAssertEqual(options.map(\.remaining), [75, 0])
    }

    func testTimelineIncludesEveryActiveCreditAndOnlyFutureVisibleEvents() {
        let acct = account("Timeline")
        var s = sample(acct)
        s.secondary = .init(title: "Weekly", usedPercent: 20, resetsAt: date(4000), windowMinutes: 10080)
        s.apiBalance = .init(title: "Budget", currencyCode: "USD", spent: 10,
                             periodEnd: date(200), accessExpiresAt: date(7000))
        s.resetCredits = [
            .init(id: "a", expiresAt: date(300), status: nil),
            .init(id: "b", expiresAt: date(100), status: nil),
            .init(id: "c", expiresAt: now, status: nil)
        ]
        let filtered = s.filtered(using: .init(hiddenMetricIDs: ["weekly"]))
        let events = QuotaMoment.upcoming(accounts: [acct], snapshots: [acct.id: filtered], now: now)
        XCTAssertEqual(events.map(\.date), [100, 200, 300, 3600, 7000].map { date($0) })
        XCTAssertEqual(events.map(\.kind), [.credit, .budget, .credit, .quota, .key])
    }

    func testForecastRequiresRecentRealSamplesInSameCycle() throws {
        let acct = account("Forecast")
        var s = sample(acct, remaining: 20)
        let window = try XCTUnwrap(s.primary)
        var history = [UsageHistoryPoint]()
        for i in 0..<4 {
            let time = date(Double(-300 * i))
            history.append(.init(accountID: acct.id, providerID: .claude, metricID: window.metricID,
                metricTitle: "Session", kind: .fiveHour, windowMinutes: 300, remainingPercent: Double(20 + 5 * i),
                recordedAt: time, resetsAt: window.resetsAt, secondsUntilReset: window.resetsAt.timeIntervalSince(time),
                source: .background, plan: "Pro"))
        }
        func forecast() -> QuotaForecast? {
            QuotaForecast.estimate(window: window, snapshot: s, history: history, now: now)
        }
        XCTAssertEqual(forecast(), .emptyBy(date(1200)))
        history[2].isSyntheticMissingQuota = true
        XCTAssertNil(forecast())
        history[2].isSyntheticMissingQuota = nil
        history[1].plan = "Free"
        XCTAssertNil(forecast())
        history[1].plan = "Pro"
        history[2].resetsAt = date(10000)
        XCTAssertNil(forecast())
        history[2].resetsAt = window.resetsAt
        history[2].remainingPercent = 10
        XCTAssertNil(forecast())
        for i in history.indices { history[i].remainingPercent = 20 + Double(i) }
        XCTAssertEqual(forecast(), .lastsUntilReset)
        s.fetchedAt = date(-4000)
        XCTAssertNil(forecast())
        s.fetchedAt = now
        history.removeLast()
        XCTAssertNil(forecast())
    }

    func testLowQuotaAlertOncePerMetricPerCycleAcrossRelaunch() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let acct = account("Alerts")
        let settings = AccountMonitorSettings(notifyAboutResets: false, lowQuotaThreshold: 20)
        let store = UsageHistoryStore(fileURL: file)
        var s = sample(acct)
        let initial = try await store.record(snapshot: s, account: acct, source: .background,
            notificationsEnabled: false, accountSettings: settings, now: now)
        XCTAssertEqual(initial.pendingNotifications.map(\.kind), [.lowQuota])
        try await store.markNotificationsDelivered(Set(initial.pendingNotifications.map(\.id)), now: now)
        let restarted = UsageHistoryStore(fileURL: file)
        s.fetchedAt = date(120)
        s.primary?.resetsAt = date(3660)
        let next = try await restarted.record(snapshot: s, account: acct, source: .server,
            notificationsEnabled: false, accountSettings: settings, now: s.fetchedAt)
        XCTAssertTrue(next.pendingNotifications.isEmpty)
        s.fetchedAt = date(3700)
        s.primary?.resetsAt = date(22000)
        let fresh = try await restarted.record(snapshot: s, account: acct, source: .manual,
            notificationsEnabled: false, accountSettings: settings, now: s.fetchedAt)
        XCTAssertEqual(fresh.pendingNotifications.map(\.kind), [.lowQuota])
    }

    func testRecoveryCancelsUndeliveredLowQuotaAndBudgetStopsAtKeyExpiry() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let acct = account("Budget")
        let settings = AccountMonitorSettings(lowQuotaThreshold: 10)
        let store = UsageHistoryStore(fileURL: file)
        var s = sample(acct, remaining: 5)
        s.apiBalance = .init(title: "Budget", currencyCode: "USD", spent: 99, limit: 100, remaining: 1,
                             periodEnd: date(7200), accessExpiresAt: date(600), kind: .budget)
        let low = try await store.record(snapshot: s, account: acct, source: .manual,
                                         accountSettings: settings, now: now)
        XCTAssertEqual(low.pendingNotifications.count, 2)
        s.fetchedAt = date(120)
        s.primary?.usedPercent = 10
        let recovered = try await store.record(snapshot: s, account: acct, source: .background,
                                               accountSettings: settings, now: s.fetchedAt)
        XCTAssertEqual(recovered.pendingNotifications.compactMap(\.metricID), ["api-balance"])
        let expired = try await store.load(now: date(600))
        XCTAssertTrue(expired.pendingNotifications.isEmpty)
    }

    func testLowQuotaSuppressesHiddenExpiredDisabledAndDemoLimits() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let store = UsageHistoryStore(fileURL: file)
        for condition in ["hidden", "expired", "disabled", "demo", "stale", "above"] {
            var acct = account(condition)
            var settings = AccountMonitorSettings(lowQuotaThreshold: 10)
            var s = sample(acct, remaining: 5)
            switch condition {
            case "hidden": settings.hiddenMetricIDs = ["five_hour"]
            case "expired": s.primary?.resetsAt = now
            case "disabled": settings.lowQuotaThreshold = nil
            case "demo": acct.workspaceID = MonitoredAccount.demoWorkspaceID
            case "stale": s.fetchedAt = date(-5000)
            default: s.primary?.usedPercent = 89
            }
            let result = try await store.record(snapshot: s, account: acct, source: .launch,
                                                 accountSettings: settings, now: now)
            XCTAssertTrue(result.pendingNotifications.isEmpty, condition)
        }
    }

    func testPrivacyAndAccountRoutes() throws {
        let acct = account("private@example.com")
        let snapshot = sample(acct)
        XCTAssertEqual(snapshot.forExternalDisplay(hideNames: false), snapshot)
        let hidden = snapshot.forExternalDisplay(hideNames: true)
        XCTAssertEqual(hidden.resolvedAccountName, "Claude")
        XCTAssertNil(hidden.plan)
        let target = UsageActivityTarget(id: "1", kind: .quota, accountName: acct.displayName, accountSymbolName: nil,
                                         providerID: .claude, title: "Test", expiresAt: date(1))
        let state = UsageActivityAttributes.ContentState(targets: [target], updatedAt: now)
        XCTAssertEqual(state.displayTargets(at: now, hideNames: true).first?.accountName, "Claude")
        XCTAssertTrue(state.displayTargets(at: date(1), hideNames: false).isEmpty)
        for refresh in [true, false] {
            let link = AccountLink(acct.id, refresh: refresh)
            XCTAssertEqual(AccountLink(url: link.url), link)
            for suffix in ["?other", "#other", "/other", "/refresh/other"] {
                XCTAssertNil(AccountLink(url: try XCTUnwrap(URL(string: link.url.absoluteString + suffix))))
            }
        }
        XCTAssertNil(AccountLink(url: try XCTUnwrap(URL(string: "whenreset://worker/\(acct.id)"))))
    }

    func testRefreshPolicyBackoffAndRecovery() {
        var policy = AutomaticRefreshPolicy()
        var s = sample(account("Smart"))
        XCTAssertFalse(policy.due(snapshot: s, now: now, onActivation: true))
        s.fetchedAt = date(-3700)
        XCTAssertTrue(policy.due(snapshot: s, now: now, onActivation: true))
        XCTAssertFalse(policy.due(snapshot: s, now: now, onActivation: false))
        s.primary?.resetsAt = now
        XCTAssertTrue(policy.due(snapshot: s, now: now, onActivation: false))
        for delay in [60, 120, 240, 480, 960, 1800, 1800] {
            policy.record(success: false, now: now)
            XCTAssertEqual(policy.nextAttempt, date(Double(delay)))
            XCTAssertFalse(policy.due(snapshot: nil, now: policy.nextAttempt.addingTimeInterval(-1), onActivation: true))
            XCTAssertTrue(policy.due(snapshot: nil, now: policy.nextAttempt, onActivation: false))
        }
        policy.record(success: true, now: now)
        XCTAssertEqual(policy.failures, 0)
    }

    func testPreviousSettingsDecodeWithSafeDefaults() throws {
        let data = Data("{}".utf8)
        XCTAssertNil(try JSONDecoder().decode(AccountMonitorSettings.self, from: data).lowQuotaThreshold)
        XCTAssertTrue(try JSONDecoder().decode(GlobalRefreshSettings.self, from: data).smartRefresh)
    }
}
