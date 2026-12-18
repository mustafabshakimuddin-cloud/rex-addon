import Foundation

/// Real-Debrid's torrent API, for releases it hasn't cached yet. Real-Debrid hands out no link to a
/// torrent until the files it was asked for have finished downloading, so a release is added, its
/// one needed file selected, and its progress watched until it is ready.
protocol DebridTorrents: Sendable {
    func torrents() async throws -> [DebridTorrent]
    func addMagnet(_ hash: String) async throws -> String
    func info(_ id: String) async throws -> DebridTorrent
    func selectFiles(_ id: String, files: [Int]) async throws
    func delete(_ id: String) async throws
    func unrestrict(_ link: String) async throws -> URL
}

struct DebridTorrent: Sendable, Equatable {
    var id: String
    var hash: String
    var status: String
    /// 0–100.
    var progress: Double = 0
    /// Bytes a second.
    var speed: Int64?
    var seeders: Int?
    var files: [DebridFile] = []
    var links: [String] = []
}

/// A file in a torrent. `id` counts from 1 in the torrent's order; `handle` is what the service needs for its link.
struct DebridFile: Sendable, Equatable {
    var id: Int
    var path: String
    var bytes: Int64
    var selected: Bool
    var handle: String? = nil
}

struct DebridError: LocalizedError, Equatable {
    var message: String
    var code: Int?
    var errorDescription: String? { message }

    /// The account is the trouble, not the release: a refused key, a full account, a limit. The
    /// same release can still be tried on another account.
    /// Real-Debrid's "infringing file": the release was taken down after a copyright claim, and
    /// the service won't serve it on any account. Nothing to retry; the next release is tried.
    static let refusedCode = 35
    var isRefusedFile: Bool { code == Self.refusedCode || message.localizedCaseInsensitiveContains("infring") }

    var isAccountProblem: Bool {
        [401, 403, 429, 8, 9, 21, 34, 36].contains(code ?? 0) || message.localizedCaseInsensitiveContains("limit")
    }
}

struct RealDebridTorrents: DebridTorrents {
    nonisolated(unsafe) static var base = "https://api.real-debrid.com/rest/1.0"
    let key: String

    static func torrent(_ json: [String: Any]) -> DebridTorrent? {
        guard let id = JSONValue.string(json["id"]) else { return nil }
        let files = ((json["files"] as? [Any]) ?? []).compactMap { raw -> DebridFile? in
            guard let file = raw as? [String: Any], let fileID = JSONValue.int(file["id"]) else { return nil }
            let selected = JSONValue.int(file["selected"]) == 1 || (file["selected"] as? Bool) == true
            return DebridFile(id: fileID, path: (file["path"] as? String) ?? "", bytes: Int64(JSONValue.int(file["bytes"]) ?? 0), selected: selected)
        }
        return DebridTorrent(
            id: id,
            hash: ((json["hash"] as? String) ?? "").lowercased(),
            status: (json["status"] as? String) ?? "",
            progress: (json["progress"] as? Double) ?? Double(JSONValue.int(json["progress"]) ?? 0),
            speed: JSONValue.int(json["speed"]).map(Int64.init),
            seeders: JSONValue.int(json["seeders"]),
            files: files,
            links: ((json["links"] as? [Any]) ?? []).compactMap { $0 as? String }
        )
    }

    private func send(_ path: String, method: String = "GET", form: String? = nil) async throws -> Any? {
        guard let url = URL(string: Self.base + path) else { throw DebridError(message: "Real-Debrid's address isn't valid.") }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        if let form {
            request.httpBody = Data(form.utf8)
            request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        }
        let (data, response) = try await HTTP.session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let json = data.isEmpty ? nil : try? JSONSerialization.jsonObject(with: data)
        guard (200..<300).contains(status) else {
            let body = json as? [String: Any]
            let message = (body?["error"] as? String)?.replacingOccurrences(of: "_", with: " ") ?? "Real-Debrid answered \(status)."
            let code = JSONValue.int(body?["error_code"])
            if code == DebridError.refusedCode || message.localizedCaseInsensitiveContains("infring") {
                throw DebridError(message: "Real-Debrid won't serve this release: it was taken down after a copyright claim.", code: DebridError.refusedCode)
            }
            throw DebridError(message: status == 401 || status == 403 ? "Real-Debrid refused the API key (\(message))." : "Real-Debrid: \(message)",
                              code: code)
        }
        return json
    }

