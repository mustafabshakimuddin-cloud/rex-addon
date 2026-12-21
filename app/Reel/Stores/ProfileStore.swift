import Foundation
import Observation
import Combine

/// Someone who watches on this device. Each has their own My List, history, resume points,
/// lists, player choices and Trakt account; the debrid service, addons and settings are shared.
struct Profile: Codable, Identifiable, Hashable {
    var id: String
    var name: String
    var symbol: String
    /// Shows only family and animation titles in lists, rows and search.
    var isKids = false
    /// Hides anime known to be ecchi, nude or sexual (Settings → Content). On by default, and
    /// always on for a kids profile. Hentai has no setting: it is never shown.
    var blockNSFW = true
    /// Anime Mode: Home, Explore, Search, Calendar and Library show anime only.
    var animeMode = false

    init(id: String, name: String, symbol: String, isKids: Bool = false, blockNSFW: Bool = true, animeMode: Bool = false) {
        self.id = id
        self.name = name
        self.symbol = symbol
        self.isKids = isKids
        self.blockNSFW = blockNSFW
        self.animeMode = animeMode
    }

    private enum CodingKeys: String, CodingKey { case id, name, symbol, isKids, blockNSFW, animeMode }

    /// Profiles saved before a field existed get its default.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = (try? c.decodeIfPresent(String.self, forKey: .name)) ?? nil ?? ""
        symbol = (try? c.decodeIfPresent(String.self, forKey: .symbol)) ?? nil ?? Self.symbols[0]
        isKids = (try? c.decodeIfPresent(Bool.self, forKey: .isKids)) ?? nil ?? false
        blockNSFW = (try? c.decodeIfPresent(Bool.self, forKey: .blockNSFW)) ?? nil ?? true
        animeMode = (try? c.decodeIfPresent(Bool.self, forKey: .animeMode)) ?? nil ?? false
    }

    var contentFilter: ContentFilter { ContentFilter(kidsOnly: isKids, blockNSFW: blockNSFW || isKids) }

    static let defaultID = "default"
    static let symbols = ["person.fill", "star.fill", "heart.fill", "moon.fill", "flame.fill", "leaf.fill", "pawprint.fill", "gamecontroller.fill"]

    var isDefault: Bool { id == Self.defaultID }

    /// The file a per-profile store keeps: the default profile keeps the names from before
    /// profiles existed, so nothing moves.
    func file(_ base: String) -> URL {
        isDefault ? JSONFile.url("\(base).json") : JSONFile.url("\(base)-\(id).json")
    }

    /// A UserDefaults or Keychain key for this profile.
    func key(_ base: String) -> String { isDefault ? base : "\(base).\(id)" }
}

@MainActor
@Observable
final class ProfileStore {
    private(set) var profiles: [Profile]
    private(set) var current: Profile

    /// The current profile's key prefix, read by stores that keep small things in UserDefaults.
    nonisolated(unsafe) static var currentKeySuffix = ""

    private let defaults = UserDefaults.standard
    private enum Keys {
        static let profiles = "profiles.list"
        static let current = "profiles.current"
    }

    init() {
        var saved = UserDefaults.standard.data(forKey: Keys.profiles)
            .flatMap { try? JSONDecoder().decode([Profile].self, from: $0) } ?? []
        if !saved.contains(where: \.isDefault) {
            saved.insert(Profile(id: Profile.defaultID, name: "Me", symbol: "person.fill"), at: 0)
        }
        profiles = saved
        let currentID = UserDefaults.standard.string(forKey: Keys.current) ?? Profile.defaultID
        current = saved.first { $0.id == currentID } ?? saved[0]
        Self.currentKeySuffix = current.isDefault ? "" : ".\(current.id)"
    }

    var hasSeveral: Bool { profiles.count > 1 }

    @discardableResult
    func add(name: String, symbol: String, isKids: Bool) -> Profile {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let profile = Profile(id: UUID().uuidString.lowercased(), name: trimmed.isEmpty ? "New Profile" : trimmed,
                              symbol: symbol, isKids: isKids)
        profiles.append(profile)
        save()
        return profile
    }

    func update(_ profile: Profile) {
        guard let index = profiles.firstIndex(where: { $0.id == profile.id }) else { return }
        profiles[index] = profile
        if current.id == profile.id { current = profile }
        save()
    }

    /// Deletes a profile and its files. The default profile stays.
    func delete(_ profile: Profile) {
        guard !profile.isDefault, profile.id != current.id else { return }
        profiles.removeAll { $0.id == profile.id }
        for base in ["library", "lists", "trakt-queue"] { try? FileManager.default.removeItem(at: profile.file(base)) }
        defaults.removeObject(forKey: profile.key("player.choices"))
        defaults.removeObject(forKey: profile.key("trakt.lastActivities"))
        Keychain.write("", for: profile.key("trakt.token"))
        // Its anime list accounts too: sign-in, account, waiting changes and the saved list.
        for tracker in Tracker.allCases {
            Keychain.write("", for: profile.key("\(tracker.rawValue).token"))
            defaults.removeObject(forKey: profile.key("\(tracker.rawValue).viewer"))
            defaults.removeObject(forKey: profile.key("\(tracker.rawValue).queue"))
            try? FileManager.default.removeItem(at: profile.file("\(tracker.rawValue)-list"))
        }
        save()
    }

    func select(_ profile: Profile) {
        guard let match = profiles.first(where: { $0.id == profile.id }) else { return }
        current = match
        Self.currentKeySuffix = match.isDefault ? "" : ".\(match.id)"
        defaults.set(match.id, forKey: Keys.current)
    }

    private func save() {
        defaults.set(try? JSONEncoder().encode(profiles), forKey: Keys.profiles)
    }
}
