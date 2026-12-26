import CryptoKit
import Foundation

/// Only quota-routing metadata. Never decode, download, or store a proxy's provider tokens.
struct CLIProxyAccount: Codable, Hashable, Identifiable, Sendable {
    enum Provider: String, Codable, Sendable {
        case codex, claude, antigravity

        var title: String {
            switch self {
            case .codex: "Codex"
            case .claude: "Claude"
            case .antigravity: "Antigravity"
            }
        }
    }

    let authIndex: String
    let provider: Provider
    let label: String
    var accountID: String?
    var projectID: String?

    var id: String { "\(provider.rawValue):\(authIndex)" }
}

enum CLIProxyError: LocalizedError {
    case managementDenied, managementUnavailable, accountUnavailable, missingProject
    case upstream(Int), invalidResponse

    var errorDescription: String? {
        switch self {
        case .managementDenied:
            "CLIProxyAPI rejected the management key. Use the management password, not an inference API key, and enable remote management when connecting from another device."
        case .managementUnavailable:
            "The CLIProxyAPI management API was not found. Check the server address and configure its remote-management secret key."
        case .accountUnavailable:
            "This proxy account is missing or disabled. Discover accounts again and select an active sign-in."
        case .missingProject:
            "Enter the Antigravity project ID from your proxy configuration. When Reset does not download authentication files to find it."
        case let .upstream(status):
            "The proxy's provider quota check failed (HTTP \(status)). Check that account's sign-in on CLIProxyAPI."
        case .invalidResponse:
            "CLIProxyAPI returned an unreadable quota response. Check the server address and proxy version."
        }
    }
}

struct CLIProxyAPIProvider: Sendable {
    private let session: URLSession

    init(session: URLSession = .shared) { self.session = session }

    /// Accept a server root, /v1, management UI, or an existing management API URL.
    static func managementURL(_ rawValue: String) throws -> URL {
        let url = try CompatibleAPIProvider.normalizedEndpoint(rawValue)
        var components = URLComponents(url: url, resolvingAgainstBaseURL: false)!
        var path = components.path
        while path.hasSuffix("/") { path.removeLast() }
        for suffix in ["/v0/management/auth-files", "/v0/management", "/management.html", "/v1"] {
            if path.hasSuffix(suffix) {
                path.removeLast(suffix.count)
                break
            }
        }
        components.path = path + "/v0/management"
        guard let result = components.url else { throw AdditionalProviderError.invalidEndpoint }
        return result
    }

