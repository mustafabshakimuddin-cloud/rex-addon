import Foundation

/// One release from a Stremio addon (Torrentio, Comet, MediaFusion…), with the facts its free-text
/// fields carry pulled apart.
struct StreamSource: Identifiable, Hashable, Codable {
    let id: String
    var addon: String              // "Torrentio", "Comet", …
    var addonHost: String?         // the addon's own host: links on it redirect to the file
    var quality: String            // "4K", "1080p", …
    var tags: [String]             // "DV", "HDR", "HDR10+", "Atmos", …
    var release: String            // torrent name
    var file: String?              // file inside a pack, when different
    var size: String?
    var sizeBytes: Double
    var seeders: Int?
    var provider: String?
    var languages: String?
    var debridTag: String?         // "RD+", "RD⚡", "RD download", …
    var cached: Bool
    var url: URL?                  // debrid resolve link or direct file
    var infoHash: String?
    var fileIndex: Int?
    var bingeGroup: String?
    /// Debrid services that told Reel they have this release ready (TorBox and Premiumize answer).
    /// Optional so sources saved before it existed still read.
    var readyOn: [DebridService]? = nil
    /// A bare torrent whose cache Reel can't ask about (Real-Debrid and AllDebrid don't say). Play
    /// adds it to find out, and takes it back off when it isn't ready at once.
    var notChecked: Bool? = nil
    /// The episode wanted from this release, set on the sources found for an episode. In a pack
    /// that names no file it picks the file, and keeps two episodes of one pack two separate items.
    var wantedEpisode: WantedEpisode? = nil
    /// Services still downloading this torrent for Reel (see `DownloadingMemory`).
    var downloadingOn: [DebridService]? = nil
    /// How many episodes a pack holds, when its source says (an extension that counts its files).
    var episodeCount: Int? = nil

    var isCached: Bool { cached }
    var isPlayable: Bool { url != nil }
    var cachedOn: [DebridService] { readyOn ?? [] }
    var unchecked: Bool { notChecked ?? false }
    /// Only a torrent: no link of its own, so a debrid account has to turn it into one.
    var isBareTorrent: Bool { url == nil && infoHash != nil }

    static let qualityOrder = ["4K", "1080p", "720p", "480p"]
    var qualityRank: Int { Self.qualityOrder.firstIndex(of: quality) ?? Self.qualityOrder.count }

    /// Identifies the same file across addons and sessions: the torrent and the file in it.
    var fileKey: String {
        if let infoHash {
            let inside = fileIndex.map(String.init) ?? file ?? wantedEpisode.map { "s\($0.season ?? 0)e\($0.episode)" } ?? ""
            return "\(infoHash.lowercased()):\(inside)"
        }
        return url?.absoluteString ?? id
    }

    /// A torrent of many episodes or seasons: marked a batch by its extension, or named like one.
    var isPack: Bool { tags.contains("Batch") || AnimeRelease.isBatch(release) }
    /// The size given is the whole pack's: nothing names the episode's file.
    var sizeIsWholePack: Bool { isPack && file == nil && fileIndex == nil }
    /// SeaDex's (or another index's) pick for the best release of a show.
    var isIndexBest: Bool { tags.contains("Best") }

    /// How many episodes a pack holds: as its source counted them, or the range its name gives ("(01-28)").
    var packEpisodes: Int? {
        if let episodeCount, episodeCount > 0 { return episodeCount }
        return isPack ? AnimeRelease.episodeSpan(release) : nil
    }

    /// The size of one episode, which is what says how good a file is: the file's own size, or a
    /// pack's size shared out over its episodes. Nil when a pack doesn't say how many it holds.
    var episodeBytes: Double? {
        guard sizeBytes > 0 else { return nil }
        guard sizeIsWholePack else { return sizeBytes }
        guard let count = packEpisodes, count > 0 else { return nil }
        return sizeBytes / Double(count)
    }

    /// The exact size of the file that plays, when known: never a whole pack's.
    var fileBytes: Double { sizeIsWholePack ? 0 : sizeBytes }

    /// This release, as found for an episode (nothing changes for a film).
    func forEpisode(_ episode: Episode?) -> StreamSource {
        guard let episode else { return self }
        var copy = self
        copy.wantedEpisode = WantedEpisode(season: episode.season, episode: episode.number)
        return copy
    }

    /// The scene group that made the release ("FLUX" in "Movie.2024.2160p.WEB-DL.DV-FLUX.mkv").
    var releaseGroup: String? {
        let name = Pattern.videoExtensionAtEnd.replacing(in: file ?? release, with: "")
        guard let group = Pattern.releaseGroup.firstGroup(in: name), !group.isEmpty else { return nil }
        return group.uppercased()
    }

    var hasDolbyVision: Bool { tags.contains("DV") }
    var hasHDR: Bool { tags.contains { ["HDR", "HDR10", "HDR10+", "DV", "HLG"].contains($0) } }

