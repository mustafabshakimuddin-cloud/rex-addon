import Foundation

/// An episode the story could do without: filler, or a recap of what came before.
enum EpisodeFlag: String, Codable, Sendable {
    case filler, recap

    var title: String {
        switch self {
        case .filler: return "Filler"
        case .recap: return "Recap"
        }
    }
}

/// Filler and recap episodes, from MyAnimeList through Jikan's public API (no key; about three
/// requests a second). Kept on disk for a week per title, since they change only while a show airs.
actor EpisodeFlags {
    static let shared = EpisodeFlags()

    nonisolated(unsafe) static var base = "https://api.jikan.moe/v4"
    private static let maxPages = 15
    private static let week: TimeInterval = 7 * 86_400

    private struct Saved: Codable {
        var fetchedAt: Date
        var filler: [Int] = []
        var recap: [Int] = []
    }

    private let file: URL
    private var saved: [Int: Saved]?

    init(file: URL = JSONFile.url("episode-flags.json")) {
        self.file = file
    }

    /// One page of Jikan's episode list: each flagged episode by its number, and whether more pages follow.
    nonisolated static func parse(_ json: [String: Any]) -> (flags: [Int: EpisodeFlag], hasNext: Bool) {
        var flags: [Int: EpisodeFlag] = [:]
        for case let episode as [String: Any] in (json["data"] as? [Any]) ?? [] {
            guard let number = JSONValue.int(episode["mal_id"]) else { continue }
            if episode["filler"] as? Bool == true { flags[number] = .filler } else if episode["recap"] as? Bool == true { flags[number] = .recap }
        }
        let more = (json["pagination"] as? [String: Any])?["has_next_page"] as? Bool ?? false
        return (flags, more)
    }

    /// A title's flagged episodes by MyAnimeList episode number. Failures are simply none, and not remembered.
    func forAnime(_ malID: Int, now: Date = Date()) async -> [Int: EpisodeFlag] {
        if saved == nil { saved = load() }
        if let entry = saved?[malID], now.timeIntervalSince(entry.fetchedAt) < Self.week { return Self.flags(entry) }
        var found: [Int: EpisodeFlag] = [:]
        for page in 1...Self.maxPages {
            guard let url = URL(string: "\(Self.base)/anime/\(malID)/episodes?page=\(page)"),
                  let (data, response) = try? await HTTP.session.data(from: url) else { return saved?[malID].map(Self.flags) ?? [:] }
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if status == 404 { break }
            guard status == 200, let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
                return saved?[malID].map(Self.flags) ?? [:]
            }
            let (flags, more) = Self.parse(json)
            found.merge(flags) { first, _ in first }
            if !more { break }
            try? await Task.sleep(nanoseconds: 400_000_000)
        }
        saved?[malID] = Saved(fetchedAt: now, filler: found.filter { $0.value == .filler }.keys.sorted(),
                              recap: found.filter { $0.value == .recap }.keys.sorted())
        if let saved, let data = try? JSONEncoder().encode(Dictionary(uniqueKeysWithValues: saved.map { (String($0.key), $0.value) })) {
            try? data.write(to: file, options: .atomic)
        }
        return found
    }

    private static func flags(_ saved: Saved) -> [Int: EpisodeFlag] {
        var flags: [Int: EpisodeFlag] = [:]
        for number in saved.filler { flags[number] = .filler }
        for number in saved.recap { flags[number] = .recap }
        return flags
    }

    private func load() -> [Int: Saved] {
        guard let data = try? Data(contentsOf: file),
              let decoded = try? JSONDecoder().decode([String: Saved].self, from: data) else { return [:] }
        return Dictionary(uniqueKeysWithValues: decoded.compactMap { key, value in Int(key).map { ($0, value) } })
    }

    /// Flags for a title's episodes, by episode id: AniList titles directly, Cinemeta episodes through the mapping.
    func forEpisodes(of item: MediaItem, _ episodes: [Episode]) async -> [String: EpisodeFlag] {
        let located = episodes.compactMap { episode -> (String, Int, Int)? in
            guard let (malID, number) = Tracker.mal.episode(PlaybackTarget(item: item, episode: episode)), let number else { return nil }
            return (episode.id, malID, number)
        }
        var byTitle: [Int: [Int: EpisodeFlag]] = [:]
        for malID in Array(Set(located.map(\.1))).sorted().prefix(8) { byTitle[malID] = await forAnime(malID) }
        var result: [String: EpisodeFlag] = [:]
        for (id, malID, number) in located { if let flag = byTitle[malID]?[number] { result[id] = flag } }
        return result
    }

    /// The episode after `index` in an ordered list, passing over filler and recaps when asked.
    nonisolated static func next(_ ordered: [Episode], after index: Int, flags: [String: EpisodeFlag], skip: Bool) -> Episode? {
        guard index >= 0 else { return nil }
        return ordered.dropFirst(index + 1).first { !skip || flags[$0.id] == nil }
    }
}