    private static func formValue(_ text: String) -> String {
        text.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "-._~"))) ?? text
    }

    func torrents() async throws -> [DebridTorrent] {
        ((try await send("/torrents?limit=100") as? [Any]) ?? []).compactMap { ($0 as? [String: Any]).flatMap(Self.torrent) }
    }

    func addMagnet(_ hash: String) async throws -> String {
        let json = try await send("/torrents/addMagnet", method: "POST", form: "magnet=" + Self.formValue("magnet:?xt=urn:btih:\(hash)"))
        guard let id = JSONValue.string((json as? [String: Any])?["id"]) else { throw DebridError(message: "Real-Debrid didn't add the release.") }
        return id
    }

    func info(_ id: String) async throws -> DebridTorrent {
        guard let json = try await send("/torrents/info/\(Self.formValue(id))") as? [String: Any], let torrent = Self.torrent(json) else {
            throw DebridError(message: "Real-Debrid lost the release.")
        }
        return torrent
    }

    func selectFiles(_ id: String, files: [Int]) async throws {
        _ = try await send("/torrents/selectFiles/\(Self.formValue(id))", method: "POST", form: "files=" + files.map(String.init).joined(separator: ","))
    }

    func delete(_ id: String) async throws {
        _ = try await send("/torrents/delete/\(Self.formValue(id))", method: "DELETE")
    }

    func unrestrict(_ link: String) async throws -> URL {
        let json = try await send("/unrestrict/link", method: "POST", form: "link=" + Self.formValue(link))
        guard let text = (json as? [String: Any])?["download"] as? String, let url = URL(string: text) else {
            throw DebridError(message: "Real-Debrid didn't give a link for the file.")
        }
        return url
    }
}

/// The torrents Reel added to the debrid account itself: the only ones it ever deletes.
enum AddedTorrents {
    private static let key = "debrid.addedTorrents"
    nonisolated(unsafe) static var defaults = UserDefaults.standard
    static var all: Set<String> { Set(defaults.stringArray(forKey: key) ?? []) }
    static func add(_ id: String) { defaults.set(Array((all.union([id])).suffix(200)), forKey: key) }
    static func remove(_ id: String) { defaults.set(Array(all.subtracting([id])), forKey: key) }
    static func contains(_ id: String) -> Bool { all.contains(id) }
}

/// One look at a release on its way to playable.
enum FetchStep: Equatable, Sendable {
    case waiting(String, progress: Double = 0)
    case downloading(percent: Double, speed: Int64?, seeders: Int?)
    case ready(URL)
    case failed(String)
}

/// A debrid service's torrent API, as the fetch uses it: find a copy already in the account, add a
/// torrent, look at how it's doing (choosing the episode's file where the service asks), and
/// remove it. Real-Debrid, TorBox, AllDebrid and Premiumize each have one.
protocol TorrentFetcher: Sendable {
    var service: DebridService { get }
    /// A copy of this release already in the account that can be used, or nil.
    func existing(_ hash: String, source: StreamSource, episode: Int?) async -> String?
    func add(_ hash: String) async throws -> String
    func poll(_ id: String, source: StreamSource, episode: Int?) async throws -> FetchStep
    func delete(_ id: String) async throws
}

/// Real-Debrid: torrents wait for a file choice, and links come out in the order of the chosen files.
struct RealDebridFetcher: TorrentFetcher {
    let api: DebridTorrents
    var service: DebridService { .realdebrid }

    func existing(_ hash: String, source: StreamSource, episode: Int?) async -> String? {
        guard let found = try? await api.torrents().filter({ $0.hash == hash }) else { return nil }
        for torrent in found {
            guard let info = try? await api.info(torrent.id), !DebridFetch.failedStatuses.contains(info.status) else { continue }
            if info.status == "waiting_files_selection" || info.status == "magnet_conversion" { return info.id }
            if let file = DebridFetch.pickFile(info.files, source: source, episode: episode), file.selected { return info.id }
        }
        return nil
    }

