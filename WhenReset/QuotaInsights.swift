import Foundation

extension UsageWindow {
    /// Only explicitly separate pools can be used independently. Unclassified limits
    /// (including additional monthly caps) still constrain the whole account.
    var poolName: String? {
        if let quotaPool, !quotaPool.isEmpty { return quotaPool }
        if metricID.hasPrefix("additional:") || metricID.hasPrefix("copilot:")
            || metricID.hasPrefix("cliproxy:claude:seven_day_") { return title }
        return nil
    }
}

struct QuotaCapacity: Equatable {
    let pool: String?
    let limit: UsageWindow
    var remaining: Double { limit.remainingPercent }

    static func options(_ windows: [UsageWindow]) -> [Self] {
        let general = windows.filter { $0.poolName == nil }
        let grouped = Dictionary(grouping: windows.filter { $0.poolName != nil }, by: \.poolName)
        var result: [Self] = []
        func append(_ name: String?, _ limits: [UsageWindow]) {
            if let limit = limits.min(by: { $0.remainingPercent < $1.remainingPercent }) {
                result.append(Self(pool: name, limit: limit))
            }
        }
        if !general.isEmpty { append(nil, general) }
        for (name, limits) in grouped { append(name, limits + general) }
        return result.sorted {
            if $0.remaining != $1.remaining { return $0.remaining > $1.remaining }
            return ($0.pool ?? "") < ($1.pool ?? "")
        }
    }
}

struct AccountRecommendation: Identifiable {
    let account: MonitoredAccount
    let capacity: QuotaCapacity
    let fetchedAt: Date
    var id: UUID { account.id }

    static func ranked(accounts: [MonitoredAccount], snapshots: [UUID: UsageSnapshot],
                       failures: Set<UUID>, pool: String?, now: Date) -> [Self] {
        accounts.compactMap { account -> Self? in
            guard !account.isDemo, !failures.contains(account.id),
                  let sample = snapshots[account.id], !sample.isStale(at: now) else { return nil }
            let relevant = sample.usageWindows.filter { $0.poolName == nil || pool == nil || $0.poolName == pool }
            let shared = relevant.filter { $0.poolName == nil }
            guard shared.allSatisfy({ $0.resetsAt > now && $0.usedPercent.isFinite }) else { return nil }
            let expiredPools = Set(relevant.filter { $0.resetsAt <= now || !$0.usedPercent.isFinite }.compactMap(\.poolName))
            let options = QuotaCapacity.options(relevant.filter { !expiredPools.contains($0.poolName ?? "") })
            guard let best = options.first(where: { pool == nil || $0.pool == pool }), best.remaining > 0 else { return nil }
            return Self(account: account, capacity: best, fetchedAt: sample.fetchedAt)
        }.sorted {
            if $0.capacity.remaining != $1.capacity.remaining { return $0.capacity.remaining > $1.capacity.remaining }
            if $0.fetchedAt != $1.fetchedAt { return $0.fetchedAt > $1.fetchedAt }
            return $0.account.id.uuidString < $1.account.id.uuidString
        }
    }
}

struct QuotaMoment: Identifiable, Equatable {
    enum Kind: String { case quota, credit, budget, key }
    var id: String
    var account: MonitoredAccount
    var title: String
    var date: Date
    var kind: Kind

    static func upcoming(accounts: [MonitoredAccount], snapshots: [UUID: UsageSnapshot],
                         now: Date) -> [Self] {
        var events: [Self] = []
        for account in accounts {
            guard let snapshot = snapshots[account.id] else { continue }
            func add(_ kind: Kind, _ key: String, _ title: String, _ date: Date?) {
                guard let date, date > now else { return }
                events.append(.init(id: "\(account.id):\(kind.rawValue):\(key)", account: account,
                                    title: title, date: date, kind: kind))
            }
            for window in snapshot.usageWindows {
                add(.quota, window.metricID, window.displayTitle, window.resetsAt)
            }
            for credit in snapshot.availableResetCredits {
                add(.credit, credit.id, "Banked reset expires", credit.expiresAt)
            }
            if let balance = snapshot.apiBalance {
                add(.key, "access", "Key expires", balance.accessExpiresAt)
                if let end = balance.periodEnd, end < (balance.accessExpiresAt ?? .distantFuture) {
                    add(.budget, "period", "\(balance.title) period ends", end)
                }
            }
        }
        var seen: Set<String> = []
        return events.sorted {
            $0.date == $1.date ? $0.id < $1.id : $0.date < $1.date
        }.filter { seen.insert($0.id).inserted }
    }
}

enum QuotaForecast: Equatable {
    case lastsUntilReset
    case emptyBy(Date)

    static let lookback: TimeInterval = 6 * 3600

    /// Use the most recent uninterrupted stretch of real samples in this cycle.
    /// Never extrapolate over a recovery, missing hour, plan change, or synthetic fill.
    static func estimate(window: UsageWindow, snapshot: UsageSnapshot, history: some Sequence<UsageHistoryPoint>,
                         now: Date) -> Self? {
        guard !snapshot.isStale(at: now), window.resetsAt > now, window.remainingPercent > 0 else { return nil }
        let eligible = history.filter {
            $0.accountID == snapshot.accountID && $0.metricID == window.metricID
                && $0.recordedAt <= snapshot.fetchedAt
                && $0.recordedAt >= snapshot.fetchedAt.addingTimeInterval(-lookback)
        }.sorted { $0.recordedAt > $1.recordedAt }
        guard let last = eligible.first, abs(last.recordedAt.timeIntervalSince(snapshot.fetchedAt)) <= 2,
              abs(last.remainingPercent - window.remainingPercent) < 0.01 else { return nil }
        var oldest = last
        var count = 0
        for point in eligible {
            guard !point.representsSyntheticMissingQuota, point.source != .demo,
                  point.remainingPercent.isFinite, point.plan == last.plan,
                  point.windowMinutes == last.windowMinutes,
                  abs(point.resetsAt.timeIntervalSince(window.resetsAt)) <= 120,
                  oldest.recordedAt.timeIntervalSince(point.recordedAt) <= 3600,
                  point.remainingPercent >= oldest.remainingPercent else { break }
            if count == 0 || point.recordedAt != oldest.recordedAt { count += 1 }
            oldest = point
        }
        let span = last.recordedAt.timeIntervalSince(oldest.recordedAt)
        let drop = oldest.remainingPercent - last.remainingPercent
        guard count >= 4, span >= 900, drop >= 2 else { return nil }
        let zero = last.recordedAt.addingTimeInterval(last.remainingPercent * span / drop)
        guard zero > now else { return nil }
        return zero < window.resetsAt ? .emptyBy(zero) : .lastsUntilReset
    }
}

struct AutomaticRefreshPolicy {
    private(set) var failures = 0
    private(set) var nextAttempt: Date = .distantPast

    mutating func record(success: Bool, now: Date) {
        failures = success ? 0 : min(6, failures + 1)
        // Cached Worker responses may still contain the same past reset.
        let delay = success ? 0 : min(1800, 60 << (failures - 1))
        nextAttempt = now.addingTimeInterval(TimeInterval(delay))
    }

    func due(snapshot: UsageSnapshot?, now: Date, onActivation: Bool) -> Bool {
        guard now >= nextAttempt else { return false }
        if failures > 0 { return true }
        guard let snapshot else { return onActivation }
        return snapshot.needsConfirmation(at: now) || (onActivation && snapshot.isStale(at: now))
    }
}
