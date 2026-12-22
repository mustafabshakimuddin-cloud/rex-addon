import SwiftUI

/// Everything already in the debrid account, newest first: open one to see its video files, tap a
/// file to play it. Nothing here adds to the account.
struct DebridCloudView: View {
    @Environment(AppSettings.self) private var settings
    @Environment(DebridTransfers.self) private var transfers
    @State private var entries: [DebridCloud.Entry] = []
    @State private var loading = true
    @State private var error: String?
    @State private var query = ""
    /// Which of your services is shown, when more than one can list its files.
    @State private var picked: DebridService?

    private var accounts: [DebridLink] { settings.debridAccounts.filter { $0.isSet && DebridCloud.supports($0.service) } }
    private var account: DebridLink? { accounts.first { $0.service == picked } ?? accounts.first }

    private var shown: [DebridCloud.Entry] {
        let words = query.lowercased().split(separator: " ").map(String.init)
        return entries
            .filter { entry in words.allSatisfy { entry.name.lowercased().contains($0) } }
            .sorted { ($0.added ?? .distantPast) > ($1.added ?? .distantPast) }
    }

    var body: some View {
        List {
            if loading && entries.isEmpty {
                ProgressView().frame(maxWidth: .infinity).listRowBackground(Color.clear)
            } else if let error, entries.isEmpty {
                StateMessage(title: "Couldn't load your files", message: error, actionTitle: "Retry") {
                    Task { await load() }
                }
                .listRowBackground(Color.clear)
            } else if entries.isEmpty {
                StateMessage(title: "Nothing here yet", message: "Releases you play or download through \(account?.service.name ?? "") appear here.",
                             systemImage: "tray")
                    .listRowBackground(Color.clear)
            }
            ForEach(shown) { entry in
                // A release still on its way shows the service's own progress, refreshed live.
                let live = liveTransfer(for: entry)
                let ready = entry.ready || live?.isReady == true
                NavigationLink {
                    if let account { DebridCloudFilesView(entry: entry, account: account) }
                } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(entry.name).font(.subheadline.weight(.semibold)).fixedSize(horizontal: false, vertical: true)
                        HStack(spacing: 8) {
                            if entry.bytes > 0 { Text(ByteCountFormatter.string(fromByteCount: entry.bytes, countStyle: .file)) }
                            if let added = entry.added { Text(added.formatted(date: .abbreviated, time: .omitted)) }
                            if !ready && live == nil { Label("Not ready", systemImage: "hourglass").foregroundStyle(Theme.warning) }
                        }
                        .font(.caption).foregroundStyle(Theme.secondaryText)
                        if let live, !ready {
                            if live.state == .downloading {
                                ProgressView(value: min(live.percent, 100), total: 100).tint(Theme.accent)
                            }
                            Label(live.progressText, systemImage: "hourglass")
                                .font(.caption).monospacedDigit()
                                .foregroundStyle(Self.isFailed(live) ? Theme.warning : Theme.secondaryText)
                        }
                    }
                }
                .disabled(!ready)
            }
        }
        .groupedList()
        .clearListBackground()
        .background(Theme.Backdrop())
        .navigationTitle("\(account?.service.name ?? "") Files")
        .searchable(text: $query, prompt: "Search your files")
        .barActions {
            if accounts.count > 1 {
                Picker("Service", selection: Binding(get: { account?.service }, set: { picked = $0 })) {
                    ForEach(accounts, id: \.service) { Text($0.service.name).tag(Optional($0.service)) }
                }
                .pickerStyle(.menu)
            }
        }
        .onAppear { transfers.watch() }
        .onDisappear { transfers.unwatch() }
        .refreshable { await load() }
        .task(id: account?.service) {
            entries = []
            error = nil
            await load()
        }
    }

    /// The service's live entry for a release in this account, while Downloads' refreshes run.
    private func liveTransfer(for entry: DebridCloud.Entry) -> DebridTransfer? {
        guard let service = account?.service else { return nil }
        return transfers.transfers.first { $0.service == service && $0.torrentID == entry.id }
    }

    private static func isFailed(_ transfer: DebridTransfer) -> Bool {
        if case .failed = transfer.state { return true }
        return false
    }

    private func load() async {
        guard let account else { loading = false; return }
        loading = true
        defer { loading = false }
        do {
            let found = try await DebridCloud.list(service: account.service, key: account.key)
            guard account.service == self.account?.service else { return }
            entries = found
            error = nil
        } catch is CancellationError {
        } catch {
            self.error = PlaybackError.describe(error)
        }
    }
}

/// The video files of one release in the account.
private struct DebridCloudFilesView: View {
    let entry: DebridCloud.Entry
    let account: DebridLink
    @Environment(PlaybackCenter.self) private var playback
    @State private var files: [DebridCloud.File] = []
    @State private var loading = true
    @State private var error: String?
    @State private var opening: String?

    var body: some View {
        List {
            if loading && files.isEmpty {
                ProgressView().frame(maxWidth: .infinity).listRowBackground(Color.clear)
            } else if let error, files.isEmpty {
                StateMessage(title: "Couldn't list the files", message: error).listRowBackground(Color.clear)
            } else if files.isEmpty {
                StateMessage(title: "No video files", message: "This release has nothing that plays.", systemImage: "film.stack")
                    .listRowBackground(Color.clear)
            }
            ForEach(files.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }) { file in
                Button { open(file) } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(file.name).font(.subheadline.weight(.medium)).fixedSize(horizontal: false, vertical: true)
                            if file.bytes > 0 {
                                Text(ByteCountFormatter.string(fromByteCount: file.bytes, countStyle: .file))
                                    .font(.caption).foregroundStyle(Theme.secondaryText)
                            }
                        }
                        Spacer()
                        if opening == file.id { ProgressView() } else { Image(systemName: "play.fill").foregroundStyle(Theme.accent) }
                    }
                }
                .cardButton()
                .disabled(opening != nil)
            }
        }
        .groupedList()
        .clearListBackground()
        .background(Theme.Backdrop())
        .navigationTitle(entry.name)
        .inlineNavigationTitle()
        .task {
            defer { loading = false }
            do {
                files = try await DebridCloud.files(of: entry, service: account.service, key: account.key)
            } catch {
                self.error = PlaybackError.describe(error)
            }
        }
    }

    private func open(_ file: DebridCloud.File) {
        opening = file.id
        Task {
            defer { opening = nil }
            do {
                let url = try await DebridCloud.link(for: file, service: account.service, key: account.key)
                playback.playCloudFile(name: file.name, size: file.bytes, url: url)
            } catch {
                playback.errorMessage = PlaybackError.describe(error)
            }
        }
    }
}

/// A ready release in Downloads that Reel didn't fetch for a known episode: its video files, found
/// in the account it's on, any of them to play.
struct DebridTransferFilesView: View {
    let transfer: DebridTransfer
    let account: DebridLink
    @State private var entry: DebridCloud.Entry?
    @State private var error: String?

    var body: some View {
        Group {
            if let entry {
                DebridCloudFilesView(entry: entry, account: account)
            } else if let error {
                StateMessage(title: "Couldn't list the files", message: error)
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(Theme.Backdrop())
        .navigationTitle(transfer.name)
        .task { await load() }
    }

    private func load() async {
        do {
            let entries = try await DebridCloud.list(service: account.service, key: account.key)
            if let match = DebridCloud.entry(for: transfer, in: entries) {
                entry = match
            } else {
                error = String(format: "%@ no longer lists this release.".localized, account.service.name)
            }
        } catch {
            self.error = error.localizedDescription
        }
    }
}
