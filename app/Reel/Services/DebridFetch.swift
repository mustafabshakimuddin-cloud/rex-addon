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
    /// The torrent's name, size and when it was added, as the account lists it.
    var name: String = ""
    var bytes: Int64 = 0
    var added: Date? = nil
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
            links: ((json["links"] as? [Any]) ?? []).compactMap { $0 as? String },
            name: (json["filename"] as? String) ?? (json["original_filename"] as? String) ?? "",
            bytes: Int64(JSONValue.int(json["bytes"]) ?? 0),
            added: (json["added"] as? String).flatMap(DateParsing.parse)
        )
    }

    private func send(_ path: String, method: String = "GET", form: String? = nil) async throws -> Any? {
        guard let url = URL(string: Self.base + path) else { throw DebridError(message: "Real-Debrid's address isn't valid.") }
        // Always asked afresh: a saved answer would show a torrent list or progress from earlier.
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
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
            // Without Real-Debrid's own code, a refused key, a forbidden account or a rate limit is
            // still told by the HTTP status, so the next account gets the release.
            let code = JSONValue.int(body?["error_code"]) ?? ([401, 403, 429].contains(status) ? status : nil)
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
    /// Fetches add and remove from several tasks at once: one change at a time, none lost.
    private static let lock = NSLock()
    nonisolated(unsafe) static var defaults = UserDefaults.standard
    /// Kept in the order added, so the oldest are the ones dropped past 200.
    private static var list: [String] { defaults.stringArray(forKey: key) ?? [] }
    static var all: Set<String> { lock.withLock { Set(list) } }
    static func add(_ id: String) { lock.withLock { defaults.set(Array((list.filter { $0 != id } + [id]).suffix(200)), forKey: key) } }
    static func remove(_ id: String) { lock.withLock { defaults.set(list.filter { $0 != id }, forKey: key) } }
    static func contains(_ id: String) -> Bool { lock.withLock { list.contains(id) } }
    /// How a torrent is remembered: Real-Debrid's ids alone, as before; others by service.
    static func mark(_ id: String, service: DebridService) -> String { service == .realdebrid ? id : "\(service.rawValue):\(id)" }
}

/// One look at a release on its way to playable.
enum FetchStep: Equatable, Sendable {
    case waiting(String, progress: Double = 0)
    case downloading(percent: Double, speed: Int64?, seeders: Int?)
    case ready(URL)
    case failed(String)
}

/// A torrent in a debrid account as the Downloads screen shows it: how far the service has got
/// with it, straight from the service.
struct DebridTransfer: Identifiable, Equatable, Sendable {
    enum State: Equatable, Sendable {
        /// Waiting its turn, or a step before or after the download ("queued", "magnet_conversion"…).
        case queued(String)
        case downloading
        case ready
        case failed(String)
    }

    var service: DebridService
    /// The account's own id for it.
    var torrentID: String
    var hash: String
    var name: String
    var bytes: Int64 = 0
    var added: Date?
    var state: State
    /// 0–100.
    var percent: Double = 0
    /// Bytes a second, while downloading.
    var speed: Int64?
    var seeders: Int?
    /// Which of your accounts lists it (its fingerprint), when more than one of a service is read.
    var account: String?

    var id: String { "\(service.rawValue):\(torrentID)" }
    var isReady: Bool { state == .ready }
    var isActive: Bool {
        switch state {
        case .queued, .downloading: return true
        case .ready, .failed: return false
        }
    }

    /// A transfer from one look at the torrent the way the fetch reads it.
    init(service: DebridService, torrentID: String, hash: String, name: String, bytes: Int64 = 0, added: Date? = nil, step: FetchStep) {
        self.service = service
        self.torrentID = torrentID
        self.hash = hash.lowercased()
        self.name = name
        self.bytes = bytes
        self.added = added
        switch step {
        case let .waiting(status, progress) where status == "downloaded":
            state = .ready
            percent = max(progress, 100)
        case let .waiting(status, progress):
            state = .queued(status)
            percent = progress
        case let .downloading(value, speed, seeders):
            state = .downloading
            percent = value
            self.speed = speed
            self.seeders = seeders
        case .ready:
            state = .ready
            percent = 100
        case let .failed(message):
            state = .failed(message)
        }
    }

