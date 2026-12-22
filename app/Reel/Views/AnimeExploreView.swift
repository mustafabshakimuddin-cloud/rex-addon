import SwiftUI

/// Explore's anime: AniList's lists as shelves, then one per genre.
struct AnimeExploreRows: View {
    private let shelves = AnimeQuery.shelves()

    var body: some View {
        LazyVStack(alignment: .leading, spacing: 30) {
            ForEach(shelves, id: \.title) { shelf in
                AnimeShelf(title: shelf.title, query: shelf.query)
            }
        }
    }
}

/// An AniList list as a shelf that fetches its titles the first time it appears.
struct AnimeShelf: View {
    let title: String
    let query: AnimeQuery
    @Environment(Library.self) private var library
    @Environment(DownloadStore.self) private var downloads
    @Environment(AppSettings.self) private var settings
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.cardScale) private var cardScale
    @State private var loaded: [MediaItem] = []
    @State private var failed = false
    @State private var attempt = 0

    private var items: [MediaItem] { library.shown(loaded, hidingWatched: settings.hideWatched) }

    var body: some View {
        let metrics = CardMetrics(sizeClass, scale: cardScale)
        Group {
            if items.isEmpty {
                VStack(alignment: .leading, spacing: 12) {
                    SectionHeader(title: title).padding(.horizontal, 20)
                    if failed {
                        HStack(spacing: 10) {
                            Text("Couldn't load this row.").font(.footnote).foregroundStyle(Theme.secondaryText)
                            Button("Retry") { attempt += 1 }.font(.footnote.weight(.semibold))
                        }
                        .padding(.horizontal, 20)
                    } else if !loaded.isEmpty {
                        Text("You've watched everything here.").font(.footnote).foregroundStyle(Theme.secondaryText).padding(.horizontal, 20)
                    } else {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 14) {
                                ForEach(0..<6, id: \.self) { _ in
                                    RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Theme.surface)
                                        .frame(width: metrics.poster, height: metrics.poster * 1.5)
                                }
                            }
                            .padding(.horizontal, 20)
                        }
                        .disabled(true)
                    }
                }
            } else {
                ShelfRow(title: title, items: items, seeAll: {
                    AnimeGridView(title: title, query: query)
                }) { item in
                    NavigationLink(value: item) { PosterCard(item: item, width: metrics.poster, mark: library.mark(for: item, downloads: downloads)) }
                        .cardButton()
                        .contextMenu { TitleContextMenu(item: item) }
                }
                .prefetchPosters(items, width: metrics.poster)
            }
        }
        .task(id: "\(title)|\(library.contentFilter.blocksNSFW)|\(attempt)") {
            loaded = []
            failed = false
            do {
                loaded = Array(try await query.page(library.contentFilter).items.prefix(20))
            } catch {
                failed = !(error is CancellationError)
            }
        }
    }
}

/// Explore's Grid layout for anime: one list at a time, narrowed by genre.
struct AnimeExploreGrid: View {
    private let lists = Array(AnimeQuery.shelves().prefix(6))
    @AppStorage("explore.animeList") private var chosen = 0
    @State private var genre: String?
    @State private var format: String?

    /// AniList's formats a grid can narrow to, with their names.
    static let formats = [("TV", "TV"), ("MOVIE", "Films"), ("OVA", "OVA"), ("ONA", "ONA"), ("SPECIAL", "Specials")]

    private var query: AnimeQuery {
        var query = lists[min(max(chosen, 0), lists.count - 1)].query
        if let genre { query.genre = genre }
        if let format { query.format = format }
        return query
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(lists.indices, id: \.self) { index in
                        let name = lists[index].title.components(separatedBy: " · ").first ?? lists[index].title
                        chip(name, selected: chosen == index) { chosen = index }
                    }
                }
                .padding(.horizontal, 20)
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    chip("Any Format", selected: format == nil) { format = nil }
                    ForEach(Self.formats, id: \.0) { entry in
                        chip(entry.1, selected: format == entry.0) { format = entry.0 }
                    }
                }
                .padding(.horizontal, 20)
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    chip("All", selected: genre == nil) { genre = nil }
                    ForEach(AnimeQuery.genres, id: \.self) { value in
                        chip(value, selected: genre == value) { genre = value }
                    }
                }
                .padding(.horizontal, 20)
            }
            AnimeGrid(query: query)
        }
    }

    private func chip(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button {
            withAnimation(.snappy) { action() }
        } label: {
            Text(title.localized).font(.subheadline.weight(.semibold)).padding(.horizontal, 6)
        }
        .buttonStyle(.glass)
        .tint(selected ? Theme.accent : nil)
    }
}

/// An AniList list as a grid that loads the next page as the last poster appears. Lives inside a
/// ScrollView.
struct AnimeGrid: View {
    let query: AnimeQuery
    @Environment(Library.self) private var library
    @Environment(DownloadStore.self) private var downloads
    @Environment(AppSettings.self) private var settings
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.cardScale) private var cardScale
    @State private var items: [MediaItem] = []
    @State private var page = 1
    @State private var done = false
    @State private var loading = false
    @State private var error: String?
    /// Moves on with every new query: a page still on its way for the old one is dropped.
    @State private var generation = 0

    var body: some View {
        let metrics = CardMetrics(sizeClass, scale: cardScale)
        let shown = library.shown(items, hidingWatched: settings.hideWatched)
        VStack(spacing: 12) {
            LazyVGrid(columns: metrics.posterColumns, spacing: 22) {
                ForEach(shown) { item in
                    NavigationLink(value: item) {
                        PosterCard(item: item, width: metrics.poster, mark: library.mark(for: item, downloads: downloads))
                    }
                    .cardButton()
                    .contextMenu { TitleContextMenu(item: item) }
                    .onAppear { if item.id == shown.last?.id { Task { await loadMore() } } }
                }
            }
            .padding(.horizontal, 20)
            if loading {
                ProgressView().padding()
            } else if let error {
                StateMessage(title: "Couldn't load", message: error, actionTitle: "Retry") { Task { await loadMore() } }
            } else if items.isEmpty, done {
                StateMessage(title: "Nothing here", message: "This list has no titles right now.", systemImage: "tray")
            }
        }
        .task(id: "\(query.hashValue)|\(library.contentFilter.blocksNSFW)") {
            generation += 1
            items = []
            page = 1
            done = false
            error = nil
            // The old query's page may still be on its way; it no longer holds this one up.
            loading = false
            await loadMore()
        }
    }

    private func loadMore() async {
        guard !loading, !done else { return }
        let mine = generation
        loading = true
        defer { if mine == generation { loading = false } }
        do {
            let next = try await query.page(library.contentFilter, page: page)
            guard mine == generation else { return }
            let known = Set(items.map(\.id))
            items += next.items.filter { !known.contains($0.id) }
            page += 1
            done = !next.hasNext
            error = nil
        } catch is CancellationError {
            return
        } catch {
            guard mine == generation else { return }
            self.error = error.localizedDescription
        }
    }
}

/// "See All" from an anime shelf.
struct AnimeGridView: View {
    let title: String
    let query: AnimeQuery

    var body: some View {
        ScrollView { AnimeGrid(query: query).padding(.vertical, 12) }
            .background(Theme.Backdrop())
            .navigationTitle(title)
            .inlineNavigationTitle()
    }
}
