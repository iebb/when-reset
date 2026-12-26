import Foundation

enum AccountQuotaFilter: String, CaseIterable, Identifiable {
    case all, attention, low, exhausted
    var id: String { rawValue }
    var title: String {
        switch self {
        case .all: "All accounts"
        case .attention: "Needs attention"
        case .low: "Low quota (≤20%)"
        case .exhausted: "Exhausted"
        }
    }
}

enum AccountQuotaSort: String, CaseIterable, Identifiable {
    case added, remaining, reset, name, provider
    var id: String { rawValue }
    var title: String {
        switch self {
        case .added: "Account order"
        case .remaining: "Least quota remaining"
        case .reset: "Next reset"
        case .name: "Account name"
        case .provider: "Provider"
        }
    }
}

struct AccountQuotaHealth: Equatable {
    var remainingPercent: Double?
    var nextReset: Date?
    var isStale: Bool
    var resetPending: Bool
    var hasFailure: Bool
    var needsAttention: Bool { isStale || resetPending || hasFailure }

    init(snapshot: UsageSnapshot?, hasFailure: Bool, now: Date = .now) {
        self.hasFailure = hasFailure
        guard let snapshot else {
            remainingPercent = nil; nextReset = nil; isStale = true; resetPending = false
            return
        }
        // Historical percentages must not masquerade as current capacity after their reset.
        let active = snapshot.usageWindows.filter { $0.resetsAt > now && $0.usedPercent.isFinite }
        let balance = snapshot.apiBalance
        remainingPercent = QuotaCapacity.options(active).first?.remaining
            ?? balance?.remainingPercent(at: now)
        nextReset = active.map(\.resetsAt).min()
        if let end = balance?.periodEnd, end > now,
           end < (balance?.accessExpiresAt ?? .distantFuture) {
            nextReset = min(nextReset ?? .distantFuture, end)
        }
        isStale = snapshot.isStale(at: now)
        resetPending = snapshot.needsConfirmation(at: now)
    }
}

enum QuotaDashboard {
    static func nextUpdate(in snapshots: [UUID: UsageSnapshot], after date: Date) -> Date {
        var next = date.addingTimeInterval(60)
        for snapshot in snapshots.values {
            if let boundary = snapshot.nextChange(after: date) { next = min(next, boundary) }
            let staleAt = snapshot.fetchedAt.addingTimeInterval(3601)
            if staleAt > date { next = min(next, staleAt) }
        }
        return next
    }

    static func providerMatches(_ provider: ProviderID, query: String) -> Bool {
        matches(query, in: [provider.displayName, provider.accountDescription, provider.rawValue])
    }

    static func accounts(_ accounts: [MonitoredAccount], snapshots: [UUID: UsageSnapshot],
                         failures: Set<UUID>, query: String, provider: ProviderID?,
                         filter: AccountQuotaFilter, sort: AccountQuotaSort,
                         now: Date = .now) -> [MonitoredAccount] {
        let visible = accounts.filter { account in
            guard provider == nil || provider == account.providerID,
                  matches(query, in: [account.resolvedDisplayName, account.providerDisplayName,
                                     snapshots[account.id]?.plan ?? account.plan ?? ""]) else { return false }
            let health = AccountQuotaHealth(snapshot: snapshots[account.id], hasFailure: failures.contains(account.id), now: now)
            return switch filter {
            case .all: true
            case .attention: health.needsAttention
            case .low: health.remainingPercent.map { $0 <= 20 } ?? false
            case .exhausted: health.remainingPercent.map { $0 <= 0 } ?? false
            }
        }
        guard sort != .added else { return visible }
        return visible.sorted { lhs, rhs in
            let left = AccountQuotaHealth(snapshot: snapshots[lhs.id], hasFailure: failures.contains(lhs.id), now: now)
            let right = AccountQuotaHealth(snapshot: snapshots[rhs.id], hasFailure: failures.contains(rhs.id), now: now)
            switch sort {
            case .remaining:
                if left.remainingPercent != right.remainingPercent {
                    return (left.remainingPercent ?? .infinity) < (right.remainingPercent ?? .infinity)
                }
            case .reset:
                if left.nextReset != right.nextReset {
                    return (left.nextReset ?? .distantFuture) < (right.nextReset ?? .distantFuture)
                }
            case .provider:
                if lhs.providerID != rhs.providerID {
                    return lhs.providerDisplayName.localizedStandardCompare(rhs.providerDisplayName) == .orderedAscending
                }
            case .name, .added: break
            }
            let comparison = lhs.resolvedDisplayName.localizedStandardCompare(rhs.resolvedDisplayName)
            if comparison != .orderedSame { return comparison == .orderedAscending }
            return lhs.id.uuidString < rhs.id.uuidString
        }
    }

    private static func matches(_ query: String, in values: [String]) -> Bool {
        let text = values.joined(separator: " ")
        return query.split(whereSeparator: \.isWhitespace).allSatisfy { text.localizedStandardContains(String($0)) }
    }
}

/// A shared request prevents simultaneous launch, timer, push, and manual refreshes rotating
/// the same OAuth refresh token twice. A newly linked credential always gets a fresh check.
@MainActor
final class AccountRefreshCoordinator {
    private var tasks: [UUID: Task<Bool, Never>] = [:]

    func run(for id: UUID, forceNew: Bool = false,
             operation: @escaping @MainActor @Sendable () async -> Bool) async -> Bool {
        if let existing = tasks[id] {
            let result = await existing.value
            if !forceNew { return result && !Task.isCancelled }
        }
        await wait(for: id)
        guard !Task.isCancelled else { return false }
        let task = Task {
            let result = await operation()
            self.tasks.removeValue(forKey: id)
            return result
        }
        tasks[id] = task
        return await withTaskCancellationHandler {
            await task.value
        } onCancel: { task.cancel() }
    }

    func cancel(for id: UUID) { tasks[id]?.cancel() }

    func wait(for id: UUID) async {
        while let existing = tasks[id] {
            _ = await existing.value
            if Task.isCancelled { return }
        }
    }
}

enum AccountRefreshBatch {
    @MainActor
    static func run(_ accounts: [MonitoredAccount], maximumConcurrentRequests: Int = 4,
                    operation: @escaping @MainActor @Sendable (MonitoredAccount) async -> Bool) async -> Bool {
        guard !Task.isCancelled else { return false }
        return await withTaskGroup(of: Bool.self) { group in
            var iterator = accounts.makeIterator()
            for _ in 0..<min(accounts.count, max(1, maximumConcurrentRequests)) {
                if let account = iterator.next() {
                    group.addTask { await operation(account) }
                }
            }
            var allSucceeded = true
            for await result in group {
                if !result { allSucceeded = false }
                if !Task.isCancelled, let account = iterator.next() {
                    group.addTask { await operation(account) }
                }
            }
            return allSucceeded && !Task.isCancelled
        }
    }
}