    /// What the Downloads screen lists: everything still on its way or failed, then what finished
    /// in the last day (or, without a date, what Reel itself fetched). Moving ones first, newest first.
    static func visible(_ transfers: [DebridTransfer], now: Date = Date(), known: Set<String> = []) -> [DebridTransfer] {
        let recent: TimeInterval = 24 * 60 * 60
        let kept = transfers.filter { transfer in
            guard transfer.isReady else { return true }
            if let added = transfer.added { return now.timeIntervalSince(added) <= recent }
            return known.contains(transfer.hash)
        }
        func rank(_ state: State) -> Int {
            switch state {
            case .downloading: return 0
            case .queued: return 1
            case .failed: return 2
            case .ready: return 3
            }
        }
        return kept.sorted { a, b in
            if rank(a.state) != rank(b.state) { return rank(a.state) < rank(b.state) }
            return (a.added ?? .distantPast) > (b.added ?? .distantPast)
        }
    }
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
    /// Every torrent in the account, with the service's own progress: for the Downloads screen.
    func transfers() async throws -> [DebridTransfer]
}

extension TorrentFetcher {
    func transfers() async throws -> [DebridTransfer] { [] }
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
            guard let files = DebridFetch.filesToKeep(info.files, source: source, episode: episode) else {
                return .failed("Couldn't find the episode's file in this release.")
            }
            try await api.selectFiles(id, files: files)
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

    func transfers() async throws -> [DebridTransfer] {
        try await api.torrents().map { torrent in
            DebridTransfer(service: .realdebrid, torrentID: torrent.id, hash: torrent.hash, name: torrent.name, bytes: torrent.bytes,
                           added: torrent.added, step: Self.step(torrent))
        }
    }

    /// One look at a listed torrent, without asking for its link.
    static func step(_ torrent: DebridTorrent) -> FetchStep {
        switch torrent.status {
        case "downloaded": return .waiting("downloaded", progress: 100)
        case "downloading": return .downloading(percent: torrent.progress, speed: torrent.speed, seeders: torrent.seeders)
        case let status where DebridFetch.failedStatuses.contains(status): return .failed(DebridFetch.failureText(status))
        default: return .waiting(torrent.status, progress: torrent.progress)
        }
    }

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
    private let interval: TimeInterval
    private let instantOnly: Bool
    private let clock: @Sendable () -> Date
    private let sleep: @Sendable (TimeInterval) async throws -> Void
    /// The torrent, whether it's to be removed, and how long it may go without progress: read by
    /// the run and changed from outside it (Cancel, Play When Ready), so behind a lock.
    private let lock = NSLock()
    private var knownTorrent: String?
    private var discarded = false
    private var stallLimit: TimeInterval

    /// The torrent this fetch uses, once known.
    var torrentID: String? { lock.withLock { knownTorrent } }
    var stallAfter: TimeInterval { lock.withLock { stallLimit } }

    var service: DebridService { fetcher.service }

