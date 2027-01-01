#if os(iOS)
import CryptoKit
import Foundation
import Security
import Testing
@testable import Reel

/// A connection whose other side was recorded: reads come from the recording, writes are kept.
private final class RecordedWire: CastWire, @unchecked Sendable {
    private let lock = NSLock()
    private var left: Data
    private var sent = Data()
    init(_ data: Data) { left = data }
    var written: Data { lock.withLock { sent } }
    var isDone: Bool { lock.withLock { left.isEmpty } }
    func write(_ data: Data) { lock.withLock { sent.append(data) } }
    func read(_ count: Int, within seconds: Double) async throws -> Data {
        try lock.withLock {
            guard left.count >= count else { throw CastError.closed }
            defer { left = Data(left.dropFirst(count)) }
            return Data(left.prefix(count))
        }
    }
    func close() {}
}

private final class Nonces: @unchecked Sendable {
    private let lock = NSLock()
    private var left: [Data]
    init(_ nonces: [String]) { left = nonces.compactMap { Data(base64Encoded: $0) } }
    func next() -> Data { lock.withLock { left.removeFirst() } }
}

/// The phone's side of a conversation recorded by the Android app's own code (CastVectorTests.kt):
/// if the two ever differ by a byte, an iPhone and an Android TV couldn't talk.
struct CastVectorTests {
    private struct Keys: Decodable { let secret: String }
    private struct Talk: Decodable {
        let phone: Keys
        let phoneNonces: [String]
        let toTV: String
        let toPhone: String
    }
    private struct Vector: Decodable {
        let code: String
        let pairKey: String
        let pairing: Talk
        let playing: Talk
        let play: String
    }
    private final class Here {}

    private func vector() throws -> Vector {
        let url = try #require(Bundle(for: Here.self).url(forResource: "cast-vector", withExtension: "json"))
        return try JSONDecoder().decode(Vector.self, from: Data(contentsOf: url))
    }

