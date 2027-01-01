import SwiftUI

/// How long until an episode airs, in a few characters: "in 2d 4h", "in 5h 12m", "in 12m".
func countdownText(_ date: Date, from now: Date = Date()) -> String {
    let left = AiringTimetable.countdown(from: now, to: date)
    if left.hasAired { return "Aired".localized }
    if left.days > 0 { return String(format: "in %1$lldd %2$lldh".localized, left.days, left.hours) }
    if left.hours > 0 { return String(format: "in %1$lldh %2$lldm".localized, left.hours, left.minutes) }
    return String(format: "in %lldm".localized, left.minutes)
}

/// Home in Anime Mode: AniList's lists and your own anime, in the order chosen for it.
struct AnimeHomeView: View {
    @Environment(AppSettings.self) private var settings
    @Environment(Library.self) private var library
    @Environment(PlaybackCenter.self) private var playback
    @Environment(AppRouter.self) private var router
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.cardScale) private var cardScale
    @State private var hero: [MediaItem] = []
    @State private var heroError: String?
    @State private var attempt = 0
    @State private var width: CGFloat = 390
    @State private var height: CGFloat = 844

    private var sections: [AnimeHomeSection] { settings.visibleAnimeHomeSections }
    private var heroItems: [MediaItem] { library.shown(hero, hidingWatched: false) }
    private var heroFirst: Bool { sections.first == .hero && !heroItems.isEmpty }

    var body: some View {
        let metrics = CardMetrics(sizeClass, scale: cardScale)
        ScrollView {
            LazyVStack(alignment: .leading, spacing: DeviceStyle.isTV ? 56 : 30) {
                if !heroFirst {
                    Text("Home").font(.largeTitle.weight(.bold)).padding(.horizontal, 20).padding(.top, 8)
                }
                ForEach(sections) { section in
                    sectionView(section, metrics: metrics)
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
                .accessibilityLabel("Settings")
            }
            .padding(.trailing, 16)
            .padding(.top, 4)
        }
        .task(id: "\(library.contentFilter.blocksNSFW)|\(attempt)|\(sections.contains(.hero))") {
            guard sections.contains(.hero) else { return }
            do {
                hero = Array(try await AniList.trending(library.contentFilter).items.filter { $0.background != nil }.prefix(6))
                heroError = nil
            } catch {
                if !(error is CancellationError) { heroError = error.localizedDescription }
            }
        }
    }

    @ViewBuilder
    private func sectionView(_ section: AnimeHomeSection, metrics: CardMetrics) -> some View {
        switch section {
        case .hero:
            if !heroItems.isEmpty {
                HeroCarousel(items: heroItems, width: width, maxHeight: height * 0.66)
            } else if let heroError {
                StateMessage(title: "Offline", message: heroError, systemImage: "wifi.slash", actionTitle: "Retry") { attempt += 1 }
            }
        case .continueWatching:
            let entries = library.continueWatching.filter { library.isAnimeTitle($0.item) }
            if !entries.isEmpty {
                ShelfRow(title: "Continue Watching", items: entries) { entry in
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
        case .airingToday:
            AiringTodayRow(width: metrics.poster)
        case .myList:
            let items = library.shown(library.watchlist, hidingWatched: false)
            if !items.isEmpty {
                ShelfRow(title: "My List", items: items) { item in
                    NavigationLink(value: item) { PosterCard(item: item, width: metrics.poster, mark: nil) }
                        .cardButton()
                        .contextMenu { TitleContextMenu(item: item) }
                }
            }
        default:
            if let query = section.query() { AnimeShelf(title: section.title, query: query) }
        }
    }
}

/// Episodes airing today, with the time each airs.
struct AiringTodayRow: View {
    let width: CGFloat
    @Environment(Library.self) private var library
    @State private var entries: [AniList.Airing] = []

    var body: some View {
        let shown = Set(library.shown(entries.map(\.item), hidingWatched: false).map(\.id))
        var seen = Set<String>()
        let today = entries.filter { shown.contains($0.item.id) && seen.insert("\($0.item.id):\($0.episode)").inserted }
        Group {
            if !today.isEmpty {
                ShelfRow(title: "Airing Today", items: today.map(AiringEntry.init)) { entry in
                    AiringCard(entry: entry.airing, width: width)
                }
            }
        }
        .task(id: library.contentFilter.blocksNSFW) {
            let start = Calendar.current.startOfDay(for: Date())
            entries = (try? await AniList.airing(from: start, to: start.addingTimeInterval(86_400), filter: library.contentFilter).entries) ?? []
        }
    }
}

/// An airing episode as a list element.
struct AiringEntry: Identifiable {
    let airing: AniList.Airing
    var id: String { "\(airing.item.id):\(airing.episode)" }
}

/// A poster with the episode and when it airs underneath.
struct AiringCard: View {
    let entry: AniList.Airing
    let width: CGFloat

    var body: some View {
        NavigationLink(value: entry.item) {
            VStack(alignment: .leading, spacing: 4) {
                PosterCard(item: entry.item, width: width, mark: nil)
                Text(String(format: "Episode %lld".localized, entry.episode)).font(.caption.weight(.semibold)).lineLimit(1)
                Text("\(entry.airingAt.formatted(date: .omitted, time: .shortened)) · \(countdownText(entry.airingAt))")
                    .font(.caption).foregroundStyle(Theme.secondaryText).lineLimit(1)
            }
            .frame(width: width, alignment: .leading)
        }
        .cardButton()
    }
}

/// Calendar in Anime Mode: a week of episodes from AniList's airing schedule, by day.
struct AiringTimetableView: View {
    @Environment(Library.self) private var library
    @AppStorage("timetable.scope") private var scope = "mine"
    @State private var entries: [AniList.Airing]?
    @State private var error: String?
    @State private var attempt = 0

    /// AniList titles in My List or with progress here.
    private var yours: Set<Int> {
        Set((library.watchlist + library.continueWatching.map(\.item)).compactMap(AnimeCatalog.anilistID))
    }

    private var days: [AiringTimetable.Day] {
        guard let entries else { return [] }
        let shown = Set(library.shown(entries.map(\.item), hidingWatched: false).map(\.id))
        return AiringTimetable.days(entries.filter { shown.contains($0.item.id) }, only: scope == "mine" ? yours : nil)
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 18) {
                Picker("Show", selection: $scope) {
                    Text("My Anime".localized).tag("mine")
                    Text("Everything".localized).tag("all")
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 360)
                .padding(.horizontal, 20)

                if let error, entries == nil {
                    StateMessage(title: "Couldn't load the schedule", message: error, systemImage: "wifi.slash", actionTitle: "Retry") { attempt += 1 }
                } else if entries == nil {
                    ProgressView().frame(maxWidth: .infinity).padding(.top, 60)
                } else if days.isEmpty, scope == "mine" {
                    StateMessage(title: "Nothing of yours airs this week", message: "Add anime that's airing to My List, and its episodes appear here.",
                                 systemImage: "calendar.badge.plus", actionTitle: "Show Everything") { scope = "all" }
                } else if days.isEmpty {
                    StateMessage(title: "Nothing airs this week", message: "AniList lists no episodes for the next seven days.", systemImage: "calendar")
                } else {
                    ForEach(days) { day in
                        Text(day.date.formatted(date: .complete, time: .omitted)).font(.headline).padding(.horizontal, 20)
                        ForEach(day.entries.map(AiringEntry.init)) { entry in
                            row(entry.airing)
                        }
                    }
                }
            }
            .padding(.vertical, 12)
        }
        .background(Theme.Backdrop())
        .scrollsToTopOnRetap(.calendar)
        .navigationTitle("Calendar")
        .task(id: "\(library.contentFilter.blocksNSFW)|\(attempt)") { await load() }
        #if os(iOS)
        .refreshable { await load() }
        #endif
    }

    private func row(_ entry: AniList.Airing) -> some View {
        NavigationLink(value: entry.item) {
            HStack(spacing: 14) {
                Text(entry.airingAt.formatted(date: .omitted, time: .shortened)).font(.subheadline.weight(.semibold)).frame(width: 64, alignment: .leading)
                RemoteImage(url: entry.item.poster).frame(width: 48, height: 68).clipShape(RoundedRectangle(cornerRadius: 8))
                VStack(alignment: .leading, spacing: 2) {
                    Text(entry.item.name).font(.body.weight(.semibold)).lineLimit(2)
                    Text(String(format: "Episode %lld".localized, entry.episode) + (entry.item.anime?.episodes.map { " / \($0)" } ?? ""))
                        .font(.caption).foregroundStyle(Theme.secondaryText)
                }
                Spacer()
                Text(countdownText(entry.airingAt)).font(.caption).foregroundStyle(Theme.accent)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func load() async {
        error = nil
        let week = AiringTimetable.week()
        var all: [AniList.Airing] = []
        do {
            // A week is a few hundred episodes; ten pages is plenty and stays inside AniList's limit.
            for page in 1...10 {
                let found = try await AniList.airing(from: week.start, to: week.end, filter: library.contentFilter, page: page)
                all += found.entries
                if !found.hasNext { break }
            }
            entries = all
        } catch is CancellationError {
            return
        } catch {
            self.error = error.localizedDescription
        }
    }
}

/// Seasons: one season's anime at a time, stepping back and forward a season.
struct SeasonBrowserView: View {
    @State private var season = AniList.Season.of().season
    @State private var year = AniList.Season.of().year

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 12) {
                    Button { step(-1) } label: { Image(systemName: "chevron.left") }
                        .buttonStyle(.glass).accessibilityLabel("Previous Season")
                    Text("\(season.rawValue.capitalized.localized) \(String(year))").font(.title2.bold())
                    Button { step(1) } label: { Image(systemName: "chevron.right") }
                        .buttonStyle(.glass).accessibilityLabel("Next Season")
                }
                .padding(.horizontal, 20)
                Picker("Season", selection: $season) {
                    ForEach(AniList.Season.allCases, id: \.self) { Text($0.rawValue.capitalized.localized).tag($0) }
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 460)
                .padding(.horizontal, 20)
                AnimeGrid(query: AnimeQuery(sort: .popularity, season: season, year: year))
            }
            .padding(.vertical, 12)
        }
        .background(Theme.Backdrop())
        .navigationTitle("Seasons")
        .inlineNavigationTitle()
    }

    private func step(_ by: Int) {
        let all = AniList.Season.allCases
        let index = all.firstIndex(of: season)! + by
        if index < 0 { season = .fall; year -= 1 } else if index >= all.count { season = .winter; year += 1 } else { season = all[index] }
    }
}

