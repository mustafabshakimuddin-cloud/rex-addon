import Foundation

/// A value an extension's setting holds: text, a number or a switch.
enum ExtensionValue: Codable, Hashable, Sendable {
    case text(String)
    case number(Double)
    case flag(Bool)

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let flag = try? container.decode(Bool.self) { self = .flag(flag) }
        else if let number = try? container.decode(Double.self) { self = .number(number) }
        else { self = .text(try container.decode(String.self)) }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case let .text(text): try container.encode(text)
        case let .number(number): try container.encode(number)
        case let .flag(flag): try container.encode(flag)
        }
    }

    /// Read from a manifest's loose JSON.
    init?(json: Any?) {
        switch json {
        case let number as NSNumber:
            // JSON's true and false arrive as numbers too; only these two are switches.
            self = CFGetTypeID(number) == CFBooleanGetTypeID() ? .flag(number.boolValue) : .number(number.doubleValue)
        case let flag as Bool: self = .flag(flag)
        case let text as String: self = .text(text)
        default: return nil
        }
    }

    var jsonObject: Any {
        switch self {
        case let .text(text): return text
        case let .number(number): return number
        case let .flag(flag): return flag
        }
    }

    var text: String {
        switch self {
        case let .text(text): return text
        case let .number(number): return number.rounded() == number ? String(Int(number)) : String(number)
        case let .flag(flag): return flag ? "true" : "false"
        }
    }
}

/// One setting an extension declares in its manifest, shown on its settings page.
struct ExtensionOption: Codable, Hashable, Sendable, Identifiable {
    enum Kind: String, Codable, Sendable { case string, number, boolean, select }
    var key: String
    var kind: Kind
    var label: String
    var choices: [String] = []
    var defaultValue: ExtensionValue?
    var id: String { key }
}

/// A source extension: a small script, installed from a list you add, that searches for releases
/// and answers with torrent hashes. Reel never downloads or shares the torrents themselves: each
/// hash goes to your debrid service, which gives back a link to play. Without a debrid service
/// that can fetch, extensions are never asked.
struct SourceExtension: Codable, Hashable, Identifiable, Sendable {
    var id: String
    var name: String
    var version: String
    var summary: String?
    var deprecated = false
    /// How well its results match the episode asked for, as the extension rates itself: low, medium or high.
    var accuracy: String?
    var icon: URL?
    /// sub, dub or both.
    var media: String?
    var languages: [String] = []
    var code: URL
    /// Where a newer manifest for this extension is published, when it names one.
    var update: URL?
    var homepage: URL?
    var options: [ExtensionOption] = []
    /// The list it was installed from.
    var source: URL
    var enabled = true
    var settings: [String: ExtensionValue] = [:]

    /// The value each option has: yours where you set one, else the extension's default.
    var effectiveSettings: [String: ExtensionValue] {
        var values: [String: ExtensionValue] = [:]
        for option in options { if let value = settings[option.key] ?? option.defaultValue { values[option.key] = value } }
        return values
    }

    /// Imported from a file on this device rather than from a list: there's nowhere to check for updates.
    var isFromFile: Bool { code.scheme == ExtensionManifest.fileScheme }

    var languageFlags: String {
        languages.compactMap(ExtensionManifest.flag).joined(separator: " ")
    }
}

/// A list of extensions you added by its address: the manifest that lists them.
struct ExtensionRepository: Codable, Hashable, Identifiable, Sendable {
    var url: URL
    var added = Date()
    var lastChecked: Date?
    var id: String { url.absoluteString }
}

enum ExtensionError: LocalizedError, Equatable {
    case invalidAddress
    case notAList
    case noTorrentExtensions
    case codeTooLarge
    case codeMissing
    case notAScript
    case loadFailed(String)
    case searchFailed(String)
    case timedOut

