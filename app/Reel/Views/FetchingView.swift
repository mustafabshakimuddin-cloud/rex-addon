import SwiftUI

/// Reel's own waiting screen while Real-Debrid fetches a release that wasn't cached: the episode,
/// how far along it is, and what to do meanwhile. Playback starts by itself when it's ready.
struct FetchingView: View {
    let fetching: PlaybackCenter.Fetching
    @Environment(PlaybackCenter.self) private var playback

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            RemoteImage(url: fetching.target.episode?.thumbnail ?? fetching.target.item.background ?? fetching.target.item.poster)
                .ignoresSafeArea()
            LinearGradient(colors: [.black.opacity(0.55), .black.opacity(0.92)], startPoint: .top, endPoint: .bottom).ignoresSafeArea()
            VStack(spacing: 14) {
                Text(fetching.target.item.name).font(.title2.bold()).multilineTextAlignment(.center)
                if let episode = fetching.target.episode {
                    Text("\(episode.code) · \(episode.title)").foregroundStyle(Theme.secondaryText).multilineTextAlignment(.center)
                }
                ring.frame(width: 120, height: 120).padding(.vertical, 6)
                Text(headline.localized).font(.headline).multilineTextAlignment(.center)
                if let detail { Text(detail).font(.footnote).foregroundStyle(Theme.secondaryText).multilineTextAlignment(.center) }
                Text(release).font(.footnote).foregroundStyle(Theme.secondaryText).multilineTextAlignment(.center)
                if let notice = fetching.notice {
                    Text(notice).font(.footnote).foregroundStyle(.orange).multilineTextAlignment(.center)
                }
                VStack(spacing: 8) {
                    Button { playback.hideFetch() } label: {
                        Text("Play When Ready".localized).font(.headline).frame(maxWidth: 320).padding(.vertical, 6)
                    }
                    .buttonStyle(.glassProminent)
                    Button("Try Another Source") { playback.fetchAnother() }
                    Button("Cancel", role: .destructive) { playback.cancelFetch() }
                }
                .padding(.top, 8)
            }
            .padding(24)
            .frame(maxWidth: 520)
        }
        #if os(tvOS)
        .onExitCommand { playback.hideFetch() }
        #endif
    }

    @ViewBuilder private var ring: some View {
        if case let .downloading(percent, _, _) = fetching.state {
            ZStack {
                Circle().stroke(Color.white.opacity(0.15), lineWidth: 8)
                Circle().trim(from: 0, to: percent / 100).stroke(Theme.accent, style: StrokeStyle(lineWidth: 8, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .animation(.easeOut, value: percent)
                Text("\(Int(percent))%").font(.title2.bold())
            }
        } else {
            ProgressView().controlSize(.large)
        }
    }

    private var headline: String {
        switch fetching.state {
        case .adding: return "Sending the release to Real-Debrid"
        case let .waiting(status): return status == "queued" ? "Queued on Real-Debrid" : "Real-Debrid is getting ready"
        case .downloading: return "Real-Debrid is fetching this episode"
        case .ready: return "Ready"
        }
    }

    private var detail: String? {
        guard case let .downloading(_, speed, seeders) = fetching.state else { return "It plays by itself as soon as it's ready.".localized }
        var parts: [String] = []
        if let speed, speed > 0 { parts.append(ByteCountFormatter.string(fromByteCount: speed, countStyle: .file) + "/s") }
        if let seeders { parts.append(String(format: "%lld sharing".localized, seeders)) }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private var release: String {
        let source = fetching.source
        let group = AnimeRelease.parse(source.release, file: source.file).group
        return [group, source.quality, source.size].compactMap { $0 }.joined(separator: " · ")
    }
}