    /// A link on the addon's own host (or a `/resolve/` link) answers with a redirect to
    /// the real file; anything else already is the file.
    var needsResolve: Bool {
        guard let url else { return false }
        if url.path.contains("/resolve/") { return true }
        if let addonHost, url.host == addonHost { return true }
        return false
    }
}

/// Which episode a release is wanted for: its season, when known, and its number.
struct WantedEpisode: Hashable, Codable, Sendable {
    var season: Int?
    var episode: Int
}

/// Reads a Stremio `/stream/` response. Torrentio, Comet, MediaFusion and most other addons share
/// the wire format but each writes its own `name`/`title` text, so the parsing is heuristic and
/// only ever adds facts: a field it cannot read stays empty.
enum StremioStreams {
    /// The torrent's hash, read from a playback link when the addon sends only the link: Torrentio,
    /// Comet and MediaFusion all put the 40-character hash in the path. It tells copies of one file
    /// apart across addons, and lets Reel fetch the release on another account.
    static func hashInPath(_ link: String) -> String? {
        guard let path = URLComponents(string: link)?.percentEncodedPath else { return nil }
        return path.split(separator: "/").map(String.init).first { Pattern.infoHash.matches($0) && $0.count == 40 }
    }
    static func fetch(_ url: URL, addon: String) async throws -> [StreamSource] {
        let response = try await HTTP.get(url, as: Response.self)
        return response.streams.enumerated().compactMap { index, raw in
            raw.source(index: index, addon: addon, addonHost: url.host)
        }
    }

    struct Response: Decodable {
        let streams: [RawStream]
        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            streams = (try? container.decode([RawStream].self, forKey: .streams)) ?? []
        }
        enum CodingKeys: String, CodingKey { case streams }
    }

    struct RawStream: Decodable {
        var name: String?
        var title: String?
        var description: String?
        var url: String?
        var infoHash: String?
        var fileIdx: Int?
        var behaviorHints: Hints?

        struct Hints: Decodable {
            var filename: String?
            var bingeGroup: String?
            var videoSize: Double?
        }

        func source(index: Int, addon: String, addonHost: String?) -> StreamSource? {
            // Torrentio: name "[RD+] Torrentio\n4k DV | HDR", title "Release\nfile.mkv\n👤 12 💾 4.1 GB ⚙️ YTS\n🇬🇧"
            // Comet:     name "[RD⚡] Comet 2160p", description "Release\n💾 15.3 GB 🔎 Provider"
            let name = self.name ?? ""
            let text = title ?? description ?? ""
            let nameLines = name.components(separatedBy: "\n")
            let head = nameLines.first ?? ""
            let debridTag = head.range(of: #"\[([^\]]+)\]"#, options: .regularExpression).map { String(head[$0].dropFirst().dropLast()) }
            let cached = (debridTag?.hasSuffix("+") ?? false) || name.contains("⚡") || name.localizedCaseInsensitiveContains("cached")

            let lines = text.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            let statsIndex = lines.firstIndex { $0.contains("👤") || $0.contains("💾") || $0.contains("⚙️") || $0.contains("🔎") }
            let textLines = (statsIndex.map { Array(lines[..<$0]) } ?? lines).filter { !Self.isDecoration($0) }
            // The stats run over the lines that carry their markers; what follows (Torrentio's
            // language flags) is separate, or the provider would read "YTS 🇬🇧 / 🇫🇷".
            let statsLines = statsIndex.map { start in Array(lines[start...].prefix { Self.isStats($0) }) } ?? []
            let stats = statsLines.joined(separator: " ")
            let afterStats = statsIndex.map { Array(lines[($0 + statsLines.count)...]) } ?? []

            let release = textLines.first ?? behaviorHints?.filename ?? "Unknown release"
            let file = textLines.count > 1 ? textLines.last : behaviorHints?.filename.flatMap { $0 == release ? nil : $0 }
            let haystack = [name, release, file ?? "", behaviorHints?.filename ?? ""].joined(separator: " ")

            let size = Pattern.size.firstGroup(in: stats)
            let sizeBytes = size.map(Self.bytes) ?? behaviorHints?.videoSize ?? 0
            let shownSize = size ?? (sizeBytes > 0 ? ByteCountFormatter.string(fromByteCount: Int64(sizeBytes), countStyle: .file) : nil)

            return StreamSource(
                id: "\(addon)-\(index)-\(infoHash ?? url ?? name)",
                addon: addon,
                addonHost: addonHost,
                quality: Self.quality(nameLines: nameLines, haystack: haystack),
                tags: Self.tags(nameLines: nameLines, haystack: haystack),
                release: release,
                file: file,
                size: shownSize,
                sizeBytes: sizeBytes,
                seeders: Pattern.seeders.firstGroup(in: stats).flatMap(Int.init),
                provider: (Pattern.providerGear.firstGroup(in: stats) ?? Pattern.providerSearch.firstGroup(in: stats))?.trimmingCharacters(in: .whitespaces),
                languages: afterStats.isEmpty ? nil : afterStats.joined(separator: " "),
                debridTag: debridTag,
                cached: cached,
                url: url.flatMap(URL.init(string:)),
                infoHash: (infoHash ?? url.flatMap(StremioStreams.hashInPath))?.lowercased(),
                fileIndex: fileIdx,
                bingeGroup: behaviorHints?.bingeGroup
            )
        }

        private static func isStats(_ line: String) -> Bool {
            line.contains("👤") || line.contains("💾") || line.contains("⚙️") || line.contains("🔎")
        }

        private static func isDecoration(_ line: String) -> Bool {
            line.hasPrefix("🇬") || line.hasPrefix("🌐") || line.allSatisfy { !$0.isLetter && !$0.isNumber }
        }

        static func quality(nameLines: [String], haystack: String) -> String {
            // Torrentio puts the resolution first on the name's second line.
            if nameLines.count > 1, let first = nameLines[1].split(whereSeparator: { $0 == " " || $0 == "|" }).first {
                let token = first.lowercased()
                if token == "4k" { return "4K" }
                if ["1080p", "720p", "480p"].contains(token) { return token }
            }
            // A ".ts" extension is a container, not a telesync.
            let lower = Pattern.videoExtension.replacing(in: haystack.lowercased(), with: " ")
            if Pattern.uhd.matches(lower) { return "4K" }
            for value in ["1080p", "720p", "480p"] where lower.contains(value) { return value }
            if Pattern.cam.matches(lower) { return "CAM" }
            return "Other"
        }

        static func tags(nameLines: [String], haystack: String) -> [String] {
            var tags: [String] = []
            func add(_ tag: String) { if !tags.contains(tag) { tags.append(tag) } }
            let lower = haystack.lowercased()
            if Pattern.dolbyVision.matches(lower) { add("DV") }
            if Pattern.hdr10Plus.matches(lower) { add("HDR10+") }
            else if Pattern.hdr.matches(lower) { add("HDR") }
            if Pattern.hlg.matches(lower) { add("HLG") }
            if lower.contains("atmos") { add("Atmos") }
            if Pattern.remux.matches(lower) { add("Remux") }
            if Pattern.hevc.matches(lower) { add("HEVC") }
            else if Pattern.av1.matches(lower) { add("AV1") }
            if Pattern.threeD.matches(lower) { add("3D") }
            return tags
        }

        /// "1.4 GB", "1,5 GB", "1,234.56 MB", "700MiB": a comma before exactly three digits groups
        /// thousands, any other is a decimal point; KiB, MiB and GiB are KB, MB and GB.
        static func bytes(_ size: String) -> Double {
            let text = size.trimmingCharacters(in: .whitespaces)
            let digits = String(text.prefix { $0.isNumber || $0 == "." || $0 == "," })
            var number = digits
            if number.contains(".") || number.range(of: #"^\d{1,3}(,\d{3})+$"#, options: .regularExpression) != nil {
                number = number.replacingOccurrences(of: ",", with: "")
            } else {
                number = number.replacingOccurrences(of: ",", with: ".")
            }
            let unit = text.dropFirst(digits.count).trimmingCharacters(in: .whitespaces).uppercased()
            let powers: [Character: Double] = ["B": 0, "K": 1, "M": 2, "G": 3, "T": 4]
            return (Double(number) ?? 0) * pow(1024, unit.first.flatMap { powers[$0] } ?? 0)
        }
    }
}

