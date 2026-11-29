import Foundation
import Observation

/// Release feeds: RSS from fansub groups and trackers (SubsPlease, nyaa…), read when the app opens.
/// A new release of something you're watching brings an alert: "Frieren 29 is out from SubsPlease".
/// A feed's first read only learns what's already there, so adding one never floods you.
@MainActor
@Observable
final class ReleaseFeeds {
    /// A release matched to a title you follow.
    struct NewRelease: Equatable {
        var item: MediaItem
        var episode: Int?
        var group: String?
        var release: String
    }

    private static let feedsKey = "anime.feeds"
    private static let seenKey = "anime.feeds.seen"
    private static let knownKey = "anime.feeds.known"
    private static let maxSeen = 3000

    private(set) var feeds: [String]
    private(set) var lastChecked: Date?
    private(set) var lastError: String?
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let load: @Sendable (URL) async throws -> Data

    init(defaults: UserDefaults = .standard,
         load: @escaping @Sendable (URL) async throws -> Data = { url in
             let (data, response) = try await HTTP.session.data(from: url)
             if let status = (response as? HTTPURLResponse)?.statusCode, !(200..<300).contains(status) { throw HTTPError.status(status, url) }
             return data
         }) {
        self.defaults = defaults
        self.load = load
        feeds = defaults.stringArray(forKey: Self.feedsKey) ?? []
    }

    func add(_ address: String) {
        let address = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !address.isEmpty, !feeds.contains(address) else { return }
        feeds.append(address)
        defaults.set(feeds, forKey: Self.feedsKey)
    }

    func remove(_ address: String) {
        feeds.removeAll { $0 == address }
        defaults.set(feeds, forKey: Self.feedsKey)
        defaults.set((defaults.stringArray(forKey: Self.knownKey) ?? []).filter { $0 != address }, forKey: Self.knownKey)
    }

    /// Reads every feed and returns the releases that are new and match a title you follow. Each
    /// release is reported once, ever.
    func check(following: [MediaItem]) async -> [NewRelease] {
        var titles: [String: MediaItem] = [:]
        for item in following { for key in ReleaseFeedParser.keys(item) { titles[key] = item } }
        var seenOrder = defaults.stringArray(forKey: Self.seenKey) ?? []
        var seen = Set(seenOrder)
        var known = Set(defaults.stringArray(forKey: Self.knownKey) ?? [])
        var found: [NewRelease] = []
        var error: String?
        for address in feeds {
            guard let url = URL(string: address) else { error = "\(address): that address isn't valid."; continue }
            let items: [ReleaseFeedParser.FeedItem]
            do {
                guard let parsed = ReleaseFeedParser.parse(try await load(url)) else { throw ReleaseFeedError.unreadable }
                items = parsed
            } catch {
                errorText(&error, url, error)
                continue
            }
            let firstRead = !known.contains(address)
            for feedItem in items {
                guard seen.insert(feedItem.guid).inserted else { continue }
                seenOrder.append(feedItem.guid)
                guard !firstRead, let item = titles[ReleaseFeedParser.showKey(feedItem.title)] else { continue }
                let release = AnimeRelease.parse(feedItem.title)
                guard !release.isBatch else { continue }
                if !found.contains(where: { $0.item.id == item.id && $0.episode == release.episode }) {
                    found.append(NewRelease(item: item, episode: release.episode, group: release.group, release: feedItem.title))
                }
            }
            known.insert(address)
        }
        defaults.set(Array(seenOrder.suffix(Self.maxSeen)), forKey: Self.seenKey)
        defaults.set(Array(known), forKey: Self.knownKey)
        lastChecked = Date()
        lastError = error
        return found
    }

    private func errorText(_ error: inout String?, _ url: URL, _ failure: Error) {
        error = "\(url.host ?? url.absoluteString): \(failure.localizedDescription)"
    }
}

enum ReleaseFeedError: LocalizedError {
    case unreadable
    var errorDescription: String? { "The feed couldn't be read." }
}
