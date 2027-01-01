import SwiftUI

@MainActor
@Observable
final class HomeModel {
    private(set) var rows: [HomeSection: [MediaItem]] = [:]
    private(set) var hero: [MediaItem] = []
    var error: String?
    private(set) var isLoading = false
    /// Moves on with each refresh, so a load already running doesn't stop the refresh from loading.
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var loadingGeneration: Int?

    /// Fetches the catalogue rows Home shows that aren't loaded yet. The featured carousel draws
    /// on the popular rows, so those load whenever it is shown, even when their own rows are hidden.
    func load(_ sections: [HomeSection]) async {
        var wanted = sections.filter { $0.catalogue != nil }
        if sections.contains(.hero) { wanted += [.popularMovies, .popularSeries] }
        let missing = Array(Set(wanted)).filter { rows[$0] == nil }
        let mine = generation
        guard !missing.isEmpty, loadingGeneration != mine else { return }
        loadingGeneration = mine
        isLoading = true
        defer {
            if loadingGeneration == mine {
                loadingGeneration = nil
                isLoading = false
            }
        }
        let results = await withTaskGroup(of: (HomeSection, [MediaItem]?).self) { group in
            for section in missing {
                guard let source = section.catalogue else { continue }
                group.addTask { (section, try? await Cinemeta.catalog(source.0, source.1, genre: source.2)) }
            }
            var collected: [HomeSection: [MediaItem]] = [:]
            for await (section, items) in group { if let items { collected[section] = items } }
            return collected
        }
        // A refresh started meanwhile loads its own rows.
        guard mine == generation else { return }
        rows.merge(results) { _, new in new }
        if hero.isEmpty {
            let movies = rows[.popularMovies] ?? [], series = rows[.popularSeries] ?? []
            hero = Array(zip(movies.prefix(4), series.prefix(4)).flatMap { [$0, $1] }.filter { $0.background != nil }.prefix(6))
        }
        error = rows.isEmpty ? "Couldn't reach the catalogue. Check your connection and pull to refresh." : nil
    }

    func reload(_ sections: [HomeSection], trakt: TraktStore) async {
        generation += 1
        rows = [:]
        hero = []
        await load(sections)
        await loadTrakt(sections, trakt: trakt, force: true)
    }

    /// Trakt's trending and recommended rows, when Trakt is connected.
    func loadTrakt(_ sections: [HomeSection], trakt: TraktStore, force: Bool = false) async {
        guard trakt.isConnected else { return }
        let wanted = sections.filter { $0.traktList != nil && (force || rows[$0] == nil) }
        guard !wanted.isEmpty else { return }
        var collected: [HomeSection: [MediaItem]] = [:]
        for section in wanted {
            guard let (list, kind) = section.traktList,
                  let items = try? await trakt.discover(list, kind: kind) else { continue }
            collected[section] = items
        }
        rows.merge(collected) { _, new in new }
    }
}

