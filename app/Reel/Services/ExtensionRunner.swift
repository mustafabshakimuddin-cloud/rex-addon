import Foundation
import JavaScriptCore
import Observation

/// The only way out of an extension: plain web requests through a session that keeps no cookies,
/// sends no credentials and never reaches this device or the local network.
enum ExtensionNetwork {
    typealias Fetch = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 30
        configuration.httpAdditionalHeaders = ["User-Agent": HTTP.userAgent]
        return URLSession(configuration: configuration, delegate: RedirectGuard(), delegateQueue: nil)
    }()

    static let fetch: Fetch = { request in
        guard let url = request.url, ExtensionNetwork.isAllowed(url) else { throw URLError(.badURL) }
        return try await ExtensionNetwork.session.data(for: request)
    }

    /// Web addresses only: not this device, not the local network, not other schemes.
    static func isAllowed(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
              var host = url.host?.lowercased(), !host.isEmpty else { return false }
        if host.hasPrefix("[") && host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
        if host.hasSuffix(".") { host.removeLast() }
        if host == "localhost" || host.hasSuffix(".localhost") || host.hasSuffix(".local") || host.hasSuffix(".internal")
            || host.hasSuffix(".lan") || host.hasSuffix(".home.arpa") { return false }
        if host.contains(":") {
            // IPv6, read as the system reads it, so a long or mixed spelling can't slip past.
            guard let bytes = ipv6(host) else { return false }
            return isPublic(ipv6: bytes)
        }
        // Every way the resolver reads an IPv4 address: "127.1", "2130706433", "0x7f.1", "0177.0.0.1".
        if let address = ipv4(host) { return isPublic(ipv4: address) }
        return true
    }

    /// An IPv4 address as the system's resolver reads one (inet_aton): one to four parts, each
    /// decimal, octal (a leading 0) or hexadecimal (0x), the last filling the bytes that are left.
    static func ipv4(_ host: String) -> UInt32? {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...4).contains(parts.count) else { return nil }
        var values: [UInt64] = []
        for part in parts {
            let text = part.lowercased()
            let value: UInt64?
            if text.hasPrefix("0x") {
                value = text.count == 2 ? 0 : UInt64(text.dropFirst(2), radix: 16)
            } else if text.count > 1, text.hasPrefix("0") {
                value = UInt64(text.dropFirst(), radix: 8)
            } else {
                value = UInt64(text, radix: 10)
            }
            guard let value else { return nil }
            values.append(value)
        }
        var address: UInt64 = 0
        for (index, value) in values.dropLast().enumerated() {
            guard value <= 255 else { return nil }
            address |= value << UInt64(24 - 8 * index)
        }
        let room = UInt64(8 * (5 - values.count))
        guard let last = values.last, last < (UInt64(1) << room) else { return nil }
        return UInt32(address | last)
    }

    static func isPublic(ipv4 address: UInt32) -> Bool {
        let a = address >> 24, b = (address >> 16) & 0xFF
        if a == 0 || a == 10 || a == 127 || a >= 224 { return false }
        if a == 169 && b == 254 { return false }
        if a == 172 && (16...31).contains(b) { return false }
        if a == 192 && b == 168 { return false }
        if a == 100 && (64...127).contains(b) { return false }
        return true
    }

    static func ipv6(_ host: String) -> [UInt8]? {
        var raw = in6_addr()
        guard host.withCString({ inet_pton(AF_INET6, $0, &raw) }) == 1 else { return nil }
        return withUnsafeBytes(of: &raw) { Array($0) }
    }

    /// Loopback, unspecified, IPv4-mapped or -compatible, link-local, site-local, unique-local and
    /// multicast addresses stay off limits; NAT64 addresses are judged by the IPv4 address inside.
    static func isPublic(ipv6 bytes: [UInt8]) -> Bool {
        guard bytes.count == 16 else { return false }
        if bytes[0..<10].allSatisfy({ $0 == 0 }) { return false }
        if bytes[0] == 0xFF { return false }
        if bytes[0] == 0xFE && (bytes[1] & 0x80) == 0x80 { return false }
        if (bytes[0] & 0xFE) == 0xFC { return false }
        if bytes[0..<12].elementsEqual([0x00, 0x64, 0xFF, 0x9B, 0, 0, 0, 0, 0, 0, 0, 0]) {
            let embedded = bytes[12...].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
            return isPublic(ipv4: embedded)
        }
        return true
    }

    /// Follows a redirect only to an address an extension may reach itself.
    private final class RedirectGuard: NSObject, URLSessionTaskDelegate, Sendable {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest) async -> URLRequest? {
            guard let url = request.url, ExtensionNetwork.isAllowed(url) else { return nil }
            return request
        }
    }
}