// MARK: - Addons

/// One list an addon offers to browse ("Trending anime", "Netflix new releases").
struct AddonCatalog: Codable, Hashable, Identifiable, Sendable {
    var id: String
    var type: String
    var name: String

    var kind: MediaKind? { MediaKind(rawValue: type) }
}

/// A Stremio addon the user added by its manifest address: its streams are where releases come
/// from, and its catalogues appear in Explore. Reel ships none; every source is one you add.
struct StreamAddon: Identifiable, Codable, Hashable {
    var id: String
    var name: String
    var base: String           // manifest address without "/manifest.json"
    var types: [String]
    var enabled = true
    /// nil for addons saved before catalogues were read: those were stream addons.
    var providesStreams: Bool?
    var catalogs: [AddonCatalog]?
    /// Your debrid keys go to this addon with each search (Torrentio-style addons only; off unless chosen).
    var useDebrid: Bool?

    var hasStreams: Bool { providesStreams ?? true }

    /// How Reel can hand this addon your debrid key, if it can.
    var keyStyle: Addons.KeyStyle? {
        let last = Addons.lastSegment(base)
        // Torrentio, or a copy, at its plain address: options go in the first path segment
        // (`realdebrid=KEY|…`). An address that already carries options is left as it is.
        if id.localizedCaseInsensitiveContains("torrentio") { return last.contains("=") ? nil : .torrentio }
        // Comet keeps its settings as base64 JSON in the path: the service and key are swapped in,
        // everything else set on its configure page stays.
        if id.localizedCaseInsensitiveContains("comet") || name.localizedCaseInsensitiveContains("comet") {
            return Addons.cometConfig(last) == nil ? nil : .comet
        }
        return nil
    }