    var errorDescription: String? {
        switch self {
        case .invalidAddress: return "That isn't a web address. Paste the full link to a manifest.json."
        case .notAList: return "That address doesn't answer with an extension list."
        case .noTorrentExtensions: return "The list has no torrent extensions. Reel only runs extensions that find torrents for your debrid service."
        case .codeTooLarge: return "The extension's script is too large to run."
        case .codeMissing: return "The extension's script isn't on this device. Check for updates to download it again, or import its file again."
        case .notAScript: return "That file isn't an extension's script. Choose the extension's .js file; a list (manifest.json) is added by its web address."
        case let .loadFailed(message): return "The extension didn't start: \(message)"
        case let .searchFailed(message): return "The extension's search failed: \(message)"
        case .timedOut: return "The extension took too long to answer."
        }
    }
}

/// Reads extension lists: a JSON array of extensions (or one extension on its own), each naming
/// the script it runs. Only torrent extensions are kept.
enum ExtensionManifest {
    static let maxManifestBytes = 2 * 1_048_576
    static let maxCodeBytes = 5 * 1_048_576
    /// Marks the script address of an extension imported from a file.
    static let fileScheme = "reel-file"

    static func address(_ text: String) throws -> URL {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed), let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http", url.host?.isEmpty == false else { throw ExtensionError.invalidAddress }
        return url
    }

    static func parse(_ data: Data, from source: URL) throws -> [SourceExtension] {
        guard let root = try? JSONSerialization.jsonObject(with: data) else { throw ExtensionError.notAList }
        let objects: [[String: Any]]
        if let list = root as? [[String: Any]] { objects = list }
        else if let one = root as? [String: Any] {
            objects = (one["extensions"] as? [[String: Any]]) ?? [one]
        } else { throw ExtensionError.notAList }
        let all = objects.compactMap { extensionEntry($0, from: source) }
        guard !objects.isEmpty, objects.contains(where: { $0["code"] != nil }) else { throw ExtensionError.notAList }
        guard !all.isEmpty else { throw ExtensionError.noTorrentExtensions }
        var seen = Set<String>()
        return all.filter { seen.insert($0.id).inserted }
    }

    static func extensionEntry(_ json: [String: Any], from source: URL) -> SourceExtension? {
        let type = (json["type"] as? String)?.lowercased() ?? "torrent"
        guard type == "torrent",
              let id = JSONValue.string(json["id"])?.trimmingCharacters(in: .whitespaces), !id.isEmpty,
              let code = link(json["code"], relativeTo: source) else { return nil }
        let name = JSONValue.string(json["name"]).flatMap { $0.isEmpty ? nil : $0 } ?? id
        let accuracy = (json["accuracy"] as? String)?.lowercased()
        return SourceExtension(
            id: id,
            name: name,
            version: JSONValue.string(json["version"]) ?? "0",
            summary: json["description"] as? String,
            deprecated: json["deprecated"] as? Bool ?? false,
            accuracy: ["low", "medium", "high"].contains(accuracy ?? "") ? accuracy : nil,
            icon: link(json["icon"], relativeTo: source),
            media: (json["media"] as? String)?.lowercased(),
            languages: (json["languages"] as? [String]) ?? [],
            code: code,
            update: link(json["update"], relativeTo: source),
            homepage: link(json["url"], relativeTo: source),
            options: options(json["options"]),
            source: source
        )
    }

    static func options(_ json: Any?) -> [ExtensionOption] {
        guard let map = json as? [String: Any] else { return [] }
        return map.keys.sorted().compactMap { key in
            guard let entry = map[key] as? [String: Any] else { return nil }
            let kind = ExtensionOption.Kind(rawValue: (entry["type"] as? String)?.lowercased() ?? "") ?? .string
            let choices = ((entry["values"] as? [Any]) ?? []).compactMap { ExtensionValue(json: $0)?.text }
            return ExtensionOption(key: key, kind: kind == .select && choices.isEmpty ? .string : kind,
                                   label: (entry["description"] as? String) ?? key,
                                   choices: choices, defaultValue: ExtensionValue(json: entry["default"]))
        }
    }

    /// An http(s) address, read relative to the list's own address when it is relative.
    static func link(_ value: Any?, relativeTo base: URL) -> URL? {
        guard let text = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty,
              let url = URL(string: text, relativeTo: base)?.absoluteURL,
              let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http" else { return nil }
        return url
    }

    /// Whether `candidate` is a newer version than `current`, comparing numbers part by part.
    static func isNewer(_ candidate: String, than current: String) -> Bool {
        func parts(_ version: String) -> [Int] {
            version.split(whereSeparator: { !$0.isNumber }).map { Int($0) ?? 0 }
        }
        let new = parts(candidate), old = parts(current)
        for index in 0..<max(new.count, old.count) {
            let lhs = index < new.count ? new[index] : 0
            let rhs = index < old.count ? old[index] : 0
            if lhs != rhs { return lhs > rhs }
        }
        return false
    }

    /// A flag for a language or country code ("en", "ja", "pt-BR"), or nil when there is none to show.
    static func flag(_ code: String) -> String? {
        let lower = code.lowercased()
        let regions = ["en": "GB", "ja": "JP", "zh": "CN", "ko": "KR", "es": "ES", "pt": "PT", "fr": "FR", "de": "DE",
                       "it": "IT", "ru": "RU", "ar": "SA", "hi": "IN", "pl": "PL", "tr": "TR", "vi": "VN", "th": "TH",
                       "id": "ID", "nl": "NL", "sv": "SE", "uk": "UA", "cs": "CZ", "hu": "HU", "ro": "RO", "he": "IL",
                       "el": "GR", "fi": "FI", "da": "DK", "no": "NO", "ms": "MY"]
        let parts = lower.split(separator: "-")
        var region: String?
        if parts.count > 1 { region = parts[1].uppercased() }
        else if let known = regions[String(parts.first ?? "")] { region = known }
        else if lower.count == 2 { region = lower.uppercased() }
        guard let region, region.count == 2, region.allSatisfy({ $0.isASCII && $0.isLetter }) else { return nil }
        return String(region.unicodeScalars.compactMap { UnicodeScalar(127_397 + $0.value) }.map(Character.init))
    }
}