struct HomeView: View {
    @Environment(Library.self) private var library
    @Environment(AppSettings.self) private var settings
    @Environment(PlaybackCenter.self) private var playback
    @Environment(AppRouter.self) private var router
    @Environment(DownloadStore.self) private var downloads
    @Environment(TraktStore.self) private var trakt
    @Environment(AlertCenter.self) private var alerts
    @Environment(UpcomingStore.self) private var upcoming
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.cardScale) private var cardScale
    @State private var model = HomeModel()
    @State private var width: CGFloat = 390
    @State private var height: CGFloat = 844

    private var sections: [HomeSection] { settings.visibleHomeSections }
    /// The featured carousel runs under the status bar; anything else starts below a title.
    private var heroFirst: Bool {
        // Only when the carousel will show something: this profile's rules may hide every pick.
        sections.first == .hero && (!library.shown(model.hero, hidingWatched: false).isEmpty || (model.hero.isEmpty && model.isLoading))
    }

    var body: some View {
        let metrics = CardMetrics(sizeClass, scale: cardScale)
        let attention = Attention(settings: settings, library: library, trakt: trakt, upcoming: upcoming)
        ScrollView {
            LazyVStack(alignment: .leading, spacing: DeviceStyle.isTV ? 56 : 30) {
                if !heroFirst {
                    Text("Home").font(.largeTitle.weight(.bold))
                        .padding(.horizontal, 20)
                        .padding(.top, 8)
                }
                ForEach(sections) { section in
                    sectionView(section, metrics: metrics, attention: attention)
                }

                if let error = model.error {
                    StateMessage(title: "Offline", message: error, systemImage: "wifi.slash", actionTitle: "Retry") {
                        Task { await model.reload(sections, trakt: trakt) }
                    }
                }
                if sections.isEmpty {
                    StateMessage(title: "Home is empty", message: "Every section is hidden. Choose what Home shows in Settings.",
                                 systemImage: "square.dashed", actionTitle: "Home Screen Settings") {
                        router.openSettings(.homeScreen)
                    }
                }
            }
            .padding(.bottom, 40)
        }
        .onGeometryChange(for: CGSize.self) { $0.size } action: { width = $0.width; height = $0.height }
        .ignoresSafeArea(edges: heroFirst ? .top : [])
        .background(Theme.Backdrop())
        .scrollsToTopOnRetap(.home)
        #if os(iOS)
        .toolbar(.hidden, for: .navigationBar)
        #endif
        .overlay(alignment: .topTrailing) {
            HStack(spacing: 10) {
                #if os(iOS)
                CastButton()
                #endif
            ProfileSwitcher()
            Button { router.openSettings() } label: {
                Image(systemName: "gearshape.fill").font(.headline).frame(width: 22, height: 22)
            }
            .buttonStyle(.glass)
            .overlay(alignment: .topTrailing) {
                if Attention.settingsNeedAttention(settings: settings, trakt: trakt, alerts: alerts) {
                    AttentionDot().offset(x: 2, y: -2)
                }
            }
            .accessibilityLabel("Settings")
            }
            .padding(.trailing, 16)
            .padding(.top, 4)
        }
        .task(id: sections) {
            await model.load(sections)
            await model.loadTrakt(sections, trakt: trakt)
        }
        .task(id: trakt.isConnected) { await model.loadTrakt(sections, trakt: trakt) }
        #if os(iOS)
        .refreshable {
            await model.reload(sections, trakt: trakt)
            await upcoming.refresh(library, force: true)
        }
        #endif
    }

    private var heroHeight: CGFloat { min(HeroCarousel.height(for: width), height * 0.66) }

    @ViewBuilder
    private func sectionView(_ section: HomeSection, metrics: CardMetrics, attention: Attention) -> some View {
        switch section {
        case .hero:
            if !library.shown(model.hero, hidingWatched: false).isEmpty {
                HeroCarousel(items: library.shown(model.hero, hidingWatched: false), width: width, maxHeight: height * 0.66)
            } else if model.isLoading {
                Rectangle().fill(Theme.surface).frame(height: heroHeight).redacted(reason: .placeholder)
            }
        case .waiting:
            AttentionStrip(attention: attention)
        case .continueWatching:
            if !library.continueWatching.isEmpty {
                ShelfRow(title: "Continue Watching", items: library.continueWatching) { entry in
                    Button {
                        playback.play(entry.target, settings: settings, library: library)
                    } label: {
                        ContinueCard(entry: entry, width: metrics.landscape)
                    }
                    .cardButton()
                    .contextMenu {
                        NavigationLink(value: entry.item) { Label("Go to Title", systemImage: "info.circle") }
                        Button { library.markWatched(entry.target) } label: { Label("Mark as Watched", systemImage: "checkmark.circle") }
                        Button(role: .destructive) { library.clearProgress(entry) } label: { Label("Remove", systemImage: "xmark") }
                    }
                }
            }
        case .newEpisodes:
            let fresh = upcoming.newEpisodes(library)
            let waiting = upcoming.unwatchedNew(library)
            if !fresh.isEmpty {
                ShelfRow(title: "New Episodes", subtitle: "Aired in the last two weeks", items: fresh) { entry in
                    let more = (waiting[entry.item.id]?.count ?? 1) - 1
                    Button {
                        playback.play(entry.target, settings: settings, library: library)
                    } label: {
                        BannerCard(item: entry.item, width: metrics.landscape, image: entry.episode.thumbnail ?? entry.item.background,
                                   eyebrow: "New · \(entry.episode.code)" + (more > 0 ? " · +\(more) more" : ""), title: entry.item.name,
                                   subtitle: "\(entry.episode.title) · \(entry.date.formatted(.relative(presentation: .named)))")
                    }
                    .cardButton()
                    .contextMenu {
                        NavigationLink(value: entry.item) { Label("Go to Series", systemImage: "info.circle") }
                        Button { playback.chooseSource(for: entry.target) } label: { Label("Choose Source", systemImage: "list.bullet.rectangle") }
                        Button { library.markWatched(entry.target) } label: { Label("Mark as Watched", systemImage: "checkmark.circle") }
                    }
                }
            }
        case .myList:
            if !library.watchlist.isEmpty {
                ShelfRow(title: "My List", items: library.watchlist) { item in
                    NavigationLink(value: item) { PosterCard(item: item, width: metrics.poster, mark: library.mark(for: item, downloads: downloads)) }
                        .cardButton()
                }
            }
        default:
            if let query = section.animeQuery {
                // Anime rows load themselves from AniList.
                AnimeShelf(title: section.title, query: query)
            } else if section.traktList != nil, let items = model.rows[section].map({ library.shown($0, hidingWatched: settings.hideWatched) }), !items.isEmpty {
                ShelfRow(title: section.title, subtitle: "From Trakt", items: items) { item in
                    NavigationLink(value: item) { PosterCard(item: item, width: metrics.poster, mark: library.mark(for: item, downloads: downloads)) }
                        .cardButton()
                        .contextMenu { TitleContextMenu(item: item) }
                }
            } else if let items = model.rows[section].map({ library.shown($0, hidingWatched: settings.hideWatched) }), !items.isEmpty, let source = section.catalogue {
                ShelfRow(title: section.title, items: items, seeAll: {
                    CatalogGridView(title: section.title, kind: source.0, catalog: source.1, genre: source.2)
                }) { item in
                    NavigationLink(value: item) { PosterCard(item: item, width: metrics.poster, mark: library.mark(for: item, downloads: downloads)) }
                        .cardButton()
                        .contextMenu { TitleContextMenu(item: item) }
                }
                .prefetchPosters(items, width: metrics.poster)
            }
        }
    }
}

