import SwiftUI

struct AccountBrowserControls: View {
    let providers: [ProviderID]
    @Binding var provider: ProviderID?
    @Binding var filter: AccountQuotaFilter
    @Binding var sort: AccountQuotaSort

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Menu {
                    Picker("Provider", selection: $provider) {
                        Text("All providers").tag(nil as ProviderID?)
                        ForEach(providers, id: \.self) { Text($0.displayName).tag(Optional($0)) }
                    }
                    .pickerStyle(.menu)
                    .accessibilityIdentifier("quota-provider-filter")
                    Picker("Quota status", selection: $filter) {
                        ForEach(AccountQuotaFilter.allCases) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.inline)
                    .accessibilityIdentifier("quota-status-filter")
                    if provider != nil || filter != .all {
                        Button("Clear filters") { provider = nil; filter = .all }
                    }
                } label: {
                    Label("Filter", systemImage: provider != nil || filter != .all
                          ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
                }
                Spacer(minLength: 6)
                Menu {
                    Picker("Sort accounts", selection: $sort) {
                        ForEach(AccountQuotaSort.allCases) { Text($0.title).tag($0) }
                    }
                } label: { Label("Sort", systemImage: "arrow.up.arrow.down") }
                .accessibilityIdentifier("quota-sort")
                .accessibilityValue(sort.title)
            }
            .font(.subheadline)
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            if provider != nil || filter != .all || sort != .added {
                Text([provider?.displayName, filter == .all ? nil : filter.title,
                      sort == .added ? nil : sort.title].compactMap { $0 }.joined(separator: " · "))
                    .foregroundStyle(.secondary).font(.caption)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

private enum InsightsPage: String, CaseIterable, Identifiable {
    case compare = "Compare"
    case timeline = "Timeline"
    var id: String { rawValue }
}

extension View {
    /// Keep filtering, counts and event lists in step when a reset or credit expires.
    func trackQuotaChanges(in snapshots: [UUID: UsageSnapshot], now: Binding<Date>) -> some View {
        let next = QuotaDashboard.nextUpdate(in: snapshots, after: now.wrappedValue)
        return task(id: next) {
            do { try await Task.sleep(for: .seconds(max(0, next.timeIntervalSinceNow))) }
            catch { return }
            now.wrappedValue = .now
        }
    }
}

struct QuotaOverview: View {
    let accounts: [MonitoredAccount]
    let snapshots: [UUID: UsageSnapshot]
    let failures: Set<UUID>
    let now: Date
    let select: (UUID) -> Void
    @State private var sheet: InsightsPage?

    var body: some View {
        let health = accounts.map {
            AccountQuotaHealth(snapshot: snapshots[$0.id], hasFailure: failures.contains($0.id), now: now)
        }
        let low = health.count { $0.remainingPercent.map { $0 <= 20 } ?? false }
        let attention = health.count(where: \.needsAttention)
        let next = QuotaMoment.upcoming(accounts: accounts, snapshots: snapshots, now: now).first
        VStack(alignment: .leading, spacing: 9) {
            ViewThatFits(in: .horizontal) {
                HStack { summary(low: low, attention: attention) }.fixedSize(horizontal: true, vertical: false)
                VStack(alignment: .leading, spacing: 4) { summary(low: low, attention: attention) }
            }
            if let next {
                Label {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("\(next.account.resolvedDisplayName) · \(next.title)").lineLimit(2)
                        Text("In \(next.date, style: .relative)").foregroundStyle(.secondary)
                    }
                } icon: { Image(systemName: "clock") }
                .font(.caption)
            }
            HStack {
                Button("Compare") { sheet = .compare }
                Spacer(minLength: 6)
                Button("Timeline") { sheet = .timeline }
            }
            .font(.subheadline).buttonStyle(.borderless)
            .lineLimit(1).minimumScaleFactor(0.8)
        }
        .sheet(item: $sheet) { page in
            QuotaInsightsView(page: page, select: select)
        }
    }

    @ViewBuilder private func summary(low: Int, attention: Int) -> some View {
        Text(accounts.count == 1 ? "1 account" : "\(accounts.count) accounts").font(.headline)
        if low > 0 { Text("\(low) low").foregroundStyle(.orange).font(.caption) }
        if attention > 0 { Text("\(attention) to check").foregroundStyle(.orange).font(.caption) }
    }
}

private struct QuotaInsightsView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State var page: InsightsPage
    let select: (UUID) -> Void
    @State private var pool: String?
    @State private var provider: ProviderID?
    @State private var now = Date.now

