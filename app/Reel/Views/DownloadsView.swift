import SwiftUI

/// Every download in one live list: a summary of what's moving and how much room is left, then
/// each title with its progress, speed and the controls its state allows.
struct DownloadsView: View {
    @Environment(DownloadStore.self) private var downloads
    @Environment(Library.self) private var library
    @Environment(PlaybackCenter.self) private var playback
    @Environment(AppSettings.self) private var settings
    @Environment(DebridQueue.self) private var debridQueue
    @Environment(DebridTransfers.self) private var transfers
    @State private var filter: Filter = .all
    @State private var confirmCleanup = false

    enum Filter: String, CaseIterable, Identifiable {
        case all = "All", active = "Active", saved = "Saved", problems = "Problems"
        var id: String { rawValue }
    }

    private var shown: [DownloadItem] {
        switch filter {
        case .all: return downloads.ordered
        case .active: return downloads.ordered.filter { $0.state == .downloading || $0.state == .paused }
        case .saved: return downloads.finished
        case .problems: return downloads.problems
        }
    }

    /// Finished downloads of things you have also finished watching.
    private var watched: [DownloadItem] { downloads.finished.filter { library.isWatched($0.target) } }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                // What the debrid accounts are downloading, live from each service, and the releases
                // sent to them from the source list that the service doesn't list yet.
                if showsDebrid {
                    HStack {
                        Text("On Your Debrid Service").font(.title3.bold())
                        Spacer()
                        if debridQueue.items.contains(where: { $0.status == .ready || $0.status == .failed }) {
                            Button("Clear Finished") { debridQueue.clearFinished() }.font(.subheadline)
                        }
                    }
                    ForEach(transfers.problems.sorted { $0.key.name < $1.key.name }, id: \.key) { entry in
                        Label(String(format: "Couldn't read %@: %@".localized, entry.key.name, entry.value), systemImage: "exclamationmark.triangle.fill")
                            .font(.caption).foregroundStyle(Theme.warning)
                    }
                    LazyVStack(spacing: 10) {
                        ForEach(liveTransfers) { transfer in DebridTransferRow(transfer: transfer) }
                        ForEach(queueOnly) { item in DebridQueueRow(item: item) }
                    }
                    if liveTransfers.isEmpty && queueOnly.isEmpty {
                        Text(transfers.loaded ? emptyDebridText : "Looking at your debrid service…".localized)
                            .font(.subheadline).foregroundStyle(Theme.secondaryText)
                            .frame(maxWidth: .infinity).padding(.vertical, 18)
                    }
                }
                if downloads.items.isEmpty {
                    if showsDebrid {
                        Text("Nothing saved for offline yet.")
                            .font(.subheadline).foregroundStyle(Theme.secondaryText)
                            .frame(maxWidth: .infinity).padding(.top, 24)
                    } else {
                        StateMessage(title: "No downloads",
                                     message: "Use the download button on a film, or long-press an episode, to save it for watching offline.",
                                     systemImage: "arrow.down.circle")
                            .padding(.top, 60)
                    }
                } else {
                    DownloadsSummary()
                    Picker("Show", selection: $filter.animation(.snappy)) {
                        ForEach(Filter.allCases) { option in
                            Text("\(option.rawValue) \(count(option))").tag(option)
                        }
                    }
                    .pickerStyle(.segmented)
                    if shown.isEmpty {
                        Text("Nothing \(filter == .problems ? "has failed" : "here").")
                            .font(.subheadline).foregroundStyle(Theme.secondaryText)
                            .frame(maxWidth: .infinity).padding(.vertical, 30)
                    }
                    LazyVStack(spacing: 10) {
                        ForEach(shown) { item in DownloadRow(item: item) }
                    }
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
            .readableWidth(860)
        }
        .background(Theme.Backdrop())
        .onAppear { transfers.watch() }
        .onDisappear { transfers.unwatch() }
        .navigationTitle("Downloads")
        .barActions {
            if !downloads.items.isEmpty {
                Menu {
                    Button { downloads.pauseAll() } label: { Label("Pause All", systemImage: "pause.fill") }
                        .disabled(downloads.active.isEmpty)
                    Button { (downloads.paused + downloads.problems).forEach { playback.retryDownload($0, settings: settings) } } label: { Label("Resume All", systemImage: "arrow.down") }
                        .disabled(downloads.paused.isEmpty && downloads.problems.isEmpty)
                    Divider()
                    Button(role: .destructive) { confirmCleanup = true } label: {
                        Label("Delete Watched Downloads", systemImage: "trash")
                    }
                    .disabled(watched.isEmpty)
                } label: {
                    Label("Manage", systemImage: "ellipsis.circle")
                }
            }
        }
        .confirmationDialog("Delete \(watched.count) downloads you have watched?", isPresented: $confirmCleanup, titleVisibility: .visible) {
            Button("Delete", role: .destructive) { watched.forEach(downloads.delete) }
        } message: {
            Text("They can be downloaded again later.")
        }
    }

    /// The debrid part shows once an account can be read, or when releases were sent to one.
    private var showsDebrid: Bool { !transfers.readable.isEmpty || !debridQueue.items.isEmpty }

    private var liveTransfers: [DebridTransfer] { transfers.visible }

    /// Names the services that were read, so an empty list says whose it is.
    private var emptyDebridText: String {
        var seen = Set<DebridService>()
        let names = transfers.readable.filter { seen.insert($0.service).inserted }.map(\.service.name)
        guard !names.isEmpty else { return "Nothing is downloading on your debrid service.".localized }
        let empty = String(format: "Nothing is downloading on %@.".localized, ListFormatter.localizedString(byJoining: names))
        // What the account holds that finished before today, so an empty list still shows it was read.
        let older = transfers.transfers.count
        return older == 0 ? empty : empty + " " + String(format: "%lld older torrents are on the account.".localized, older)
    }

    /// Queued releases the service doesn't list (yet): waiting their turn, failed, or on an account
    /// that can't be read. The rest show as the service's own entry.
    private var queueOnly: [DebridQueue.Item] {
        let listed = Set(transfers.transfers.map(\.hash))
        return debridQueue.items.filter { item in
            guard let hash = item.source.infoHash?.lowercased(), item.status == .fetching || item.status == .ready else { return true }
            return !listed.contains(hash)
        }
    }

    private func count(_ option: Filter) -> Int {
        switch option {
        case .all: return downloads.items.count
        case .active: return downloads.active.count + downloads.paused.count
        case .saved: return downloads.finished.count
        case .problems: return downloads.problems.count
        }
    }
}