    var takesDebridKey: Bool { keyStyle != nil }

    /// Whether searches send your keys: chosen, and the addon takes them.
    var sendsDebridKey: Bool { useDebrid == true && takesDebridKey }

    func supports(_ kind: MediaKind) -> Bool { types.isEmpty || types.contains(kind.rawValue) }

    init(id: String, name: String, base: String, types: [String], enabled: Bool = true,
         providesStreams: Bool? = nil, catalogs: [AddonCatalog]? = nil, useDebrid: Bool? = nil) {
        self.id = id
        self.name = name
        self.base = base
        self.types = types
        self.enabled = enabled
        self.providesStreams = providesStreams
        self.catalogs = catalogs
        self.useDebrid = useDebrid
    }

    private enum CodingKeys: String, CodingKey { case id, name, base, types, enabled, providesStreams, catalogs, useDebrid }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = (try? c.decode(String.self, forKey: .name)) ?? id
        base = try c.decode(String.self, forKey: .base)
        types = (try? c.decode([String].self, forKey: .types)) ?? []
        enabled = (try? c.decode(Bool.self, forKey: .enabled)) ?? true
        providesStreams = try? c.decodeIfPresent(Bool.self, forKey: .providesStreams)
        catalogs = try? c.decodeIfPresent([AddonCatalog].self, forKey: .catalogs)
        useDebrid = try? c.decodeIfPresent(Bool.self, forKey: .useDebrid)
    }
}

enum AddonError: LocalizedError {
    case invalidAddress, noStreams

    var errorDescription: String? {
        switch self {
        case .invalidAddress: return "That isn't an addon address. Paste the link that ends in manifest.json."
        case .noStreams: return "This addon offers neither streams nor catalogues of films and series."
        }
    }
}

enum Addons {
    /// Fetches the manifest at a pasted address (https://… or stremio://…) and describes the addon.
    static func install(from text: String) async throws -> StreamAddon {
        var address = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if address.hasPrefix("stremio://") { address = "https://" + address.dropFirst("stremio://".count) }
        if address.hasSuffix("/") { address.removeLast() }
        if address.hasSuffix("/manifest.json") { address.removeLast("/manifest.json".count) }
        guard let manifestURL = URL(string: address + "/manifest.json"), manifestURL.scheme?.hasPrefix("http") == true else {
            throw AddonError.invalidAddress
        }
        let manifest = try await HTTP.get(manifestURL, as: Manifest.self)
        let catalogs = manifest.browsableCatalogs
        guard manifest.providesStreams || !catalogs.isEmpty else { throw AddonError.noStreams }
        return StreamAddon(id: manifest.id, name: manifest.name, base: address, types: manifest.streamTypes,
                           providesStreams: manifest.providesStreams, catalogs: catalogs)
    }