    private var snapshots: [UUID: UsageSnapshot] { store.dashboardSnapshots }

    var body: some View {
        NavigationStack {
            VStack(spacing: 8) {
                Picker("View", selection: $page) {
                    ForEach(InsightsPage.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented).labelsHidden().padding(.horizontal)
                if page == .compare { compare(at: now) }
                else { timeline(at: now) }
            }
            .trackQuotaChanges(in: snapshots, now: $now)
            .navigationTitle("Quotas")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
#if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
#else
            .padding(.top, 12)
#endif
        }
#if os(macOS)
        .frame(minWidth: 500, idealWidth: 560, minHeight: 450, idealHeight: 550)
#endif
    }

    private func compare(at date: Date) -> some View {
        let accounts = store.accounts.filter { !($0.isDemo) && (provider == nil || $0.providerID == provider) }
        let data = snapshots
        let models = Set(accounts.flatMap { data[$0.id]?.usageWindows.compactMap(\.poolName) ?? [] }).sorted()
        let results = AccountRecommendation.ranked(accounts: accounts, snapshots: data,
            failures: Set(store.refreshFailures.keys), pool: pool, now: date)
        return List {
            Section {
                Picker("Provider", selection: $provider) {
                    Text("All providers").tag(nil as ProviderID?)
                    ForEach(ProviderID.allCases.filter { id in store.accounts.contains { $0.providerID == id && !$0.isDemo } },
                            id: \.self) { Text($0.displayName).tag(Optional($0)) }
                }
                .onChange(of: provider) { _, _ in pool = nil }
                if !models.isEmpty || pool != nil {
                    Picker("Model or pool", selection: $pool) {
                        Text("Best available").tag(nil as String?)
                        ForEach(models, id: \.self) { Text($0).tag(Optional($0)) }
                    }
                }
            } footer: {
                Text("Ranked by the smallest remaining allowance across applicable limits. Only recently checked accounts with usable quota are shown.")
            }
            if results.isEmpty {
                ContentUnavailableView("No confirmed quota", systemImage: "gauge.with.dots.needle.0percent",
                    description: Text("Try another pool or refresh your accounts."))
            } else {
                Section("Most quota remaining") {
                    ForEach(results) { row in
                        Button { open(row.account.id) } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(row.account.resolvedDisplayName).font(.headline)
                                    Text([row.account.providerDisplayName, row.capacity.pool, row.capacity.limit.displayTitle]
                                        .compactMap { $0 }.joined(separator: " · "))
                                        .font(.caption).foregroundStyle(.secondary)
                                    if let sample = data[row.id] {
                                        ForecastLabel(window: row.capacity.limit, snapshot: sample, now: date)
                                    }
                                }
                                Spacer()
                                Text(row.capacity.remaining < 0.5 ? "<1%" : "\(Int(row.capacity.remaining.rounded()))%")
                                    .font(.headline.monospacedDigit())
                                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
                            }.contentShape(Rectangle())
                        }.buttonStyle(.plain)
                    }
                }
            }
        }
    }

    private func timeline(at date: Date) -> some View {
        let events = QuotaMoment.upcoming(accounts: store.accounts, snapshots: snapshots, now: date)
        let groups = Dictionary(grouping: events) { Calendar.current.startOfDay(for: $0.date) }
        return List {
            if events.isEmpty { ContentUnavailableView("No upcoming resets", systemImage: "calendar") }
            ForEach(groups.keys.sorted(), id: \.self) { day in
                Section(day.formatted(date: .abbreviated, time: .omitted)) {
                    ForEach(groups[day] ?? []) { event in
                        Button { open(event.account.id) } label: {
                            HStack {
                                Text(event.date, style: .time).font(.subheadline.monospacedDigit()).fixedSize()
                                VStack(alignment: .leading) {
                                    Text(event.account.resolvedDisplayName).font(.headline)
                                    Text(event.title).font(.subheadline).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Image(systemName: event.kind == .credit || event.kind == .key
                                      ? "hourglass" : "clock.arrow.circlepath")
                            }.contentShape(Rectangle())
                        }.buttonStyle(.plain)
                    }
                }
            }
        }
    }

    private func open(_ id: UUID) {
        dismiss()
        select(id)
    }
}