/// The extensions' scripts, kept as files on this device. A script is downloaded once when an
/// extension is installed or updated, and run from here.
enum ExtensionStore {
    static let folder: URL = {
        let folder = JSONFile.folder.appendingPathComponent("Extensions", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }()

    static func file(for id: String, in folder: URL = folder) -> URL {
        let safe = String(id.unicodeScalars.map { CharacterSet.alphanumerics.contains($0) || $0 == "-" || $0 == "_" ? Character($0) : "_" })
        return folder.appendingPathComponent("\(safe.prefix(80))-\(abs(id.hashValueStable)).js")
    }

    static func code(for id: String, in folder: URL = folder) throws -> String {
        guard let data = try? Data(contentsOf: file(for: id, in: folder)), let text = String(data: data, encoding: .utf8) else {
            throw ExtensionError.codeMissing
        }
        return text
    }

    static func save(_ code: Data, for id: String, in folder: URL = folder) throws {
        guard code.count <= ExtensionManifest.maxCodeBytes else { throw ExtensionError.codeTooLarge }
        try code.write(to: file(for: id, in: folder), options: .atomic)
    }

    static func remove(_ id: String, in folder: URL = folder) {
        try? FileManager.default.removeItem(at: file(for: id, in: folder))
    }
}

extension String {
    /// A hash that stays the same across launches (Swift's own is seeded per launch).
    var hashValueStable: Int {
        var hash: UInt64 = 5381
        for byte in utf8 { hash = (hash &* 33) ^ UInt64(byte) }
        return Int(truncatingIfNeeded: hash & 0x7FFF_FFFF_FFFF)
    }
}

/// Installs, updates and removes extensions. Downloads go through a plain session that sends no
/// cookies; nothing about your accounts is ever sent.
enum ExtensionInstaller {
    typealias Loader = @Sendable (URL) async throws -> Data

