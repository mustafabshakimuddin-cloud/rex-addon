import SwiftUI

/// Your debrid accounts, in order: the first that has a release ready plays it, and the first that
/// can fetch a release downloads it. Add, test, reorder and remove.
struct DebridAccountsView: View {
    @Environment(AppSettings.self) private var settings
    @State private var drafts: [DebridService: String] = [:]
    @State private var tests: [DebridService: SettingsView.TestState] = [:]

    var body: some View {
        Form {
            Section {
                if settings.debridAccounts.isEmpty {
                    Text("None yet. Choose a service below.").foregroundStyle(Theme.secondaryText)
                }
                ForEach(Array(settings.debridAccounts.enumerated()), id: \.element.service) { index, account in
                    row(account, index: index)
                }
            } footer: {
                Text("A debrid service fetches releases for you and streams them over HTTPS. With more than one, a release any of them has ready plays at once, and the first that can fetch one does the downloading. Keys are stored in this device's Keychain.")
            }
            let others = DebridService.allCases.filter { service in service != .none && !settings.debridAccounts.contains { $0.service == service } }
            if !others.isEmpty {
                Section("Add a Service") {
                    Menu {
                        ForEach(others) { service in
                            Button(service.name) { settings.debridAccounts.append(DebridLink(service: service)) }
                        }
                    } label: {
                        Label("Add a Service", systemImage: "plus.circle")
                    }
                }
            }
        }
        .clearListBackground()
        .background(Theme.Backdrop())
        .navigationTitle("Debrid Services")
    }

    @ViewBuilder private func row(_ account: DebridLink, index: Int) -> some View {
        let service = account.service
        let draft = Binding(get: { drafts[service] ?? account.key }, set: { drafts[service] = $0 })
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(service.name).font(.headline)
                    Text((service.canFetch ? "Plays and fetches releases" : "Plays releases from addons set up with it").localized)
                        .font(.caption).foregroundStyle(Theme.secondaryText)
                }
                Spacer()
                #if !os(tvOS)
                Button { move(index, by: -1) } label: { Image(systemName: "arrow.up") }
                    .buttonStyle(.borderless).disabled(index == 0).accessibilityLabel("Move up")
                Button { move(index, by: 1) } label: { Image(systemName: "arrow.down") }
                    .buttonStyle(.borderless).disabled(index == settings.debridAccounts.count - 1).accessibilityLabel("Move down")
                #endif
                Button(role: .destructive) { remove(service) } label: { Image(systemName: "trash") }
                    .buttonStyle(.borderless).accessibilityLabel("Remove")
            }
            SecureField("API key", text: draft)
                .textContentType(.password)
                .autocorrectionDisabled()
                .plainField()
                .onSubmit { save(service, draft.wrappedValue) }
            HStack {
                Button("Save and Test") { save(service, draft.wrappedValue); Task { await test(service) } }
                    .disabled(draft.wrappedValue.trimmingCharacters(in: .whitespaces).isEmpty || tests[service] == .testing)
                Spacer()
                switch tests[service] ?? .idle {
                case .idle: EmptyView()
                case .testing: ProgressView()
                case let .ok(text): Label(text.localized, systemImage: "checkmark.circle.fill").foregroundStyle(Theme.cached).font(.footnote)
                case let .failed(text): Label(text, systemImage: "xmark.octagon.fill").foregroundStyle(.red).font(.footnote).lineLimit(2)
                }
            }
            if let page = service.keyPage {
                Link(destination: page) { Label(String(format: "Get your %@ API key".localized, service.name), systemImage: "arrow.up.right.square") }
            }
        }
        .padding(.vertical, 4)
        #if os(tvOS)
        .contextMenu {
            if index > 0 { Button("Move up") { move(index, by: -1) } }
            if index < settings.debridAccounts.count - 1 { Button("Move down") { move(index, by: 1) } }
        }
        #endif
    }

    private func move(_ index: Int, by offset: Int) {
        let target = index + offset
        guard settings.debridAccounts.indices.contains(target) else { return }
        settings.debridAccounts.swapAt(index, target)
        AppStores.current?.resumeDebridQueue()
    }

    private func remove(_ service: DebridService) {
        settings.debridAccounts.removeAll { $0.service == service }
        drafts[service] = nil
        tests[service] = nil
        AppStores.current?.resumeDebridQueue()
    }

    private func save(_ service: DebridService, _ key: String) {
        settings.debridAccounts = settings.debridAccounts.map { $0.service == service ? DebridLink(service: service, key: key.trimmingCharacters(in: .whitespacesAndNewlines)) : $0 }
        AppStores.current?.resumeDebridQueue()
    }

    /// Read from the service's account page; nothing is added to the account.
    private func test(_ service: DebridService) async {
        guard let link = settings.debridAccounts.first(where: { $0.service == service }) else { return }
        tests[service] = .testing
        switch await DebridCheck.run(link) {
        case let .success(pass):
            tests[service] = .ok(pass.summary)
            if settings.debridAccounts.first?.service == service, let account = pass.account { settings.debridAccount = account }
        case let .failure(error):
            tests[service] = .failed(error.localizedDescription)
        }
    }
}