struct ForecastLabel: View {
    @Environment(AppStore.self) private var store
    let window: UsageWindow
    let snapshot: UsageSnapshot
    let now: Date

    var body: some View {
        Group {
            switch store.forecast(for: window, in: snapshot, at: now) {
            case nil: EmptyView()
            case .emptyBy(let date):
                Label("At this pace, empty by \(date, format: .dateTime.weekday().hour().minute())",
                      systemImage: "chart.line.downtrend.xyaxis").foregroundStyle(.orange)
            case .lastsUntilReset:
                Label("On track to last until reset", systemImage: "chart.line.uptrend.xyaxis")
                    .foregroundStyle(.secondary)
            }
        }.font(.caption)
    }
}

struct LowQuotaControls: View {
    @Binding var threshold: Int?
    var body: some View {
        Toggle("Low quota alert", isOn: Binding(
            get: { threshold != nil }, set: { threshold = $0 ? 20 : nil }
        ))
        if let threshold {
            Stepper("Alert at \(threshold)% left", value: Binding(
                get: { threshold }, set: { self.threshold = $0 }
            ), in: 1...100)
            Text("Once per visible limit each cycle, when a refresh confirms low quota.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}

struct AccountPrivacyToggle: View {
    @Environment(AppStore.self) private var store
    var body: some View {
        Toggle("Hide account names", isOn: Binding(
            get: { store.hidesAccountNames }, set: { store.setPrivacy($0) }
        ))
#if os(iOS)
        Text("Show provider names on widgets and Live Activities.").font(.caption).foregroundStyle(.secondary)
#else
        Text("Show provider names on widgets and in the menu bar.").font(.caption).foregroundStyle(.secondary)
#endif
    }
}

struct SnapshotFreshnessLabel: View {
    let snapshot: UsageSnapshot
    let now: Date

    var body: some View {
        let health = AccountQuotaHealth(snapshot: snapshot, hasFailure: false, now: now)
        VStack(alignment: .leading, spacing: 4) {
            if health.resetPending {
                Label("Refresh to confirm updated limits", systemImage: "clock.badge.exclamationmark")
                    .foregroundStyle(.orange)
            }
            if health.isStale {
                Label("Saved usage · last checked \(snapshot.fetchedAt, style: .relative) ago", systemImage: "wifi.exclamationmark")
                    .foregroundStyle(.orange)
            } else {
                HStack { Text("Updated"); Spacer(); Text(snapshot.fetchedAt, style: .relative) }
                    .foregroundStyle(.secondary)
            }
        }
        .font(.caption2)
        .accessibilityElement(children: .combine)
    }
}

struct CLIProxyLinkView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let relinkingAccount: MonitoredAccount?
    @State private var endpoint = ""
    @State private var key = ""
    @State private var accounts: [CLIProxyAccount] = []
    @State private var selectedID: String?
    @State private var projectID = ""
    @State private var isDiscovering = false
    @State private var didDiscover = false
    @State private var error: String?
    @State private var connectionRevision = 0
    @State private var connectionTask: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Read quota from accounts already signed in to your CLIProxyAPI server.")
                .foregroundStyle(.secondary)
            TextField("Server URL, e.g. https://proxy.example.com", text: $endpoint)
                .autocorrectionDisabled()
#if os(iOS)
                .textInputAutocapitalization(.never)
                .keyboardType(.URL)
#endif
                .accessibilityLabel("CLIProxyAPI server URL")
            SecureField("Management key", text: $key)
                .accessibilityLabel("CLIProxyAPI management key")
            Text("Use the management password, not an inference key. HTTP is supported only for localhost. On iPhone, localhost refers to that iPhone; use your server’s HTTPS address.")
                .font(.caption).foregroundStyle(.secondary)
            Button {
                connectionTask = Task { await discover() }
            } label: {
                HStack {
                    if isDiscovering { ProgressView().controlSize(.small) }
                    Text(isDiscovering ? "Discovering…" : "Discover accounts")
                }
            }
            .disabled(endpoint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || key.isEmpty || isDiscovering || store.isLinking)
            if !accounts.isEmpty {
                Picker("Proxy account", selection: $selectedID) {
                    Text("Choose an account").tag(nil as String?)
                    ForEach(accounts) { account in
                        Text("\(account.provider.title) · \(account.label)").tag(Optional(account.id))
                    }
                }
                if let selected = accounts.first(where: { $0.id == selectedID }), selected.provider == .antigravity {
                    TextField("Antigravity project ID", text: $projectID)
                        .autocorrectionDisabled()
                    Text("Required if the proxy’s account list does not include a project ID.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Button(store.isLinking ? "Checking quota…" : "Connect selected account") {
                    connectionTask = Task { await connect() }
                }
                .buttonStyle(.borderedProminent)
                .disabled(selectedID == nil || store.isLinking || isDiscovering)
            } else if didDiscover {
                Label("No active Codex, Claude, or Antigravity accounts with a runtime auth index were found. Sign in on your proxy first.",
                      systemImage: "person.crop.circle.badge.questionmark")
                    .font(.callout).foregroundStyle(.secondary)
            }
            if let error {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.callout).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
            Text("Your management key is stored in Keychain and can sync through iCloud Keychain. Provider tokens stay on the proxy. This connection only lists accounts and reads quota; it never downloads auth files, consumes reset credits, changes routing, or sends prompts. Worker monitoring and device uploads are unavailable for this connection.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .textFieldStyle(.roundedBorder)
        .onChange(of: endpoint) { _, _ in invalidateDiscovery() }
        .onChange(of: key) { _, _ in invalidateDiscovery() }
        .onDisappear { connectionTask?.cancel() }
        .onChange(of: selectedID) { _, value in
            projectID = accounts.first { $0.id == value }?.projectID ?? ""
        }
        .task {
            if let account = relinkingAccount,
               let saved = try? KeychainStore.load(for: account.id) {
                endpoint = saved.endpointURL ?? ""
            }
        }
    }

    private func invalidateDiscovery() {
        connectionTask?.cancel()
        connectionRevision += 1
        accounts = []; selectedID = nil; didDiscover = false; error = nil
    }

    @MainActor private func discover() async {
        isDiscovering = true; error = nil
        let revision = connectionRevision
        defer { isDiscovering = false }
        do {
            let found = try await CLIProxyAPIProvider().discover(endpoint: endpoint, key: key)
            guard revision == connectionRevision, !Task.isCancelled else { return }
            accounts = found; didDiscover = true
            selectedID = found.count == 1 ? found.first?.id : nil
        } catch {
            guard revision == connectionRevision, !Task.isCancelled else { return }
            self.error = error.localizedDescription
        }
    }

    @MainActor private func connect() async {
        guard var selected = accounts.first(where: { $0.id == selectedID }) else { return }
        if selected.provider == .antigravity { selected.projectID = projectID }
        if await store.addCLIProxyAccount(endpoint: endpoint, key: key, selected: selected, replacing: relinkingAccount) {
            dismiss()
        }
    }
}

/// Re-evaluate the whole card at a boundary, even without a network response.
struct QuotaClock<Content: View>: View {
    let snapshot: UsageSnapshot
    @ViewBuilder let content: (Date) -> Content

    var body: some View {
        let start = min(snapshot.fetchedAt, Date.now)
        let dates = snapshot.usageWindows.map(\.resetsAt)
            + snapshot.resetCredits.compactMap(\.expiresAt)
            + [snapshot.apiBalance?.periodEnd, snapshot.apiBalance?.accessExpiresAt,
               snapshot.fetchedAt.addingTimeInterval(3601)].compactMap { $0 }
        // A single clock drives both the card and its forecasts until the sample goes stale.
        let minutes = (0...60).map { start.addingTimeInterval(Double($0 * 60)) }
        TimelineView(.explicit((minutes + dates).sorted())) { context in
            content(max(.now, context.date))
        }
    }
}

struct PendingQuotaLabel: View {
    let title: String
    var keyExpired = false
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.headline)
            Label(keyExpired ? "Key expired" : "Awaiting reset confirmation", systemImage: "clock.badge.questionmark")
                .font(.subheadline).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}