/// What's moving, how fast, and how much room is left.
struct DownloadsSummary: View {
    @Environment(DownloadStore.self) private var downloads

    var body: some View {
        let active = downloads.active
        let written = active.reduce(Int64(0)) { $0 + $1.written }
        let expected = active.reduce(Int64(0)) { $0 + $1.expected }
        let speed = active.compactMap { downloads.speeds[$0.id] }.reduce(0, +)
        let used = downloads.usedBytes
        let free = downloads.freeBytes
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(active.isEmpty ? "Nothing downloading" : (active.count == 1 ? "1 downloading" : "\(active.count) downloading"))
                        .font(.headline)
                    if !active.isEmpty, expected > 0 {
                        Text("\(bytes(written)) of \(bytes(expected))" + (speed > 0 ? " · \(bytes(Int64(speed)))/s" : ""))
                            .font(.caption).foregroundStyle(Theme.secondaryText).monospacedDigit()
                    } else {
                        Text("\(downloads.finished.count) saved for offline").font(.caption).foregroundStyle(Theme.secondaryText)
                    }
                }
                Spacer()
                if !downloads.problems.isEmpty {
                    StatusPill(text: "\(downloads.problems.count) failed", systemImage: "exclamationmark.triangle.fill", tint: Theme.problem)
                }
            }
            if !active.isEmpty, expected > 0 {
                ProgressView(value: Double(written), total: Double(expected)).tint(Theme.accent)
            }
            if let free {
                VStack(alignment: .leading, spacing: 6) {
                    GeometryReader { proxy in
                        let total = Double(used + free)
                        Capsule().fill(Theme.surface)
                            .overlay(alignment: .leading) {
                                Capsule().fill(Theme.accentGradient)
                                    .frame(width: total > 0 ? max(6, proxy.size.width * Double(used) / total) : 0)
                            }
                    }
                    .frame(height: 8)
                    HStack {
                        Label("\(bytes(used)) downloads", systemImage: "internaldrive")
                        Spacer()
                        Text("\(bytes(free)) free")
                    }
                    .font(.caption).foregroundStyle(Theme.secondaryText)
                }
                .accessibilityElement(children: .combine)
            }
        }
        .padding(14)
        .glassEffect(.regular, in: .rect(cornerRadius: 20))
    }

    private func bytes(_ count: Int64) -> String { ByteCountFormatter.string(fromByteCount: count, countStyle: .file) }
}

