#if os(iOS)
import CryptoKit
import Foundation
import Network
import Security

/// Turns an Android TV on and opens Reel there, through the remote service that Android TVs and
/// Google TVs have built in (the one Google's own remote app uses). Google doesn't document it for
/// other apps, so some TVs refuse it. It needs a pairing of its own, with a code the TV shows.
///
/// The messages follow what the open source androidtvremote2 (Apache-2.0,
/// github.com/tronikos/androidtvremote2) and its sources worked out; the code here is Reel's.
struct TVRemote: Sendable {
    static let link = "reel://cast"
    /// Where every Android TV has it; the tests put a stand-in elsewhere.
    var pairingPort: UInt16 = 6467
    var remotePort: UInt16 = 6466

    private enum Feature {
        static let ping: UInt64 = 1, key: UInt64 = 2, power: UInt64 = 32, volume: UInt64 = 64, appLink: UInt64 = 512
    }

    /// Set up between `begin` and `finish`: the TV is showing its code.
    struct Pairing: Sendable {
        fileprivate let line: Line
        fileprivate let identity: Identity
        fileprivate let server: Data
        func cancel() { line.socket.close() }
    }

    /// Asks the TV to show its code: six characters, 0 to 9 and A to F.
    func begin(host: String, phoneName: String) async throws -> Pairing {
        let identity = try Identity.load()
        let (line, server) = try await connect(host, pairingPort, identity, pinned: nil)
        do {
            line.write(Self.outer { $0.message(10) { $0.text(1, "atvremote"); $0.text(2, phoneName) } })
            try await line.expect(11)
            let encoding: (inout Proto) -> Void = { $0.number(1, 3); $0.number(2, 6) }  // hexadecimal, six of them
            line.write(Self.outer { $0.message(20) { $0.message(1, encoding); $0.number(3, 1) } })
            try await line.expect(20)
            line.write(Self.outer { $0.message(30) { $0.message(1, encoding); $0.number(2, 1) } })
            try await line.expect(31)
            return Pairing(line: line, identity: identity, server: server)
        } catch {
            line.socket.close()
            throw error
        }
    }

    /// Finishes with the code typed. What comes back identifies the TV from then on.
    func finish(_ pairing: Pairing, code: String) async throws -> String {
        defer { pairing.line.socket.close() }
        guard let client = Self.rsaNumbers(ofCertificate: pairing.identity.certificate), let server = Self.rsaNumbers(ofCertificate: pairing.server),
              let secret = Self.secret(client: client, server: server, code: code) else { throw CastError.wrongCode }
        pairing.line.write(Self.outer { $0.message(40) { $0.bytes(1, secret) } })
        try await pairing.line.expect(41)
        return Self.fingerprint(pairing.server)
    }

    /// Turns the TV on if it's off, then opens Reel. Throws when the TV can't be reached or refuses.
    func open(host: String, pinned: String) async throws {
        let (line, _) = try await connect(host, remotePort, Identity.load(), pinned: pinned)
        defer { line.socket.close() }
        var features = Feature.ping | Feature.key | Feature.power | Feature.volume | Feature.appLink
        var isOn: Bool?
        // The TV asks who this is and says whether it's on before it takes anything.
        while isOn == nil {
            let message = try await line.read(within: 8)
            if let configure = message.message(1) {
                features &= configure.number(1) ?? features
                guard features & Feature.appLink != 0 else { throw CastError(why: .refused, message: "This TV doesn't let a phone open apps.".localized) }
                line.write(Proto.make { $0.message(1) { $0.number(1, features); $0.message(2) { $0.number(3, 1); $0.text(4, "1"); $0.text(5, "atvremote"); $0.text(6, "1.0.0") } } })
            }
            if message.message(2) != nil { line.write(Proto.make { $0.message(2) { $0.number(1, features) } }) }
            Self.answerPing(message, line)
            if let start = message.message(40) { isOn = (start.number(1) ?? 0) != 0 }
        }
        if isOn == false {
            line.write(Proto.make { $0.message(10) { $0.number(1, 26); $0.number(2, 3) } })  // the power key, pressed once
            let deadline = Date().addingTimeInterval(8)
            while Date() < deadline {
                guard let message = try? await line.read(within: max(0.1, deadline.timeIntervalSinceNow)) else { break }
                Self.answerPing(message, line)
                if let on = message.message(40)?.number(1), on != 0 { break }
            }
            try await Task.sleep(nanoseconds: 1_500_000_000)
        } else {
            try await Task.sleep(nanoseconds: 500_000_000)
        }
        line.write(Proto.make { $0.message(90) { $0.text(1, Self.link) } })
        // Closing at once can lose the request.
        try await Task.sleep(nanoseconds: 1_500_000_000)
    }

