import Foundation

extension APIBalance {
    func isExpired(at date: Date) -> Bool {
        (accessExpiresAt ?? .distantFuture) <= date || (periodEnd ?? .distantFuture) <= date
    }

    var nextBoundary: Date? { [periodEnd, accessExpiresAt].compactMap { $0 }.min() }

    func remainingPercent(at date: Date) -> Double? {
        guard !isExpired(at: date), !isUnlimited else { return nil }
        // A zero wallet is empty even when the provider has no concept of a total.
        if let remaining, remaining <= 0 { return 0 }
        return fractionRemaining.map { $0 * 100 }
    }
}

extension UsageSnapshot {
    func isStale(at date: Date) -> Bool {
        date.timeIntervalSince(fetchedAt) > 3_600 || fetchedAt.timeIntervalSince(date) > 300
    }

    var supportsLowQuotaAlerts: Bool {
        !usageWindows.isEmpty || (apiBalance?.fractionRemaining != nil && apiBalance?.nextBoundary != nil)
    }

    func activeCredits(at date: Date) -> [ResetCredit] {
        availableResetCredits.filter { ($0.expiresAt ?? .distantFuture) > date }
    }

    func remainingResetCount(at date: Date) -> Int {
        // Some providers send a total and only the next known expiry.
        let credits = availableResetCredits
        let expired = credits.count { ($0.expiresAt ?? .distantFuture) <= date }
        return max(availableResetCount, credits.count) - expired
    }

    func needsConfirmation(at date: Date) -> Bool {
        usageWindows.contains { $0.resetsAt <= date }
            || apiBalance?.isExpired(at: date) == true
            || availableResetCredits.contains { ($0.expiresAt ?? .distantFuture) <= date }
    }

    func nextChange(after date: Date) -> Date? {
        (usageWindows.map(\.resetsAt) + [nextBankedResetExpiry(after: date), apiBalance?.nextBoundary]
            .compactMap { $0 }).filter { $0 > date }.min()
    }

    func forExternalDisplay(hideNames: Bool) -> Self {
        guard hideNames else { return self }
        var result = self
        result.accountName = accountProviderID?.displayName ?? "Account"
        result.providerName = result.accountName
        result.plan = nil
        return result
    }
}

struct AccountLink: Equatable, Sendable {
    let accountID: UUID
    let refresh: Bool

    init(_ accountID: UUID, refresh: Bool = false) {
        self.accountID = accountID
        self.refresh = refresh
    }

    var url: URL {
        URL(string: "whenreset://account/\(accountID.uuidString)" + (refresh ? "/refresh" : ""))!
    }

    init?(url: URL) {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme == "whenreset", parts.host == "account",
              parts.user == nil, parts.password == nil, parts.port == nil,
              parts.fragment == nil, parts.query == nil,
              let first = parts.path.split(separator: "/").first,
              let id = UUID(uuidString: String(first)) else { return nil }
        self.init(id, refresh: parts.path.hasSuffix("/refresh"))
        guard self.url.absoluteString.lowercased() == url.absoluteString.lowercased() else { return nil }
    }
}