/// One download: picture, title, quality, progress and its control.
struct DownloadRow: View {
    let item: DownloadItem
    @Environment(DownloadStore.self) private var downloads
    @Environment(PlaybackCenter.self) private var playback
    @Environment(AppSettings.self) private var settings
    @Environment(Library.self) private var library

    var body: some View {
        HStack(spacing: 14) {
            RemoteImage(url: item.target.episode?.thumbnail ?? item.target.item.background ?? item.target.item.poster, targetWidth: 120)
                .frame(width: 112, height: 63)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(alignment: .bottomTrailing) {
                    if library.isWatched(item.target) {
                        Image(systemName: "checkmark.circle.fill").font(.caption).foregroundStyle(Theme.cached).padding(4)
                    }
                }
            VStack(alignment: .leading, spacing: 5) {
                Text(item.target.displayTitle).font(.subheadline.weight(.semibold)).lineLimit(2)
                HStack(spacing: 6) {
                    QualityBadge(quality: item.source.quality)
                    Text(status).font(.caption).foregroundStyle(statusColor).lineLimit(1).monospacedDigit()
                }
                if !item.isFinished {
                    ProgressView(value: item.fraction).tint(Theme.accent)
                }
            }
            Spacer(minLength: 4)
            control
        }
        .padding(10)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .contextMenu {
            if item.isFinished {
                Button { playback.play(item.target, settings: settings, library: library) } label: { Label("Play", systemImage: "play.fill") }
            }
            NavigationLink(value: item.target.item) { Label("Go to Title", systemImage: "info.circle") }
            Button(role: .destructive) { downloads.delete(item) } label: { Label("Delete Download", systemImage: "trash") }
        }
    }

    @ViewBuilder private var control: some View {
        switch item.state {
        case .finished:
            Button { playback.play(item.target, settings: settings, library: library) } label: {
                Image(systemName: "play.fill").font(.headline)
            }
            .buttonStyle(.glass)
            .accessibilityLabel("Play \(item.target.displayTitle)")
        case .downloading:
            Button { downloads.pause(item) } label: { Image(systemName: "pause.fill").font(.headline) }
                .buttonStyle(.glass)
                .accessibilityLabel("Pause")
        case .paused:
            Button { playback.retryDownload(item, settings: settings) } label: { Image(systemName: "arrow.down").font(.headline) }
                .buttonStyle(.glass)
                .accessibilityLabel("Resume")
        case .failed:
            Button { playback.retryDownload(item, settings: settings) } label: { Image(systemName: "arrow.clockwise").font(.headline) }
                .buttonStyle(.glass)
                .accessibilityLabel("Retry")
        }
    }

    private var statusColor: Color {
        if case .failed = item.state { return Theme.problem }
        return Theme.secondaryText
    }

    private var status: String {
        switch item.state {
        case .finished:
            return item.expected > 0 ? ByteCountFormatter.string(fromByteCount: item.expected, countStyle: .file) : "Downloaded"
        case .downloading:
            guard item.expected > 0 else { return "Starting…" }
            var text = "\(Int(item.fraction * 100))% of \(ByteCountFormatter.string(fromByteCount: item.expected, countStyle: .file))"
            if let seconds = downloads.remainingSeconds(item) {
                text += " · " + Self.remaining(seconds)
            }
            return text
        case .paused: return "Paused · \(Int(item.fraction * 100))%"
        case let .failed(message): return message
        }
    }

    static func remaining(_ seconds: Double) -> String {
        let formatter = DateComponentsFormatter()
        formatter.allowedUnits = seconds >= 3600 ? [.hour, .minute] : [.minute, .second]
        formatter.unitsStyle = .abbreviated
        formatter.maximumUnitCount = 2
        return (formatter.string(from: seconds) ?? "") + " left"
    }
}


