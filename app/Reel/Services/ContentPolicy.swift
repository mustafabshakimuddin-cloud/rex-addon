import Foundation

/// Where a title stands. Only a title *labelled hentai* by a catalogue is `.hentai`; adult, NSFW and
/// R18 flags also cover risqué series, so they are `.nsfw`. `.unknown` titles are shown: a title is
/// hidden only once it is known to be blocked.
enum ContentTier: Sendable {
    case unknown, safe, nsfw, hentai
}

/// Ids of titles known to be hentai or NSFW, shipped with the app and refreshed weekly, so a verdict
/// is instant and works offline. Keys are `anilist:N`, `mal:N`, `kitsu:N` and IMDb ids. A hit is a
/// known verdict; a miss proves nothing.
struct ContentBlocklist: Codable, Sendable, Equatable {
    var version = 1
    /// When the lists were built, ISO-8601.
    var built: String?
    var hentai: Set<String> = []
    var nsfw: Set<String> = []

    init(version: Int = 1, built: String? = nil, hentai: Set<String> = [], nsfw: Set<String> = []) {
        self.version = version
        self.built = built
        self.hentai = hentai
        self.nsfw = nsfw
    }

    private enum CodingKeys: String, CodingKey { case version, built, hentai, nsfw }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = c.flexInt(.version) ?? 1
        built = c.flexString(.built)
        hentai = Set(c.strings(.hentai))
        nsfw = Set(c.strings(.nsfw))
    }

    /// The lists in use: the shipped copy until a refresh replaces it.
    nonisolated(unsafe) static var current: ContentBlocklist = bundled() ?? ContentBlocklist()

    /// Reads a lists file; `nil` when it isn't one, so a bad download never empties the lists.
    static func decode(_ data: Data) -> ContentBlocklist? {
        guard let list = try? JSONDecoder().decode(ContentBlocklist.self, from: data), !list.hentai.isEmpty else { return nil }
        return list
    }

    /// The copy inside the app.
    static func bundled() -> ContentBlocklist? {
        guard let url = Bundle.main.url(forResource: "content-blocklist", withExtension: "json"),
              let data = try? Data(contentsOf: url) else { return nil }
        return decode(data)
    }
}

/// What a profile hides. Kids profiles keep their own rule and always block NSFW.
struct ContentFilter: Equatable, Sendable {
    var kidsOnly = false
    var blockNSFW = true

    var blocksNSFW: Bool { blockNSFW || kidsOnly }
}

enum ContentPolicy {
    /// Tags at or above these ranks count; below, a tag is a passing mention.
    static let nudityRank = 50
    static let sexualContentRank = 60
    static let sexualContentCategory = "Sexual Content"

    /// Whether a title is known to be hentai. Takes no setting on purpose: nothing a user, a backup
    /// or a build flag can change shows hentai.
    static func isHentai(_ item: MediaItem, blocklist: ContentBlocklist = .current) -> Bool {
        if item.animeKeys.contains(where: blocklist.hentai.contains) { return true }
        guard let labels = item.anime?.labels else { return false }
        if labels.anilistGenres.contains(where: { $0.caseInsensitiveCompare("Hentai") == .orderedSame }) { return true }
        if labels.malGenres.contains(where: { $0.caseInsensitiveCompare("Hentai") == .orderedSame }) { return true }
        if let rating = labels.malRating, isMalHentaiRating(rating) { return true }
        return false
    }

    /// Whether a title is known to be NSFW (and not hentai, which `isHentai` answers first).
    static func isNSFW(_ item: MediaItem, blocklist: ContentBlocklist = .current) -> Bool {
        if item.animeKeys.contains(where: blocklist.nsfw.contains) { return true }
        // Cinemeta and addons have no hentai label; animation marked adult is a signal, not a label.
        if item.genres.contains(where: { $0.caseInsensitiveCompare("Animation") == .orderedSame }),
           item.genres.contains(where: { $0.caseInsensitiveCompare("Adult") == .orderedSame }) { return true }
        guard let labels = item.anime?.labels else { return false }
        if labels.anilistAdult == true { return true }
        if labels.anilistGenres.contains(where: { $0.caseInsensitiveCompare("Ecchi") == .orderedSame }) { return true }
        for tag in labels.anilistTags {
            if tag.name.caseInsensitiveCompare("Nudity") == .orderedSame, tag.rank >= nudityRank { return true }
            let sexual = tag.isAdult || tag.category?.caseInsensitiveCompare(sexualContentCategory) == .orderedSame
            if sexual, tag.rank >= sexualContentRank { return true }
        }
        if labels.malGenres.contains(where: { $0.caseInsensitiveCompare("Erotica") == .orderedSame }) { return true }
        if let rating = labels.malRating, isMalMildNudityRating(rating) { return true }
        if labels.kitsuNSFW == true { return true }
        return false
    }

    static func tier(_ item: MediaItem, blocklist: ContentBlocklist = .current) -> ContentTier {
        if isHentai(item, blocklist: blocklist) { return .hentai }
        if isNSFW(item, blocklist: blocklist) { return .nsfw }
        return item.anime?.labels != nil ? .safe : .unknown
    }

    /// Whether a profile sees this title. Unknown titles are shown.
    static func isShown(_ item: MediaItem, filter: ContentFilter, blocklist: ContentBlocklist = .current) -> Bool {
        switch tier(item, blocklist: blocklist) {
        case .hentai: return false
        case .nsfw: return !filter.blocksNSFW
        case .safe, .unknown: return true
        }
    }

    /// Titles a profile sees, in order.
    static func shown(_ items: [MediaItem], filter: ContentFilter, blocklist: ContentBlocklist = .current) -> [MediaItem] {
        items.filter { isShown($0, filter: filter, blocklist: blocklist) }
    }

    /// MAL's own label for `rx` is "Rx - Hentai".
    static func isMalHentaiRating(_ rating: String) -> Bool {
        let text = rating.trimmingCharacters(in: .whitespaces).lowercased()
        return text == "rx" || text.hasPrefix("rx ") || text.hasPrefix("rx-")
    }

    /// "R+ - Mild Nudity".
    static func isMalMildNudityRating(_ rating: String) -> Bool {
        rating.trimmingCharacters(in: .whitespaces).lowercased().hasPrefix("r+")
    }

    /// Torrent sites that only carry adult releases: never a provider or a feed.
    static let adultTrackerHosts: Set<String> = ["sukebei.nyaa.si", "sukebei.nyaa.se", "sukebei.pantsu.cat"]

    static func isAdultTracker(_ text: String) -> Bool {
        let lower = text.lowercased()
        return lower.contains("sukebei") || adultTrackerHosts.contains(where: lower.contains)
    }

    /// A release that says it is hentai, or comes from a tracker that only carries such releases. A
    /// guard against a wrong id mapping: the title's verdict is what decides, this only drops strays.
    static func isAdultRelease(_ source: StreamSource) -> Bool {
        if let provider = source.provider, isAdultTracker(provider) { return true }
        let text = [source.release, source.file ?? ""].joined(separator: " ")
        return text.range(of: #"[\[(]\s*hentai\s*[\])]"#, options: [.regularExpression, .caseInsensitive]) != nil
    }
}