    private static func answerPing(_ message: Proto.Fields, _ line: Line) {
        if let ping = message.message(8) { line.write(Proto.make { $0.message(9) { $0.number(1, ping.number(1) ?? 0) } }) }
    }

    // MARK: The connection

    /// Messages with their length in front, as a varint, over TLS.
    fileprivate struct Line: Sendable {
        let socket: CastSocket

        func write(_ message: Data) {
            var framed = Proto()
            framed.varint(UInt64(message.count))
            socket.write(framed.data + message)
        }

        func read(within seconds: Double) async throws -> Proto.Fields {
            var size: UInt64 = 0
            for index in 0..<4 {
                let byte = try await socket.read(1, within: seconds)[0]
                size |= UInt64(byte & 0x7f) << (7 * UInt64(index))
                if byte & 0x80 == 0 {
                    guard size <= 256 * 1024 else { throw CastError.protocolError }
                    return try await Proto.Fields(socket.read(Int(size), within: seconds))
                }
            }
            throw CastError.protocolError
        }

        /// The next step of pairing, or an error when the TV says no.
        func expect(_ field: Int) async throws {
            let message = try await read(within: 15)
            if message.number(2) == 402 { throw CastError.wrongCode }
            guard message.number(2) == 200, message.message(field) != nil else {
                throw CastError(why: .refused, message: "The TV refused to pair for turning it on.".localized)
            }
        }
    }

