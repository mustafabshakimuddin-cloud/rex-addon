import Foundation

enum DebridService: String, CaseIterable, Identifiable, Codable {
    case none, realdebrid, alldebrid, premiumize, torbox, debridlink, easydebrid, offcloud, putio

    var id: String { rawValue }

    var name: String {
        switch self {
        case .none: return "None"
        case .realdebrid: return "Real-Debrid"
        case .alldebrid: return "AllDebrid"
        case .premiumize: return "Premiumize"
        case .torbox: return "TorBox"
        case .debridlink: return "Debrid-Link"
        case .easydebrid: return "EasyDebrid"
        case .offcloud: return "Offcloud"
        case .putio: return "Put.io"
        }
    }

    /// The account page, to renew a plan.
    var accountPage: URL? {
        switch self {
        case .none: return nil
        case .realdebrid: return URL(string: "https://real-debrid.com/premium")
        case .alldebrid: return URL(string: "https://alldebrid.com/offer/")
        case .premiumize: return URL(string: "https://www.premiumize.me/premium")
        case .torbox: return URL(string: "https://torbox.app/pricing")
        case .debridlink: return URL(string: "https://debrid-link.com/premium")
        default: return keyPage
        }
    }

    /// Where the user finds their API key.
    var keyPage: URL? {
        switch self {
        case .none: return nil
        case .realdebrid: return URL(string: "https://real-debrid.com/apitoken")
        case .alldebrid: return URL(string: "https://alldebrid.com/apikeys")
        case .premiumize: return URL(string: "https://www.premiumize.me/account")
        case .torbox: return URL(string: "https://torbox.app/settings")
        case .debridlink: return URL(string: "https://debrid-link.com/webapp/apikey")
        case .easydebrid: return URL(string: "https://paradise-cloud.com/products/easydebrid")
        case .offcloud: return URL(string: "https://offcloud.com/#/account")
        case .putio: return URL(string: "https://app.put.io/oauth")
        }
    }
}

extension DebridService {
    /// Reel adds releases to the account and watches them download itself.
    var canFetch: Bool { [.realdebrid, .torbox, .alldebrid, .premiumize].contains(self) }
    /// The service answers whether it has a release cached; Real-Debrid and AllDebrid no longer do.
    var canCheckCache: Bool { self == .torbox || self == .premiumize }
}

/// One debrid account: the service and the API key you made for it there.
struct DebridLink: Equatable, Hashable, Codable {
    var service: DebridService
    var key: String = ""
    var isSet: Bool { service != .none && !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    /// Identifies the account in memory caches without holding the key. Never stored.
    var fingerprint: String { "\(service.rawValue):\(key.trimmingCharacters(in: .whitespacesAndNewlines).hashValue)" }
}

/// Reel's own rules for which releases are listed, applied to every addon's results alike. Addons
/// have their own options on their configure pages; these work whichever addons you use.
struct SourceRules: Equatable {
    var excludedQualities: [String] = []
    var maxSizeGB: Int = 0
    /// Only releases a debrid service has ready to stream. Off: Reel fetches the others first.
    var cachedOnly = true
    /// Releases with fewer seeders are hidden (uncached releases only).
    var minSeeders: Int = 0

    static let qualityOptions = ["4k", "1080p", "720p", "480p", "scr", "cam", "unknown", "dolbyvision", "hdrall", "threed"]
}

enum StreamResolver {
    /// An addon's playback links (Torrentio's `/resolve/`, Comet's `/playback/`) make the debrid
    /// service prepare the file, then redirect to it. Follow that one redirect here so the player
    /// gets the final address, and turn the addons' "error videos" into readable errors instead of
    /// playing a clip that explains the failure. Only the headers are read: a link that turns out
    /// to be the file itself is cancelled before its body arrives.
    static func resolve(_ source: StreamSource) async throws -> URL {
        guard let url = source.url else { throw ResolveError.notCached }
        guard source.needsResolve else { return url }
        var request = URLRequest(url: url, timeoutInterval: 90)
        request.setValue(HTTP.userAgent, forHTTPHeaderField: "User-Agent")
        let (bytes, response) = try await HTTP.session.bytes(for: request, delegate: RedirectStopper.shared)
        bytes.task.cancel()
        guard let http = response as? HTTPURLResponse else { throw ResolveError.unexpected("no response") }
        if let location = http.value(forHTTPHeaderField: "Location"), let target = URL(string: location, relativeTo: url)?.absoluteURL {
            if let failure = ResolveError(errorVideo: target) { throw failure }
            return target
        }
        if (200..<300).contains(http.statusCode) { return url }
        throw ResolveError.unexpected("HTTP \(http.statusCode)")
    }
}

enum ResolveError: LocalizedError, Equatable {
    case accessDenied, downloading, infringement, tooBig, archive, notCached, limit, unexpected(String)