    /// A page of an addon's catalogue. Only titles with an IMDb id are kept: title pages and
    /// Torrentio both work by IMDb id.
    static func catalog(_ catalog: AddonCatalog, from addon: StreamAddon, page: Int = 0) async throws -> [MediaItem] {
        let id = catalog.id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "/"))) ?? catalog.id
        let skip = page > 0 ? "/skip=\(page * 100)" : ""
        let url = try HTTP.url("\(addon.base)/catalog/\(catalog.type)/\(id)\(skip).json")
        return try await Cinemeta.items(at: url, fallbackKind: catalog.kind ?? .movie)
    }

    static func streams(from addon: StreamAddon, kind: MediaKind, videoID: String, account: DebridLink? = nil, cachedOnly: Bool = false) async throws -> [StreamSource] {
        let id = videoID.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "/:"))) ?? videoID
        let base = account.map { keyedBase(addon, account: $0, cachedOnly: cachedOnly) } ?? addon.base
        let url = try HTTP.url("\(base)/stream/\(kind.rawValue)/\(id).json")
        return try await StremioStreams.fetch(url, addon: addon.name)
    }

    enum KeyStyle { case torrentio, comet }

    static func lastSegment(_ base: String) -> String {
        var trimmed = base
        while trimmed.hasSuffix("/") { trimmed.removeLast() }
        return trimmed.split(separator: "/").last.map(String.init) ?? ""
    }

    /// The addon's address with one account's key in it, the way its configure page would put it.
    static func keyedBase(_ addon: StreamAddon, account: DebridLink, cachedOnly: Bool) -> String {
        var base = addon.base
        while base.hasSuffix("/") { base.removeLast() }
        switch addon.keyStyle {
        case .torrentio:
            return base + "/" + keySegment(account, cachedOnly: cachedOnly)
        case .comet:
            guard let slash = base.lastIndex(of: "/"), let segment = cometSegment(String(base[base.index(after: slash)...]), account: account) else { return base }
            return String(base[..<slash]) + "/" + segment
        case nil:
            return base
        }
    }

    /// Debrid accounts written into addon addresses on their own configure pages: Torrentio's
    /// `realdebrid=KEY|…` options and Comet's settings. Those addons download to these accounts,
    /// which may not be the ones set in Reel.
    static func linkedAccounts(_ addons: [StreamAddon]) -> [DebridLink] {
        var found: [DebridLink] = []
        for addon in addons where addon.enabled {
            let segment = lastSegment(addon.base)
            if let config = cometConfig(segment) {
                if let name = config["debridService"] as? String, let service = DebridService(rawValue: name.lowercased()),
                   let key = config["debridApiKey"] as? String {
                    found.append(DebridLink(service: service, key: key))
                }
                for entry in (config["debridServices"] as? [[String: Any]]) ?? [] {
                    guard let name = entry["service"] as? String, let service = DebridService(rawValue: name.lowercased()),
                          let key = entry["apiKey"] as? String else { continue }
                    found.append(DebridLink(service: service, key: key))
                }
                continue
            }
            for option in (segment.removingPercentEncoding ?? segment).split(separator: "|") {
                let parts = option.split(separator: "=", maxSplits: 1).map(String.init)
                guard parts.count == 2, let service = DebridService(rawValue: parts[0].lowercased()), service != .none else { continue }
                found.append(DebridLink(service: service, key: parts[1]))
            }
        }
        return found.filter(\.isSet)
    }

    /// Comet's settings: base64 JSON with a `debridService` field, or nil when the segment isn't that.
    static func cometConfig(_ segment: String) -> [String: Any]? {
        guard segment.count >= 8 else { return nil }
        var text = (segment.removingPercentEncoding ?? segment).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        text += String(repeating: "=", count: (4 - text.count % 4) % 4)
        guard let data = Data(base64Encoded: text), let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              object["debridService"] != nil else { return nil }
        return object
    }

    /// Comet's settings again, with this account's service and key. Newer Comet reads a list of
    /// services, which wins over the single one when set, so that list is set to this account too.
    /// Comet decodes plain base64, and the result goes in a path: a `/` in it would split the path,
    /// so the JSON is shifted by a leading space until there is none.
    static func cometSegment(_ segment: String, account: DebridLink) -> String? {
        guard var config = cometConfig(segment) else { return nil }
        let key = account.key.trimmingCharacters(in: .whitespacesAndNewlines)
        config["debridService"] = account.service.rawValue
        config["debridApiKey"] = key
        if config["debridServices"] != nil { config["debridServices"] = [["service": account.service.rawValue, "apiKey": key]] }
        guard let json = try? JSONSerialization.data(withJSONObject: config, options: [.sortedKeys]) else { return nil }
        for pad in 0...2 {
            let encoded = (Data(repeating: 0x20, count: pad) + json).base64EncodedString()
            if !encoded.contains("/") { return encoded }
        }
        return nil
    }

    /// The options segment a Torrentio-style addon reads, with one account's key: `realdebrid=KEY`,
    /// plus `debridoptions=nodownloadlinks` when only ready releases are wanted. `|` is encoded, as
    /// the addon's own links do.
    static func keySegment(_ account: DebridLink, cachedOnly: Bool) -> String {
        let key = account.key.trimmingCharacters(in: .whitespacesAndNewlines).filter { $0 != "|" && $0 != "=" && $0 != "/" }
        let encoded = key.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "-._~"))) ?? key
        return ((cachedOnly ? ["debridoptions=nodownloadlinks"] : []) + ["\(account.service.rawValue)=\(encoded)"]).joined(separator: "%7C")
    }

    private struct Manifest: Decodable {
        let id: String
        let name: String
        let types: [String]
        let resources: [Resource]
        let catalogs: [Catalog]

        struct Catalog: Decodable {
            let type: String
            let id: String
            let name: String?
            let extra: [Extra]?
            let extraRequired: [String]?

            struct Extra: Decodable {
                let name: String
                let isRequired: Bool?
            }

            /// Listable without typing anything: no required search, genre or skip.
            var browsable: Bool {
                (extra ?? []).allSatisfy { $0.isRequired != true } && (extraRequired ?? []).isEmpty
            }
        }

        struct Resource: Decodable {
            let name: String
            let types: [String]?
            init(from decoder: Decoder) throws {
                if let single = try? decoder.singleValueContainer().decode(String.self) {
                    name = single
                    types = nil
                } else {
                    let container = try decoder.container(keyedBy: CodingKeys.self)
                    name = try container.decode(String.self, forKey: .name)
                    types = try? container.decode([String].self, forKey: .types)
                }
            }
            enum CodingKeys: String, CodingKey { case name, types }
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            id = (try? container.decode(String.self, forKey: .id)) ?? UUID().uuidString
            name = (try? container.decode(String.self, forKey: .name)) ?? "Addon"
            types = (try? container.decode([String].self, forKey: .types)) ?? []
            resources = (try? container.decode([Resource].self, forKey: .resources)) ?? []
            catalogs = (try? container.decode([Lossy<Catalog>].self, forKey: .catalogs))?.compactMap(\.value) ?? []
        }
        enum CodingKeys: String, CodingKey { case id, name, types, resources, catalogs }

        var browsableCatalogs: [AddonCatalog] {
            catalogs.filter { $0.browsable && MediaKind(rawValue: $0.type) != nil }
                .map { AddonCatalog(id: $0.id, type: $0.type, name: $0.name ?? $0.id) }
        }

        var providesStreams: Bool { resources.contains { $0.name == "stream" } }
        var streamTypes: [String] { resources.first { $0.name == "stream" }?.types ?? types }
    }
}

