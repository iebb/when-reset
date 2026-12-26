import Foundation

enum SharedSnapshotStore {
    static let suiteName = "group.ad.neko.when"
    static var hidesAccountNames: Bool {
        get { UserDefaults(suiteName: suiteName)?.bool(forKey: "hideAccountNames") ?? false }
        set { UserDefaults(suiteName: suiteName)?.set(newValue, forKey: "hideAccountNames") }
    }
    private static let snapshotsKey = "usageSnapshots.v1"

    static func load() -> [UsageSnapshot] {
        guard let data = UserDefaults(suiteName: suiteName)?.data(forKey: snapshotsKey) else { return [] }
        return (try? JSONDecoder().decode([UsageSnapshot].self, from: data)) ?? []
    }

    static func save(_ snapshots: [UsageSnapshot]) {
        guard let data = try? JSONEncoder().encode(snapshots) else { return }
        UserDefaults(suiteName: suiteName)?.set(data, forKey: snapshotsKey)
    }

    static func loadHistoryPoints(now: Date = .now) -> [UsageHistoryPoint] {
        let fileURL = UsageHistoryStore.defaultFileURL()
        guard let data = try? Data(contentsOf: fileURL),
              let archive = try? JSONDecoder().decode(UsageHistoryArchive.self, from: data),
              archive.schemaVersion <= UsageHistoryArchive.currentSchemaVersion else {
            return []
        }
        let cutoff = now.addingTimeInterval(-UsageHistoryStore.retentionInterval)
        return archive.points
            .filter { $0.recordedAt >= cutoff && $0.recordedAt <= now.addingTimeInterval(5 * 60) }
            .sorted {
                if $0.recordedAt != $1.recordedAt { return $0.recordedAt < $1.recordedAt }
                if $0.accountID != $1.accountID {
                    return $0.accountID.uuidString < $1.accountID.uuidString
                }
                return $0.metricID < $1.metricID
            }
    }
}

enum UsageRefreshSource: String, Codable, Hashable, Sendable {
    case launch
    case manual
    case accountLink
    case background
    case server
    case demo
}

struct UsageHistoryPoint: Codable, Hashable, Identifiable, Sendable {
    var accountID: UUID
    var providerID: ProviderID
    var metricID: String
    var metricTitle: String
    var kind: UsageWindowKind?
    var windowMinutes: Int?
    var remainingPercent: Double
    var recordedAt: Date
    var resetsAt: Date
    var secondsUntilReset: TimeInterval
    var source: UsageRefreshSource
    var plan: String? = nil
    var isSyntheticMissingQuota: Bool? = nil
    var rowTag: String? = nil

    var representsSyntheticMissingQuota: Bool { isSyntheticMissingQuota == true }

    var id: String {
        resolvedRowTag
    }

    var resolvedRowTag: String {
        rowTag ?? Self.makeRowTag(
            accountID: accountID,
            metricID: metricID,
            recordedAt: recordedAt
        )
    }

    var deduplicationKey: String {
        "\(accountID.uuidString.lowercased()):\(metricID):\(Int64(recordedAt.timeIntervalSince1970.rounded(.down)))"
    }

    static func makeRowTag(accountID: UUID, metricID: String, recordedAt: Date) -> String {
        let encodedMetric = Data(metricID.utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        let seconds = Int64(recordedAt.timeIntervalSince1970.rounded(.down))
        return "h1.\(accountID.uuidString.lowercased()).\(encodedMetric).\(seconds)"
    }
}

struct UsageHistoryLineChartPoint: Identifiable, Equatable, Sendable {
    let id: String
    let point: UsageHistoryPoint
    let segmentID: String
    let isGapConnector: Bool
}

enum UsageHistoryLineSegmentation {
    static let dashedGapThreshold: TimeInterval = 60 * 60

    static func chartPoints(
        from points: [UsageHistoryPoint],
        seriesID: String
    ) -> [UsageHistoryLineChartPoint] {
        let sorted = points.sorted { $0.recordedAt < $1.recordedAt }
        guard let first = sorted.first else { return [] }

        var solidSegment = 0
        var result = [UsageHistoryLineChartPoint(
            id: "\(seriesID):solid:0:0",
            point: first,
            segmentID: "\(seriesID):solid:0",
            isGapConnector: false
        )]

        for index in sorted.indices.dropFirst() {
            let previous = sorted[index - 1]
            let current = sorted[index]
            if current.recordedAt.timeIntervalSince(previous.recordedAt) > dashedGapThreshold {
                let gapSegmentID = "\(seriesID):gap:\(index)"
                result.append(UsageHistoryLineChartPoint(
                    id: "\(gapSegmentID):lower",
                    point: previous,
                    segmentID: gapSegmentID,
                    isGapConnector: true
                ))
                result.append(UsageHistoryLineChartPoint(
                    id: "\(gapSegmentID):upper",
                    point: current,
                    segmentID: gapSegmentID,
                    isGapConnector: true
                ))
                solidSegment += 1
            }
            result.append(UsageHistoryLineChartPoint(
                id: "\(seriesID):solid:\(solidSegment):\(index)",
                point: current,
                segmentID: "\(seriesID):solid:\(solidSegment)",
                isGapConnector: false
            ))
        }
        return result
    }

