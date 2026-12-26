import Foundation

struct MagpieCard: Identifiable, Sendable {
    let id: String
    let label: String
    let provider: String
    let plan: String?
    let windows: [UsageWindow]
    let resetCount: Int
    let credits: [ResetCredit]
    let readAt: Date?

    fileprivate init?(_ raw: [String: Any]) {
        typealias Parse = AdditionalProviderParsing
        guard let provider = Parse.string(raw["provider"]),
              let kind = Parse.string(raw["kind"]),
              let name = Parse.firstString(raw, keys: ["user", "name"]),
              Parse.string(raw["error"]) == nil else { return nil }
        let source = Parse.string(raw["from"])
        self.provider = provider
        id = Parse.fingerprint(source ?? "", provider, kind, name)
        let title = Parse.string(raw["alias"]) ?? name
        label = [source, Parse.string(raw["name"]) ?? provider, title]
            .compactMap { $0 }.reduce(into: [String]()) { parts, part in
                if !parts.contains(part) { parts.append(part) }
            }.joined(separator: " · ")
        plan = Parse.string(raw["plan"])
        readAt = Parse.firstDate(raw, keys: ["readAt", "asOf"])
        var seen = Set<String>()
        windows = Parse.dictionaries(raw["windows"]).compactMap { span in
            guard span["text"] as? Bool != true, span["unlimited"] as? Bool != true,
                  span["balance"] == nil, let name = Parse.string(span["name"]),
                  let percent = Parse.number(span["used"]), let reset = Parse.date(span["resetsAt"])
            else { return nil }
            let lane = Parse.string(span["lane"])
            let pool = Parse.string(span["pool"])
            let identifier = "magpie:" + Parse.fingerprint(name, lane ?? "", pool ?? "")
            guard seen.insert(identifier).inserted else { return nil }
            let kind: UsageWindowKind
            switch (lane ?? pool, name.lowercased()) {
            case (nil, "5 hours"), (nil, "5h"), (nil, "5-hour"): kind = .fiveHour
            case (nil, "7 days"), (nil, "7d"), (nil, "weekly"): kind = .weekly
            default: kind = .additional
            }
            return UsageWindow(title: [pool, lane, name].compactMap { $0 }.joined(separator: " · "),
                               usedPercent: min(100, max(0, percent)), resetsAt: reset,
                               windowMinutes: kind == .fiveHour ? 300 : kind == .weekly ? 10_080 : nil,
                               kind: kind, identifier: identifier, quotaPool: pool ?? lane)
        }
        let resets = Parse.dictionary(raw["resets"]) ?? [:]
        var cards = Parse.dictionaries(resets["each"]).enumerated().map { index, credit in
            ResetCredit(id: Parse.string(credit["id"]) ?? "magpie-reset-\(index)",
                        expiresAt: Parse.date(credit["until"]), status: nil)
        }
        if cards.isEmpty, let expiration = Parse.date(resets["until"]) {
            cards.append(ResetCredit(id: "magpie-next-reset", expiresAt: expiration, status: nil))
        }
        credits = cards
        resetCount = max(cards.count, Parse.integer(resets["count"]) ?? 0)
        guard !windows.isEmpty || resetCount > 0 else { return nil }
    }

    func snapshot(for account: MonitoredAccount) -> UsageSnapshot {
        let primary = windows.first { $0.kind == .fiveHour }
        let secondary = windows.first { $0.kind == .weekly }
        return UsageSnapshot(accountID: account.id, providerName: "Magpie · \(provider)",
                             accountName: account.displayName, accountProviderID: .magpie, plan: plan,
                             primary: primary, secondary: secondary, availableResetCount: resetCount,
                             resetCredits: credits, fetchedAt: readAt ?? .now,
                             extraWindows: windows.filter { $0 != primary && $0 != secondary })
    }
}

struct MagpieProvider {
    static func quotaURL(_ raw: String) throws -> URL {
        let endpoint = try CompatibleAPIProvider.normalizedEndpoint(raw)
        var parts = URLComponents(url: endpoint, resolvingAgainstBaseURL: false)!
        var path = parts.percentEncodedPath
        while path.hasSuffix("/") { path.removeLast() }
        for suffix in ["/v1/magpie/quotas", "/v1"] where path.hasSuffix(suffix) {
            path.removeLast(suffix.count)
            break
        }
        parts.percentEncodedPath = path + "/v1/magpie/quotas"
        guard let url = parts.url else { throw AdditionalProviderError.invalidEndpoint }
        return url
    }

    static func request(endpoint: String, key: String) throws -> URLRequest {
        let url = try quotaURL(endpoint).appending(queryItems: [URLQueryItem(name: "kept", value: "1")])
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        let key = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard key.utf8.count <= 16_384, key.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw AdditionalProviderError.invalidCredential("Magpie", "Enter a valid Magpie gateway key.")
        }
        if !key.isEmpty { request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization") }
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        return request
    }

    func discover(endpoint: String, key: String) async throws -> [MagpieCard] {
        let request = try Self.request(endpoint: endpoint, key: key)
        let (data, response) = try await AdditionalProviderNetworking.data(for: request, session: .shared, provider: "Magpie")
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 401 || status == 403 { throw AdditionalProviderError.authorizationFailed("Magpie") }
        guard (200..<300).contains(status) else { throw AdditionalProviderError.server("Magpie", status) }
        guard request.url == response.url else { throw AdditionalProviderError.invalidEndpoint }
        return try Self.parse(data)
    }

    static func parse(_ data: Data) throws -> [MagpieCard] {
        let root = try AdditionalProviderParsing.json(data, provider: "Magpie")
        if root["data"] is NSNull { return [] }
        guard let raw = root["data"] as? [[String: Any]] else { throw AdditionalProviderError.invalidResponse("Magpie") }
        let cards = Dictionary(grouping: raw.compactMap(MagpieCard.init), by: \.id)
        return cards.values.compactMap { $0.count == 1 ? $0.first : nil }
            .sorted { $0.label.localizedStandardCompare($1.label) == .orderedAscending }
    }

    static func identity(endpoint: String, key: String, card: MagpieCard) throws -> LinkedIdentity {
        let url = try quotaURL(endpoint).absoluteString
        return LinkedIdentity(workspaceID: "magpie:" + AdditionalProviderParsing.fingerprint(url, card.id),
                              displayName: card.label, plan: card.plan,
                              credentials: AccountCredentials(accessToken: key.trimmingCharacters(in: .whitespacesAndNewlines),
                                  refreshToken: "", idToken: "", endpointURL: url, magpieCardID: card.id))
    }

    func fetchUsage(account: MonitoredAccount, credentials: AccountCredentials) async throws -> UsageSnapshot {
        guard let endpoint = credentials.endpointURL else { throw AdditionalProviderError.invalidEndpoint }
        let cards = try await discover(endpoint: endpoint, key: credentials.accessToken)
        guard let card = cards.first(where: { $0.id == credentials.magpieCardID }) else {
            throw AdditionalProviderError.noResettableQuota("The selected Magpie account")
        }
        return card.snapshot(for: account)
    }
}
