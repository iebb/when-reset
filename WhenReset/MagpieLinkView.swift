import SwiftUI

struct MagpieLinkView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let relinkingAccount: MonitoredAccount?
    @State private var endpoint = ""
    @State private var key = ""
    @State private var cards: [MagpieCard]?
    @State private var selection: String?
    @State private var error: String?
    @State private var discovering = false
    @State private var task: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            TextField("Magpie gateway URL", text: $endpoint)
                .autocorrectionDisabled()
#if os(iOS)
                .textInputAutocapitalization(.never)
                .keyboardType(.URL)
#endif
            SecureField("Gateway key (if required)", text: $key)
            Text("Use localhost for Magpie on this device, or an HTTPS address and a gateway key with quota access. The address and key can sync via iCloud Keychain.")
                .font(.caption).foregroundStyle(.secondary)
            Button(discovering ? "Discovering…" : "Discover accounts") {
                task = Task { await discover() }
            }
            .disabled(endpoint.isEmpty || discovering || store.isLinking)
            if let cards {
                if cards.isEmpty {
                    Text("No cached quota windows or reset credits are available. Refresh Usage in Magpie and discover again.")
                } else {
                    Picker("Magpie account", selection: $selection) {
                        Text("Choose an account").tag(nil as String?)
                        ForEach(cards) { Text($0.label).tag(Optional($0.id)) }
                    }
                    Button("Connect selected account") {
                        guard let card = cards.first(where: { $0.id == selection }) else { return }
                        task = Task {
                            if await store.addMagpieAccount(endpoint: endpoint, key: key, card: card, replacing: relinkingAccount) {
                                dismiss()
                            }
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(selection == nil || discovering || store.isLinking)
                }
            }
            if let error { Text(error).foregroundStyle(.orange) }
        }
        .textFieldStyle(.roundedBorder)
        .onChange(of: endpoint) { invalidate() }
        .onChange(of: key) { invalidate() }
        .onDisappear { task?.cancel() }
        .task {
            if let account = relinkingAccount, let saved = try? KeychainStore.load(for: account.id) {
                endpoint = saved.endpointURL ?? ""
            } else {
#if os(macOS)
                endpoint = "http://127.0.0.1:3425"
#endif
            }
        }
    }

    private func invalidate() {
        task?.cancel()
        cards = nil
        selection = nil
        discovering = false
        error = nil
    }

    @MainActor private func discover() async {
        discovering = true
        error = nil
        defer { if !Task.isCancelled { discovering = false } }
        do {
            let found = try await MagpieProvider().discover(endpoint: endpoint, key: key)
            try Task.checkCancellation()
            cards = found
            selection = found.count == 1 ? found.first?.id : nil
        } catch {
            if !Task.isCancelled { self.error = error.localizedDescription }
        }
    }
}