// MARK: - Finding sources

/// What a source search needs from the settings, copied so it can run off the main actor.
struct SourceQuery: Sendable, Equatable {
    var rules: SourceRules
    var addons: [StreamAddon]
    /// The debrid accounts, in your order: the first that can play or fetch a release is used.
    var accounts: [DebridLink] = []
    /// Releases no service has cached are listed too, to be fetched, with no seeders included: some
    /// sources (SeaDex) can't count seeders and report 0. Your minimum seeders setting still applies.
    var includesUncached = false
    /// Source extensions that are on. They are only asked when an account can fetch what they find.
    var extensions: [SourceExtension] = []

    var hasDebrid: Bool { accounts.contains { $0.isSet } }
    /// Extensions find torrents only, so they need a debrid service that can fetch one.
    var canUseExtensions: Bool { accounts.contains { $0.isSet && $0.service.canFetch } }
}

struct NoAddonsError: LocalizedError {
    var errorDescription: String? { "There's nowhere to find releases yet. Add a Stremio addon in Settings → Sources." }
}

/// How long one addon or extension took to answer in a search, shown under the sources list.
struct SourceTiming: Equatable, Sendable {
    var source: String
    var seconds: Double
    /// False when it failed or found nothing it could give.
    var answered: Bool

    /// "SeaDex 18.4 s", or "Nyaa failed (3.1 s)".
    var label: String {
        let time = seconds < 10 ? String(format: "%.1f s", seconds) : String(format: "%.0f s", seconds)
        return answered ? "\(source) \(time)" : "\(source) " + "failed".localized + " (\(time))"
    }

    /// The same addon asked once per account counts once: by its slowest answer.
    static func adding(_ timing: SourceTiming, to list: [SourceTiming]) -> [SourceTiming] {
        var list = list
        if let index = list.firstIndex(where: { $0.source == timing.source }) {
            list[index].seconds = max(list[index].seconds, timing.seconds)
            list[index].answered = list[index].answered || timing.answered
        } else {
            list.append(timing)
        }
        return list
    }
}

enum SourceFinder {
    typealias Timing = @Sendable (SourceTiming) async -> Void
    typealias CacheCheck = @Sendable ([String], DebridLink) async throws -> Set<String>
    typealias ExtensionSearch = @Sendable (SourceExtension, ExtensionQuery) async throws -> [StreamSource]
    typealias Partial = @Sendable ([StreamSource]) async -> Void

    /// Every enabled addon at once, merged. One addon failing or timing out never hides the
    /// others' results; only when every one of them fails is that an error. Bare torrents are then
    /// checked against the debrid accounts that can say what they have cached.
    /// Source extensions are asked alongside, when the title is anime they can search for and an
    /// account can fetch what they find: they only ever answer with torrents for debrid to fetch.
    static func find(kind: MediaKind, videoID: String, query: SourceQuery, extensionQuery: ExtensionQuery? = nil,
                     checkCache: @escaping CacheCheck = { try await DebridCache.check($0, account: $1) },
                     searchExtension: @escaping ExtensionSearch = { try await ExtensionHost.shared.search($0, query: $1) },
                     onUpdate: Partial? = nil, onTiming: Timing? = nil) async throws -> [StreamSource] {
        let addons = query.addons.filter { $0.enabled && $0.hasStreams && $0.supports(kind) }
        let extensions = extensionQuery != nil && query.canUseExtensions ? query.extensions.filter(\.enabled) : []
        guard !addons.isEmpty || !extensions.isEmpty else { throw NoAddonsError() }
        // An addon that takes your keys is asked once per account, in your order: each answer marks
        // what that service has ready, and the merge keeps a ready copy over one that isn't.
        let keyed = query.accounts.filter(\.isSet)
        let asks: [(StreamAddon, DebridLink?)] = addons.flatMap { addon -> [(StreamAddon, DebridLink?)] in
            addon.sendsDebridKey && !keyed.isEmpty ? keyed.map { (addon, $0) } : [(addon, nil)]
        }
        let cachedOnly = !query.includesUncached && query.rules.cachedOnly
        // Each torrent is asked about once per service, however many times the list is put together.
        let answers = CacheAnswers(checkCache)
        let check: CacheCheck = { try await answers.check($0, account: $1) }
        @Sendable func finish(_ results: [Int: [StreamSource]]) async -> [StreamSource] {
            // Releases from adult-only trackers or named as hentai never reach the list, whatever the title.
            let merged = merge(results.keys.sorted().compactMap { results[$0] }).filter { !ContentPolicy.isAdultRelease($0) }
            return await mark(merged, accounts: query.accounts, checkCache: check)
                .filter { passes($0, query.rules, hasDebrid: query.hasDebrid) }
        }
        let total = asks.count + (extensionQuery == nil ? 0 : extensions.count)
        var answered = 0
        var results: [Int: [StreamSource]] = [:]
        var firstError: Error?
        await withTaskGroup(of: (Int, Result<[StreamSource], Error>).self) { group in
            for (offset, ask) in asks.enumerated() {
                let (addon, account) = ask
                group.addTask {
                    let started = Date()
                    do {
                        let streams = try await withTimeout(seconds: 20) {
                            try await Addons.streams(from: addon, kind: kind, videoID: videoID, account: account, cachedOnly: cachedOnly)
                        }
                        await onTiming?(SourceTiming(source: addon.name, seconds: Date().timeIntervalSince(started), answered: true))
                        return (offset, .success(streams))
                    } catch {
                        await onTiming?(SourceTiming(source: addon.name, seconds: Date().timeIntervalSince(started), answered: false))
                        return (offset, .failure(error))
                    }
                }
            }
            if let extensionQuery {
                let first = asks.count
                for (offset, item) in extensions.enumerated() {
                    group.addTask {
                        let started = Date()
                        do {
                            // No time limit here: a slow extension (SeaDex often takes over 12 seconds)
                            // is waited for, while the others' results show as they come in.
                            let streams = try await searchExtension(item, extensionQuery)
                            await onTiming?(SourceTiming(source: item.name, seconds: Date().timeIntervalSince(started), answered: true))
                            return (first + offset, .success(streams))
                        } catch {
                            await onTiming?(SourceTiming(source: item.name, seconds: Date().timeIntervalSince(started), answered: false))
                            return (first + offset, .failure(error))
                        }
                    }
                }
            }
            for await (slot, result) in group {
                answered += 1
                switch result {
                case let .success(streams):
                    results[slot] = streams
                    // The list so far, while others are still searching.
                    if let onUpdate, answered < total, !streams.isEmpty { await onUpdate(await finish(results)) }
                case let .failure(error): if firstError == nil { firstError = error }
                }
            }
        }
        if results.isEmpty, let firstError { throw firstError }
        return await finish(results)
    }