/// Holds a value that is only ever used on one queue.
private struct Confined<Value>: @unchecked Sendable { let value: Value }

/// Resumes a continuation once, from whichever of the answer, the time limit or a cancel comes first.
private final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<String, Error>?
    private var outcome: Result<String, Error>?
    /// Whether the run began, and whether it has been counted as ended; read and written only on
    /// the runner's queue.
    var runStarted = false
    var runCounted = false

    func set(_ continuation: CheckedContinuation<String, Error>) {
        lock.lock()
        if let outcome {
            lock.unlock()
            continuation.resume(with: outcome)
            return
        }
        self.continuation = continuation
        lock.unlock()
    }

    func finish(_ result: Result<String, Error>) {
        lock.lock()
        guard outcome == nil else { lock.unlock(); return }
        outcome = result
        let waiting = continuation
        continuation = nil
        lock.unlock()
        waiting?.resume(with: result)
    }
}

/// One extension's script, running in its own JavaScript engine on its own queue. The script sees
/// standard JavaScript, `fetch` for web requests, timers and a few web helpers, and nothing else:
/// no files, no settings, no debrid keys. Each call has a time limit, and a script that runs on
/// without answering is stopped.
final class ExtensionRunner: @unchecked Sendable {
    static let requestLimit = 60
    static let responseLimit = 8 * 1_048_576
    /// How long one stretch of the script may run before the engine stops it.
    static let executionLimit: Double = 8

    let fingerprint: String
    private let queue: DispatchQueue
    private let context: JSContext
    private let fetcher: ExtensionNetwork.Fetch
    // Used only on `queue`.
    private var timers: [Int: DispatchWorkItem] = [:]
    private var nextTimer = 1
    private var requests = 0
    private var activeRuns = 0
    private let stateLock = NSLock()
    private var stuck = false

    /// A runner whose script stopped answering: the host starts a new one.
    var isStuck: Bool {
        stateLock.lock(); defer { stateLock.unlock() }
        return stuck
    }

    init(id: String, code: String, fingerprint: String, fetcher: @escaping ExtensionNetwork.Fetch = ExtensionNetwork.fetch) throws {
        guard let context = JSContext() else { throw ExtensionError.loadFailed("no JavaScript engine") }
        self.context = context
        self.fingerprint = fingerprint
        self.fetcher = fetcher
        queue = DispatchQueue(label: "reel.extension.\(id.hashValueStable)")
        context.name = "Extension"
        Self.limitExecution(context)
        let source = try Self.prepare(code)
        try queue.sync {
            installNatives()
            context.evaluateScript(Self.prelude, withSourceURL: URL(string: "reel-prelude.js"))
            if let exception = context.exception { throw ExtensionError.loadFailed(exception.toString() ?? "prelude") }
            context.evaluateScript(source, withSourceURL: URL(string: "extension.js"))
            if let exception = context.exception {
                context.exception = nil
                throw ExtensionError.loadFailed(exception.toString() ?? "unknown error")
            }
            let exported = context.objectForKeyedSubscript("__reelExtension")
            if exported == nil || exported!.isUndefined || exported!.isNull {
                throw ExtensionError.loadFailed("the script exports nothing")
            }
        }
    }