/// One release sent to a debrid service: how far it is, and Play once it's ready.
private struct DebridQueueRow: View {
    let item: DebridQueue.Item
    @Environment(DebridQueue.self) private var queue
    @Environment(PlaybackCenter.self) private var playback
    @Environment(AppSettings.self) private var settings
    @Environment(Library.self) private var library

    var body: some View {
        Button {
            if item.status == .ready { playback.play(item.target, settings: settings, library: library, automatic: true) }
        } label: {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(item.target.displayTitle).font(.subheadline.weight(.semibold)).lineLimit(2)
                    Text(item.source.release).font(.caption).foregroundStyle(Theme.secondaryText).fixedSize(horizontal: false, vertical: true)
                    switch item.status {
                    case .waiting:
                        Text("Waiting").font(.caption).foregroundStyle(Theme.secondaryText)
                    case .fetching:
                        ProgressView(value: item.percent, total: 100).tint(Theme.accent)
                        Text([String(format: "%d%%", Int(item.percent)), item.speed.map { String(format: "%.1f MB/s", Double($0) / 1_000_000) }]
                            .compactMap { $0 }.joined(separator: " · "))
                            .font(.caption).foregroundStyle(Theme.secondaryText)
                    case .ready:
                        Text("Ready to play").font(.caption).foregroundStyle(Theme.cached)
                    case .failed:
                        Text(item.error ?? "Couldn't fetch this release.".localized).font(.caption).foregroundStyle(Theme.warning).lineLimit(2)
                    }
                }
                Spacer(minLength: 0)
                if item.status == .ready { Image(systemName: "play.fill").foregroundStyle(Theme.accent) }
            }
            .padding(12)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .contentShape(Rectangle())
        }
        .cardButton()
        .contextMenu {
            if item.status == .ready {
                Button { playback.play(item.target, settings: settings, library: library, automatic: true) } label: { Label("Play", systemImage: "play.fill") }
            }
            if item.status == .failed {
                Button { queue.retry(item.id) } label: { Label("Try Again", systemImage: "arrow.clockwise") }
            }
            Button(role: .destructive) { queue.remove(item.id) } label: { Label("Remove", systemImage: "trash") }
        }
    }
}


/// One torrent on a debrid account, live from the service: what it's for, when Reel fetched it,
/// how far along it is, and Play once it's ready. Tapping one still on its way opens the waiting
/// screen again.
private struct DebridTransferRow: View {
    let transfer: DebridTransfer
    @Environment(PlaybackCenter.self) private var playback
    @Environment(AppSettings.self) private var settings
    @Environment(Library.self) private var library
    @Environment(DebridTransfers.self) private var transfers
    @Environment(DebridQueue.self) private var queue
    @State private var confirmRemove = false

    private var origin: FetchOrigins.Origin? { FetchOrigins.origin(for: transfer.hash) }
    private var isTheFetchUnderWay: Bool {
        guard let fetching = playback.fetching, !transfer.hash.isEmpty else { return false }
        return fetching.source.infoHash?.lowercased() == transfer.hash
    }
    private var canOpen: Bool {
        if isTheFetchUnderWay { return true }
        guard origin != nil else { return false }
        if case .failed = transfer.state { return false }
        return true
    }

    /// The account that lists it, for opening its files.
    private var account: DebridLink? {
        transfers.readable.first { $0.fingerprint == transfer.account } ?? transfers.readable.first { $0.service == transfer.service }
    }

    /// Ready, but not fetched by Reel for a known episode: its files open, and one plays from there.
    private var opensFiles: Bool {
        transfer.isReady && origin == nil && !isTheFetchUnderWay && account != nil && DebridCloud.supports(transfer.service)
    }

    var body: some View {
        Group {
            if opensFiles, let account {
                NavigationLink { DebridTransferFilesView(transfer: transfer, account: account) } label: { row }
            } else {
                Button(action: open) { row }
            }
        }
        .cardButton()
        .contextMenu {
            if canOpen {
                Button(action: open) {
                    Label(transfer.isReady ? LocalizedStringKey("Play") : LocalizedStringKey("Show Progress"),
                          systemImage: transfer.isReady ? "play.fill" : "gauge.with.needle")
                }
            }
            Button(role: .destructive) { confirmRemove = true } label: {
                Label(String(format: "Remove from %@".localized, transfer.service.name), systemImage: "trash")
            }
        }
        .confirmationDialog(String(format: "Remove this from %@?".localized, transfer.service.name), isPresented: $confirmRemove, titleVisibility: .visible) {
            Button("Remove", role: .destructive) { remove() }
        } message: {
            Text(transfer.name)
        }
    }