    /// The services' cache answers for one search, so a list put together several times asks about
    /// each torrent only once.
    actor CacheAnswers {
        private let checkCache: CacheCheck
        private var asked: [String: Set<String>] = [:]
        private var found: [String: Set<String>] = [:]
        init(_ checkCache: @escaping CacheCheck) { self.checkCache = checkCache }

        func check(_ hashes: [String], account: DebridLink) async throws -> Set<String> {
            let key = account.fingerprint
            let fresh = hashes.filter { !(asked[key]?.contains($0) ?? false) }
            if !fresh.isEmpty {
                asked[key, default: []].formUnion(fresh)
                do {
                    found[key, default: []].formUnion(try await checkCache(fresh, account))
                } catch {
                    asked[key]?.subtract(fresh)
                    throw error
                }
            }
            return (found[key] ?? []).intersection(hashes)
        }
    }

    /// Asks TorBox and Premiumize which of the torrents they have, and marks those cached, along
    /// with torrents Real-Debrid or AllDebrid had ready before (see `ReadyMemory`). Other torrents no
    /// account can be asked about are marked unchecked when one of those two could still have them.
    static func mark(_ sources: [StreamSource], accounts: [DebridLink], remembered: [String: Set<DebridService>] = ReadyMemory.snapshot(),
                     checkCache: @escaping CacheCheck) async -> [StreamSource] {
        let set = accounts.filter(\.isSet)
        let hashes = Array(Set(sources.compactMap(\.infoHash)))
        guard !set.isEmpty, !hashes.isEmpty else { return sources }
        var answers: [(DebridService, Set<String>)] = []
        await withTaskGroup(of: (DebridService, Set<String>).self) { group in
            for account in set where account.service.canCheckCache {
                group.addTask { (account.service, (try? await checkCache(hashes, account)) ?? []) }
            }
            for await answer in group { answers.append(answer) }
        }
        let blind = set.contains { $0.service.canFetch && !$0.service.canCheckCache }
        // Services that can't be asked: what they had ready before, as seen on this device.
        let blindServices = Set(set.filter { $0.service.canFetch && !$0.service.canCheckCache }.map(\.service))
        return sources.map { source in
            guard let hash = source.infoHash else { return source }
            var marked = source
            let asked = set.map(\.service).filter { service in answers.contains { $0.0 == service && $0.1.contains(hash) } }
            let seen = (remembered[hash] ?? []).filter { blindServices.contains($0) && !asked.contains($0) }
            let on = asked + seen.sorted { $0.rawValue < $1.rawValue }
            if !on.isEmpty {
                marked.readyOn = on
                if source.isBareTorrent { marked.cached = true }
            } else if source.isBareTorrent && blind {
                marked.notChecked = true
            }
            return marked
        }
    }