    static let defaultLoader: Loader = { url in
        let (data, response) = try await ExtensionNetwork.session.data(from: url)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw HTTPError.status(http.statusCode, url)
        }
        return data
    }

    /// The extensions a list offers, with each one's script downloaded and saved.
    static func install(from text: String, loader: Loader = defaultLoader, folder: URL = ExtensionStore.folder) async throws -> [SourceExtension] {
        let url = try ExtensionManifest.address(text)
        let data = try await loader(url)
        guard data.count <= ExtensionManifest.maxManifestBytes else { throw ExtensionError.notAList }
        let found = try ExtensionManifest.parse(data, from: url)
        var installed: [SourceExtension] = []
        var firstError: Error?
        for item in found {
            do {
                try ExtensionStore.save(try await loader(item.code), for: item.id, in: folder)
                installed.append(item)
            } catch {
                if firstError == nil { firstError = error }
            }
        }
        if installed.isEmpty, let firstError { throw firstError }
        return installed
    }

    /// An extension from a script file you chose, saved like a downloaded one. Its id comes from the
    /// file's name, so importing a file of the same name again replaces it. It runs under the same
    /// limits as any other extension.
    static func importFile(_ data: Data, named fileName: String, folder: URL = ExtensionStore.folder) throws -> SourceExtension {
        guard data.count <= ExtensionManifest.maxCodeBytes else { throw ExtensionError.codeTooLarge }
        guard let code = String(data: data, encoding: .utf8) else { throw ExtensionError.notAScript }
        let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)
        // A list is JSON; it names scripts on the web, so it's added by its address instead.
        if trimmed.hasPrefix("{") || trimmed.hasPrefix("[") || fileName.lowercased().hasSuffix(".json") { throw ExtensionError.notAScript }
        let prepared = try ExtensionRunner.prepare(code)
        guard prepared.contains("__reelExtension") else { throw ExtensionError.notAScript }
        let base = ((fileName as NSString).lastPathComponent as NSString).deletingPathExtension.trimmingCharacters(in: .whitespaces)
        let slug = String(base.lowercased().unicodeScalars.map { CharacterSet.alphanumerics.contains($0) && $0.isASCII ? Character($0) : "-" })
            .split(separator: "-").joined(separator: "-")
        // Letters that don't fit an id (日本語, é) still tell files apart: a short mark of the
        // whole name follows, so two such files don't replace each other.
        let lost = base.lowercased().unicodeScalars.contains { CharacterSet.alphanumerics.contains($0) && !$0.isASCII }
        let mark = lost ? String(format: "%08x", base.hashValueStable & 0xFFFF_FFFF) : nil
        let stem = String((slug.isEmpty ? "extension" : slug).prefix(mark == nil ? 60 : 51))
        let name = mark.map { "\(stem)-\($0)" } ?? stem
        let id = "file.\(name)"
        let digest = String(format: "%08x", code.hashValueStable & 0xFFFF_FFFF)
        try ExtensionStore.save(data, for: id, in: folder)
        return SourceExtension(
            id: id,
            name: base.isEmpty ? "Extension" : base,
            version: digest,
            summary: "Imported from a file on this device.",
            code: URL(string: "\(ExtensionManifest.fileScheme):///\(name).js#\(digest)")!,
            source: URL(string: "\(ExtensionManifest.fileScheme):///")!
        )
    }

    /// The installed list with newer versions from each extension's own list put in, keeping
    /// whether each is on and its settings. Returns how many were updated.
    static func update(_ installed: [SourceExtension], loader: Loader = defaultLoader,
                       folder: URL = ExtensionStore.folder) async -> (extensions: [SourceExtension], updated: Int, failed: Int) {
        var lists: [URL: [SourceExtension]] = [:]
        var result = installed
        var updated = 0
        var failed = 0
        // One imported from a file has no list to check: it changes only when you import it again.
        for (index, current) in installed.enumerated() where !current.isFromFile {
            let listURL = current.update ?? current.source
            if lists[listURL] == nil {
                lists[listURL] = (try? await loader(listURL)).flatMap { try? ExtensionManifest.parse($0, from: listURL) } ?? []
            }
            guard let fresh = lists[listURL]?.first(where: { $0.id == current.id }) else {
                if lists[listURL]?.isEmpty ?? true { failed += 1 }
                continue
            }
            let missing = (try? ExtensionStore.code(for: current.id, in: folder)) == nil
            guard missing || ExtensionManifest.isNewer(fresh.version, than: current.version) else { continue }
            do {
                try ExtensionStore.save(try await loader(fresh.code), for: fresh.id, in: folder)
                var replaced = fresh
                replaced.source = current.source
                replaced.enabled = current.enabled
                replaced.settings = current.settings.filter { key, _ in fresh.options.contains { $0.key == key } }
                result[index] = replaced
                updated += 1
            } catch {
                failed += 1
            }
        }
        return (result, updated, failed)
    }
}