    init?(errorVideo url: URL) {
        // Addons that follow Torrentio's convention send an explanatory clip under /videos/.
        guard url.path.contains("/videos/") else { return nil }
        let name = url.deletingPathExtension().lastPathComponent
        let known = ["failed_", "downloading"].contains { name.hasPrefix($0) } || name.contains("limit")
        guard known else { return nil }
        switch true {
        case name.hasPrefix("failed_access"): self = .accessDenied
        case name.hasPrefix("downloading"): self = .downloading
        case name.hasPrefix("failed_infringement"): self = .infringement
        case name.hasPrefix("failed_too_big"): self = .tooBig
        case name.hasPrefix("failed_rar"): self = .archive
        case name.contains("limit"): self = .limit
        default: self = .unexpected(name.replacingOccurrences(of: "_", with: " "))
        }
    }

    var errorDescription: String? {
        switch self {
        case .accessDenied: return "Your debrid service refused the API key. Check it in Settings."
        case .downloading: return "This release isn't cached yet. Your debrid service is downloading it; try another source or come back later."
        case .infringement: return "Your debrid service removed this file. Try another source."
        case .tooBig: return "This file is too big for your debrid service. Try a smaller source."
        case .archive: return "This release is packed in an archive that can't be streamed. Try another source."
        case .notCached: return "This source needs a debrid service. Add one in Settings."
        case .limit: return "Your debrid service's limit was reached. Try again later."
        case let .unexpected(detail): return "Couldn't prepare this source (\(detail))."
        }
    }
}

extension DebridService {
    /// The service an addon's tag names: "RD+" and "[RD⚡]" are Real-Debrid, "TB+" TorBox, and so on.
    init?(tag: String?) {
        guard let tag else { return nil }
        switch String(tag.trimmingCharacters(in: .whitespaces).prefix { $0.isLetter }).uppercased() {
        case "RD": self = .realdebrid
        case "AD": self = .alldebrid
        case "PM": self = .premiumize
        case "TB": self = .torbox
        case "DL": self = .debridlink
        case "ED": self = .easydebrid
        case "OC": self = .offcloud
        case "PO", "PIO", "PUTIO": self = .putio
        default: return nil
        }
    }
}

/// Which torrents each debrid service had ready, as seen on this device: a release that played at
/// once, or that an addon marked ready and that then resolved. Real-Debrid and AllDebrid won't say
/// what they have, so this is how a bare torrent can still show as ready there. Kept for two weeks
/// (services drop files nobody plays), and forgotten as soon as a remembered one turns out not to be.
enum ReadyMemory {
    private static let key = "debrid.ready"
    private static let limit = 3000
    private static let lifetime: TimeInterval = 14 * 86_400
    nonisolated(unsafe) static var defaults = UserDefaults.standard
    private static let lock = NSLock()

    private static func load() -> [String: Double] { defaults.dictionary(forKey: key) as? [String: Double] ?? [:] }
    private static func save(_ map: [String: Double]) {
        defaults.set(Dictionary(uniqueKeysWithValues: map.sorted { $0.value > $1.value }.prefix(limit).map { ($0.key, $0.value) }), forKey: key)
    }
    private static func entry(_ hash: String, _ service: DebridService) -> String { "\(hash.lowercased())|\(service.rawValue)" }

    static func note(_ hash: String, service: DebridService) {
        lock.lock(); defer { lock.unlock() }
        var map = load()
        map[entry(hash, service)] = Date().timeIntervalSince1970
        save(map)
    }

    static func forget(_ hash: String, service: DebridService) {
        lock.lock(); defer { lock.unlock() }
        var map = load()
        if map.removeValue(forKey: entry(hash, service)) != nil { save(map) }
    }