    /// Reduces chart cost without reclassifying intentionally skipped samples as missing data.
    /// Gap connectors are computed from the complete source series first, then always retained.
    static func downsampledChartPoints(
        from points: [UsageHistoryPoint],
        seriesID: String,
        maximumSolidPoints: Int
    ) -> [UsageHistoryLineChartPoint] {
        let segmented = chartPoints(from: points, seriesID: seriesID)
        let solidCount = segmented.lazy.filter { !$0.isGapConnector }.count
        guard maximumSolidPoints > 1, solidCount > maximumSolidPoints else { return segmented }

        let stride = max(1, Int(ceil(Double(solidCount) / Double(maximumSolidPoints))))
        var lastSolidIndexBySegment: [String: Int] = [:]
        for (index, point) in segmented.enumerated() where !point.isGapConnector {
            lastSolidIndexBySegment[point.segmentID] = index
        }

        var ordinalBySegment: [String: Int] = [:]
        return segmented.enumerated().compactMap { index, chartPoint in
            guard !chartPoint.isGapConnector else { return chartPoint }
            let ordinal = ordinalBySegment[chartPoint.segmentID, default: 0]
            ordinalBySegment[chartPoint.segmentID] = ordinal + 1
            let isEndpoint = ordinal == 0 || lastSolidIndexBySegment[chartPoint.segmentID] == index
            return isEndpoint || ordinal.isMultiple(of: stride) ? chartPoint : nil
        }
    }
}

struct UsageNotificationEvent: Codable, Hashable, Identifiable, Sendable {
    enum Kind: String, Codable, Hashable, Sendable {
        case quotaReset
        case probableEarlyReset
        case probableEarlyWeeklyReset
        case newBankedReset
        case lowQuota
    }

    var id: String
    var accountID: UUID
    var kind: Kind
    var title: String
    var body: String
    var createdAt: Date
    fileprivate var deduplicationKey: String
    var metricID: String?
    var validUntil: Date?
    var threshold: Int?
}

struct UsageHistoryLoadResult: Sendable {
    var points: [UsageHistoryPoint]
    var pendingNotifications: [UsageNotificationEvent]
}

struct UsageHistoryRecordResult: Sendable {
    var points: [UsageHistoryPoint]
    var pendingNotifications: [UsageNotificationEvent]
}

private struct BankedCreditObservation: Codable, Hashable, Sendable {
    var id: String
    var expiresAt: Date?
    var grantedAt: Date?
}

private struct SeenBankedCredit: Codable, Hashable, Sendable {
    var lastSeenAt: Date
    var expiresAt: Date?
}

private struct PendingWeeklyRecovery: Codable, Hashable, Sendable {
    var previousRemainingPercent: Double
    var currentRemainingPercent: Double
    var previousResetAt: Date
    var observedAt: Date
}

private struct PendingCreditConsumption: Codable, Hashable, Sendable {
    var creditIDs: [String]
    var observedAt: Date
}

private struct UsageAlertDetectorState: Codable, Hashable, Sendable {
    var sourceIdentity: String
    var lastObservedAt: Date
    var metricObservations: [String: UsageHistoryPoint]
    var weeklyObservation: UsageHistoryPoint?
    var creditBaselineEstablished: Bool
    var availableCredits: [String: BankedCreditObservation]
    var seenCredits: [String: SeenBankedCredit]
    var lastAvailableResetCount: Int?
    var lowQuotaCycles: [String: Date] = [:]
    var pendingWeeklyRecovery: PendingWeeklyRecovery?
    var pendingCreditConsumption: PendingCreditConsumption?

    init(sourceIdentity: String, lastObservedAt: Date, points: [UsageHistoryPoint],
         weeklyObservation: UsageHistoryPoint?,
         credits: [BankedCreditObservation], availableResetCount: Int) {
        self.sourceIdentity = sourceIdentity
        self.lastObservedAt = lastObservedAt
        metricObservations = Dictionary(
            points.map { ($0.metricID, $0) },
            uniquingKeysWith: { _, latest in latest }
        )
        self.weeklyObservation = weeklyObservation
        creditBaselineEstablished = !credits.isEmpty || availableResetCount == 0
        availableCredits = Dictionary(
            credits.map { ($0.id, $0) },
            uniquingKeysWith: { existing, candidate in
                (candidate.expiresAt ?? .distantPast) > (existing.expiresAt ?? .distantPast)
                    ? candidate : existing
            }
        )
        seenCredits = Dictionary(
            credits.map {
                ($0.id, SeenBankedCredit(lastSeenAt: lastObservedAt, expiresAt: $0.expiresAt))
            },
            uniquingKeysWith: { existing, candidate in
                (candidate.expiresAt ?? .distantPast) > (existing.expiresAt ?? .distantPast)
                    ? candidate : existing
            }
        )
        lastAvailableResetCount = availableResetCount
        pendingWeeklyRecovery = nil
        pendingCreditConsumption = nil
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        sourceIdentity = try values.decode(String.self, forKey: .sourceIdentity)
        lastObservedAt = try values.decode(Date.self, forKey: .lastObservedAt)
        weeklyObservation = try values.decodeIfPresent(UsageHistoryPoint.self,
                                                       forKey: .weeklyObservation)
        metricObservations = try values.decodeIfPresent(
            [String: UsageHistoryPoint].self,
            forKey: .metricObservations
        ) ?? weeklyObservation.map { [$0.metricID: $0] } ?? [:]
        creditBaselineEstablished = try values.decodeIfPresent(
            Bool.self,
            forKey: .creditBaselineEstablished
        ) ?? false
        availableCredits = try values.decodeIfPresent(
            [String: BankedCreditObservation].self,
            forKey: .availableCredits
        ) ?? [:]
        seenCredits = try values.decodeIfPresent(
            [String: SeenBankedCredit].self,
            forKey: .seenCredits
        ) ?? [:]
        lowQuotaCycles = try values.decodeIfPresent([String: Date].self, forKey: .lowQuotaCycles) ?? [:]
        lastAvailableResetCount = try values.decodeIfPresent(Int.self,
                                                             forKey: .lastAvailableResetCount)
        pendingWeeklyRecovery = try values.decodeIfPresent(
            PendingWeeklyRecovery.self,
            forKey: .pendingWeeklyRecovery
        )
        pendingCreditConsumption = try values.decodeIfPresent(
            PendingCreditConsumption.self,
            forKey: .pendingCreditConsumption
        )
    }