    static func managementKey(_ rawValue: String) throws -> String {
        let value = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, value.utf8.count <= 16_384,
              !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw AdditionalProviderError.invalidCredential("CLIProxyAPI", "Enter a valid CLIProxyAPI management key.")
        }
        return value
    }

    func discover(endpoint: String, key: String) async throws -> [CLIProxyAccount] {
        let data = try await managementRequest(
            base: Self.managementURL(endpoint), key: Self.managementKey(key), path: "auth-files"
        )
        return try Self.parseAccounts(data)
    }

    static func parseAccounts(_ data: Data) throws -> [CLIProxyAccount] {
        let root = try AdditionalProviderParsing.json(data, provider: "CLIProxyAPI")
        guard let files = root["files"] as? [[String: Any]] else { throw CLIProxyError.invalidResponse }
        var seen = Set<String>()
        return files.compactMap { file -> CLIProxyAccount? in
            guard file["disabled"] as? Bool != true,
                  let rawProvider = AdditionalProviderParsing.firstString(file, keys: ["provider", "type"]),
                  let provider = CLIProxyAccount.Provider(rawValue: rawProvider.lowercased()),
                  let index = AdditionalProviderParsing.string(file["auth_index"] ?? file["authIndex"]),
                  index.utf8.count <= 256 else { return nil }
            let metadata = file["metadata"] as? [String: Any] ?? [:]
            let attributes = file["attributes"] as? [String: Any] ?? [:]
            let identity = file["id_token"] as? [String: Any] ?? [:]
            let label = AdditionalProviderParsing.firstString(file, keys: ["label", "email", "name"])
                ?? provider.title
            let account = CLIProxyAccount(
                authIndex: index, provider: provider, label: String(label.prefix(128)),
                accountID: AdditionalProviderParsing.firstString(file, keys: ["chatgpt_account_id", "account_id"])
                    ?? AdditionalProviderParsing.firstString(identity, keys: ["chatgpt_account_id"])
                    ?? AdditionalProviderParsing.firstString(metadata, keys: ["chatgpt_account_id", "account_id"]),
                projectID: AdditionalProviderParsing.firstString(file, keys: ["project_id", "projectId"])
                    ?? AdditionalProviderParsing.firstString(metadata, keys: ["project_id", "projectId"])
                    ?? AdditionalProviderParsing.firstString(attributes, keys: ["project_id", "projectId"])
            )
            return seen.insert(account.id).inserted ? account : nil
        }.sorted { $0.label.localizedStandardCompare($1.label) == .orderedAscending }
    }

    func link(endpoint: String, key: String, selected: CLIProxyAccount) async throws -> LinkedIdentity {
        let base = try Self.managementURL(endpoint)
        let key = try Self.managementKey(key)
        let credentials = AccountCredentials(
            accessToken: key, refreshToken: "", idToken: "", endpointURL: base.absoluteString,
            proxyAccount: selected
        )
        let digest = SHA256.hash(data: Data("\(base.absoluteString)|\(selected.id)".utf8))
            .map { String(format: "%02x", $0) }.joined()
        let workspace = "cliproxy:\(digest)"
        let pending = MonitoredAccount(
            id: UUID(), providerID: .cliProxyAPI, displayName: selected.label,
            workspaceID: workspace, plan: nil, addedAt: .now
        )
        let snapshot = try await fetchUsage(account: pending, credentials: credentials)
        return LinkedIdentity(workspaceID: workspace, displayName: selected.label,
                              plan: snapshot.plan, credentials: credentials)
    }

    func fetchUsage(account: MonitoredAccount, credentials: AccountCredentials) async throws -> UsageSnapshot {
        guard let endpoint = credentials.endpointURL, let selected = credentials.proxyAccount else {
            throw CLIProxyError.accountUnavailable
        }
        let base = try Self.managementURL(endpoint)
        let key = try Self.managementKey(credentials.accessToken)
        var snapshot: UsageSnapshot
        switch selected.provider {
        case .codex:
            var headers = ["User-Agent": "codex-tui/0.149.1"]
            if let id = selected.accountID { headers["Chatgpt-Account-Id"] = id }
            let data = try await quotaRequest(base: base, key: key, selected: selected,
                url: "https://chatgpt.com/backend-api/wham/usage", headers: headers)
            snapshot = try ChatGPTProvider().parse(account: account, usage: data, credits: Data("{}".utf8))
        case .claude:
            let data = try await quotaRequest(base: base, key: key, selected: selected,
                url: "https://api.anthropic.com/api/oauth/usage",
                headers: ["anthropic-beta": "oauth-2025-04-20", "User-Agent": "claude-cli/2.1.280 (external, cli)"])
            snapshot = try Self.claudeSnapshot(account: account, data: data)
        case .antigravity:
            guard let project = selected.projectID?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !project.isEmpty else { throw CLIProxyError.missingProject }
            let data = try await quotaRequest(base: base, key: key, selected: selected,
                url: "https://daily-cloudcode-pa.googleapis.com/v1internal:retrieveUserQuotaSummary",
                method: "POST", headers: ["User-Agent": "antigravity/hub/2.23.0 darwin/arm64"],
                body: ["project": project])
            snapshot = try Self.antigravitySnapshot(account: account, data: data)
        }
        guard !snapshot.usageWindows.isEmpty else {
            throw AdditionalProviderError.noResettableQuota(selected.provider.title)
        }
        snapshot.providerName = "CLIProxyAPI · \(selected.provider.title)"
        snapshot.accountName = account.displayName
        snapshot.accountProviderID = .cliProxyAPI
        return snapshot
    }

    private func quotaRequest(base: URL, key: String, selected: CLIProxyAccount, url: String,
                              method: String = "GET", headers: [String: String] = [:],
                              body: [String: String]? = nil) async throws -> Data {
        var headers = headers
        headers["Authorization"] = "Bearer $TOKEN$"
        headers["Accept"] = "application/json"
        headers["Content-Type"] = "application/json"
        var payload: [String: Any] = [
            "auth_index": selected.authIndex, "method": method, "url": url, "header": headers,
        ]
        if let body {
            payload["data"] = String(decoding: try JSONSerialization.data(withJSONObject: body), as: UTF8.self)
        }
        let data = try await managementRequest(base: base, key: key, path: "api-call", body: payload)
        return try Self.unwrapQuotaResponse(data)
    }

    static func unwrapQuotaResponse(_ data: Data) throws -> Data {
        let root = try AdditionalProviderParsing.json(data, provider: "CLIProxyAPI")
        guard let status = AdditionalProviderParsing.integer(root["status_code"] ?? root["statusCode"]) else {
            throw CLIProxyError.invalidResponse
        }
        guard (200..<300).contains(status) else { throw CLIProxyError.upstream(status) }
        if let text = root["body"] as? String {
            return try AdditionalProviderParsing.bounded(Data(text.utf8), provider: "CLIProxyAPI")
        }
        guard let body = root["body"], JSONSerialization.isValidJSONObject(body) else {
            throw CLIProxyError.invalidResponse
        }
        return try JSONSerialization.data(withJSONObject: body)
    }

    private func managementRequest(base: URL, key: String, path: String,
                                   body: [String: Any]? = nil) async throws -> Data {
        let url = base.appendingPathComponent(path)
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 25)
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let body {
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let (data, response) = try await AdditionalProviderNetworking.data(
            for: request, session: session, provider: "CLIProxyAPI"
        )
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 401 || status == 403 { throw CLIProxyError.managementDenied }
        if status == 404 { throw CLIProxyError.managementUnavailable }
        guard (200..<300).contains(status) else { throw AdditionalProviderError.server("CLIProxyAPI", status) }
        guard response.url == url else { throw AdditionalProviderError.invalidEndpoint }
        return data
    }

    static func claudeSnapshot(account: MonitoredAccount, data: Data, now: Date = .now) throws -> UsageSnapshot {
        let root = try AdditionalProviderParsing.json(data, provider: "Claude")
        var windows: [UsageWindow] = []
        for key in root.keys.sorted() {
            guard let value = root[key] as? [String: Any],
                  let percent = AdditionalProviderParsing.number(value["utilization"]),
                  let reset = AdditionalProviderParsing.date(value["resets_at"]) else { continue }
            let minutes = key == "five_hour" ? 300 : key.hasPrefix("seven_day") ? 10_080 : nil
            windows.append(UsageWindow(
                title: key.replacingOccurrences(of: "_", with: " ").capitalized,
                usedPercent: min(100, max(0, percent)), resetsAt: reset, windowMinutes: minutes,
                kind: key == "five_hour" ? .fiveHour : key == "seven_day" ? .weekly : .additional,
                identifier: "cliproxy:claude:\(key)",
                quotaPool: key.hasPrefix("seven_day_")
                    ? String(key.dropFirst("seven_day_".count)).replacingOccurrences(of: "_", with: " ").capitalized : nil
            ))
        }
        return try snapshot(account: account, windows: windows, now: now)
    }

    static func antigravitySnapshot(account: MonitoredAccount, data: Data, now: Date = .now) throws -> UsageSnapshot {
        let root = try AdditionalProviderParsing.json(data, provider: "Antigravity")
        guard let groups = root["groups"] as? [[String: Any]] else {
            // Older versions expose per-model remainingFraction/resetTime entries.
            return try AntigravityProvider.parseUsage(account: account, data: data, now: now)
        }
        var windows: [UsageWindow] = []
        for group in groups {
            let name = AdditionalProviderParsing.firstString(group, keys: ["displayName", "display_name", "id"])
                ?? "Model quota"
            let buckets = group["buckets"] as? [[String: Any]] ?? []
            func scopeName(_ bucket: [String: Any]) -> String {
                AdditionalProviderParsing.firstString(bucket, keys: ["window", "type"]) ?? "quota"
            }
            let scopeCounts = Dictionary(grouping: buckets, by: scopeName).mapValues(\.count)
            for bucket in buckets {
                guard let fraction = AdditionalProviderParsing.number(bucket["remainingFraction"] ?? bucket["remaining_fraction"]),
                      let reset = AdditionalProviderParsing.date(bucket["resetTime"] ?? bucket["reset_time"]) else { continue }
                let scope = scopeName(bucket)
                let bucketID = AdditionalProviderParsing.firstString(bucket, keys: ["bucketId", "bucket_id", "id"])
                    ?? scope
                // Multiple buckets in the same window can represent separate model pools.
                let bucketTitle = AdditionalProviderParsing.firstString(bucket, keys: ["displayName", "display_name"])
                    ?? ((scopeCounts[scope] ?? 0) > 1 ? bucketID : scope)
                let kind: UsageWindowKind = scope.lowercased().contains("week") ? .weekly
                    : scope.lowercased().contains("5") || scope.lowercased().contains("five") ? .fiveHour : .additional
                let id = SHA256.hash(data: Data("\(name)|\(bucketID)".utf8)).prefix(12)
                    .map { String(format: "%02x", $0) }.joined()
                windows.append(UsageWindow(title: "\(name) · \(bucketTitle)", usedPercent: min(100, max(0, 100 - fraction * 100)),
                    resetsAt: reset, windowMinutes: kind == .weekly ? 10_080 : kind == .fiveHour ? 300 : nil,
                    kind: .additional, identifier: "cliproxy:antigravity:\(id)",
                    quotaPool: bucketTitle == scope ? name : "\(name) · \(bucketTitle)"))
            }
        }
        return try snapshot(account: account, windows: windows, now: now)
    }

    private static func snapshot(account: MonitoredAccount, windows: [UsageWindow], now: Date) throws -> UsageSnapshot {
        guard !windows.isEmpty else { throw AdditionalProviderError.noResettableQuota("CLIProxyAPI") }
        let primary = windows.first { $0.kind == .fiveHour }
        let secondary = windows.first { $0.kind == .weekly }
        let extras = windows.filter { $0 != primary && $0 != secondary }
        return UsageSnapshot(accountID: account.id, providerName: "CLIProxyAPI", accountName: account.displayName,
            plan: account.plan, primary: primary, secondary: secondary, availableResetCount: 0,
            resetCredits: [], fetchedAt: now, extraWindows: extras.isEmpty ? nil : Array(extras.prefix(32)))
    }
}