    /// Calls one of the extension's methods (`single`, `batch`, `movie`, `test`) and answers with
    /// what it returned, as JSON.
    func call(_ method: String, queryJSON: String, optionsJSON: String, timeout: Double) async throws -> String {
        let once = Once()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                once.set(continuation)
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { [weak self] in
                    once.finish(.failure(ExtensionError.timedOut))
                    self?.checkResponsive()
                    // A script that never answers still ends its run, so the next search starts with
                    // its own request allowance and no timers left over.
                    self?.queue.async { self?.endRun(once) }
                }
                queue.async { self.start(method, queryJSON: queryJSON, optionsJSON: optionsJSON, once: once) }
            }
        } onCancel: { [weak self] in
            once.finish(.failure(CancellationError()))
            self?.queue.async { self?.endRun(once) }
        }
    }

    private func start(_ method: String, queryJSON: String, optionsJSON: String, once: Once) {
        // Already over (timed out or cancelled before it began): nothing to start.
        guard !once.runCounted else { return }
        if activeRuns == 0 { requests = 0 }
        activeRuns += 1
        once.runStarted = true
        let done: @convention(block) (JSValue?, JSValue?) -> Void = { [weak self] error, value in
            guard !once.runCounted else { return }
            self?.endRun(once)
            if let error, !error.isNull, !error.isUndefined {
                once.finish(.failure(ExtensionError.searchFailed(error.toString() ?? "unknown error")))
            } else {
                once.finish(.success(value.flatMap { $0.isString ? $0.toString() : nil } ?? "null"))
            }
        }
        let run = context.objectForKeyedSubscript("__reelRun")
        _ = run?.call(withArguments: [method, queryJSON, optionsJSON, JSValue(object: unsafeBitCast(done, to: AnyObject.self), in: context) as Any])
        if let exception = context.exception {
            context.exception = nil
            endRun(once)
            once.finish(.failure(ExtensionError.searchFailed(exception.toString() ?? "unknown error")))
        }
    }

    /// Counts one run as ended, once, whichever of its answer, time limit or cancel comes first.
    private func endRun(_ once: Once) {
        guard !once.runCounted else { return }
        once.runCounted = true
        if once.runStarted { runEnded() }
    }

    /// When nothing is running any more, timers left behind are dropped.
    private func runEnded() {
        activeRuns = max(0, activeRuns - 1)
        if activeRuns == 0 {
            for item in timers.values { item.cancel() }
            timers.removeAll()
        }
    }

    /// After a time-out: if the queue doesn't answer within a second, the script is stuck in a loop.
    private func checkResponsive() {
        let answered = DispatchSemaphore(value: 0)
        queue.async { answered.signal() }
        if answered.wait(timeout: .now() + 1) == .timedOut {
            stateLock.lock(); stuck = true; stateLock.unlock()
        }
    }

    // MARK: Natives

    private func installNatives() {
        let fetch: @convention(block) (String, String, String, JSValue?, JSValue?) -> Void = { [weak self] address, method, headersJSON, body, callback in
            guard let self, let callback else { return }
            self.fetch(address: address, method: method, headersJSON: headersJSON, body: body, reply: Confined(value: callback))
        }
        let setTimer: @convention(block) (JSValue?, Double) -> Int = { [weak self] function, delay in
            guard let self, let function else { return 0 }
            return self.addTimer(Confined(value: function), delay: delay)
        }
        let clearTimer: @convention(block) (Int) -> Void = { [weak self] id in
            self?.timers.removeValue(forKey: id)?.cancel()
        }
        let parseURL: @convention(block) (String, String) -> String = { href, base in
            Self.parseURL(href, base: base)
        }
        context.setObject(unsafeBitCast(fetch, to: AnyObject.self), forKeyedSubscript: "__reelFetch" as NSString)
        context.setObject(unsafeBitCast(setTimer, to: AnyObject.self), forKeyedSubscript: "__reelSetTimer" as NSString)
        context.setObject(unsafeBitCast(clearTimer, to: AnyObject.self), forKeyedSubscript: "__reelClearTimer" as NSString)
        context.setObject(unsafeBitCast(parseURL, to: AnyObject.self), forKeyedSubscript: "__reelParseURL" as NSString)
    }

    private func addTimer(_ function: Confined<JSValue>, delay: Double) -> Int {
        let id = nextTimer
        nextTimer += 1
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.timers.removeValue(forKey: id) != nil else { return }
            _ = function.value.call(withArguments: [])
            self.context.exception = nil
        }
        timers[id] = item
        let seconds = min(max(delay.isFinite ? delay : 0, 0), 20_000) / 1000
        queue.asyncAfter(deadline: .now() + seconds, execute: item)
        return id
    }

    private func fetch(address: String, method: String, headersJSON: String, body: JSValue?, reply: Confined<JSValue>) {
        func fail(_ message: String) {
            queue.async { _ = reply.value.call(withArguments: [message]) }
        }
        guard requests < Self.requestLimit else { return fail("Reel allows \(Self.requestLimit) requests per search") }
        requests += 1
        guard let url = URL(string: address), ExtensionNetwork.isAllowed(url) else {
            return fail("extensions can only reach web addresses")
        }
        var request = URLRequest(url: url)
        request.httpMethod = method.isEmpty ? "GET" : method.uppercased()
        if let headers = (try? JSONSerialization.jsonObject(with: Data(headersJSON.utf8))) as? [String: String] {
            for (name, value) in headers where name.lowercased() != "cookie" { request.setValue(value, forHTTPHeaderField: name) }
        }
        if let body, body.isString, let text = body.toString() { request.httpBody = Data(text.utf8) }
        let fetcher = self.fetcher
        let sent = request
        Task {
            do {
                let (data, response) = try await fetcher(sent)
                guard data.count <= Self.responseLimit else { throw URLError(.dataLengthExceedsMaximum) }
                let http = response as? HTTPURLResponse
                var headers: [String: String] = [:]
                for (key, value) in http?.allHeaderFields ?? [:] {
                    if let key = key as? String { headers[key.lowercased()] = "\(value)" }
                }
                let headerText = (try? JSONSerialization.data(withJSONObject: headers)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
                let decoded = String(data: data, encoding: .utf8)
                let text = decoded ?? String(decoding: data, as: UTF8.self)
                // Bytes that aren't text (a .torrent, an image) also go as they came, for arrayBuffer().
                let bytes: Any = decoded == nil ? data.base64EncodedString() : NSNull()
                let status = http?.statusCode ?? 200
                let statusText = HTTPURLResponse.localizedString(forStatusCode: status)
                let finalAddress = response.url?.absoluteString ?? address
                self.queue.async {
                    _ = reply.value.call(withArguments: [NSNull(), status, statusText, headerText, text, finalAddress, bytes])
                    self.context.exception = nil
                }
            } catch {
                let message = error.localizedDescription
                self.queue.async { _ = reply.value.call(withArguments: [message]) }
            }
        }
    }

    // MARK: Script

    /// The script as Reel can run it: an ES module's default export becomes `__reelExtension`.
    /// Scripts that import other files aren't supported: an extension comes as one bundled file.
    static func prepare(_ code: String) throws -> String {
        if code.range(of: #"(?m)^\s*import\s+[\w{*'"]"#, options: .regularExpression) != nil {
            throw ExtensionError.loadFailed("it imports other files, which Reel can't load")
        }
        var source = code
        // export { name as default, other }
        let exportList = try NSRegularExpression(pattern: #"\bexport\s*\{([^}]*)\}\s*;?"#)
        for match in exportList.matches(in: source, range: NSRange(source.startIndex..., in: source)).reversed() {
            guard let whole = Range(match.range, in: source), let inner = Range(match.range(at: 1), in: source) else { continue }
            let names = source[inner].split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            let exported = names.compactMap { entry -> String? in
                let parts = entry.components(separatedBy: .whitespaces).filter { !$0.isEmpty }
                return parts.count == 3 && parts[1] == "as" && parts[2] == "default" ? parts[0] : nil
            }.first
            source.replaceSubrange(whole, with: exported.map { "globalThis.__reelExtension = \($0);" } ?? "")
        }
        source = source.replacingOccurrences(of: #"\bexport\s+default\s+"#, with: "globalThis.__reelExtension = ", options: .regularExpression)
        source = source.replacingOccurrences(of: #"(?m)^(\s*)export\s+(?=(async\s+)?(const|let|var|function|class)\b)"#, with: "$1", options: .regularExpression)
        return source
    }

    static func parseURL(_ href: String, base: String) -> String {
        let baseURL = base.isEmpty ? nil : URL(string: base)
        guard let url = URL(string: href, relativeTo: baseURL)?.absoluteURL,
              let components = URLComponents(url: url, resolvingAgainstBaseURL: true),
              let scheme = components.scheme else { return "" }
        let host = components.percentEncodedHost ?? ""
        let port = components.port.map(String.init) ?? ""
        let path = components.percentEncodedPath.isEmpty && !host.isEmpty ? "/" : components.percentEncodedPath
        let parts: [String: String] = [
            "protocol": scheme + ":",
            "hostname": host,
            "port": port,
            "pathname": path,
            "search": components.percentEncodedQuery.map { $0.isEmpty ? "" : "?" + $0 } ?? "",
            "hash": components.percentEncodedFragment.map { $0.isEmpty ? "" : "#" + $0 } ?? "",
            "username": components.percentEncodedUser ?? "",
            "password": components.percentEncodedPassword ?? ""
        ]
        return (try? JSONSerialization.data(withJSONObject: parts)).flatMap { String(data: $0, encoding: .utf8) } ?? ""
    }

    /// Stops a stretch of script that runs past the limit, where the engine offers it.
    private static func limitExecution(_ context: JSContext) {
        typealias SetLimit = @convention(c) (OpaquePointer?, Double, UnsafeRawPointer?, UnsafeMutableRawPointer?) -> Void
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "JSContextGroupSetExecutionTimeLimit") else { return }
        let setLimit = unsafeBitCast(symbol, to: SetLimit.self)
        setLimit(JSContextGetGroup(context.jsGlobalContextRef), executionLimit, nil, nil)
    }

    // swiftlint:disable line_length
    static let prelude = #"""
    (function () {
      const g = globalThis;
      const nativeFetch = g.__reelFetch, setTimer = g.__reelSetTimer, clearTimer = g.__reelClearTimer, parseURL = g.__reelParseURL;
      delete g.__reelFetch; delete g.__reelSetTimer; delete g.__reelClearTimer; delete g.__reelParseURL;
      const quiet = function () {};
      g.console = { log: quiet, info: quiet, warn: quiet, error: quiet, debug: quiet, trace: quiet };
      g.setTimeout = function (fn, ms) { const args = Array.prototype.slice.call(arguments, 2); return setTimer(function () { if (typeof fn === 'function') fn.apply(undefined, args); }, Number(ms) || 0); };
      g.clearTimeout = function (id) { clearTimer(Number(id) || 0); };
      const intervals = {}; let nextInterval = 1;
      g.setInterval = function (fn, ms) { const args = Array.prototype.slice.call(arguments, 2); const handle = nextInterval++; const delay = Math.max(Number(ms) || 0, 50);
        const tick = function () { if (!intervals[handle]) return; intervals[handle] = setTimer(tick, delay); fn.apply(undefined, args); };
        intervals[handle] = setTimer(tick, delay); return handle; };
      g.clearInterval = function (handle) { if (intervals[handle]) { clearTimer(intervals[handle]); delete intervals[handle]; } };
      g.queueMicrotask = function (fn) { Promise.resolve().then(fn); };
      const chars = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/=';
      g.btoa = function (input) { const str = String(input); let output = '';
        for (let block = 0, charCode, i = 0, map = chars; str.charAt(i | 0) || (map = '=', i % 1); output += map.charAt(63 & block >> 8 - i % 1 * 8)) {
          charCode = str.charCodeAt(i += 3 / 4); if (charCode > 0xFF) throw new Error('btoa: character out of range'); block = block << 8 | charCode; }
        return output; };
      g.atob = function (input) { const str = String(input).replace(/[=\s]+$/, ''); let output = '';
        for (let bc = 0, bs = 0, buffer, i = 0; (buffer = str.charAt(i++)); ~buffer && (bs = bc % 4 ? bs * 64 + buffer : buffer, bc++ % 4) ? output += String.fromCharCode(255 & bs >> (-2 * bc & 6)) : 0) {
          buffer = chars.indexOf(buffer); }
        return output; };
      g.TextEncoder = class { encode(text) { const s = unescape(encodeURIComponent(String(text === undefined ? '' : text))); const out = new Uint8Array(s.length); for (let i = 0; i < s.length; i++) out[i] = s.charCodeAt(i); return out; } };
      g.TextDecoder = class { decode(bytes) { if (!bytes) return ''; const view = bytes instanceof Uint8Array ? bytes : new Uint8Array(bytes.buffer || bytes); let s = '';
        for (let i = 0; i < view.length; i += 8192) s += String.fromCharCode.apply(null, view.subarray(i, i + 8192));
        try { return decodeURIComponent(escape(s)); } catch (e) { return s; } } };
      const decode = function (s) { try { return decodeURIComponent(s.replace(/\+/g, ' ')); } catch (e) { return s; } };
      const encode = function (s) { return encodeURIComponent(s).replace(/%20/g, '+'); };
      class URLSearchParams {
        constructor(init) { this._list = []; if (init == null) return;
          if (typeof init === 'string') { const s = init.charAt(0) === '?' ? init.slice(1) : init;
            s.split('&').forEach(part => { if (!part) return; const i = part.indexOf('='); this._list.push([decode(i < 0 ? part : part.slice(0, i)), decode(i < 0 ? '' : part.slice(i + 1))]); }); }
          else if (init instanceof URLSearchParams) { this._list = init._list.map(p => p.slice()); }
          else if (typeof init[Symbol.iterator] === 'function') { for (const p of init) this._list.push([String(p[0]), String(p[1])]); }
          else { Object.keys(init).forEach(k => this._list.push([k, String(init[k])])); } }
        append(k, v) { this._list.push([String(k), String(v)]); }
        set(k, v) { k = String(k); const i = this._list.findIndex(p => p[0] === k); if (i < 0) { this._list.push([k, String(v)]); return; } this._list[i][1] = String(v); this._list = this._list.filter((p, j) => j <= i || p[0] !== k); }
        get(k) { const p = this._list.find(p => p[0] === String(k)); return p ? p[1] : null; }
        getAll(k) { return this._list.filter(p => p[0] === String(k)).map(p => p[1]); }
        has(k) { return this._list.some(p => p[0] === String(k)); }
        delete(k) { this._list = this._list.filter(p => p[0] !== String(k)); }
        forEach(fn, self) { this._list.forEach(p => fn.call(self, p[1], p[0], this)); }
        keys() { return this._list.map(p => p[0])[Symbol.iterator](); }
        values() { return this._list.map(p => p[1])[Symbol.iterator](); }
        entries() { return this._list.map(p => p.slice())[Symbol.iterator](); }
        [Symbol.iterator]() { return this.entries(); }
        get size() { return this._list.length; }
        toString() { return this._list.map(p => encode(p[0]) + '=' + encode(p[1])).join('&'); }
      }
      g.URLSearchParams = URLSearchParams;
      class URL {
        constructor(href, base) { const text = parseURL(String(href), base === undefined || base === null ? '' : String(base));
          if (!text) throw new TypeError('Invalid URL: ' + href); const p = JSON.parse(text);
          this.protocol = p.protocol; this.hostname = p.hostname; this.port = p.port; this.pathname = p.pathname; this.hash = p.hash;
          this.username = p.username; this.password = p.password; this.searchParams = new URLSearchParams(p.search); }
        get host() { return this.hostname + (this.port ? ':' + this.port : ''); }
        get origin() { return this.protocol + '//' + this.host; }
        get search() { const q = this.searchParams.toString(); return q ? '?' + q : ''; }
        set search(value) { this.searchParams = new URLSearchParams(String(value)); }
        get href() { const auth = this.username ? this.username + (this.password ? ':' + this.password : '') + '@' : ''; return this.protocol + '//' + auth + this.host + this.pathname + this.search + this.hash; }
        toString() { return this.href; }
        toJSON() { return this.href; }
      }
      g.URL = URL;
      class Headers {
        constructor(init) { this._map = {}; if (!init) return;
          if (init instanceof Headers) { init.forEach((v, k) => this.append(k, v)); }
          else if (Array.isArray(init)) { init.forEach(p => this.append(p[0], p[1])); }
          else { Object.keys(init).forEach(k => this.append(k, init[k])); } }
        append(k, v) { k = String(k).toLowerCase(); this._map[k] = this._map[k] ? this._map[k] + ', ' + String(v) : String(v); }
        set(k, v) { this._map[String(k).toLowerCase()] = String(v); }
        get(k) { const v = this._map[String(k).toLowerCase()]; return v === undefined ? null : v; }
        has(k) { return String(k).toLowerCase() in this._map; }
        delete(k) { delete this._map[String(k).toLowerCase()]; }
        forEach(fn, self) { Object.keys(this._map).forEach(k => fn.call(self, this._map[k], k, this)); }
        entries() { return Object.keys(this._map).map(k => [k, this._map[k]])[Symbol.iterator](); }
        keys() { return Object.keys(this._map)[Symbol.iterator](); }
        values() { return Object.keys(this._map).map(k => this._map[k])[Symbol.iterator](); }
        [Symbol.iterator]() { return this.entries(); }
      }
      g.Headers = Headers;
      class Response {
        constructor(body, init) { init = init || {}; this._body = body == null ? '' : String(body); this._bytes64 = init.bytes64 || null; this.status = init.status === undefined ? 200 : init.status;
          this.statusText = init.statusText || ''; this.headers = new Headers(init.headers); this.url = init.url || ''; this.ok = this.status >= 200 && this.status < 300;
          this.redirected = false; this.bodyUsed = false; this.type = 'basic'; }
        text() { this.bodyUsed = true; return Promise.resolve(this._body); }
        json() { this.bodyUsed = true; try { return Promise.resolve(JSON.parse(this._body)); } catch (e) { return Promise.reject(e); } }
        arrayBuffer() { this.bodyUsed = true;
          if (this._bytes64) { const bin = g.atob(this._bytes64); const out = new Uint8Array(bin.length); for (let i = 0; i < bin.length; i++) out[i] = bin.charCodeAt(i); return Promise.resolve(out.buffer); }
          return Promise.resolve(new g.TextEncoder().encode(this._body).buffer); }
        clone() { return new Response(this._body, { status: this.status, statusText: this.statusText, headers: this.headers, url: this.url, bytes64: this._bytes64 }); }
      }
      g.Response = Response;
      g.AbortController = class { constructor() { this.signal = { aborted: false, reason: undefined, addEventListener: quiet, removeEventListener: quiet, throwIfAborted: quiet }; } abort(reason) { this.signal.aborted = true; this.signal.reason = reason; } };
      g.AbortSignal = { timeout: function () { return { aborted: false, addEventListener: quiet, removeEventListener: quiet, throwIfAborted: quiet }; } };
      g.fetch = function (input, init) {
        init = init || {};
        const address = typeof input === 'string' ? input : (input && input.url) || (input && input.href) || String(input);
        const headers = new Headers(init.headers || (input && typeof input === 'object' && input.headers) || undefined);
        let body = init.body;
        if (body instanceof URLSearchParams) { if (!headers.has('content-type')) headers.set('content-type', 'application/x-www-form-urlencoded;charset=UTF-8'); body = body.toString(); }
        else if (body != null && typeof body !== 'string') { body = String(body); }
        const flat = {}; headers.forEach((v, k) => { flat[k] = v; });
        return new Promise(function (resolve, reject) {
          if (init.signal && init.signal.aborted) { reject(new Error('The operation was aborted.')); return; }
          nativeFetch(String(address), String(init.method || 'GET'), JSON.stringify(flat), body == null ? null : body,
            function (error, status, statusText, headerText, text, finalURL, bytes64) {
              if (error) { reject(new TypeError(String(error))); return; }
              resolve(new Response(text, { status: status, statusText: statusText, headers: JSON.parse(headerText), url: finalURL, bytes64: bytes64 }));
            });
        });
      };
      g.__reelRun = function (method, queryJSON, optionsJSON, done) {
        let finished = false;
        const finish = function (error, value) { if (finished) return; finished = true; done(error, value); };
        Promise.resolve().then(function () {
          let ext = g.__reelExtension;
          if (typeof ext === 'function' && ext.prototype && (typeof ext.prototype.single === 'function' || typeof ext.prototype.movie === 'function')) { ext = g.__reelExtension = new ext(); }
          if (!ext) throw new Error('the script exports nothing');
          const fn = ext[method];
          if (typeof fn !== 'function') return method === 'test' ? true : [];
          const query = JSON.parse(queryJSON);
          query.fetch = g.fetch;
          return fn.call(ext, query, JSON.parse(optionsJSON));
        }).then(function (value) {
          let text;
          try { text = JSON.stringify(value === undefined ? null : value); } catch (e) { text = 'null'; }
          finish(null, text === undefined ? 'null' : text);
        }, function (error) { finish(String((error && error.message) || error), null); });
      };
    })();
    """#
    // swiftlint:enable line_length
}

/// How each extension's last search went, for the dot beside it in Settings.
@MainActor
@Observable
final class ExtensionActivity {
    static let shared = ExtensionActivity()

    struct Outcome: Equatable {
        var working: Bool
        var message: String?
        var found: Int
        var at: Date
    }

    private(set) var outcomes: [String: Outcome] = [:]

    func record(_ id: String, _ outcome: Outcome) { outcomes[id] = outcome }
    func forget(_ id: String) { outcomes[id] = nil }
}

/// Keeps one runner per installed extension and asks it for releases.
actor ExtensionHost {
    static let shared = ExtensionHost()

    private var runners: [String: ExtensionRunner] = [:]
    private let folder: URL
    private let fetcher: ExtensionNetwork.Fetch
    private let records: Bool

    init(folder: URL = ExtensionStore.folder, fetcher: @escaping ExtensionNetwork.Fetch = ExtensionNetwork.fetch, records: Bool = true) {
        self.folder = folder
        self.fetcher = fetcher
        self.records = records
    }

    private func runner(for item: SourceExtension) throws -> ExtensionRunner {
        let fingerprint = "\(item.id)@\(item.version)@\(item.code.absoluteString)"
        if let existing = runners[item.id], existing.fingerprint == fingerprint, !existing.isStuck { return existing }
        let code = try ExtensionStore.code(for: item.id, in: folder)
        let runner = try ExtensionRunner(id: item.id, code: code, fingerprint: fingerprint, fetcher: fetcher)
        runners[item.id] = runner
        return runner
    }

    func forget(_ id: String) { runners[id] = nil }

    /// Only for a script that has broken and will never answer, so the list can still finish.
    /// A working extension is never cut off: a real search ends long before this.
    static let searchSafetyLimit: Double = 180

    /// The extension's releases for one episode or film: each search it supports, at once.
    func search(_ item: SourceExtension, query: ExtensionQuery, timeout: Double = ExtensionHost.searchSafetyLimit) async throws -> [StreamSource] {
        do {
            let runner = try runner(for: item)
            let queryJSON = try Self.json(query.jsonObject)
            let optionsJSON = try Self.json(item.effectiveSettings.mapValues(\.jsonObject))
            var answers: [Int: Result<String, Error>] = [:]
            await withTaskGroup(of: (Int, Result<String, Error>).self) { group in
                for (index, method) in query.methods.enumerated() {
                    group.addTask {
                        do {
                            return (index, .success(try await runner.call(method.rawValue, queryJSON: queryJSON, optionsJSON: optionsJSON, timeout: timeout)))
                        } catch {
                            return (index, .failure(error))
                        }
                    }
                }
                for await (index, answer) in group { answers[index] = answer }
            }
            var found: [StreamSource] = []
            var firstError: Error?
            for index in answers.keys.sorted() {
                switch answers[index] {
                case let .success(text)?:
                    let json = (try? JSONSerialization.jsonObject(with: Data(text.utf8), options: [.fragmentsAllowed])) ?? [Any]()
                    found += ExtensionResults.sources(json, from: item)
                case let .failure(error)?:
                    if firstError == nil { firstError = error }
                case nil: break
                }
            }
            var seen = Set<String>()
            found = found.filter { seen.insert($0.id).inserted }
            if found.isEmpty, let firstError { throw firstError }
            await record(item.id, working: true, message: nil, found: found.count)
            return found
        } catch is CancellationError {
            // The search was called off (the list closed, a newer search began): says nothing about the extension.
            throw CancellationError()
        } catch {
            await record(item.id, working: false, message: error.localizedDescription, found: 0)
            throw error
        }
    }

    /// Runs the extension's own check, when it has one.
    func test(_ item: SourceExtension, timeout: Double = 20) async throws {
        do {
            let runner = try runner(for: item)
            let options = try Self.json(item.effectiveSettings.mapValues(\.jsonObject))
            let answer = try await runner.call("test", queryJSON: "{}", optionsJSON: options, timeout: timeout)
            if answer == "false" { throw ExtensionError.searchFailed("its own check failed") }
            await record(item.id, working: true, message: nil, found: 0)
        } catch {
            await record(item.id, working: false, message: error.localizedDescription, found: 0)
            throw error
        }
    }

    private func record(_ id: String, working: Bool, message: String?, found: Int) async {
        guard records else { return }
        let outcome = ExtensionActivity.Outcome(working: working, message: message, found: found, at: Date())
        await MainActor.run { ExtensionActivity.shared.record(id, outcome) }
    }

    private static func json(_ object: Any) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: object)
        return String(data: data, encoding: .utf8) ?? "{}"
    }
}