    init(fetcher: TorrentFetcher, source: StreamSource, episode: Int? = nil, stallAfter: TimeInterval = 180, interval: TimeInterval = 2.5,
         instantOnly: Bool = false, clock: @escaping @Sendable () -> Date = { Date() },
         sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { try await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000)) }) {
        self.fetcher = fetcher
        self.source = source
        self.episode = episode
        self.stallLimit = stallAfter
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
    private func mark(_ id: String) -> String { AddedTorrents.mark(id, service: fetcher.service) }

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
        // Cancelled while the torrent was being added: the removal didn't know it yet, so it goes now.
        let wasDiscarded = lock.withLock { () -> Bool in
            knownTorrent = id
            return discarded
        }
        if wasDiscarded {
            await forget()
            throw CancellationError()
        }
        // On its way on the account: an addon may call it ready, but until it's done it's downloading.
        DownloadingMemory.note(hash, service: fetcher.service)
        do {
            return try await watch(id, onUpdate)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            await forget()
            throw error
        }
    }

    /// Removes the torrent, if Reel added it; never one the user added by hand. Called before the
    /// torrent is known (still being added), it is removed as soon as it is.
    func forget() async {
        let known = lock.withLock { () -> String? in
            discarded = true
            return knownTorrent
        }
        if let hash = source.infoHash { DownloadingMemory.clear(hash, service: fetcher.service) }
        guard let id = known, AddedTorrents.contains(mark(id)) else { return }
        try? await fetcher.delete(id)
        AddedTorrents.remove(mark(id))
    }

    /// Gives a slow release longer before it counts as stalled: nobody is waiting at the screen any more.
    func allowLonger(_ seconds: TimeInterval) {
        lock.withLock { stallLimit = max(stallLimit, seconds) }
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
                // Ready now on the account, whether it was there already or has just finished
                // downloading: remembered for the next search, so it shows as ready there.
                if let hash = source.infoHash {
                    DownloadingMemory.clear(hash, service: fetcher.service)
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

    /// What Real-Debrid's own status for a failed torrent means, with the status itself.
    static func failureText(_ status: String) -> String {
        switch status {
        case "magnet_error":
            return "Real-Debrid couldn't read this torrent's magnet link (status: magnet_error). Try another release."
        case "virus":
            return "Real-Debrid flagged a file in this release as a virus (status: virus). Try another release."
        case "dead":
            return "Real-Debrid gave up on this release: nobody is sharing it any more (status: dead). Try another release."
        case "error":
            return "Real-Debrid stopped downloading this release with an error on its side (status: error). The torrent is usually broken or can't be fetched; try another release."
        default:
            return "Real-Debrid couldn't fetch this release (status: \(status)). Try another release."
        }
    }

    /// The file a release's episode is in: the file the addon named, then its index (counted from 1
    /// here, from 0 by the addons), then the episode number in a batch's file names, then the
    /// largest video. The episode is the one asked for, or else the one the release was found for;
    /// in a pack of several seasons, a file of the right season wins over the same number in another.
    static func pickFile(_ files: [DebridFile], source: StreamSource, episode: Int?) -> DebridFile? {
        let videos = files.filter { videoExtensions.contains(($0.path as NSString).pathExtension.lowercased()) }
        let pool = videos.isEmpty ? files : videos
        func name(_ path: String) -> String { path.components(separatedBy: "/").last ?? path }
        if let wanted = source.file.map(name),
           let match = pool.first(where: { name($0.path).caseInsensitiveCompare(wanted) == .orderedSame }) { return match }
        if let index = source.fileIndex, let match = pool.first(where: { $0.id == index + 1 }) { return match }
        if let number = episode ?? source.wantedEpisode?.episode {
            let numbered = pool.filter { AnimeRelease.episode(of: $0.path).episode == number }
            let season = source.wantedEpisode?.season
            let sameSeason = numbered.filter { season != nil && Self.season(of: $0.path) == season }
            if let match = (sameSeason.isEmpty ? numbered : sameSeason).max(by: { $0.bytes < $1.bytes }) { return match }
            if let match = byPosition(pool, number: number, season: season) { return match }
        }
        return pool.max { $0.bytes < $1.bytes }
    }

    /// The files Real-Debrid is told to keep. A single release: the file that plays. A pack: every
    /// video in it, so one copy serves each episode and the next one finds it already there,
    /// rather than the pack being added again for every episode. Nil when no file fits.
    static func filesToKeep(_ files: [DebridFile], source: StreamSource, episode: Int?) -> [Int]? {
        guard let wanted = pickFile(files, source: source, episode: episode) else { return nil }
        guard source.isPack else { return [wanted.id] }
        let videos = files.filter { videoExtensions.contains(($0.path as NSString).pathExtension.lowercased()) }
        return Set(videos.map(\.id) + [wanted.id]).sorted()
    }

    /// A pack numbered across the whole show ("29" to "56" for season 2) has no file numbered 1:
    /// its episodes are taken in order, so episode 1 is the lowest-numbered file. Only when the
    /// numbering doesn't start at 1, where a missing number would otherwise pick the wrong file.
    static func byPosition(_ files: [DebridFile], number: Int, season: Int?) -> DebridFile? {
        var numbered = files.compactMap { file in AnimeRelease.episode(of: file.path).episode.map { (file: file, episode: $0) } }
        if let season {
            let sameSeason = numbered.filter { Self.season(of: $0.file.path) == season }
            if !sameSeason.isEmpty { numbered = sameSeason }
        }
        // One file for each number (the largest, where a number repeats), in episode order.
        let byNumber = Dictionary(grouping: numbered, by: \.episode).compactMapValues { $0.max { $0.file.bytes < $1.file.bytes } }
        let ordered = byNumber.values.sorted { $0.episode < $1.episode }
        // Numbering that clearly runs on from earlier seasons: it starts past the pack's own count.
        guard let first = ordered.first, first.episode > ordered.count, number >= 1, number <= ordered.count else { return nil }
        return ordered[number - 1].file
    }

    /// A file's season: from its name ("S02E05"), else from its folder ("Season 2/05.mkv").
    static func season(of path: String) -> Int? {
        if let season = AnimeRelease.episode(of: path).season { return season }
        let folder = (path as NSString).deletingLastPathComponent.replacingOccurrences(of: "/", with: " ")
        return folder.isEmpty ? nil : AnimeRelease.episode(of: folder).season
    }
}