    func add(_ hash: String) async throws -> String { try await api.addMagnet(hash) }

    func poll(_ id: String, source: StreamSource, episode: Int?) async throws -> FetchStep {
        let info = try await api.info(id)
        switch info.status {
        case "waiting_files_selection":
            guard let file = DebridFetch.pickFile(info.files, source: source, episode: episode) else {
                return .failed("Couldn't find the episode's file in this release.")
            }
            try await api.selectFiles(id, files: [file.id])
            return .waiting(info.status)
        case "downloaded":
            guard let link = linkFor(info, source: source, episode: episode) else { return .failed("Real-Debrid finished but gave no link for the file.") }
            return .ready(try await api.unrestrict(link))
        case let status where DebridFetch.failedStatuses.contains(status):
            return .failed(DebridFetch.failureText(status))
        case "downloading":
            return .downloading(percent: info.progress, speed: info.speed, seeders: info.seeders)
        default:
            return .waiting(info.status, progress: info.progress)
        }
    }

    func delete(_ id: String) async throws { try await api.delete(id) }

    /// The link for the chosen file: Real-Debrid lists links for the selected files, in file order.
    private func linkFor(_ info: DebridTorrent, source: StreamSource, episode: Int?) -> String? {
        let selected = info.files.filter(\.selected).sorted { $0.id < $1.id }
        let index = DebridFetch.pickFile(selected, source: source, episode: episode).flatMap { file in selected.firstIndex(of: file) } ?? 0
        return info.links.indices.contains(index) ? info.links[index] : info.links.first
    }
}

/// Watches one release from "add it" to a playable address. `onUpdate` hears every step, for the
/// waiting screen. Fails, and removes the torrent if Reel added it, when the service reports an
/// error or the download makes no progress for `stallAfter`. With `instantOnly`, a release that
/// isn't ready within a few seconds wasn't cached: it is taken back off and the fetch fails.
final class DebridFetch: @unchecked Sendable {
    enum State: Equatable, Sendable {
        case adding
        case waiting(String)
        case downloading(percent: Double, speed: Int64?, seeders: Int?)
        case ready(URL)
    }

    static let stalled = -1
    static let notCached = -2
    /// A cached release is ready within a second or two of being added.
    static let instantWait: TimeInterval = 8
    static let failedStatuses: Set<String> = ["magnet_error", "error", "virus", "dead"]
    private static let videoExtensions: Set<String> = ["mkv", "mp4", "avi", "m4v", "ts", "webm", "mov"]

    let fetcher: TorrentFetcher
    let source: StreamSource
    /// The episode's number in the release's own numbering, to find its file in a batch.
    let episode: Int?
    private let stallAfter: TimeInterval
    private let interval: TimeInterval
    private let instantOnly: Bool
    private let clock: @Sendable () -> Date
    private let sleep: @Sendable (TimeInterval) async throws -> Void
    /// The torrent this fetch uses, once known.
    private(set) var torrentID: String?

    var service: DebridService { fetcher.service }