/// The long-press menu shared by poster cards: list, watched, details.
struct TitleContextMenu: View {
    let item: MediaItem
    @Environment(Library.self) private var library
    @Environment(PlaybackCenter.self) private var playback
    @Environment(AppSettings.self) private var settings

    var body: some View {
        // The full name first: a long one is cut short under its poster.
        Text(item.name)
        Button {
            library.toggleWatchlist(item)
        } label: {
            Label(library.isInWatchlist(item) ? "Remove from My List" : "Add to My List",
                  systemImage: library.isInWatchlist(item) ? "minus.circle" : "plus.circle")
        }
        if item.kind == .movie {
            let target = PlaybackTarget(item: item)
            Button { playback.play(target, settings: settings, library: library) } label: { Label("Play", systemImage: "play.fill") }
            if library.isWatched(target) {
                Button { library.markUnwatched(target) } label: { Label("Mark as Unwatched", systemImage: "circle") }
            } else {
                Button { library.markWatched(target) } label: { Label("Mark as Watched", systemImage: "checkmark.circle") }
            }
        }
        AddToListMenu(item: item)
        NavigationLink(value: item) { Label(item.kind == .movie ? "Details" : "Episodes", systemImage: "info.circle") }
    }
}

struct HeroCarousel: View {
    let items: [MediaItem]
    let width: CGFloat
    /// The outer display of iPhone Duo is short (678 pt); a poster-shaped hero would fill it.
    var maxHeight: CGFloat = .infinity
    @Environment(Library.self) private var library
    @Environment(AppSettings.self) private var settings
    @Environment(PlaybackCenter.self) private var playback
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var selection: String?
    /// The slide whose buttons have focus (Apple TV): the row stays put while someone is on it.
    @FocusState private var focusedSlide: String?

    /// Auto-advance only while someone can see it: not in the background, not behind the player.
    private struct AdvanceKey: Equatable { let ids: [String]; let running: Bool }

    /// Taller on narrow screens (poster-like), wider and shallower when the window is wide.
    static func height(for width: CGFloat) -> CGFloat {
        width < 600 ? min(width * 1.25, 620) : min(max(width * 0.48, 420), 620)
    }