    /// Reel's rules, applied the same way to every addon's results.
    static func passes(_ source: StreamSource, _ rules: SourceRules, hasDebrid: Bool) -> Bool {
        let excluded = Set(rules.excludedQualities)
        switch source.quality {
        case "4K": if excluded.contains("4k") { return false }
        case "1080p", "720p", "480p": if excluded.contains(source.quality) { return false }
        case "CAM": if excluded.contains("cam") || excluded.contains("scr") { return false }
        case "Other": if excluded.contains("unknown") { return false }
        default: break
        }
        if excluded.contains("dolbyvision") && source.hasDolbyVision { return false }
        if excluded.contains("hdrall") && source.hasHDR { return false }
        if excluded.contains("threed") && source.tags.contains("3D") { return false }
        // Per episode: a season pack isn't too big because its episodes add up. A pack that doesn't
        // say how many it holds can't be judged, so it stays.
        if rules.maxSizeGB > 0, let bytes = source.episodeBytes, bytes > Double(rules.maxSizeGB) * 1_073_741_824 { return false }
        // Unchecked torrents stay: whether they're ready is found out when one is played.
        if rules.cachedOnly && hasDebrid && !source.isCached && !source.unchecked { return false }
        if rules.minSeeders > 0, !source.isCached, let seeders = source.seeders, seeders < rules.minSeeders { return false }
        return true
    }

    /// Keeps the first copy of each file (addons in the order they were added),
    /// but a cached copy from a later addon replaces an uncached one.
    static func merge(_ lists: [[StreamSource]]) -> [StreamSource] {
        var order: [String] = []
        var byKey: [String: StreamSource] = [:]
        for list in lists {
            for source in list {
                let key = source.fileKey
                if let existing = byKey[key] {
                    if !existing.isCached && source.isCached && source.isPlayable { byKey[key] = source }
                } else {
                    byKey[key] = source
                    order.append(key)
                }
            }
        }
        return order.compactMap { byKey[$0] }
    }
}

struct TimeoutError: LocalizedError {
    var errorDescription: String? { "The addon took too long to answer." }
}

func withTimeout<T: Sendable>(seconds: Double, _ work: @escaping @Sendable () async throws -> T) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask { try await work() }
        group.addTask {
            try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            throw TimeoutError()
        }
        guard let first = try await group.next() else { throw TimeoutError() }
        group.cancelAll()
        return first
    }
}

// MARK: - Patterns

/// The release-name patterns, compiled once: parsing a search runs them hundreds of times.
enum Pattern {
    static let videoExtensionAtEnd = make(#"\.(mkv|mp4|avi|m4v|ts|webm)$"#)
    static let videoExtension = make(#"\.(mkv|mp4|avi|m4v|ts|m2ts|webm)\b"#)
    static let releaseGroup = make(#"-([A-Za-z0-9]{2,20})(?:\[[^\]]*\])?$"#, caseInsensitive: false)
    static let size = make(#"💾\s*([\d.,]+\s*[KMGT]?B)"#)
    static let seeders = make(#"👤\s*(\d+)"#)
    static let providerGear = make(#"⚙️\s*([^💾👤🔎]+)"#)
    static let providerSearch = make(#"🔎\s*([^💾👤⚙️]+)"#)
    static let uhd = make(#"\b(2160p|4k|uhd)\b"#)
    static let cam = make(#"\b(cam|camrip|hdcam|ts|hdts|tsrip|telesync)\b"#)
    static let dolbyVision = make(#"\b(dv|dovi|dolby[ .]?vision)\b"#)
    static let hdr10Plus = make(#"hdr10(\+|plus)"#)
    static let hdr = make(#"\bhdr(10)?\b"#)
    static let hlg = make(#"\bhlg\b"#)
    static let remux = make(#"\bremux\b"#)
    static let hevc = make(#"\b(x265|hevc|h\.?265)\b"#)
    static let av1 = make(#"\bav1\b"#)
    static let infoHash = make(#"^[0-9a-f]{40}$"#)
    static let threeD = make(#"\b(3d|h-?sbs|half[ .-]?sbs|h-?ou|half[ .-]?ou)\b"#)

    static func make(_ pattern: String, caseInsensitive: Bool = true) -> NSRegularExpression {
        // The patterns are constants; a typo is a programming error caught by the tests.
        try! NSRegularExpression(pattern: pattern, options: caseInsensitive ? [.caseInsensitive] : [])
    }
}

extension NSRegularExpression {
    func matches(_ text: String) -> Bool {
        firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    /// The first capture group of the first match.
    func firstGroup(in text: String) -> String? {
        guard let match = firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              match.numberOfRanges > 1, let range = Range(match.range(at: 1), in: text) else { return nil }
        return String(text[range])
    }

    func replacing(in text: String, with template: String) -> String {
        stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: template)
    }
}

/// Runs async work and captures its outcome, so two requests can run side by side and each
/// failure be looked at on its own.
func asyncResult<T>(_ work: () async throws -> T) async -> Result<T, Error> {
    do { return .success(try await work()) } catch { return .failure(error) }
}