    init(fetcher: TorrentFetcher, source: StreamSource, episode: Int? = nil, stallAfter: TimeInterval = 180, interval: TimeInterval = 2.5,
         instantOnly: Bool = false, clock: @escaping @Sendable () -> Date = { Date() },
         sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { try await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000)) }) {
        self.fetcher = fetcher
        self.source = source
        self.episode = episode
        self.stallAfter = stallAfter
        self.interval = interval
        self.instantOnly = instantOnly
        self.clock = clock
        self.sleep = sleep
    }

    /// Real-Debrid, as before there was a choice of service.
    convenience init(api: DebridTorrents, source: StreamSource, episode: Int? = nil, stallAfter: TimeInterval = 180, interval: TimeInterval = 2.5,
                     clock: @escaping @Sendable () -> Date = { Date() },
                     sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { try await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000)) }) {
        self.init(fetcher: RealDebridFetcher(api: api), source: source, episode: episode, stallAfter: stallAfter, interval: interval, clock: clock, sleep: sleep)
    }

    /// How the account's torrent is remembered as Reel's: Real-Debrid's ids alone, as before; others by service.
    private func mark(_ id: String) -> String { fetcher.service == .realdebrid ? id : "\(fetcher.service.rawValue):\(id)" }

    func run(_ onUpdate: @escaping @MainActor @Sendable (State) -> Void = { _ in }) async throws -> URL {
        guard let hash = source.infoHash?.lowercased() else { throw DebridError(message: "This release has no torrent to fetch.") }
        await onUpdate(.adding)
        let id: String
        if let reused = await fetcher.existing(hash, source: source, episode: episode) {
            id = reused
        } else {
            id = try await fetcher.add(hash)
            AddedTorrents.add(mark(id))
        }
        torrentID = id
        do {
            return try await watch(id, onUpdate)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            await forget()
            throw error
        }
    }

    /// Removes the torrent, if Reel added it; never one the user added by hand.
    func forget() async {
        guard let id = torrentID, AddedTorrents.contains(mark(id)) else { return }
        try? await fetcher.delete(id)
        AddedTorrents.remove(mark(id))
    }

    private func watch(_ id: String, _ onUpdate: @escaping @MainActor @Sendable (State) -> Void) async throws -> URL {
        var lastProgress = -1.0
        let started = clock()
        var lastChange = started
        while true {
            try Task.checkCancellation()
            let progress: Double
            switch try await fetcher.poll(id, source: source, episode: episode) {
            case let .ready(url):
                // Ready within moments: the service had it. Remembered for the next search.
                if clock().timeIntervalSince(started) <= Self.instantWait, let hash = source.infoHash {
                    ReadyMemory.note(hash, service: fetcher.service)
                }
                await onUpdate(.ready(url))
                return url
            case let .failed(message):
                throw DebridError(message: message)
            case let .downloading(percent, speed, seeders):
                await onUpdate(.downloading(percent: percent, speed: speed, seeders: seeders))
                progress = percent
            case let .waiting(status, value):
                await onUpdate(.waiting(status))
                progress = value
            }
            if instantOnly && clock().timeIntervalSince(started) >= Self.instantWait {
                if let hash = source.infoHash { ReadyMemory.forget(hash, service: fetcher.service) }
                throw DebridError(message: "\(fetcher.service.name) doesn't have this release ready.", code: Self.notCached)
            }
            if progress > lastProgress {
                lastProgress = progress
                lastChange = clock()
            } else if clock().timeIntervalSince(lastChange) >= stallAfter {
                throw DebridError(message: "That release stalled: no progress for \(Int(stallAfter / 60)) minutes.", code: Self.stalled)
            }
            try await sleep(instantOnly ? min(interval, 1) : interval)
        }
    }

    static func failureText(_ status: String) -> String {
        switch status {
        case "magnet_error": return "Real-Debrid couldn't read this release."
        case "virus": return "Real-Debrid flagged this release."
        case "dead": return "This release has no one sharing it any more."
        default: return "Real-Debrid couldn't fetch this release."
        }
    }

    /// The file a release's episode is in: the file the addon named, then its index (counted from 1
    /// here, from 0 by the addons), then the episode number in a batch's file names, then the
    /// largest video.
    static func pickFile(_ files: [DebridFile], source: StreamSource, episode: Int?) -> DebridFile? {
        let videos = files.filter { videoExtensions.contains(($0.path as NSString).pathExtension.lowercased()) }
        let pool = videos.isEmpty ? files : videos
        func name(_ path: String) -> String { path.components(separatedBy: "/").last ?? path }
        if let wanted = source.file.map(name),
           let match = pool.first(where: { name($0.path).caseInsensitiveCompare(wanted) == .orderedSame }) { return match }
        if let index = source.fileIndex, let match = pool.first(where: { $0.id == index + 1 }) { return match }
        if let episode,
           let match = pool.filter({ AnimeRelease.episode(of: name($0.path)).episode == episode }).max(by: { $0.bytes < $1.bytes }) {
            return match
        }
        return pool.max { $0.bytes < $1.bytes }
    }
}