    private var row: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(origin?.target.displayTitle ?? transfer.name).font(.subheadline.weight(.semibold))
                    .lineLimit(origin == nil ? nil : 2).fixedSize(horizontal: false, vertical: origin == nil)
                if origin != nil {
                    Text(transfer.name).font(.caption).foregroundStyle(Theme.secondaryText).fixedSize(horizontal: false, vertical: true)
                }
                status
                Text(footer).font(.caption2).foregroundStyle(Theme.secondaryText)
            }
            Spacer(minLength: 0)
            if canOpen || opensFiles {
                Image(systemName: transfer.isReady ? "play.fill" : "chevron.right").foregroundStyle(Theme.accent)
            }
        }
        .padding(12)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .contentShape(Rectangle())
    }

    @ViewBuilder private var status: some View {
        switch transfer.state {
        case .downloading:
            ProgressView(value: min(transfer.percent, 100), total: 100).tint(Theme.accent)
            Text(Self.detail(transfer)).font(.caption).foregroundStyle(Theme.secondaryText).monospacedDigit()
        case let .queued(step):
            Text(Self.waiting(step, percent: transfer.percent)).font(.caption).foregroundStyle(Theme.secondaryText)
        case .ready:
            Text(origin == nil && !opensFiles ? LocalizedStringKey("Ready on the service") : LocalizedStringKey("Ready to play")).font(.caption).foregroundStyle(Theme.cached)
        case let .failed(message):
            Text(message).font(.caption).foregroundStyle(Theme.warning).lineLimit(2)
        }
    }

    private var footer: String {
        var parts = [transfer.service.name]
        if transfer.bytes > 0 { parts.append(ByteCountFormatter.string(fromByteCount: transfer.bytes, countStyle: .file)) }
        return parts.joined(separator: " · ")
    }

    /// "42% · 3.1 MB/s · 12 sharing"
    static func detail(_ transfer: DebridTransfer) -> String {
        var parts = [String(format: "%d%%", Int(transfer.percent))]
        if let speed = transfer.speed, speed > 0 { parts.append(ByteCountFormatter.string(fromByteCount: speed, countStyle: .file) + "/s") }
        if let seeders = transfer.seeders { parts.append(String(format: "%lld sharing".localized, seeders)) }
        return parts.joined(separator: " · ")
    }

    static func waiting(_ step: String, percent: Double) -> String {
        let text: String
        switch step.lowercased() {
        case "queued", "waiting": text = "Queued".localized
        case "magnet_conversion", "metadl": text = "Reading the torrent".localized
        case "waiting_files_selection": text = "Choosing the file".localized
        case "compressing", "uploading", "finishing", "moving": text = "Finishing up".localized
        case "paused": text = "Paused".localized
        default: text = "Getting ready".localized
        }
        return percent > 0 && percent < 100 ? "\(text) · \(Int(percent))%" : text
    }

    private func open() {
        guard canOpen else { return }
        if isTheFetchUnderWay {
            playback.showFetch()
        } else if let origin {
            playback.play(origin.target, settings: settings, library: library, source: origin.source)
        }
    }

    private func remove() {
        Task {
            do {
                try await transfers.remove(transfer)
                // A queued release for the same torrent goes too, or it would only fail later.
                for item in queue.items where item.source.infoHash?.lowercased() == transfer.hash { queue.remove(item.id) }
            } catch {
                playback.errorMessage = error.localizedDescription
            }
        }
    }
}

extension DebridTransfer {
    /// How far along it is, in one line: "42% · 3.1 MB/s · 12 sharing", or the step it's at.
    var progressText: String {
        switch state {
        case .downloading: return DebridTransferRow.detail(self)
        case let .queued(step): return DebridTransferRow.waiting(step, percent: percent)
        case .ready: return "Ready to play".localized
        case let .failed(message): return message
        }
    }
}