/// What an extension is asked: the title, the episode, and its ids in the anime catalogues.
/// Extensions only run for anime that has an AniList id.
struct ExtensionQuery: Sendable, Equatable {
    enum Method: String, Sendable { case single, batch, movie }
    var anilistID: Int
    var malID: Int?
    var kitsuID: Int?
    var anidbID: Int?
    var tvdbID: Int?
    var imdbID: String?
    var titles: [String]
    var episode: Int?
    var episodeCount: Int?
    var format: String?
    var status: String?
    var resolution = "1080"
    var methods: [Method]

    static func make(_ target: PlaybackTarget, index: AnimeMappingIndex? = AnimeMappingStore.current) -> ExtensionQuery? {
        let item = target.item
        var anilist = AnimeCatalog.anilistID(item)
        var number = target.episode?.number
        var mapping: AnimeMappingEntry?
        // A Cinemeta title numbers episodes by IMDb season; extensions want AniList's own numbering.
        if item.id.hasPrefix("tt"), let episode = target.episode,
           let found = index?.entry(imdbID: item.id, season: episode.season, episode: episode.number) {
            mapping = found.entry
            anilist = found.entry.anilistID ?? anilist
            number = found.episode
        }
        guard let anilist else { return nil }
        mapping = mapping ?? index?.anilist(anilist)
        let anime = item.anime
        let sameEntry = anime?.anilistID == nil || anime?.anilistID == anilist
        let titles = ((sameEntry ? [anime?.titleRomaji, anime?.titleEnglish, anime?.titleNative] : []) + [item.name])
            .compactMap { $0?.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        var seen = Set<String>()
        let format = sameEntry ? anime?.format : mapping?.type
        let isFilm = format?.uppercased() == "MOVIE" || (item.kind == .movie && target.episode == nil)
        let episodes = sameEntry ? anime?.episodes : nil
        var methods: [Method] = isFilm ? [.movie] : [.single]
        if !isFilm, sameEntry, anime?.status?.uppercased() == "FINISHED", (episodes ?? 0) > 1 { methods.append(.batch) }
        return ExtensionQuery(
            anilistID: anilist,
            malID: sameEntry ? anime?.malID ?? mapping?.malID : mapping?.malID,
            kitsuID: sameEntry ? anime?.kitsuID ?? mapping?.kitsuID : mapping?.kitsuID,
            anidbID: mapping?.anidbID,
            tvdbID: mapping?.tvdbID,
            imdbID: (sameEntry ? anime?.imdbID : nil) ?? mapping?.imdbIDs.first ?? (item.id.hasPrefix("tt") ? item.id : nil),
            titles: titles.filter { seen.insert($0.lowercased()).inserted },
            episode: isFilm ? nil : (number ?? 1),
            episodeCount: episodes,
            format: format,
            status: sameEntry ? anime?.status : nil,
            methods: methods
        )
    }

    /// The query as an extension reads it.
    var jsonObject: [String: Any] {
        var media: [String: Any] = [
            "id": anilistID,
            "title": ["romaji": titles.first ?? "", "english": titles.dropFirst().first ?? titles.first ?? "", "userPreferred": titles.first ?? ""],
            "synonyms": Array(titles.dropFirst())
        ]
        if let malID { media["idMal"] = malID }
        if let episodeCount { media["episodes"] = episodeCount }
        if let format { media["format"] = format }
        if let status { media["status"] = status }
        var query: [String: Any] = [
            "anilistId": anilistID,
            "media": media,
            "titles": titles,
            "resolution": resolution,
            "exclusions": [String]()
        ]
        if let anidbID { query["anidbAid"] = anidbID }
        if let tvdbID { query["tvdbId"] = tvdbID }
        if let imdbID { query["imdbId"] = imdbID }
        if let episode {
            query["episode"] = episode
            query["absoluteEpisodeNumber"] = episode
        }
        if let episodeCount { query["episodeCount"] = episodeCount }
        return query
    }
}

/// Turns what an extension answers into releases. A result without a torrent hash is left out:
/// the hash is all Reel hands to the debrid service.
enum ExtensionResults {
    static func sources(_ json: Any, from item: SourceExtension) -> [StreamSource] {
        guard let list = json as? [Any] else { return [] }
        var seen = Set<String>()
        return list.compactMap { $0 as? [String: Any] }.compactMap { result -> StreamSource? in
            guard let hash = infoHash(result), seen.insert(hash).inserted else { return nil }
            let title = (JSONValue.string(result["title"]) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let release = title.isEmpty ? hash : title
            let bytes = (result["size"] as? NSNumber)?.doubleValue ?? Double(JSONValue.string(result["size"]) ?? "") ?? 0
            var tags = StremioStreams.RawStream.tags(nameLines: [], haystack: release)
            // "best": the index's own pick (SeaDex's best release); "batch", or more than one
            // episode counted, a pack.
            let type = (result["type"] as? String)?.lowercased()
            let episodes = JSONValue.int(result["episodes"])
            if type == "best" { tags.append("Best") }
            if type == "batch" || (episodes ?? 0) > 1 { tags.append("Batch") }
            return StreamSource(
                id: "ext:\(item.id):\(hash)",
                addon: item.name,
                addonHost: nil,
                quality: StremioStreams.RawStream.quality(nameLines: [], haystack: release),
                tags: tags,
                release: release,
                file: nil,
                size: bytes > 0 ? ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file) : nil,
                sizeBytes: bytes,
                seeders: JSONValue.int(result["seeders"]),
                provider: nil,
                languages: item.languageFlags.isEmpty ? nil : item.languageFlags,
                debridTag: nil,
                cached: false,
                url: nil,
                infoHash: hash,
                fileIndex: nil,
                bingeGroup: nil,
                episodeCount: (episodes ?? 0) > 1 ? episodes : nil
            )
        }
    }

    /// The 40-character hex hash, from the result's hash, a magnet link or a bare hash link.
    static func infoHash(_ result: [String: Any]) -> String? {
        for candidate in [JSONValue.string(result["hash"]), JSONValue.string(result["link"])].compactMap({ $0 }) {
            if let hash = normalized(candidate) { return hash }
            if let range = candidate.range(of: "urn:btih:", options: .caseInsensitive) {
                let rest = candidate[range.upperBound...].prefix { $0.isLetter || $0.isNumber }
                if let hash = normalized(String(rest)) { return hash }
            }
        }
        return nil
    }

    /// A hex hash as is, or a base32 one converted.
    static func normalized(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.count == 40, trimmed.allSatisfy(\.isHexDigit) { return trimmed.lowercased() }
        guard trimmed.count == 32 else { return nil }
        let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ234567")
        var bits = 0, value = 0
        var bytes: [UInt8] = []
        for character in trimmed.uppercased() {
            guard let index = alphabet.firstIndex(of: character) else { return nil }
            value = (value << 5) | index
            bits += 5
            if bits >= 8 {
                bytes.append(UInt8((value >> (bits - 8)) & 0xFF))
                bits -= 8
            }
        }
        guard bytes.count == 20 else { return nil }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }
}
