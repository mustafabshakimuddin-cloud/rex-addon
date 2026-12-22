import Foundation

/// The fetcher for an account, when Reel can drive that service's torrents itself.
enum Fetchers {
    static func make(_ account: DebridLink) -> TorrentFetcher? {
        guard account.isSet else { return nil }
        let key = account.key.trimmingCharacters(in: .whitespacesAndNewlines)
        switch account.service {
        case .realdebrid: return RealDebridFetcher(api: RealDebridTorrents(key: key))
        case .torbox: return TorBoxFetcher(key: key)
        case .alldebrid: return AllDebridFetcher(key: key)
        case .premiumize: return PremiumizeFetcher(key: key)
        default: return nil
        }
    }

    static func magnet(_ hash: String) -> String { "magnet:?xt=urn:btih:\(hash.lowercased())" }

    static func formValue(_ text: String) -> String {
        text.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "-._~"))) ?? text
    }

    /// Sends a request and reads JSON, turning a refused key or an error answer into a readable failure.
    static func json(_ request: URLRequest, service: DebridService, failed: ([String: Any]) -> String? = { _ in nil }) async throws -> [String: Any] {
        let (data, response) = try await HTTP.session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let json = (data.isEmpty ? nil : try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        if status == 401 || status == 403 { throw DebridError(message: "\(service.name) refused the API key.", code: status) }
        if let message = failed(json) { throw DebridError(message: "\(service.name): \(message)", code: status) }
        guard (200..<300).contains(status) else { throw DebridError(message: "\(service.name) answered \(status).", code: status) }
        return json
    }

    static func request(_ address: String, method: String = "GET", bearer: String? = nil, form: String? = nil) throws -> URLRequest {
        guard let url = URL(string: address) else { throw DebridError(message: "That address isn't valid.") }
        // Always asked afresh: a saved answer would show a torrent list or progress from earlier.
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        request.httpMethod = form == nil ? method : "POST"
        if let bearer { request.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization") }
        if let form {
            request.httpBody = Data(form.utf8)
            request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        }
        return request
    }

    static func bool(_ value: Any?) -> Bool? { (value as? Bool) ?? (value as? NSNumber)?.boolValue }
    static func double(_ value: Any?) -> Double? {
        switch value {
        case let number as Double: return number
        case let number as Int: return Double(number)
        case let number as NSNumber: return number.doubleValue
        case let text as String: return Double(text)
        default: return nil
        }
    }
    static func objects(_ value: Any?) -> [[String: Any]] { (value as? [Any])?.compactMap { $0 as? [String: Any] } ?? [] }
}

/// Which of these torrents a service already has, ready to stream. Only TorBox and Premiumize say.
enum DebridCache {
    nonisolated(unsafe) static var torboxBase = "https://api.torbox.app/v1/api"
    nonisolated(unsafe) static var premiumizeBase = "https://www.premiumize.me/api"

    static func check(_ hashes: [String], account: DebridLink) async throws -> Set<String> {
        let key = account.key.trimmingCharacters(in: .whitespacesAndNewlines)
        var found = Set<String>()
        for start in stride(from: 0, to: hashes.count, by: 100) {
            let batch = Array(hashes[start..<min(start + 100, hashes.count)])
            switch account.service {
            case .torbox:
                let request = try Fetchers.request("\(torboxBase)/torrents/checkcached?hash=\(batch.joined(separator: ","))&format=list&list_files=false", bearer: key)
                let json = try await Fetchers.json(request, service: .torbox) { Fetchers.bool($0["success"]) == false ? (($0["detail"] as? String) ?? "error") : nil }
                found.formUnion(torboxHashes(json["data"]))
            case .premiumize:
                let items = batch.map { "items%5B%5D=\($0)" }.joined(separator: "&")
                let request = try Fetchers.request("\(premiumizeBase)/cache/check?apikey=\(Fetchers.formValue(key))&\(items)")
                let json = try await Fetchers.json(request, service: .premiumize) { $0["status"] as? String == "error" ? (($0["message"] as? String) ?? "error") : nil }
                let answers = ((json["response"] as? [Any]) ?? []).map { Fetchers.bool($0) == true }
                for (hash, cached) in zip(batch, answers) where cached { found.insert(hash) }
            default:
                break
            }
        }
        return Set(found.map { $0.lowercased() })
    }

    /// TorBox lists what it has, or keys it by hash, depending on the format asked for.
    static func torboxHashes(_ data: Any?) -> Set<String> {
        let listed = Fetchers.objects(data).compactMap { $0["hash"] as? String }
        let keyed = (data as? [String: Any]).map { Array($0.keys) } ?? []
        return Set((listed + keyed).map { $0.lowercased() })
    }
}

/// TorBox: a torrent is added whole, its files listed with ids, and a link for one file is asked
/// for once the torrent is in the account.
struct TorBoxFetcher: TorrentFetcher {
    nonisolated(unsafe) static var base = "https://api.torbox.app/v1/api"
    let key: String
    var service: DebridService { .torbox }

    static func files(_ json: [String: Any]) -> [DebridFile] {
        Fetchers.objects(json["files"]).compactMap { file in
            guard let id = JSONValue.int(file["id"]) else { return nil }
            // TorBox counts files from 0; the fetch counts from 1, as the addons' indexes are matched.
            return DebridFile(id: id + 1, path: (file["name"] as? String) ?? (file["short_name"] as? String) ?? "",
                              bytes: Int64(Fetchers.double(file["size"]) ?? 0), selected: true, handle: String(id))
        }
    }

    static func step(_ json: [String: Any]) -> FetchStep {
        let state = ((json["download_state"] as? String) ?? "").lowercased()
        let progress = (Fetchers.double(json["progress"]) ?? 0) * 100
        let present = Fetchers.bool(json["download_present"]) == true
        let finished = Fetchers.bool(json["download_finished"]) == true && ["completed", "cached", "uploading", "seeding"].contains(state)
        if present || finished { return .waiting("downloaded", progress: 100) }
        if state.contains("error") || state.contains("failed") { return .failed("TorBox couldn't fetch this release (state: \(state)). Try another release.") }
        if state == "downloading" {
            return .downloading(percent: progress, speed: Fetchers.double(json["download_speed"]).map { Int64($0) }, seeders: JSONValue.int(json["seeds"]))
        }
        return .waiting(state == "metadl" ? "magnet_conversion" : (state.isEmpty ? "queued" : state), progress: progress)
    }

    private func json(_ request: URLRequest) async throws -> [String: Any] {
        try await Fetchers.json(request, service: service) {
            Fetchers.bool($0["success"]) == false ? (($0["detail"] as? String) ?? ($0["error"] as? String) ?? "error") : nil
        }
    }

    func existing(_ hash: String, source: StreamSource, episode: Int?) async -> String? {
        guard let list = try? await json(Fetchers.request("\(Self.base)/torrents/mylist?bypass_cache=true", bearer: key)) else { return nil }
        let match = Fetchers.objects(list["data"]).first {
            guard ($0["hash"] as? String)?.lowercased() == hash else { return false }
            if case .failed = Self.step($0) { return false }
            return true
        }
        return match.flatMap { JSONValue.string($0["id"]) }
    }

    func add(_ hash: String) async throws -> String {
        let boundary = "reel-\(UUID().uuidString)"
        var body = ""
        for (name, value) in [("magnet", Fetchers.magnet(hash)), ("allow_zip", "false")] {
            body += "--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n"
        }
        body += "--\(boundary)--\r\n"
        var request = try Fetchers.request("\(Self.base)/torrents/createtorrent", method: "POST", bearer: key)
        request.httpBody = Data(body.utf8)
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        let data = try await json(request)["data"] as? [String: Any]
        guard let id = JSONValue.string(data?["torrent_id"]) ?? JSONValue.string(data?["id"]) else { throw DebridError(message: "TorBox didn't add the release.") }
        return id
    }

    func poll(_ id: String, source: StreamSource, episode: Int?) async throws -> FetchStep {
        let torrent = (try await json(Fetchers.request("\(Self.base)/torrents/mylist?id=\(Fetchers.formValue(id))&bypass_cache=true", bearer: key))["data"] as? [String: Any]) ?? [:]
        let step = Self.step(torrent)
        guard step == .waiting("downloaded", progress: 100) else { return step }
        guard let file = DebridFetch.pickFile(Self.files(torrent), source: source, episode: episode), let handle = file.handle else {
            return .failed("Couldn't find the episode's file in this release.")
        }
        let address = "\(Self.base)/torrents/requestdl?token=\(Fetchers.formValue(key))&torrent_id=\(Fetchers.formValue(id))&file_id=\(handle)&zip_link=false"
        guard let link = (try await json(Fetchers.request(address, bearer: key))["data"] as? String).flatMap(URL.init(string:)) else {
            return .failed("TorBox finished but gave no link for the file.")
        }
        return .ready(link)
    }

    func transfers() async throws -> [DebridTransfer] {
        let list = try await json(Fetchers.request("\(Self.base)/torrents/mylist?bypass_cache=true", bearer: key))
        return Fetchers.objects(list["data"]).compactMap { item in
            guard let id = JSONValue.string(item["id"]) else { return nil }
            return DebridTransfer(service: .torbox, torrentID: id, hash: (item["hash"] as? String) ?? "", name: (item["name"] as? String) ?? id,
                                  bytes: Int64(Fetchers.double(item["size"]) ?? 0), added: (item["created_at"] as? String).flatMap(DateParsing.parse),
                                  step: Self.step(item))
        }
    }

    func delete(_ id: String) async throws {
        var request = try Fetchers.request("\(Self.base)/torrents/controltorrent", method: "POST", bearer: key)
        let torrent: Any = Int(id) ?? id
        request.httpBody = try JSONSerialization.data(withJSONObject: ["torrent_id": torrent, "operation": "delete"])
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        _ = try await json(request)
    }
}

/// AllDebrid: a magnet is uploaded and downloaded whole (no file choice), then its files come as a
/// tree of links, each unlocked for a stream.
struct AllDebridFetcher: TorrentFetcher {
    nonisolated(unsafe) static var base = "https://api.alldebrid.com"
    let key: String
    var service: DebridService { .alldebrid }

    /// The magnet's status: one object when asked by id, a list otherwise.
    static func magnets(_ json: [String: Any]) -> [[String: Any]] {
        let magnets = (json["data"] as? [String: Any])?["magnets"]
        if let one = magnets as? [String: Any] { return [one] }
        return Fetchers.objects(magnets)
    }

    static func step(_ magnet: [String: Any]) -> FetchStep {
        let code = JSONValue.int(magnet["statusCode"]) ?? 0
        let size = Fetchers.double(magnet["size"]) ?? 0
        let done = Fetchers.double(magnet["downloaded"]) ?? 0
        let percent = size > 0 ? done / size * 100 : 0
        switch code {
        case 4: return .waiting("downloaded", progress: 100)
        case 0: return .waiting("queued", progress: percent)
        case 1: return .downloading(percent: percent, speed: Fetchers.double(magnet["downloadSpeed"]).map { Int64($0) }, seeders: JSONValue.int(magnet["seeders"]))
        case 2, 3: return .waiting((magnet["status"] as? String) ?? "uploading", progress: percent)
        default: return .failed("AllDebrid couldn't fetch this release" + ((magnet["status"] as? String).map { " (\($0))." } ?? "."))
        }
    }

    /// The video files of a magnet's tree: `{n, s, l}` for a file, `{n, e: [...]}` for a folder.
    /// Files are counted in the tree's order, those without a link too, so a file keeps the number
    /// the addons give it (`fileIdx`) even when one before it can't be streamed.
    static func files(_ json: [String: Any]) -> [DebridFile] {
        var found: [DebridFile] = []
        var counted = 0
        func walk(_ nodes: [[String: Any]], _ folder: String) {
            for node in nodes {
                guard let name = node["n"] as? String else { continue }
                if node["e"] != nil { walk(Fetchers.objects(node["e"]), "\(folder)/\(name)"); continue }
                counted += 1
                guard let link = node["l"] as? String else { continue }
                found.append(DebridFile(id: counted, path: "\(folder)/\(name)", bytes: Int64(Fetchers.double(node["s"]) ?? 0), selected: true, handle: link))
            }
        }
        for magnet in Fetchers.objects((json["data"] as? [String: Any])?["magnets"]) { walk(Fetchers.objects(magnet["files"]), "") }
        return found
    }

    private func url(_ path: String, _ query: String = "") -> String {
        "\(Self.base)\(path)?agent=\(AppConfig.name)&apikey=\(Fetchers.formValue(key))" + (query.isEmpty ? "" : "&\(query)")
    }
    private func json(_ request: URLRequest) async throws -> [String: Any] {
        try await Fetchers.json(request, service: service) {
            $0["status"] as? String == "error" ? ((($0["error"] as? [String: Any])?["message"] as? String) ?? "error") : nil
        }
    }

    func existing(_ hash: String, source: StreamSource, episode: Int?) async -> String? {
        guard let list = try? await json(Fetchers.request(url("/v4.1/magnet/status"), form: "")) else { return nil }
        let match = Self.magnets(list).first {
            guard ($0["hash"] as? String)?.lowercased() == hash else { return false }
            if case .failed = Self.step($0) { return false }
            return true
        }
        return match.flatMap { JSONValue.string($0["id"]) }
    }

    func add(_ hash: String) async throws -> String {
        let answer = try await json(Fetchers.request(url("/v4/magnet/upload"), form: "magnets%5B%5D=" + Fetchers.formValue(Fetchers.magnet(hash))))
        let magnet = Fetchers.objects((answer["data"] as? [String: Any])?["magnets"]).first
        if let error = magnet?["error"] as? [String: Any] {
            throw DebridError(message: "AllDebrid: " + ((error["message"] as? String) ?? "the release wasn't added."))
        }
        guard let id = JSONValue.string(magnet?["id"]) else { throw DebridError(message: "AllDebrid didn't add the release.") }
        return id
    }

    func poll(_ id: String, source: StreamSource, episode: Int?) async throws -> FetchStep {
        guard let magnet = Self.magnets(try await json(Fetchers.request(url("/v4.1/magnet/status"), form: "id=" + Fetchers.formValue(id)))).first else {
            return .failed("AllDebrid lost the release.")
        }
        let step = Self.step(magnet)
        guard step == .waiting("downloaded", progress: 100) else { return step }
        let files = Self.files(try await json(Fetchers.request(url("/v4/magnet/files"), form: "id%5B%5D=" + Fetchers.formValue(id))))
        guard let file = DebridFetch.pickFile(files, source: source, episode: episode), let handle = file.handle else {
            return .failed("Couldn't find the episode's file in this release.")
        }
        let unlocked = try await json(Fetchers.request(url("/v4/link/unlock", "link=" + Fetchers.formValue(handle))))
        guard let link = ((unlocked["data"] as? [String: Any])?["link"] as? String).flatMap(URL.init(string:)) else {
            return .failed("AllDebrid finished but gave no link for the file.")
        }
        return .ready(link)
    }

    func transfers() async throws -> [DebridTransfer] {
        let list = try await json(Fetchers.request(url("/v4.1/magnet/status"), form: ""))
        return Self.magnets(list).compactMap { magnet in
            guard let id = JSONValue.string(magnet["id"]) else { return nil }
            return DebridTransfer(service: .alldebrid, torrentID: id, hash: (magnet["hash"] as? String) ?? "", name: (magnet["filename"] as? String) ?? id,
                                  bytes: Int64(Fetchers.double(magnet["size"]) ?? 0),
                                  added: Fetchers.double(magnet["uploadDate"]).map { Date(timeIntervalSince1970: $0) }, step: Self.step(magnet))
        }
    }

    func delete(_ id: String) async throws {
        _ = try await json(Fetchers.request(url("/v4/magnet/delete"), form: "id=" + Fetchers.formValue(id)))
    }
}

/// Premiumize: a cached release hands out its files at once ("direct download"); anything else
/// becomes a transfer, and once that finishes the same call hands out the files.
struct PremiumizeFetcher: TorrentFetcher {
    nonisolated(unsafe) static var base = "https://www.premiumize.me/api"
    private static let direct = "direct:"
    let key: String
    var service: DebridService { .premiumize }

    static func files(_ json: [String: Any]) -> [DebridFile] {
        Fetchers.objects(json["content"]).enumerated().compactMap { index, file in
            guard let link = (file["link"] as? String) ?? (file["stream_link"] as? String) else { return nil }
            return DebridFile(id: index + 1, path: (file["path"] as? String) ?? "", bytes: Int64(Fetchers.double(file["size"]) ?? 0), selected: true, handle: link)
        }
    }

    static func step(_ transfer: [String: Any]) -> FetchStep {
        let status = (transfer["status"] as? String) ?? ""
        let percent = (Fetchers.double(transfer["progress"]) ?? 0) * 100
        switch status {
        case "finished", "seeding": return .waiting("downloaded", progress: 100)
        case "running": return .downloading(percent: percent, speed: nil, seeders: nil)
        case "error", "timeout", "deleted", "banned":
            return .failed("Premiumize couldn't fetch this release" + ((transfer["message"] as? String).map { " (\($0))." } ?? "."))
        default: return .waiting(status.isEmpty ? "queued" : status, progress: percent)
        }
    }

    private func url(_ path: String) -> String { "\(Self.base)\(path)?apikey=\(Fetchers.formValue(key))" }
    private func json(_ request: URLRequest) async throws -> [String: Any] {
        try await Fetchers.json(request, service: service) { $0["status"] as? String == "error" ? (($0["message"] as? String) ?? "error") : nil }
    }
    private func directFiles(_ hash: String) async throws -> [DebridFile] {
        Self.files(try await json(Fetchers.request(url("/transfer/directdl"), form: "src=" + Fetchers.formValue(Fetchers.magnet(hash)))))
    }
    private func rawTransfers() async throws -> [[String: Any]] {
        Fetchers.objects(try await json(Fetchers.request(url("/transfer/list")))["transfers"])
    }

    func existing(_ hash: String, source: StreamSource, episode: Int?) async -> String? {
        // Already cached: its files come straight away, and nothing is added to the account.
        if let files = try? await directFiles(hash), !files.isEmpty { return Self.direct + hash }
        guard let list = try? await rawTransfers() else { return nil }
        let match = list.first {
            guard ($0["src"] as? String)?.lowercased().contains(hash) == true else { return false }
            if case .failed = Self.step($0) { return false }
            return true
        }
        return match.flatMap { JSONValue.string($0["id"]) }
    }

    func add(_ hash: String) async throws -> String {
        let answer = try await json(Fetchers.request(url("/transfer/create"), form: "src=" + Fetchers.formValue(Fetchers.magnet(hash))))
        guard let id = JSONValue.string(answer["id"]) else { throw DebridError(message: "Premiumize didn't add the release.") }
        return id
    }

    func poll(_ id: String, source: StreamSource, episode: Int?) async throws -> FetchStep {
        let hash: String
        if id.hasPrefix(Self.direct) {
            hash = String(id.dropFirst(Self.direct.count))
        } else {
            guard let transfer = try await rawTransfers().first(where: { JSONValue.string($0["id"]) == id }) else { return .failed("Premiumize lost the release.") }
            let step = Self.step(transfer)
            guard step == .waiting("downloaded", progress: 100) else { return step }
            guard let infoHash = source.infoHash else { return .failed("Premiumize lost the release.") }
            hash = infoHash
        }
        guard let file = DebridFetch.pickFile(try await directFiles(hash), source: source, episode: episode) else { return .waiting("finishing", progress: 100) }
        guard let link = file.handle.flatMap(URL.init(string:)) else { return .failed("Premiumize finished but gave no link for the file.") }
        return .ready(link)
    }

    /// Premiumize lists transfers without a date or a speed: their progress and state only.
    func transfers() async throws -> [DebridTransfer] {
        try await rawTransfers().compactMap { transfer in
            guard let id = JSONValue.string(transfer["id"]) else { return nil }
            let source = (transfer["src"] as? String) ?? ""
            return DebridTransfer(service: .premiumize, torrentID: id, hash: Self.hash(in: source) ?? "", name: (transfer["name"] as? String) ?? id,
                                  step: Self.step(transfer))
        }
    }

    /// The torrent's hash in a magnet link.
    static func hash(in magnet: String) -> String? {
        guard let range = magnet.range(of: #"btih:([0-9A-Za-z]{32,40})"#, options: .regularExpression) else { return nil }
        return String(magnet[range].dropFirst(5)).lowercased()
    }

    func delete(_ id: String) async throws {
        guard !id.hasPrefix(Self.direct) else { return }
        _ = try await json(Fetchers.request(url("/transfer/delete"), form: "id=" + Fetchers.formValue(id)))
    }
}