    private func dice(_ talk: Talk) throws -> CastDice {
        let key = try P256.KeyAgreement.PrivateKey(rawRepresentation: #require(Data(base64Encoded: talk.phone.secret)))
        let nonces = Nonces(talk.phoneNonces)
        return CastDice(keyPair: { key }, nonce: { nonces.next() })
    }

    @Test func pairingMatchesAndroidByteForByte() async throws {
        let vector = try vector()
        let wire = RecordedWire(try #require(Data(base64Encoded: vector.pairing.toPhone)))
        let dice = try dice(vector.pairing)
        let greeting = try await CastHandshake.greet(wire, phoneID: "phone-0001", phoneName: "Test iPhone", pairKey: nil, dice: dice)
        #expect(greeting.tvName == "Living Room TV")
        let key = try await CastHandshake.prove(greeting.channel, code: "402 913", dice: dice)
        #expect(key.base64EncodedString() == vector.pairKey)
        #expect(try await greeting.channel.receive(within: 1).t == "paired")
        #expect(try await greeting.channel.receive(within: 1).t == "ready")
        greeting.channel.send(CastMessage(t: "hi", version: "1.0"))
        #expect(wire.written.base64EncodedString() == vector.pairing.toTV)
        #expect(wire.isDone)
    }

    @Test func aPairedPhoneReadsWhatTheTVSays() async throws {
        let vector = try vector()
        let wire = RecordedWire(try #require(Data(base64Encoded: vector.playing.toPhone)))
        let key = try #require(Data(base64Encoded: vector.pairKey))
        let channel = try await CastHandshake.greet(wire, phoneID: "phone-0001", phoneName: "", pairKey: key, dice: dice(vector.playing)).channel
        #expect(try await channel.receive(within: 1).name == "Living Room TV")
        channel.trust()
        channel.send(CastMessage(t: "hi", version: "1.0"))
        let state = try #require(try await channel.receive(within: 1).state)
        #expect(state.status == "playing" && state.at == 75.25 && state.duration == 2880 && state.nextReady && state.isActive)
        #expect(state.audio == [CastTrack(id: "1", label: "English · 5.1", language: "en")])
        let seen = try #require(try await channel.receive(within: 1).seen?.first)
        #expect(seen.id == "tt0903747:1:2" && seen.at == 2871 && seen.seenAt == 1_798_800_000.5)
        channel.send(CastMessage(t: "got", got: [seen.id]))
        #expect(wire.written.base64EncodedString() == vector.playing.toTV)
    }

    @Test func aWrongCodeStopsAndSaysSo() async throws {
        let vector = try vector()
        let wire = RecordedWire(try #require(Data(base64Encoded: vector.pairing.toPhone)))
        let dice = try dice(vector.pairing)
        let channel = try await CastHandshake.greet(wire, phoneID: "phone-0001", phoneName: "Test iPhone", pairKey: nil, dice: dice).channel
        await #expect(throws: CastError.wrongCode) { try await CastHandshake.prove(channel, code: "502913", dice: dice) }
    }

    @Test func someoneWithoutThePairingKeyReadsNothing() async throws {
        let vector = try vector()
        let wire = RecordedWire(try #require(Data(base64Encoded: vector.playing.toPhone)))
        let channel = try await CastHandshake.greet(wire, phoneID: "phone-0001", phoneName: "", pairKey: Data(count: 32), dice: dice(vector.playing)).channel
        await #expect(throws: CastError.protocolError) { try await channel.receive(within: 1) }
    }

    @Test func playIsWrittenTheWayTheTVTestsReadIt() throws {
        let target = PlaybackTarget(
            item: MediaItem(id: "tt0903747", kind: .series, name: "Breaking Bad", poster: URL(string: "https://images.example/p/tt0903747.jpg"), year: "2008", genres: ["Crime"]),
            episode: Episode(id: "tt0903747:1:2", season: 1, number: 2, title: "Cat’s in the Bag… / \"Один\""))
        let play = CastPlay(id: "play-1", target: target, url: "https://cdn.example/dl/abc/File%20Name.mkv?token=signed", quality: "2160p",
                            release: "Show.S01E02.2160p", size: "12.5 GB", fileBytes: 13_421_772_800, at: 61.5, audio: ["eng", "en"])
        let written = try String(decoding: CastMessage(t: "play", play: play).encoded(), as: UTF8.self)
        #expect(written == (try vector().play))
    }
}

/// What may leave the phone: a video's own address, for every debrid service alike, and never a key.
/// The same checks as the Android app's CastLinkTests.
@MainActor
@Suite(.serialized)
struct CastLinkTests {
    private static let services = DebridService.allCases.filter { $0 != .none }
    private static func key(_ service: DebridService) -> String { "KEY\(service.rawValue.uppercased())0123456789" }
    private var accounts: [DebridLink] { Self.services.map { DebridLink(service: $0, key: Self.key($0)) } }

    private func source(tag: String? = "RD+", host: String? = "addon.example") -> StreamSource {
        StreamSource(id: "x", addon: "Addon", addonHost: host, quality: "1080p", tags: [], release: "Film", file: nil, size: nil, sizeBytes: 0,
                     seeders: nil, provider: nil, languages: nil, debridTag: tag, cached: true, url: nil, infoHash: nil, fileIndex: nil, bingeGroup: nil)
    }

    private func send(_ address: String, redirects: [String: String] = [:], source: StreamSource? = nil, accounts: [DebridLink]? = nil,
                      addons: [StreamAddon] = []) async throws -> String {
        try await CastLink.forTV(#require(URL(string: address)), source: source ?? self.source(), accounts: accounts ?? self.accounts, addons: addons) { url in
            if let to = redirects[url.absoluteString] { return (302, to) }
            return (url.path.contains("/gone/") ? 404 : 200, nil)
        }.absoluteString
    }

    private func refused(_ address: String, source: StreamSource? = nil, accounts: [DebridLink]? = nil, addons: [StreamAddon] = [],
                         _ place: SourceLocation = #_sourceLocation) async {
        await #expect(throws: CastLink.keyInside, sourceLocation: place) { try await send(address, source: source, accounts: accounts, addons: addons) }
    }

    @Test func everyServiceEndsAtTheVideoWithNoKey() async throws {
        #expect(Self.services.count > 4)
        for service in Self.services {
            let name = service.rawValue, key = Self.key(service)
            let first = "https://addon.example/resolve/\(name)/\(key)/hash/null/0/Film.mkv"
            // Some services' own API takes the key again on the way to the file.
            let second = "https://api.\(name).example/v1/requestdl?token=\(key)&file_id=1&redirect=true"
            let file = "https://cdn.\(name).example/dl/abc123/Film.mkv?token=signed-for-this-file"
            let redirects = [first: second, second: file]
            #expect(try await send(first, redirects: redirects) == file)
            #expect(try await send(second, redirects: redirects) == file)
        }
    }

    @Test func aLinkThatKeepsTheKeyIsNeverSentWhicheverServiceItBelongsTo() async {
        for service in Self.services {
            let key = Self.key(service)
            await refused("https://api.\(service.rawValue).example/file?token=\(key)")
            await refused("https://cdn.example/\(key)/Film.mkv")
            await refused("https://cdn.example/dl?u=" + key.utf8.map { String(format: "%%%02X", $0) }.joined())
            let config = Data(#"{"service":"\#(service.rawValue)","apiKey":"\#(key)"}"#.utf8).base64EncodedString()
                .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
            await refused("https://cdn.example/p/\(config)/Film.mkv")
            await refused("https://cdn.example/dl?d=" + Data("id:\(key)".utf8).base64EncodedString().replacingOccurrences(of: "=", with: "%3D"))
        }
    }

    @Test func aKeyInAnAddonsAddressCountsToo() async throws {
        let comet = Data(#"{"debridService":"torbox","debridApiKey":"ONLYINCOMET999"}"#.utf8).base64EncodedString()
        var off = StreamAddon(id: "comet", name: "Comet", base: "https://comet.example/\(comet)", types: [])
        off.enabled = false
        let addons = [StreamAddon(id: "com.stremio.torrentio.addon", name: "Torrentio", base: "https://torrentio.example/sort=size%7Crealdebrid=ONLYINTORRENTIO1", types: []),
                      off, StreamAddon(id: "other", name: "Other", base: "https://other.example/stremio/0f1e2d3c4b5a69788796a5b4c3d2e1f0/manifest", types: [])]
        await refused("https://cdn.example/f?k=ONLYINTORRENTIO1", accounts: [], addons: addons)
        await refused("https://cdn.example/f?k=ONLYINCOMET999", accounts: [], addons: addons)
        await refused("https://cdn.example/0f1e2d3c4b5a69788796a5b4c3d2e1f0/Film.mkv", accounts: [], addons: addons)
        #expect(try await send("https://cdn.example/f/Film.mkv", accounts: [], addons: addons) == "https://cdn.example/f/Film.mkv")
    }

    @Test func aDebridReleaseThatNeverLeavesTheAddonIsNotSent() async throws {
        let addons = [StreamAddon(id: "proxy", name: "Proxy", base: "https://addon.example", types: [])]
        await refused("https://addon.example/playback/opaque", addons: addons)
        #expect(try await send("https://addon.example/files/Film.mp4", source: source(tag: nil), addons: addons) == "https://addon.example/files/Film.mp4")
    }

    @Test func otherSignsOfAnAccountStopItToo() async {
        await refused("https://user:password@files.example/Film.mkv")
        await refused("https://api.example/files/1/download?oauth_token=SOMEONEELSES")
        await refused("https://api.example/f?apikey=x")
    }

    @Test func whatCannotPlayOnTheTVSaysWhy() async {
        await #expect(throws: CastError.self) { try await send("http://127.0.0.1:8080/Film.mkv") }
        await #expect(throws: ResolveError.downloading) {
            try await send("https://addon.example/resolve/x", redirects: ["https://addon.example/resolve/x": "https://addon.example/videos/downloading_v2.mp4"])
        }
        await #expect(throws: HTTPError.self) { try await send("https://cdn.example/gone/Film.mkv") }
        await #expect(throws: ResolveError.self) {
            try await send("https://cdn.example/a", redirects: ["https://cdn.example/a": "https://cdn.example/b", "https://cdn.example/b": "https://cdn.example/a"])
        }
    }

    @Test func theTitleSentHasNoPictureWithAKeyInIt() {
        let item = MediaItem(id: "tt1", kind: .movie, name: "Film", poster: URL(string: "https://posters.example/\(Self.key(.torbox))/tt1.jpg"),
                             background: URL(string: "https://images.example/b.jpg"))
        let sent = PlaybackTarget(item: item, episode: nil).forTV(secrets: CastLink.secrets(accounts: accounts, addons: []))
        #expect(sent.item.poster == nil)
        #expect(sent.item.background?.absoluteString == "https://images.example/b.jpg")
    }
}

/// Turning a TV on: the certificate this phone signs for itself, and the proof made from the code.
struct TVRemoteTests {
    private func certificate() throws -> Data {
        var error: Unmanaged<CFError>?
        let key = try #require(SecKeyCreateRandomKey([kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeySizeInBits: 2048] as CFDictionary, &error))
        let raw = try #require(SecKeyCopyPublicKey(key).flatMap { SecKeyCopyExternalRepresentation($0, nil) as Data? })
        let der = try SelfSigned.certificate(name: "Reel test", rsaKey: raw, from: Date()) { body in
            try #require(SecKeyCreateSignature(key, .rsaSignatureMessagePKCS1v15SHA256, body as CFData, nil) as Data?)
        }
        // The key inside is the one that signed it.
        let numbers = try #require(TVRemote.rsaNumbers(ofCertificate: der))
        #expect(numbers.modulus.count == 256 && numbers.exponent == Data([1, 0, 1]))
        #expect(numbers.modulus == TVRemote.rsaNumbers(ofKey: raw)?.modulus)
        return der
    }

    @Test func itsOwnCertificateIsOneIOSAccepts() throws {
        let der = try certificate()
        let made = try #require(SecCertificateCreateWithData(nil, der as CFData))
        #expect(SecCertificateCopySubjectSummary(made) as String? == "Reel test")
        // Trusted when it's its own authority: the signature and the dates are right.
        var trust: SecTrust?
        #expect(SecTrustCreateWithCertificates(made, SecPolicyCreateBasicX509(), &trust) == errSecSuccess)
        let whole = try #require(trust)
        SecTrustSetAnchorCertificates(whole, [made] as CFArray)
        #expect(SecTrustEvaluateWithError(whole, nil))
    }

    @Test func theCodeIsCheckedBeforeItIsSent() throws {
        let phone = try #require(TVRemote.rsaNumbers(ofCertificate: certificate()))
        let tv = try #require(TVRemote.rsaNumbers(ofCertificate: certificate()))
        let right = (0...255).map { String(format: "%02Xa7f0", $0) }.filter { TVRemote.secret(client: phone, server: tv, code: $0) != nil }
        // Its first two characters check the other four.
        #expect(right.count == 1)
        #expect(TVRemote.secret(client: phone, server: tv, code: right[0].uppercased())?.count == 32)
        #expect(TVRemote.secret(client: tv, server: phone, code: right[0]) != TVRemote.secret(client: phone, server: tv, code: right[0]))
        #expect(TVRemote.secret(client: phone, server: tv, code: "12345") == nil)
        #expect(TVRemote.secret(client: phone, server: tv, code: "12345G") == nil)
    }

    @Test func messagesReadBack() throws {
        let fields = try Proto.Fields(Proto.make { $0.number(1, 300); $0.message(40) { $0.text(1, "reel://cast"); $0.number(2, .max) } })
        #expect(fields.number(1) == 300)
        #expect(fields.message(40)?.bytes(1) == Data("reel://cast".utf8))
        #expect(fields.message(40)?.number(2) == .max)
        #expect(throws: CastError.self) { try Proto.Fields(Data([0x0a, 0x7f, 1])) }
        #expect(throws: CastError.self) { try Proto.Fields(Data(repeating: 0xff, count: 12)) }
    }
}

/// The TVs a phone knows.
@MainActor
struct CastPairingsTests {
    @Test func aPairingIsKeptAndForgotten() throws {
        final class Box: @unchecked Sendable { var kept: [String: String] = [:] }
        let box = Box()
        let secrets = SecretStore(read: { box.kept[$0] }, write: { box.kept[$1] = $0.isEmpty ? nil : $0 })
        let defaults = try #require(UserDefaults(suiteName: "cast-tests-\(UUID().uuidString)"))
        let pairings = CastPairings(defaults: defaults, secrets: secrets)
        let key = CastCrypto.random(32)
        pairings.add(CastPeer(id: "tv-000001", name: "TV"), key: key)
        pairings.update("tv-000001") { $0.host = "192.168.1.5" }
        // The key isn't where the list is.
        #expect(!String(decoding: defaults.data(forKey: "cast.tvs") ?? Data(), as: UTF8.self).contains(key.base64EncodedString()))
        let again = CastPairings(defaults: defaults, secrets: secrets)
        #expect(again.peers.map(\.host) == ["192.168.1.5"])
        #expect(again.key("tv-000001") == key)
        #expect(again.myID == pairings.myID)
        again.remove("tv-000001")
        #expect(again.peers.isEmpty && again.key("tv-000001") == nil && box.kept.isEmpty)
    }
}
#endif