    /// Every remembered torrent and the services that had it, read once for a whole search.
    static func snapshot() -> [String: Set<DebridService>] {
        lock.lock(); defer { lock.unlock() }
        let oldest = Date().timeIntervalSince1970 - lifetime
        var out: [String: Set<DebridService>] = [:]
        for (entry, at) in load() where at >= oldest {
            let parts = entry.split(separator: "|").map(String.init)
            guard parts.count == 2, let service = DebridService(rawValue: parts[1]) else { continue }
            out[parts[0], default: []].insert(service)
        }
        return out
    }
}

/// Releases you chose to have downloaded, as seen on this device: one you sent to a debrid
/// service with its button, or picked from the list when it wasn't ready yet. Once one is ready,
/// it goes ahead of the other ready releases. Kept two months.
enum ChosenReleases {
    private static let key = "debrid.chosen"
    private static let limit = 500
    private static let lifetime: TimeInterval = 60 * 86_400
    nonisolated(unsafe) static var defaults = UserDefaults.standard
    private static let lock = NSLock()

    static func note(_ hash: String, at: Date = Date()) {
        lock.lock(); defer { lock.unlock() }
        var map = defaults.dictionary(forKey: key) as? [String: Double] ?? [:]
        map[hash.lowercased()] = at.timeIntervalSince1970
        defaults.set(Dictionary(uniqueKeysWithValues: map.sorted { $0.value > $1.value }.prefix(limit).map { ($0.key, $0.value) }), forKey: key)
    }

    /// Every chosen torrent still remembered, read once for a whole ranking.
    static func snapshot(now: Date = Date()) -> Set<String> {
        lock.lock(); defer { lock.unlock() }
        let oldest = now.timeIntervalSince1970 - lifetime
        return Set((defaults.dictionary(forKey: key) as? [String: Double] ?? [:]).filter { $0.value >= oldest }.keys)
    }
}

/// Season packs you've played from, by torrent: the next episode of that show comes from the same
/// pack first, whichever way you start it, since the service already has it. Kept two months.
enum PlayedPacks {
    private static let key = "debrid.playedPacks"
    private static let limit = 300
    private static let lifetime: TimeInterval = 60 * 86_400
    nonisolated(unsafe) static var defaults = UserDefaults.standard
    private static let lock = NSLock()

    static func note(_ hash: String, at: Date = Date()) {
        lock.lock(); defer { lock.unlock() }
        var map = defaults.dictionary(forKey: key) as? [String: Double] ?? [:]
        map[hash.lowercased()] = at.timeIntervalSince1970
        defaults.set(Dictionary(uniqueKeysWithValues: map.sorted { $0.value > $1.value }.prefix(limit).map { ($0.key, $0.value) }), forKey: key)
    }

    static func snapshot(now: Date = Date()) -> Set<String> {
        lock.lock(); defer { lock.unlock() }
        let oldest = now.timeIntervalSince1970 - lifetime
        return Set((defaults.dictionary(forKey: key) as? [String: Double] ?? [:]).filter { $0.value >= oldest }.keys)
    }
}

/// Torrents a debrid account is still downloading for Reel, as seen on this device. An addon can
/// list such a torrent as ready (Torrentio's "RD+") the moment it's in the account, though nothing
/// plays until it's finished; while it downloads it shows as downloading, and playing it watches
/// that download. Kept a day at most, and cleared once it's ready, fails or is removed.
enum DownloadingMemory {
    private static let key = "debrid.downloading"
    private static let limit = 200
    private static let lifetime: TimeInterval = 86_400
    nonisolated(unsafe) static var defaults = UserDefaults.standard
    private static let lock = NSLock()

    private static func load() -> [String: Double] { defaults.dictionary(forKey: key) as? [String: Double] ?? [:] }
    private static func save(_ map: [String: Double]) {
        defaults.set(Dictionary(uniqueKeysWithValues: map.sorted { $0.value > $1.value }.prefix(limit).map { ($0.key, $0.value) }), forKey: key)
    }
    private static func entry(_ hash: String, _ service: DebridService) -> String { "\(hash.lowercased())|\(service.rawValue)" }

    static func note(_ hash: String, service: DebridService, at: Date = Date()) {
        lock.lock(); defer { lock.unlock() }
        var map = load()
        map[entry(hash, service)] = at.timeIntervalSince1970
        save(map)
    }

    static func clear(_ hash: String, service: DebridService) {
        lock.lock(); defer { lock.unlock() }
        var map = load()
        if map.removeValue(forKey: entry(hash, service)) != nil { save(map) }
    }