    private enum CodingKeys: String, CodingKey {
        case sourceIdentity, lastObservedAt, metricObservations, weeklyObservation
        case creditBaselineEstablished, availableCredits, seenCredits, lastAvailableResetCount, lowQuotaCycles
        case pendingWeeklyRecovery, pendingCreditConsumption
    }
}

private struct UsageHistoryArchive: Codable, Hashable, Sendable {
    static let currentSchemaVersion = 3

    var schemaVersion = currentSchemaVersion
    var points: [UsageHistoryPoint] = []
    var detectorStates: [UUID: UsageAlertDetectorState] = [:]
    var pendingNotifications: [UsageNotificationEvent] = []
    var deliveredNotificationIDs: [String: Date] = [:]
    var notificationDeduplicationKeys: [String: Date] = [:]
}

enum UsageHistoryStoreError: LocalizedError {
    case unsupportedSchema(Int)

    var errorDescription: String? {
        switch self {
        case let .unsupportedSchema(version):
            "Usage history was created by a newer app version (schema \(version))."
        }
    }
}

actor UsageHistoryStore {
    static let retentionInterval: TimeInterval = 35 * 24 * 60 * 60
    static let pendingNotificationLifetime: TimeInterval = 24 * 60 * 60
    static let refreshTaskIdentifier = "ad.neko.when.refresh"

    private let fileURL: URL
    private var cachedArchive: UsageHistoryArchive?
    private var activeRetentionInterval = UsageHistoryStore.retentionInterval

    init(fileURL: URL = UsageHistoryStore.defaultFileURL()) {
        self.fileURL = fileURL
    }

    func setRetentionInterval(_ interval: TimeInterval, now: Date = .now) throws {
        activeRetentionInterval = max(Self.retentionInterval, interval)
        guard cachedArchive != nil || FileManager.default.fileExists(atPath: fileURL.path) else {
            return
        }
        var archive = try loadedArchive()
        prune(&archive, now: now)
        try persist(archive)
        cachedArchive = archive
    }

    func load(now: Date = .now) throws -> UsageHistoryLoadResult {
        var archive = try loadedArchive()
        prune(&archive, now: now)
        cachedArchive = archive
        return .init(points: archive.points, pendingNotifications: archive.pendingNotifications)
    }

    func record(snapshot: UsageSnapshot, account: MonitoredAccount,
                source: UsageRefreshSource, notificationsEnabled: Bool = true,
                accountSettings: AccountMonitorSettings = .init(),
                now: Date = .now) throws -> UsageHistoryRecordResult {
        var archive = try loadedArchive()
        prune(&archive, now: now)

        let observationSource: UsageRefreshSource = account.isDemo ? .demo : source
        let recordedPlan = normalizedPlan(snapshot.plan) ?? normalizedPlan(account.plan)
        let mappedPoints = snapshot.usageWindows.map { window in
            var point = UsageHistoryPoint(
                accountID: account.id,
                providerID: account.providerID,
                metricID: window.metricID,
                metricTitle: window.displayTitle,
                kind: window.kind,
                windowMinutes: window.windowMinutes,
                remainingPercent: max(0, min(100, window.remainingPercent)),
                recordedAt: snapshot.fetchedAt,
                resetsAt: window.resetsAt,
                secondsUntilReset: max(0, window.resetsAt.timeIntervalSince(snapshot.fetchedAt)),
                source: observationSource,
                plan: recordedPlan
            )
            point.rowTag = point.resolvedRowTag
            return point
        }
        let actualPoints = Dictionary(
            mappedPoints.map { ($0.metricID, $0) },
            uniquingKeysWith: { _, latest in latest }
        ).values.sorted { $0.metricID < $1.metricID }
        let actualMetricIDs = Set(actualPoints.map(\.metricID))
        let latestKnownPoints = archive.points
            .filter { $0.accountID == account.id }
            .reduce(into: [String: UsageHistoryPoint]()) { result, point in
                if let existing = result[point.metricID], existing.recordedAt >= point.recordedAt {
                    return
                }
                result[point.metricID] = point
            }
        let missingPoints = latestKnownPoints.values.compactMap { previous -> UsageHistoryPoint? in
            guard !actualMetricIDs.contains(previous.metricID),
                  accountSettings.missingQuotaHistoryBehavior(for: previous.metricID) == .recordAsFull
            else { return nil }
            var point = UsageHistoryPoint(
                accountID: account.id,
                providerID: account.providerID,
                metricID: previous.metricID,
                metricTitle: previous.metricTitle,
                kind: previous.kind,
                windowMinutes: previous.windowMinutes,
                remainingPercent: 100,
                recordedAt: snapshot.fetchedAt,
                resetsAt: previous.resetsAt,
                secondsUntilReset: max(0, previous.resetsAt.timeIntervalSince(snapshot.fetchedAt)),
                source: observationSource,
                plan: recordedPlan,
                isSyntheticMissingQuota: true
            )
            point.rowTag = point.resolvedRowTag
            return point
        }
        let newPoints = (actualPoints + missingPoints).sorted { $0.metricID < $1.metricID }

        for point in newPoints {
            archive.points.removeAll { existing in
                existing.accountID == point.accountID
                    && existing.metricID == point.metricID
                    && observationMilliseconds(existing.recordedAt) == observationMilliseconds(point.recordedAt)
            }
            archive.points.append(point)
        }
        archive.points.sort {
            if $0.recordedAt != $1.recordedAt { return $0.recordedAt < $1.recordedAt }
            if $0.accountID != $1.accountID { return $0.accountID.uuidString < $1.accountID.uuidString }
            return $0.metricID < $1.metricID
        }

        if !account.isDemo {
            let lastCheck = archive.detectorStates[account.id]?.lastObservedAt
            updateResetDetector(
                snapshot: snapshot,
                account: account,
                points: actualPoints,
                notificationsEnabled: notificationsEnabled,
                archive: &archive
            )
            if snapshot.fetchedAt > (lastCheck ?? .distantPast), !snapshot.isStale(at: now) {
                detectLowQuota(snapshot: snapshot.filtered(using: accountSettings), account: account,
                               threshold: accountSettings.lowQuotaThreshold, now: now, archive: &archive)
            }
        }

        try persist(archive)
        cachedArchive = archive
        return .init(points: archive.points, pendingNotifications: archive.pendingNotifications)
    }

    func markNotificationsDelivered(_ ids: Set<String>, now: Date = .now) throws {
        guard !ids.isEmpty else { return }
        var archive = try loadedArchive()
        archive.pendingNotifications.removeAll { event in
            guard ids.contains(event.id) else { return false }
            archive.deliveredNotificationIDs[event.id] = now
            return true
        }
        prune(&archive, now: now)
        try persist(archive)
        cachedArchive = archive
    }

    func discardPendingNotifications(accountID: UUID, lowQuotaOnly: Bool? = nil, now: Date = .now) throws {
        let ids = Set(try loadedArchive().pendingNotifications
            .filter { $0.accountID == accountID && (lowQuotaOnly == nil || ($0.kind == .lowQuota) == lowQuotaOnly) }
            .map(\.id))
        try markNotificationsDelivered(ids, now: now)
    }

    func remove(accountID: UUID, now: Date = .now) throws -> [UsageHistoryPoint] {
        var archive = try loadedArchive()
        archive.points.removeAll { $0.accountID == accountID }
        archive.detectorStates.removeValue(forKey: accountID)
        archive.pendingNotifications.removeAll { $0.accountID == accountID }
        prune(&archive, now: now)
        try persist(archive)
        cachedArchive = archive
        return archive.points
    }

    func mergeAccount(sourceID: UUID, into targetID: UUID,
                      now: Date = .now) throws -> [UsageHistoryPoint] {
        guard sourceID != targetID else { return try loadedArchive().points }
        var archive = try loadedArchive()
        archive.points = archive.points.map { point in
            guard point.accountID == sourceID else { return point }
            var merged = point
            merged.accountID = targetID
            merged.rowTag = UsageHistoryPoint.makeRowTag(
                accountID: targetID,
                metricID: merged.metricID,
                recordedAt: merged.recordedAt
            )
            return merged
        }
        archive.points = Array(Dictionary(
            archive.points.map { ($0.deduplicationKey, $0) },
            uniquingKeysWith: { existing, candidate in
                candidate.source == .server ? candidate : existing
            }
        ).values)
        archive.points.sort {
            if $0.recordedAt != $1.recordedAt { return $0.recordedAt < $1.recordedAt }
            if $0.accountID != $1.accountID {
                return $0.accountID.uuidString < $1.accountID.uuidString
            }
            return $0.metricID < $1.metricID
        }
        if let sourceState = archive.detectorStates.removeValue(forKey: sourceID) {
            archive.detectorStates[targetID] = mergedDetectorState(
                canonical: archive.detectorStates[targetID],
                duplicate: sourceState,
                accountID: targetID
            )
        }
        archive.pendingNotifications.removeAll { $0.accountID == sourceID }
        // Re-keying an identity must not enforce the actor's default 35-day retention. This path
        // can run before launch has applied a user's 90-day–2-year preference, and it introduces
        // no new history. Normal load/record operations perform configured retention pruning.
        try persist(archive)
        cachedArchive = archive
        return archive.points
    }

    private func mergedDetectorState(
        canonical: UsageAlertDetectorState?,
        duplicate: UsageAlertDetectorState,
        accountID: UUID
    ) -> UsageAlertDetectorState {
        let rekeyedDuplicate = rekeyedDetectorState(duplicate, accountID: accountID)
        guard let canonical else { return rekeyedDuplicate }
        var rekeyedCanonical = rekeyedDetectorState(canonical, accountID: accountID)
        guard rekeyedCanonical.sourceIdentity == rekeyedDuplicate.sourceIdentity else {
            return rekeyedCanonical
        }

        let older: UsageAlertDetectorState
        if rekeyedDuplicate.lastObservedAt > rekeyedCanonical.lastObservedAt {
            older = rekeyedCanonical
            rekeyedCanonical = rekeyedDuplicate
        } else {
            older = rekeyedDuplicate
        }
        rekeyedCanonical.lowQuotaCycles.merge(older.lowQuotaCycles, uniquingKeysWith: max)
        for (metricID, point) in older.metricObservations {
            if let existing = rekeyedCanonical.metricObservations[metricID],
               existing.recordedAt >= point.recordedAt { continue }
            rekeyedCanonical.metricObservations[metricID] = point
        }
        if let olderWeekly = older.weeklyObservation,
           (rekeyedCanonical.weeklyObservation?.recordedAt ?? .distantPast)
            < olderWeekly.recordedAt {
            rekeyedCanonical.weeklyObservation = olderWeekly
        }
        rekeyedCanonical.creditBaselineEstablished = rekeyedCanonical.creditBaselineEstablished
            || older.creditBaselineEstablished
        for (creditID, seen) in older.seenCredits {
            if let existing = rekeyedCanonical.seenCredits[creditID],
               existing.lastSeenAt >= seen.lastSeenAt { continue }
            rekeyedCanonical.seenCredits[creditID] = seen
        }
        return rekeyedCanonical
    }

    private func rekeyedDetectorState(
        _ state: UsageAlertDetectorState,
        accountID: UUID
    ) -> UsageAlertDetectorState {
        var result = state
        result.metricObservations = result.metricObservations.mapValues {
            rekeyedHistoryPoint($0, accountID: accountID)
        }
        if let weekly = result.weeklyObservation {
            result.weeklyObservation = rekeyedHistoryPoint(weekly, accountID: accountID)
        }
        return result
    }

    private func rekeyedHistoryPoint(_ point: UsageHistoryPoint, accountID: UUID)
        -> UsageHistoryPoint {
        var result = point
        result.accountID = accountID
        result.rowTag = UsageHistoryPoint.makeRowTag(
            accountID: accountID,
            metricID: result.metricID,
            recordedAt: result.recordedAt
        )
        return result
    }

    func mergeServerHistory(_ incomingPoints: [UsageHistoryPoint],
                            account: MonitoredAccount,
                            now: Date = .now) throws -> [UsageHistoryPoint] {
        var archive = try loadedArchive()
        prune(&archive, now: now)
        let earliest = now.addingTimeInterval(-activeRetentionInterval)
        let accepted = incomingPoints.filter { point in
            point.accountID == account.id
                && point.providerID == account.providerID
                && point.recordedAt >= earliest
                && point.recordedAt <= now.addingTimeInterval(5 * 60)
                && point.resetsAt >= point.recordedAt.addingTimeInterval(-5 * 60)
                && point.remainingPercent.isFinite
        }.map { point in
            var normalized = point
            normalized.remainingPercent = max(0, min(100, point.remainingPercent))
            normalized.source = .server
            normalized.rowTag = normalized.resolvedRowTag
            return normalized
        }

        let acceptedKeys = Set(accepted.map(\.deduplicationKey))
        archive.points.removeAll { acceptedKeys.contains($0.deduplicationKey) }
        archive.points.append(contentsOf: accepted)
        archive.points.sort {
            if $0.recordedAt != $1.recordedAt { return $0.recordedAt < $1.recordedAt }
            if $0.accountID != $1.accountID {
                return $0.accountID.uuidString < $1.accountID.uuidString
            }
            return $0.metricID < $1.metricID
        }
        prune(&archive, now: now)
        try persist(archive)
        cachedArchive = archive
        return archive.points
    }

    private func updateResetDetector(snapshot: UsageSnapshot, account: MonitoredAccount,
                                     points: [UsageHistoryPoint], notificationsEnabled: Bool,
                                     archive: inout UsageHistoryArchive) {
        let observedAt = snapshot.fetchedAt
        let sourceIdentity = "\(account.providerID.rawValue):\(account.workspaceID)"
        let weekly = points.first { point in
            point.kind == .weekly || point.windowMinutes == 10_080 || point.metricID == "weekly"
        }
        let creditObservations = snapshot.availableResetCredits
            .filter { ($0.expiresAt ?? .distantFuture) > observedAt }
            .map {
                BankedCreditObservation(id: $0.id, expiresAt: $0.expiresAt, grantedAt: $0.grantedAt)
            }
        let credits = Dictionary(
            creditObservations.map { ($0.id, $0) },
            uniquingKeysWith: { existing, candidate in
                (candidate.expiresAt ?? .distantPast) > (existing.expiresAt ?? .distantPast)
                    ? candidate : existing
            }
        ).values.sorted { $0.id < $1.id }

        guard var state = archive.detectorStates[account.id],
              state.sourceIdentity == sourceIdentity else {
            archive.detectorStates[account.id] = UsageAlertDetectorState(
                sourceIdentity: sourceIdentity,
                lastObservedAt: observedAt,
                points: points,
                weeklyObservation: weekly,
                credits: credits,
                availableResetCount: snapshot.availableResetCount
            )
            return
        }
        guard observedAt > state.lastObservedAt else { return }

        let accountName = account.resolvedDisplayName
        detectQuotaResets(
            previousPoints: state.metricObservations,
            currentPoints: points,
            account: account,
            sourceIdentity: sourceIdentity,
            observedAt: observedAt,
            notificationsEnabled: notificationsEnabled,
            archive: &archive
        )

        guard account.providerID == .chatGPT else {
            updateMetricObservations(points, state: &state)
            state.lastObservedAt = observedAt
            archive.detectorStates[account.id] = state
            return
        }

        let currentCreditMap = Dictionary(
            credits.map { ($0.id, $0) },
            uniquingKeysWith: { _, latest in latest }
        )
        let hadCreditIdentityBaseline = state.creditBaselineEstablished
        let newlySeen = credits.filter { state.seenCredits[$0.id] == nil }
        if hadCreditIdentityBaseline, !newlySeen.isEmpty {
            let count = newlySeen.count
            enqueue(
                kind: .newBankedReset,
                accountID: account.id,
                title: count == 1 ? "New banked reset available" : "New banked resets available",
                body: count == 1
                    ? "A new banked reset was added to \(accountName)."
                    : "\(count) new banked resets were added to \(accountName).",
                createdAt: observedAt,
                deduplicationKey: "new-credit:\(sourceIdentity):\(newlySeen.map(\.id).sorted().joined(separator: ","))",
                notificationsEnabled: notificationsEnabled,
                archive: &archive
            )
        } else if credits.isEmpty,
                  let previousCount = state.lastAvailableResetCount,
                  snapshot.availableResetCount > previousCount {
            enqueue(
                kind: .newBankedReset,
                accountID: account.id,
                title: "Banked resets increased",
                body: "\(accountName) now has \(snapshot.availableResetCount) banked resets available.",
                createdAt: observedAt,
                deduplicationKey: "credit-count:\(sourceIdentity):\(previousCount):\(snapshot.availableResetCount):\(observationMilliseconds(observedAt))",
                notificationsEnabled: notificationsEnabled,
                archive: &archive
            )
        } else if !hadCreditIdentityBaseline, !credits.isEmpty {
            if let previousCount = state.lastAvailableResetCount,
               snapshot.availableResetCount > previousCount {
                enqueue(
                    kind: .newBankedReset,
                    accountID: account.id,
                    title: "Banked resets increased",
                    body: "\(accountName) now has \(snapshot.availableResetCount) banked resets available.",
                    createdAt: observedAt,
                    deduplicationKey: "credit-baseline-count:\(sourceIdentity):\(previousCount):\(snapshot.availableResetCount):\(observationMilliseconds(observedAt))",
                    notificationsEnabled: notificationsEnabled,
                    archive: &archive
                )
            }
            state.creditBaselineEstablished = true
        }

        for credit in credits {
            state.seenCredits[credit.id] = SeenBankedCredit(lastSeenAt: observedAt,
                                                            expiresAt: credit.expiresAt)
        }

        let disappearedUnexpiredCredits = state.availableCredits.values.filter { previous in
            currentCreditMap[previous.id] == nil
                && (previous.expiresAt ?? .distantPast) > observedAt.addingTimeInterval(5 * 60)
        }
        let recentPendingRecovery = state.pendingWeeklyRecovery.flatMap { pending in
            observedAt.timeIntervalSince(pending.observedAt) <= 60 * 60 ? pending : nil
        }
        let recentPendingConsumption = state.pendingCreditConsumption.flatMap { pending in
            observedAt.timeIntervalSince(pending.observedAt) <= 60 * 60 ? pending : nil
        }

        var currentRecovery: PendingWeeklyRecovery?
        if let previous = state.weeklyObservation, let weekly,
           weekly.recordedAt > previous.recordedAt,
           canonicalPlan(previous.plan) == canonicalPlan(weekly.plan) {
            let recovery = weekly.remainingPercent - previous.remainingPercent
            let scheduledResetIsStillDistant = previous.resetsAt > observedAt.addingTimeInterval(15 * 60)
            if recovery >= 1, scheduledResetIsStillDistant {
                currentRecovery = PendingWeeklyRecovery(
                    previousRemainingPercent: previous.remainingPercent,
                    currentRemainingPercent: weekly.remainingPercent,
                    previousResetAt: previous.resetsAt,
                    observedAt: observedAt
                )
            }
        }

        let correlatedRecovery: PendingWeeklyRecovery?
        if let currentRecovery,
           !disappearedUnexpiredCredits.isEmpty || recentPendingConsumption != nil {
            correlatedRecovery = currentRecovery
        } else if !disappearedUnexpiredCredits.isEmpty, let recentPendingRecovery {
            correlatedRecovery = recentPendingRecovery
        } else if let currentRecovery,
                  currentRecovery.currentRemainingPercent - currentRecovery.previousRemainingPercent >= 10 {
            correlatedRecovery = currentRecovery
        } else {
            correlatedRecovery = nil
        }

        if let recovery = correlatedRecovery {
            let previousValue = Int(recovery.previousRemainingPercent.rounded())
            let currentValue = Int(recovery.currentRemainingPercent.rounded())
            enqueue(
                kind: .probableEarlyWeeklyReset,
                accountID: account.id,
                title: "Weekly limit reset early",
                body: "\(accountName)’s weekly allowance increased from \(previousValue)% to \(currentValue)% before its scheduled reset. A banked reset was probably applied.",
                createdAt: observedAt,
                deduplicationKey: "early-weekly:\(sourceIdentity):\(cycleBucket(recovery.previousResetAt))",
                notificationsEnabled: notificationsEnabled,
                archive: &archive
            )
            state.pendingWeeklyRecovery = nil
            state.pendingCreditConsumption = nil
        } else {
            state.pendingWeeklyRecovery = currentRecovery ?? recentPendingRecovery
            if !disappearedUnexpiredCredits.isEmpty {
                state.pendingCreditConsumption = PendingCreditConsumption(
                    creditIDs: disappearedUnexpiredCredits.map(\.id).sorted(),
                    observedAt: observedAt
                )
            } else {
                state.pendingCreditConsumption = recentPendingConsumption
            }
        }

        if let weekly, state.weeklyObservation == nil || weekly.recordedAt > state.weeklyObservation!.recordedAt {
            state.weeklyObservation = weekly
        }
        updateMetricObservations(points, state: &state)
        state.availableCredits = currentCreditMap
        state.lastAvailableResetCount = snapshot.availableResetCount
        state.lastObservedAt = observedAt
        archive.detectorStates[account.id] = state
    }

    private func detectLowQuota(snapshot: UsageSnapshot, account: MonitoredAccount,
                                threshold: Int?, now: Date, archive: inout UsageHistoryArchive) {
        guard let threshold, var state = archive.detectorStates[account.id] else { return }
        var limits = snapshot.usageWindows.filter { $0.usedPercent.isFinite }.map {
            ($0.metricID, $0.displayTitle, $0.remainingPercent, $0.resetsAt)
        }
        if let balance = snapshot.apiBalance, let end = balance.nextBoundary,
           let percent = balance.remainingPercent(at: now) {
            limits.append(("api-balance", balance.title, percent, end))
        }
        let low = limits.filter { $0.3 > max(now, snapshot.fetchedAt) && $0.2 <= Double(threshold) }
        // A notification waiting for permission must not outlive a recovery or hidden limit.
        archive.pendingNotifications.removeAll { event in
            guard event.kind == .lowQuota, event.accountID == account.id else { return false }
            return event.threshold != threshold || !low.contains { $0.0 == event.metricID }
        }
        for (id, title, percent, reset) in low {
            // The original deadline prevents a slightly drifting reset time from firing twice.
            if let previous = state.lowQuotaCycles[id],
               previous > snapshot.fetchedAt || abs(reset.timeIntervalSince(previous)) < 120 { continue }
            state.lowQuotaCycles[id] = reset
            enqueue(kind: .lowQuota, accountID: account.id, title: "Low quota",
                    body: "\(account.resolvedDisplayName) · \(title) has \(Int(percent.rounded()))% left.",
                    createdAt: snapshot.fetchedAt,
                    deduplicationKey: "low:\(account.id):\(id):\(cycleBucket(reset))",
                    notificationsEnabled: true, archive: &archive, metricID: id,
                    validUntil: reset, threshold: threshold)
        }
        archive.detectorStates[account.id] = state
    }

    private func detectQuotaResets(previousPoints: [String: UsageHistoryPoint],
                                   currentPoints: [UsageHistoryPoint],
                                   account: MonitoredAccount, sourceIdentity: String,
                                   observedAt: Date, notificationsEnabled: Bool,
                                   archive: inout UsageHistoryArchive) {
        var scheduledResets: [(previous: UsageHistoryPoint, current: UsageHistoryPoint)] = []
        var probableEarlyResets: [(previous: UsageHistoryPoint, current: UsageHistoryPoint)] = []

        for current in currentPoints {
            guard let previous = previousPoints[current.metricID],
                  current.recordedAt > previous.recordedAt else { continue }

            if previous.kind != current.kind || previous.windowMinutes != current.windowMinutes {
                continue
            }
            if canonicalPlan(previous.plan) != canonicalPlan(current.plan) {
                continue
            }

            let windowDuration = TimeInterval(previous.windowMinutes ?? 120) * 60
            let targetAdvanceThreshold = max(30 * 60, windowDuration * 0.25)
            let resetCycleAdvanced = current.resetsAt.timeIntervalSince(previous.resetsAt)
                >= targetAdvanceThreshold
            let scheduledBoundaryReached = previous.resetsAt
                <= observedAt.addingTimeInterval(15 * 60)
            let increase = current.remainingPercent - previous.remainingPercent
            if scheduledBoundaryReached, resetCycleAdvanced || increase >= 5 {
                scheduledResets.append((previous, current))
                continue
            }

            let resetWasNotDue = previous.resetsAt > observedAt.addingTimeInterval(15 * 60)
            let isChatGPTWeekly = account.providerID == .chatGPT
                && (current.kind == .weekly || current.windowMinutes == 10_080
                    || current.metricID == "weekly")
            guard !isChatGPTWeekly, resetWasNotDue, increase >= 5,
                  resetCycleAdvanced || current.remainingPercent >= 95 else { continue }
            probableEarlyResets.append((previous, current))
        }

        if !scheduledResets.isEmpty {
            let titles = scheduledResets.map { $0.current.metricTitle }
            let values = scheduledResets.map {
                "\($0.current.metricTitle) \(Int($0.current.remainingPercent.rounded()))%"
            }
            let cycleIDs = scheduledResets.map {
                "\($0.current.metricID):\(cycleBucket($0.previous.resetsAt))"
            }.sorted()
            enqueue(
                kind: .quotaReset,
                accountID: account.id,
                title: titles.count == 1 ? "\(titles[0]) reset" : "Usage limits reset",
                body: titles.count == 1
                    ? "\(account.resolvedDisplayName)’s \(titles[0]) started a new period with \(Int(scheduledResets[0].current.remainingPercent.rounded()))% remaining."
                    : "\(account.resolvedDisplayName)’s usage limits started new periods: \(values.joined(separator: ", ")).",
                createdAt: observedAt,
                deduplicationKey: "quota-reset:\(sourceIdentity):\(cycleIDs.joined(separator: ","))",
                notificationsEnabled: notificationsEnabled,
                archive: &archive
            )
        }

        if !probableEarlyResets.isEmpty {
            let titles = probableEarlyResets.map { $0.current.metricTitle }
            let changes = probableEarlyResets.map {
                "\($0.current.metricTitle) \(Int($0.previous.remainingPercent.rounded()))%→\(Int($0.current.remainingPercent.rounded()))%"
            }
            let cycleIDs = probableEarlyResets.map {
                "\($0.current.metricID):\(cycleBucket($0.previous.resetsAt))"
            }.sorted()
            enqueue(
                kind: .probableEarlyReset,
                accountID: account.id,
                title: titles.count == 1 ? "\(titles[0]) probably reset" : "Usage limits probably reset",
                body: "\(account.resolvedDisplayName)’s remaining allowance increased before the scheduled reset: \(changes.joined(separator: ", ")). A reset was probably applied.",
                createdAt: observedAt,
                deduplicationKey: "early-quota-reset:\(sourceIdentity):\(cycleIDs.joined(separator: ","))",
                notificationsEnabled: notificationsEnabled,
                archive: &archive
            )
        }
    }

    private func updateMetricObservations(_ points: [UsageHistoryPoint],
                                          state: inout UsageAlertDetectorState) {
        state.metricObservations = Dictionary(
            points.map { ($0.metricID, $0) },
            uniquingKeysWith: { existing, candidate in
                candidate.recordedAt > existing.recordedAt ? candidate : existing
            }
        )
    }

    private func enqueue(kind: UsageNotificationEvent.Kind, accountID: UUID,
                         title: String, body: String, createdAt: Date,
                         deduplicationKey: String, notificationsEnabled: Bool,
                         archive: inout UsageHistoryArchive, metricID: String? = nil,
                         validUntil: Date? = nil, threshold: Int? = nil) {
        guard notificationsEnabled else { return }
        guard archive.notificationDeduplicationKeys[deduplicationKey] == nil else { return }
        let event = UsageNotificationEvent(
            id: UUID().uuidString,
            accountID: accountID,
            kind: kind,
            title: title,
            body: body,
            createdAt: createdAt,
            deduplicationKey: deduplicationKey, metricID: metricID, validUntil: validUntil, threshold: threshold
        )
        archive.notificationDeduplicationKeys[deduplicationKey] = createdAt
        archive.pendingNotifications.append(event)
    }

    private func loadedArchive() throws -> UsageHistoryArchive {
        if let cachedArchive { return cachedArchive }
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            let empty = UsageHistoryArchive()
            cachedArchive = empty
            return empty
        }
        do {
            let data = try Data(contentsOf: fileURL)
            if let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
               let version = (object["schemaVersion"] as? NSNumber)?.intValue,
               version > UsageHistoryArchive.currentSchemaVersion {
                throw UsageHistoryStoreError.unsupportedSchema(version)
            }
            var decoded = try JSONDecoder().decode(UsageHistoryArchive.self, from: data)
            guard decoded.schemaVersion <= UsageHistoryArchive.currentSchemaVersion else {
                throw UsageHistoryStoreError.unsupportedSchema(decoded.schemaVersion)
            }
            var upgraded = decoded.schemaVersion < UsageHistoryArchive.currentSchemaVersion
            decoded.points = decoded.points.map { point in
                guard point.rowTag == nil else { return point }
                var tagged = point
                tagged.rowTag = tagged.resolvedRowTag
                upgraded = true
                return tagged
            }
            if upgraded {
                decoded.schemaVersion = UsageHistoryArchive.currentSchemaVersion
                try persist(decoded)
            }
            cachedArchive = decoded
            return decoded
        } catch let error as UsageHistoryStoreError {
            throw error
        } catch {
            let stamp = Int(Date.now.timeIntervalSince1970)
            let backupURL = fileURL.deletingPathExtension()
                .appendingPathExtension("corrupt-\(stamp).json")
            try? FileManager.default.moveItem(at: fileURL, to: backupURL)
            let empty = UsageHistoryArchive()
            cachedArchive = empty
            return empty
        }
    }