/// Library in Anime Mode: Watching, Planning and Completed, from what you've watched here; with
/// AniList connected, its own statuses, Paused and Dropped too.
struct AnimeLibraryShelves: View {
    @Environment(Library.self) private var library
    @Environment(AnimeTrackers.self) private var trackers
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.cardScale) private var cardScale

    var body: some View {
        let metrics = CardMetrics(sizeClass, scale: cardScale)
        VStack(alignment: .leading, spacing: 30) {
            ForEach(groups.filter { !$0.items.isEmpty }) { shelf in
                ShelfRow(title: shelf.title, subtitle: String(format: "%lld titles".localized, shelf.items.count), items: shelf.items) { item in
                    NavigationLink(value: item) { PosterCard(item: item, width: metrics.poster, mark: nil) }
                        .cardButton()
                        .contextMenu { TitleContextMenu(item: item) }
                }
            }
        }
    }

    /// AniList's statuses once connected; otherwise what was watched here.
    private var groups: [Shelf] {
        if let account = trackers.connected.first {
            let shelves = account.shelves(library)
            return [Shelf(title: "Watching", items: shelves.watching), Shelf(title: "Planning", items: shelves.planning),
                    Shelf(title: "Paused", items: shelves.paused), Shelf(title: "Completed", items: shelves.completed),
                    Shelf(title: "Dropped", items: shelves.dropped)]
        }
        let shelves = library.animeShelves()
        return [Shelf(title: "Watching", items: shelves.watching), Shelf(title: "Planning", items: shelves.planning),
                Shelf(title: "Completed", items: shelves.completed)]
    }

    private struct Shelf: Identifiable {
        let title: String
        let items: [MediaItem]
        var id: String { title }
    }
}
