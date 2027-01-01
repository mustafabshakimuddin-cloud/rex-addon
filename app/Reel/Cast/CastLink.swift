#if os(iOS)
import Foundation

/// Makes sure the address a TV gets is only the video's. Whatever debrid service or addon it came
/// from, it goes through the same two steps: every redirect is followed here on the phone, since
/// the ones on the way can carry the account's key, and the address at the end is searched for
/// every key this phone holds. An address that still has one is never sent.
enum CastLink {
    private static let maxRedirects = 8
    /// Shorter text turns up in addresses by chance.
    private static let shortestSecret = 8
    private static let keyParameters: Set<String> = ["apikey", "api_key", "oauth_token", "access_token", "debridapikey", "agent_apikey"]
    /// Words addon addresses use between the parts that matter.
    private static let plainSegments: Set<String> = ["manifest.json", "stremio", "configure", "addon", "stream"]

    static let keyInside = CastError(why: .keyInLink, message: "This release only plays through a link with your key in it, so it wasn't sent to the TV. Try another release.".localized)

    /// One request, headers only: its status and where it redirects. Tests answer it themselves.
    typealias Hop = @Sendable (URL) async throws -> (status: Int, location: String?)

    static let hop: Hop = { url in
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 90)
        request.setValue(HTTP.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("*/*", forHTTPHeaderField: "Accept")
        let (bytes, response) = try await HTTP.session.bytes(for: request, delegate: RedirectStopper.shared)
        bytes.task.cancel()
        guard let http = response as? HTTPURLResponse else { throw ResolveError.unexpected("no response") }
        return (http.statusCode, http.value(forHTTPHeaderField: "Location"))
    }

    /// The video's own address, free of every key, or an error that says why it can't be sent.
    @MainActor
    static func forTV(_ url: URL, source: StreamSource, settings: AppSettings) async throws -> URL {
        try await forTV(url, source: source, accounts: settings.debridAccounts, addons: settings.addons)
    }

    static func forTV(_ url: URL, source: StreamSource, accounts: [DebridLink], addons: [StreamAddon], hop: Hop = CastLink.hop) async throws -> URL {
        let secrets = secrets(accounts: accounts, addons: addons)
        let final = try await follow(url, hop: hop)
        if holdsSecret(final.absoluteString, secrets: secrets) || staysOnAddon(final, source: source, addons: addons) { throw keyInside }
        let host = final.host() ?? ""
        if final.isFileURL || host == "localhost" || host == "::1" || host.hasPrefix("127.") {
            throw CastError(why: .refused, message: "This file is on your phone, so the TV can't open it. Pick a release from the list.".localized)
        }
        return final
    }

    /// Follows every redirect, reading headers only.
    static func follow(_ url: URL, hop: Hop = CastLink.hop) async throws -> URL {
        var address = url
        guard address.scheme == "https" || address.scheme == "http" else { return address }
        for _ in 0..<maxRedirects {
            let (status, location) = try await hop(address)
            guard (300..<400).contains(status) else {
                if (200..<300).contains(status) { return address }
                throw HTTPError.status(status, address)
            }
            guard let location, let next = URL(string: location, relativeTo: address)?.absoluteURL else { throw ResolveError.unexpected("a redirect to nowhere") }
            if let failure = ResolveError(errorVideo: next) { throw failure }
            address = next
        }
        throw ResolveError.unexpected("too many redirects")
    }

    /// Every key on this phone that an address could carry, from every account and addon, on or off.
    @MainActor
    static func secrets(_ settings: AppSettings) -> Set<String> {
        secrets(accounts: settings.debridAccounts, addons: settings.addons)
    }

    static func secrets(accounts: [DebridLink], addons: [StreamAddon]) -> Set<String> {
        var found = Set(accounts.map { $0.key.trimmingCharacters(in: .whitespacesAndNewlines) })
        let all = addons.map { addon in var on = addon; on.enabled = true; return on }
        found.formUnion(Addons.linkedAccounts(all).map { $0.key.trimmingCharacters(in: .whitespacesAndNewlines) })
        // Whatever an addon's address has been configured with: options, or an account in one piece.
        for segment in addons.flatMap({ segments($0.base) }) {
            let decoded = decode(segment)
            found.insert(segment)
            found.insert(decoded)
            if decoded.contains("=") {
                for option in decoded.split(separator: "|") {
                    found.insert(option.firstIndex(of: "=").map { String(option[option.index(after: $0)...]) } ?? String(option))
                }
            }
        }
        return found.filter { $0.count >= shortestSecret }
    }

    /// The parts of an addon's address that look like settings rather than words.
    private static func segments(_ base: String) -> [String] {
        let rest = base.range(of: "://").map { String(base[$0.upperBound...]) } ?? base
        return rest.split(separator: "/").dropFirst().map(String.init).filter { segment in
            (segment.count >= 16 && !plainSegments.contains(segment.lowercased())) || segment.contains("=") || segment.contains("|")
        }
    }

    /// Whether an address has one of the secrets in it, plainly, percent-encoded or inside base64.
    static func holdsSecret(_ url: String, secrets: Set<String>) -> Bool {
        let parts = URLComponents(string: url)
        if parts?.user != nil || parts?.password != nil { return true }
        let query = url.firstIndex(of: "?").map { String(url[url.index(after: $0)...]) } ?? ""
        let names = query.split(separator: "&").map { $0.prefix { $0 != "=" }.lowercased() }
        if names.contains(where: keyParameters.contains) { return true }
        var texts = [url, decode(url), decode(decode(url))]
        for part in url.split(whereSeparator: { "/?&=#.;,".contains($0) }).map(String.init) {
            for text in Set([part, decode(part)]) {
                if let inside = unpack(text) { texts.append(inside) }
            }
        }
        return secrets.contains { secret in
            secret.count >= shortestSecret && texts.contains { $0.range(of: secret, options: .caseInsensitive) != nil }
        }
    }

    /// A debrid release that ends on the addon's own server plays through the account the addon
    /// holds, even where the address hides the key: it counts as having it.
    private static func staysOnAddon(_ url: URL, source: StreamSource, addons: [StreamAddon]) -> Bool {
        guard let host = url.host()?.lowercased() else { return false }
        let here = addons.filter { URLComponents(string: $0.base)?.host?.lowercased() == host }
        guard !here.isEmpty || source.addonHost?.lowercased() == host else { return false }
        return source.debridTag != nil || here.contains { !segments($0.base).isEmpty }
    }

    private static func decode(_ text: String) -> String { text.removingPercentEncoding ?? text }

    private static func unpack(_ text: String) -> String? {
        guard text.count >= 12 else { return nil }
        var normal = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while normal.hasSuffix("=") { normal.removeLast() }
        normal += String(repeating: "=", count: (4 - normal.count % 4) % 4)
        return Data(base64Encoded: normal).flatMap { String(data: $0, encoding: .isoLatin1) }
    }
}
#endif