    var body: some View {
        let height = min(Self.height(for: width), maxHeight)
        ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(spacing: 0) {
                ForEach(items) { item in
                    // One page is exactly the scroll view's visible width, whatever insets the
                    // system applies (the iPhone Duo's vertical rail, iPad sidebars).
                    slide(item, height: height)
                        .frame(height: height)
                        .containerRelativeFrame(.horizontal)
                        .clipped()
                        .id(item.id)
                }
            }
            .scrollTargetLayout()
        }
        .scrollTargetBehavior(.paging)
        .scrollPosition(id: $selection)
        .frame(height: height)
        #if os(iOS)
        // The pages are as wide as the safe area; on iPhone Duo's outer display (and beside the
        // side rail) that stops short of the screen edge. Continue the picture underneath.
        .backgroundExtensionEffect()
        #else
        .focusSection()
        .onChange(of: focusedSlide) { _, slide in if let slide { withAnimation(.easeInOut(duration: 0.4)) { selection = slide } } }
        #endif
        .overlay(alignment: .bottom) {
            HStack(spacing: 6) {
                ForEach(items) { item in
                    Capsule().fill(item.id == (selection ?? items.first?.id) ? Color.white : Color.white.opacity(0.3))
                        .frame(width: item.id == (selection ?? items.first?.id) ? 18 : 6, height: 6)
                }
            }
            .animation(.snappy, value: selection)
            .padding(.bottom, 10)
        }
        .task(id: AdvanceKey(ids: items.map(\.id), running: autoAdvance)) {
            // Gentle auto-advance; any swipe simply moves the position it continues from.
            guard autoAdvance else { return }
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 7_000_000_000)
                guard !Task.isCancelled, !items.isEmpty else { return }
                let current = items.firstIndex { $0.id == selection } ?? 0
                withAnimation(.easeInOut(duration: 0.6)) { selection = items[(current + 1) % items.count].id }
            }
        }
    }

    private var autoAdvance: Bool {
        settings.heroAutoAdvance && !reduceMotion && scenePhase == .active && playback.session == nil && focusedSlide == nil
    }

    static func subtitle(for item: MediaItem) -> String {
        var parts = [item.kind.singular]
        if let year = item.year { parts.append(year) }
        parts.append(contentsOf: item.genres.prefix(2))
        return parts.joined(separator: " · ")
    }

    private func slide(_ item: MediaItem, height: CGFloat) -> some View {
        let wide = width >= 600
        return ZStack(alignment: .bottomLeading) {
            RemoteImage(url: wide ? (item.background ?? item.poster) : (item.poster ?? item.background), targetWidth: width * 0.75)
                .frame(maxWidth: .infinity, minHeight: height, maxHeight: height)
                .clipped()
            LinearGradient(stops: [
                .init(color: .clear, location: 0.35),
                .init(color: Theme.background.opacity(0.7), location: 0.72),
                .init(color: Theme.background, location: 1),
            ], startPoint: .top, endPoint: .bottom)
            if wide {
                LinearGradient(colors: [Theme.background.opacity(0.8), .clear], startPoint: .leading, endPoint: .center)
            }
            VStack(alignment: wide ? .leading : .center, spacing: 14) {
                TitleLogo(item: item, maxHeight: wide ? 110 : 84)
                    .frame(maxWidth: wide ? 420 : width * 0.75, alignment: wide ? .leading : .center)
                Text(Self.subtitle(for: item))
                    .font(.footnote.weight(.medium)).foregroundStyle(Theme.secondaryText)
                HStack(spacing: 12) {
                    if item.kind == .movie {
                        Button {
                            playback.play(PlaybackTarget(item: item), settings: settings, library: library)
                        } label: {
                            Label("Play", systemImage: "play.fill").font(.headline).padding(.horizontal, 10)
                        }
                        .buttonStyle(.glassProminent)
                        .focused($focusedSlide, equals: item.id)
                    }
                    NavigationLink(value: item) {
                        Label(item.kind == .movie ? "Details" : "Episodes", systemImage: "info.circle").font(.headline)
                    }
                    .buttonStyle(.glass)
                    .focused($focusedSlide, equals: item.id)
                    Button {
                        library.toggleWatchlist(item)
                    } label: {
                        Image(systemName: library.isInWatchlist(item) ? "checkmark" : "plus").font(.headline)
                    }
                    .buttonStyle(.glass)
                    .focused($focusedSlide, equals: item.id)
                    .accessibilityLabel(library.isInWatchlist(item) ? "Remove from My List" : "Add to My List")
                }
            }
            .frame(maxWidth: .infinity, alignment: wide ? .leading : .center)
            .padding(.horizontal, wide ? 48 : 20)
            .padding(.bottom, 34)
        }
    }
}