    /// A TV signs its own certificate, so no authority can vouch for it. While pairing, the code
    /// covers it (both certificates go into the secret); after that only the same one is accepted.
    private func connect(_ host: String, _ port: UInt16, _ identity: Identity, pinned: String?) async throws -> (Line, Data) {
        let tls = NWProtocolTLS.Options()
        let options = tls.securityProtocolOptions
        guard let local = sec_identity_create(identity.reference), let port = NWEndpoint.Port(rawValue: port) else { throw CastError.protocolError }
        sec_protocol_options_set_local_identity(options, local)
        let seen = Seen()
        sec_protocol_options_set_verify_block(options, { _, trust, complete in
            let trust = sec_trust_copy_ref(trust).takeRetainedValue()
            let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate]
            guard let first = chain?.first else { complete(false); return }
            let certificate = SecCertificateCopyData(first) as Data
            seen.set(certificate)
            complete(pinned == nil || Self.fingerprint(certificate) == pinned)
        }, DispatchQueue(label: "community.reel.cast.tls"))
        let tcp = NWProtocolTCP.Options()
        tcp.connectionTimeout = 4
        let socket = CastSocket(to: .hostPort(host: NWEndpoint.Host(host), port: port), using: NWParameters(tls: tls, tcp: tcp))
        try await socket.open(within: 8)
        guard let server = seen.get() else { socket.close(); throw CastError.protocolError }
        return (Line(socket: socket), server)
    }

    private final class Seen: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Data?
        func set(_ data: Data) { lock.withLock { value = data } }
        func get() -> Data? { lock.withLock { value } }
    }

    // MARK: The proof

    static func fingerprint(_ certificate: Data) -> String { CastCrypto.sha256(certificate).base64EncodedString() }

    /// The proof both sides can make from the code and the two certificates' keys; nil when the code can't be right.
    static func secret(client: (modulus: Data, exponent: Data), server: (modulus: Data, exponent: Data), code: String) -> Data? {
        let digits = code.filter { !$0.isWhitespace }.uppercased()
        guard digits.count == 6, digits.allSatisfy({ "0123456789ABCDEF".contains($0) }) else { return nil }
        let characters = Array(digits)
        let bytes = stride(from: 0, to: 6, by: 2).compactMap { UInt8(String(characters[$0...($0 + 1)]), radix: 16) }
        let hash = CastCrypto.sha256(client.modulus, client.exponent, server.modulus, server.exponent, Data(bytes[1...2]))
        return hash.first == bytes[0] ? hash : nil
    }

    /// The two numbers of a certificate's RSA key.
    static func rsaNumbers(ofCertificate der: Data) -> (modulus: Data, exponent: Data)? {
        guard let certificate = SecCertificateCreateWithData(nil, der as CFData), let key = SecCertificateCopyKey(certificate),
              let raw = SecKeyCopyExternalRepresentation(key, nil) as Data? else { return nil }
        return rsaNumbers(ofKey: raw)
    }

    /// A key as PKCS#1 writes it: a sequence of the modulus and the exponent.
    static func rsaNumbers(ofKey der: Data) -> (modulus: Data, exponent: Data)? {
        var reader = DER.Reader(Data(der))
        guard var inside = reader.next(0x30).map({ DER.Reader($0) }), let modulus = inside.next(0x02), let exponent = inside.next(0x02) else { return nil }
        func plain(_ number: Data) -> Data { number.count > 1 && number.first == 0 ? Data(number.dropFirst()) : number }
        return (plain(modulus), plain(exponent))
    }

    /// A pairing message: version 2, status OK, and one step.
    static func outer(_ build: (inout Proto) -> Void) -> Data { Proto.make { $0.number(1, 2); $0.number(2, 200); build(&$0) } }

    // MARK: Who this phone is

    /// Who this phone is to a TV's remote service: a key and a certificate it signed itself, kept in the Keychain.
    struct Identity: @unchecked Sendable {
        let reference: SecIdentity
        let certificate: Data

        private static let label = "Reel TV remote"

        static func load() throws -> Identity {
            if let found = find() { return found }
            try make()
            guard let made = find() else { throw failed(errSecItemNotFound) }
            return made
        }

        private static func find() -> Identity? {
            let query: [String: Any] = [kSecClass as String: kSecClassIdentity, kSecAttrLabel as String: label,
                                        kSecReturnRef as String: true, kSecMatchLimit as String: kSecMatchLimitOne]
            var result: CFTypeRef?
            guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let result, CFGetTypeID(result) == SecIdentityGetTypeID() else { return nil }
            let identity = result as! SecIdentity
            var certificate: SecCertificate?
            guard SecIdentityCopyCertificate(identity, &certificate) == errSecSuccess, let certificate else { return nil }
            return Identity(reference: identity, certificate: SecCertificateCopyData(certificate) as Data)
        }

        private static func make() throws {
            // Leftovers of an attempt that stopped halfway would never match each other.
            for kind in [kSecClassKey, kSecClassCertificate] {
                SecItemDelete([kSecClass as String: kind, kSecAttrLabel as String: label] as CFDictionary)
            }
            let attributes: [String: Any] = [
                kSecAttrKeyType as String: kSecAttrKeyTypeRSA, kSecAttrKeySizeInBits as String: 2048, kSecAttrLabel as String: label,
                kSecPrivateKeyAttrs as String: [kSecAttrIsPermanent as String: true, kSecAttrLabel as String: label,
                                                kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock] as [String: Any],
            ]
            guard let key = SecKeyCreateRandomKey(attributes as CFDictionary, nil), let publicKey = SecKeyCopyPublicKey(key),
                  let raw = SecKeyCopyExternalRepresentation(publicKey, nil) as Data? else { throw failed(errSecParam) }
            let name = "reel-" + CastCrypto.random(6).map { String(format: "%02x", $0) }.joined()
            let der = try SelfSigned.certificate(name: name, rsaKey: raw, from: Date()) { body in
                guard let signature = SecKeyCreateSignature(key, .rsaSignatureMessagePKCS1v15SHA256, body as CFData, nil) as Data? else { throw failed(errSecParam) }
                return signature
            }
            guard let certificate = SecCertificateCreateWithData(nil, der as CFData) else { throw failed(errSecDecode) }
            let status = SecItemAdd([kSecClass as String: kSecClassCertificate, kSecValueRef as String: certificate, kSecAttrLabel as String: label,
                                     kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock] as CFDictionary, nil)
            guard status == errSecSuccess || status == errSecDuplicateItem else { throw failed(status) }
        }

        private static func failed(_ status: OSStatus) -> CastError {
            AppLog.record("Turn on a TV", "This phone's certificate couldn't be made (\(status))")
            return CastError(why: .refused, message: "This phone couldn't get ready to turn the TV on.".localized)
        }
    }
}

/// The few parts of Protocol Buffers these messages use.
struct Proto {
    private(set) var data = Data()

    static func make(_ build: (inout Proto) -> Void) -> Data {
        var proto = Proto()
        build(&proto)
        return proto.data
    }

    mutating func varint(_ value: UInt64) {
        var rest = value
        while rest > 0x7f { data.append(UInt8(rest & 0x7f) | 0x80); rest >>= 7 }
        data.append(UInt8(rest))
    }

    mutating func number(_ field: Int, _ value: UInt64) { varint(UInt64(field) << 3); varint(value) }
    mutating func bytes(_ field: Int, _ value: Data) { varint(UInt64(field) << 3 | 2); varint(UInt64(value.count)); data.append(value) }
    mutating func text(_ field: Int, _ value: String) { bytes(field, Data(value.utf8)) }
    mutating func message(_ field: Int, _ build: (inout Proto) -> Void) { bytes(field, Self.make(build)) }

    /// A message read back: the last value of each field.
    struct Fields {
        private var numbers: [Int: UInt64] = [:]
        private var parts: [Int: Data] = [:]