    /// Every torrent still downloading and the services downloading it.
    static func snapshot(now: Date = Date()) -> [String: Set<DebridService>] {
        lock.lock(); defer { lock.unlock() }
        let oldest = now.timeIntervalSince1970 - lifetime
        var out: [String: Set<DebridService>] = [:]
        for (entry, at) in load() where at >= oldest {
            let parts = entry.split(separator: "|").map(String.init)
            guard parts.count == 2, let service = DebridService(rawValue: parts[1]) else { continue }
            out[parts[0], default: []].insert(service)
        }
        return out
    }

    /// Releases still downloading on a service lose its "ready" mark there and say they're downloading.
    static func mark(_ sources: [StreamSource], downloading: [String: Set<DebridService>] = snapshot()) -> [StreamSource] {
        guard !downloading.isEmpty else { return sources }
        return sources.map { source in
            guard let hash = source.infoHash?.lowercased(), let services = downloading[hash], !services.isEmpty else { return source }
            var marked = source
            marked.downloadingOn = services.sorted { $0.rawValue < $1.rawValue }
            if let ready = marked.readyOn { marked.readyOn = ready.filter { !services.contains($0) } }
            // The addon's own "ready" for that service, or a bare torrent ready nowhere else now.
            let tagged = DebridService(tag: source.debridTag)
            if marked.cached && (tagged.map { services.contains($0) } ?? marked.cachedOn.isEmpty) { marked.cached = false }
            return marked
        }
    }
}

/// Releases a debrid service refused to serve, as seen on this device: Real-Debrid answers
/// "infringing file" for a torrent taken down after a copyright claim. Reel doesn't try to get
/// around that; it leaves the release out of lists for that service and moves on to the next one.
/// Kept for a month.
enum RefusedReleases {
    private static let key = "debrid.refused"
    private static let limit = 2000
    private static let lifetime: TimeInterval = 30 * 86_400
    nonisolated(unsafe) static var defaults = UserDefaults.standard
    private static let lock = NSLock()

    private static func load() -> [String: Double] { defaults.dictionary(forKey: key) as? [String: Double] ?? [:] }
    private static func entry(_ hash: String, _ service: DebridService) -> String { "\(hash.lowercased())|\(service.rawValue)" }

    static func note(_ hash: String, service: DebridService) {
        lock.lock(); defer { lock.unlock() }
        var map = load()
        map[entry(hash, service)] = Date().timeIntervalSince1970
        defaults.set(Dictionary(uniqueKeysWithValues: map.sorted { $0.value > $1.value }.prefix(limit).map { ($0.key, $0.value) }), forKey: key)
    }

    /// Every refused torrent and the services that refused it, read once for a whole list.
    static func snapshot() -> [String: Set<DebridService>] {
        lock.lock(); defer { lock.unlock() }
        let oldest = Date().timeIntervalSince1970 - lifetime
        var out: [String: Set<DebridService>] = [:]
        for (entry, at) in load() where at >= oldest {
            let parts = entry.split(separator: "|").map(String.init)
            guard parts.count == 2, let service = DebridService(rawValue: parts[1]) else { continue }
            out[parts[0], default: []].insert(service)
        }
        return out
    }

    /// The services that could play this source. A bare torrent goes to any account that can fetch;
    /// an addon's link names its own service.
    static func services(for source: StreamSource, fetchServices: [DebridService]) -> [DebridService] {
        if source.isBareTorrent { return fetchServices }
        return DebridService(tag: source.debridTag).map { [$0] } ?? []
    }

    /// Leaves out releases that every service able to play them has refused.
    static func filter(_ sources: [StreamSource], fetchServices: [DebridService], refused: [String: Set<DebridService>] = snapshot()) -> [StreamSource] {
        guard !refused.isEmpty else { return sources }
        return sources.filter { source in
            guard let hash = source.infoHash?.lowercased(), let gone = refused[hash] else { return true }
            let able = services(for: source, fetchServices: fetchServices)
            return able.isEmpty || !able.allSatisfy(gone.contains)
        }
    }
}

/// Apple's public sample stream: real footage in Dolby Vision (profile 5) and HDR10, with Dolby
/// Atmos, for checking how HDR looks in the player on this screen. Settings → Player plays it.
enum HDRTest {
    static let url = URL(string: "https://devstreaming-cdn.apple.com/videos/streaming/examples/adv_dv_atmos/main.m3u8")!
    static let title = "HDR test video"
}

private final class RedirectStopper: NSObject, URLSessionTaskDelegate {
    static let shared = RedirectStopper()
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