    private func persist(_ archive: UsageHistoryArchive) throws {
        let directory = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var currentArchive = archive
        currentArchive.schemaVersion = UsageHistoryArchive.currentSchemaVersion
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(currentArchive)
        try data.write(to: fileURL, options: .atomic)
        try? FileManager.default.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: fileURL.path
        )
    }

    private func prune(_ archive: inout UsageHistoryArchive, now: Date) {
        let historyCutoff = now.addingTimeInterval(-activeRetentionInterval)
        let pendingCutoff = now.addingTimeInterval(-Self.pendingNotificationLifetime)
        archive.points.removeAll { $0.recordedAt < historyCutoff }
        archive.pendingNotifications.removeAll {
            $0.createdAt < pendingCutoff || ($0.validUntil ?? .distantFuture) <= now
                || ($0.kind == .lowQuota && now.timeIntervalSince($0.createdAt) > 3600)
        }
        archive.deliveredNotificationIDs = archive.deliveredNotificationIDs.filter { $0.value >= historyCutoff }
        archive.notificationDeduplicationKeys = archive.notificationDeduplicationKeys.filter {
            $0.value >= historyCutoff
        }
        for accountID in archive.detectorStates.keys {
            guard var state = archive.detectorStates[accountID] else { continue }
            state.lowQuotaCycles = state.lowQuotaCycles.filter { $0.value >= historyCutoff }
            state.metricObservations = state.metricObservations.filter {
                $0.value.recordedAt >= historyCutoff
            }
            if let weekly = state.weeklyObservation, weekly.recordedAt < historyCutoff {
                state.weeklyObservation = nil
            }
            state.seenCredits = state.seenCredits.filter { _, seen in
                seen.lastSeenAt >= historyCutoff || (seen.expiresAt ?? .distantPast) >= historyCutoff
            }
            if let pending = state.pendingWeeklyRecovery,
               now.timeIntervalSince(pending.observedAt) > 60 * 60 {
                state.pendingWeeklyRecovery = nil
            }
            if let pending = state.pendingCreditConsumption,
               now.timeIntervalSince(pending.observedAt) > 60 * 60 {
                state.pendingCreditConsumption = nil
            }
            archive.detectorStates[accountID] = state
        }
    }

    private func observationMilliseconds(_ date: Date) -> Int64 {
        Int64((date.timeIntervalSince1970 * 1_000).rounded())
    }

    private func cycleBucket(_ date: Date) -> Int64 {
        Int64((date.timeIntervalSince1970 / (5 * 60)).rounded())
    }

    private func normalizedPlan(_ plan: String?) -> String? {
        guard let normalized = plan?.trimmingCharacters(in: .whitespacesAndNewlines),
              !normalized.isEmpty else { return nil }
        return String(normalized.prefix(128))
    }

    private func canonicalPlan(_ plan: String?) -> String? {
        normalizedPlan(plan)?.folding(
            options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
            locale: Locale(identifier: "en_US_POSIX")
        )
    }

    static func defaultFileURL(fileManager: FileManager = .default) -> URL {
        if let container = fileManager.containerURL(
            forSecurityApplicationGroupIdentifier: SharedSnapshotStore.suiteName
        ) {
            return container
                .appendingPathComponent("Library", isDirectory: true)
                .appendingPathComponent("Application Support", isDirectory: true)
                .appendingPathComponent("usage-history-v1.json", isDirectory: false)
        }
        let applicationSupport = fileManager.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first ?? fileManager.temporaryDirectory
        return applicationSupport
            .appendingPathComponent("WhenReset", isDirectory: true)
            .appendingPathComponent("usage-history-v1.json", isDirectory: false)
    }
}