        init(_ data: Data) throws {
            let bytes = [UInt8](data)
            var at = 0
            func varint() throws -> UInt64 {
                var value: UInt64 = 0
                for index in 0..<10 {
                    guard at < bytes.count else { throw CastError.protocolError }
                    let byte = bytes[at]
                    at += 1
                    value |= UInt64(byte & 0x7f) << (7 * UInt64(index))
                    if byte & 0x80 == 0 { return value }
                }
                throw CastError.protocolError
            }
            while at < bytes.count {
                let tag = try varint()
                guard let field = Int(exactly: tag >> 3) else { throw CastError.protocolError }
                switch tag & 7 {
                case 0: numbers[field] = try varint()
                case 1: at += 8
                case 2:
                    guard let size = Int(exactly: try varint()), size <= bytes.count - at else { throw CastError.protocolError }
                    parts[field] = Data(bytes[at..<(at + size)])
                    at += size
                case 5: at += 4
                default: throw CastError.protocolError
                }
            }
        }

        func number(_ field: Int) -> UInt64? { numbers[field] }
        func bytes(_ field: Int) -> Data? { parts[field] }
        func message(_ field: Int) -> Fields? { parts[field].flatMap { try? Fields($0) } }
    }
}

/// Just enough of DER to write a certificate and read a key.
enum DER {
    static func tagged(_ tag: UInt8, _ content: Data) -> Data {
        let size = content.count
        var out = Data([tag])
        if size < 0x80 { out.append(UInt8(size)) }
        else if size < 0x100 { out.append(contentsOf: [0x81, UInt8(size)]) }
        else { out.append(contentsOf: [0x82, UInt8(size >> 8), UInt8(size & 0xff)]) }
        return out + content
    }

    static func sequence(_ parts: Data...) -> Data { tagged(0x30, parts.reduce(Data(), +)) }

    struct Reader {
        private let bytes: [UInt8]
        private var at = 0
        init(_ data: Data) { bytes = [UInt8](data) }

        /// The content of the next element, when it has this tag.
        mutating func next(_ tag: UInt8) -> Data? {
            guard at + 1 < bytes.count, bytes[at] == tag else { return nil }
            var size = Int(bytes[at + 1])
            at += 2
            if size & 0x80 != 0 {
                let count = size & 0x7f
                guard (1...4).contains(count), at + count <= bytes.count else { return nil }
                size = bytes[at..<(at + count)].reduce(0) { $0 << 8 | Int($1) }
                at += count
            }
            guard size <= bytes.count - at else { return nil }
            defer { at += size }
            return Data(bytes[at..<(at + size)])
        }
    }
}

/// A certificate signed with its own key, written out byte by byte: iOS has no call for one.
enum SelfSigned {
    static func certificate(name: String, rsaKey: Data, from: Date, sign: (Data) throws -> Data) throws -> Data {
        let null = Data([5, 0])
        let algorithm = DER.sequence(DER.tagged(0x06, Data([0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x01, 0x0b])), null)  // sha256WithRSAEncryption
        let keyKind = DER.sequence(DER.tagged(0x06, Data([0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x01, 0x01])), null)   // rsaEncryption
        let publicKey = DER.sequence(keyKind, DER.tagged(0x03, Data([0]) + rsaKey))
        let subject = DER.sequence(DER.tagged(0x31, DER.sequence(DER.tagged(0x06, Data([0x55, 0x04, 0x03])), DER.tagged(0x0c, Data(name.utf8)))))
        // A day early, for a TV whose clock is behind.
        let validity = DER.sequence(time(from.addingTimeInterval(-86_400)), time(from.addingTimeInterval(20 * 365 * 86_400)))
        let serial = DER.tagged(0x02, Data([1]) + CastCrypto.random(8))
        let version = DER.tagged(0xa0, DER.tagged(0x02, Data([2])))
        // Marked as its own authority and named, as the remotes TVs are known to work with do.
        let authority = DER.sequence(DER.tagged(0x06, Data([0x55, 0x1d, 0x13])), DER.tagged(0x04, DER.sequence(Data([1, 1, 0xff]), DER.tagged(0x02, Data([0])))))
        let names = DER.sequence(DER.tagged(0x06, Data([0x55, 0x1d, 0x11])), DER.tagged(0x04, DER.sequence(DER.tagged(0x82, Data(name.utf8)))))
        let extensions = DER.tagged(0xa3, DER.sequence(authority, names))
        let body = DER.sequence(version, serial, algorithm, subject, validity, subject, publicKey, extensions)
        return DER.sequence(body, algorithm, DER.tagged(0x03, Data([0]) + (try sign(body))))
    }

    /// With two digits for the year, as certificates write dates before 2050.
    private static func time(_ date: Date) -> Data {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyMMddHHmmss'Z'"
        return DER.tagged(0x17, Data(formatter.string(from: date).utf8))
    }
}
#endif
