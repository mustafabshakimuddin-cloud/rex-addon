#if os(iOS)
import CryptoKit
import Foundation
import Network

/// Bytes to and from a TV.
protocol CastWire: Sendable {
    /// Queued in the order called.
    func write(_ data: Data)
    /// Exactly this many bytes. Takes the connection down when they don't come in time.
    func read(_ count: Int, within seconds: Double) async throws -> Data
    func close()
}

/// A connection to another device, as calls that wait.
final class CastSocket: CastWire, @unchecked Sendable {
    private let connection: NWConnection
    private let queue = DispatchQueue(label: "community.reel.cast")

    init(to endpoint: NWEndpoint, using parameters: NWParameters? = nil) {
        connection = NWConnection(to: endpoint, using: parameters ?? Self.plain)
    }

    /// The other end of one, for the tests' stand-in TV.
    init(_ connection: NWConnection) { self.connection = connection }

    private static var plain: NWParameters {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.connectionTimeout = 5
        return NWParameters(tls: nil, tcp: tcp)
    }

    /// Where the other device answered, to find it again without asking the network.
    var place: (host: String, port: UInt16)? {
        guard case let .hostPort(host, port)? = connection.currentPath?.remoteEndpoint else { return nil }
        // Without the interface iOS adds ("192.168.1.5%en0"), which changes from one Wi-Fi to the next.
        if case let .ipv4(address) = host { return (address.rawValue.map(String.init).joined(separator: "."), port.rawValue) }
        return ("\(host)", port.rawValue)
    }

    func open(within seconds: Double) async throws {
        let timer = expire(after: seconds)
        defer { timer.cancel() }
        let connection = connection
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let once = Once()
                connection.stateUpdateHandler = { state in
                    switch state {
                    case .ready: once.run { continuation.resume() }
                    case let .failed(error): once.run { continuation.resume(throwing: error) }
                    case let .waiting(error):
                        // Nothing listens there: waiting won't change that. Other reasons may pass.
                        if case .posix(.ECONNREFUSED) = error { once.run { continuation.resume(throwing: error) }; connection.cancel() }
                    case .cancelled: once.run { continuation.resume(throwing: CastError.closed) }
                    default: break
                    }
                }
                connection.start(queue: queue)
            }
        } onCancel: { connection.cancel() }
    }

    func write(_ data: Data) {
        connection.send(content: data, completion: .contentProcessed { _ in })
    }

    func read(_ count: Int, within seconds: Double) async throws -> Data {
        guard count > 0 else { return Data() }
        let timer = expire(after: seconds)
        defer { timer.cancel() }
        let connection = connection
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
                connection.receive(minimumIncompleteLength: count, maximumLength: count) { data, _, _, error in
                    if let data, data.count == count { continuation.resume(returning: data) }
                    else { continuation.resume(throwing: error ?? CastError.closed) }
                }
            }
        } onCancel: { connection.cancel() }
    }

    func close() { connection.cancel() }

    /// Says there is nothing more to come, and closes once the TV has hung up or had time to.
    func finish() {
        connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in })
        let connection = connection
        queue.asyncAfter(deadline: .now() + 1.5) { connection.cancel() }
    }

    private func expire(after seconds: Double) -> Task<Void, Never> {
        let connection = connection
        return Task.detached {
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            if !Task.isCancelled { connection.cancel() }
        }
    }

    private final class Once: @unchecked Sendable {
        private let lock = NSLock()
        private var done = false
        func run(_ work: () -> Void) {
            lock.lock()
            let first = !done
            done = true
            lock.unlock()
            if first { work() }
        }
    }
}

/// The cryptography under casting, all of it CryptoKit's.
enum CastCrypto {
    static func random(_ count: Int) -> Data { Data((0..<count).map { _ in UInt8.random(in: .min ... .max) }) }

    static func sha256(_ parts: Data...) -> Data {
        var hash = SHA256()
        parts.forEach { hash.update(data: $0) }
        return Data(hash.finalize())
    }

    static func hkdf(_ secret: Data, salt: Data, info: String, count: Int) -> Data {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: secret), salt: salt, info: Data(info.utf8), outputByteCount: count)
            .withUnsafeBytes { Data($0) }
    }

    static func shared(_ mine: P256.KeyAgreement.PrivateKey, _ theirs: Data) throws -> Data {
        // CryptoKit refuses a point that isn't on the curve.
        guard let key = try? P256.KeyAgreement.PublicKey(x963Representation: theirs), let secret = try? mine.sharedSecretFromKeyAgreement(with: key) else {
            throw CastError.protocolError
        }
        return secret.withUnsafeBytes { Data($0) }
    }

    /// Each direction has its own key and counts its messages, so no nonce is ever used twice.
    private static func nonce(_ counter: UInt64) -> AES.GCM.Nonce? {
        try? AES.GCM.Nonce(data: Data(count: 4) + withUnsafeBytes(of: counter.bigEndian) { Data($0) })
    }

    static func seal(_ plain: Data, key: Data, counter: UInt64) throws -> Data {
        let box = try AES.GCM.seal(plain, using: SymmetricKey(data: key), nonce: nonce(counter))
        return box.ciphertext + box.tag
    }

    static func open(_ sealed: Data, key: Data, counter: UInt64) throws -> Data {
        guard sealed.count >= 16, let nonce = nonce(counter),
              let box = try? AES.GCM.SealedBox(nonce: nonce, ciphertext: sealed.dropLast(16), tag: sealed.suffix(16)),
              let plain = try? AES.GCM.open(box, using: SymmetricKey(data: key)) else { throw CastError.protocolError }
        return plain
    }

    static func base64(_ text: String?) throws -> Data {
        guard let text, let data = Data(base64Encoded: text) else { throw CastError.protocolError }
        return data
    }
}

/// Messages with their length in front.
enum CastFrames {
    /// Before the other side has shown who it is, only small messages are read.
    static let helloLimit = 4 * 1024
    static let limit = 1024 * 1024

    static func write(_ data: Data, to wire: CastWire) {
        wire.write(withUnsafeBytes(of: UInt32(data.count).bigEndian) { Data($0) } + data)
    }

    static func read(from wire: CastWire, limit: Int, within seconds: Double) async throws -> Data {
        let size = try await wire.read(4, within: seconds).reduce(0) { $0 << 8 | Int($1) }
        guard (1...limit).contains(size) else { throw CastError.protocolError }
        return try await wire.read(size, within: seconds)
    }
}

/// An encrypted connection: every message sealed under a key only this connection has.
final class CastChannel: @unchecked Sendable {
    let wire: CastWire
    /// Ties pairing to this one connection.
    let transcript: Data
    let shared: Data
    private let sendKey: Data
    private let receiveKey: Data
    private let lock = NSLock()
    private var sent: UInt64 = 0
    private var received: UInt64 = 0
    private var limit = CastFrames.helloLimit

    /// The phone's end of a connection.
    init(wire: CastWire, shared: Data, pairKey: Data?, transcript: Data) {
        self.wire = wire
        self.transcript = transcript
        self.shared = shared
        let keys = CastCrypto.hkdf(shared + (pairKey ?? Data()), salt: transcript, info: "reel-cast keys", count: 64)
        sendKey = Data(keys.prefix(32))
        receiveKey = Data(keys.suffix(32))
    }

    func send(_ message: CastMessage) {
        lock.lock()
        defer { lock.unlock() }
        guard let plain = try? message.encoded(), let sealed = try? CastCrypto.seal(plain, key: sendKey, counter: sent) else { return }
        sent += 1
        CastFrames.write(sealed, to: wire)
    }

    /// One reader at a time.
    func receive(within seconds: Double) async throws -> CastMessage {
        let sealed = try await CastFrames.read(from: wire, limit: lock.withLock { limit }, within: seconds)
        let counter = lock.withLock { () -> UInt64 in defer { received += 1 }; return received }
        return try CastMessage.decode(CastCrypto.open(sealed, key: receiveKey, counter: counter))
    }

    /// The other side has proved itself: longer messages are read from here on.
    func trust() { lock.withLock { limit = CastFrames.limit } }
}

/// The random parts of a conversation, handed in so the tests can replay a recorded one.
struct CastDice: Sendable {
    var keyPair: @Sendable () -> P256.KeyAgreement.PrivateKey = { P256.KeyAgreement.PrivateKey() }
    var nonce: @Sendable () -> Data = { CastCrypto.random(32) }
}

/// How this phone meets a TV. Each connection agrees on fresh keys. Once paired, the key from
/// pairing is mixed in, which nobody listening or in between has. To pair, phone and TV prove to
/// each other that both know the code on the TV's screen, one digit at a time and each committing
/// before the other shows its hand, so someone in between gets one guess in a million, once.
enum CastHandshake {
    static let helloSeconds: Double = 10
    static let pairingSeconds: Double = 120
    private static let digits = 6

    struct Greeting: Sendable {
        let channel: CastChannel
        let tvID: String
        let tvName: String
    }

    /// Says hello and agrees on keys. With `pairKey`, the connection is only usable if the TV has it too.
    static func greet(_ wire: CastWire, phoneID: String, phoneName: String, pairKey: Data?, dice: CastDice = CastDice()) async throws -> Greeting {
        let mine = dice.keyPair()
        let hello = try CastHello(want: pairKey == nil ? "pair" : "connect", id: phoneID, name: pairKey == nil ? phoneName : nil,
                                  key: mine.publicKey.x963Representation.base64EncodedString(), nonce: dice.nonce().base64EncodedString()).encoded()
        CastFrames.write(hello, to: wire)
        let raw = try await CastFrames.read(from: wire, limit: CastFrames.helloLimit, within: helloSeconds)
        let answer = try CastHello.decode(raw)
        guard answer.ok == true else { throw CastError.refused(answer.why) }
        guard answer.reel == CastHello.currentVersion else { throw CastError.refused("version") }
        guard let tvID = answer.id else { throw CastError.protocolError }
        let shared = try CastCrypto.shared(mine, CastCrypto.base64(answer.key))
        return Greeting(channel: CastChannel(wire: wire, shared: shared, pairKey: pairKey, transcript: transcript(hello, raw)),
                        tvID: tvID, tvName: answer.name ?? "TV")
    }

    /// Proves the typed code to the TV and checks the TV knows it too. The key both keep comes back.
    static func prove(_ channel: CastChannel, code: String, dice: CastDice = CastDice()) async throws -> Data {
        let code = code.filter { $0.isASCII && $0.isNumber }
        guard code.count == digits else { throw CastError.wrongCode }
        for (round, digit) in code.utf8.enumerated() {
            let mine = dice.nonce()
            channel.send(CastMessage(t: "digit", round: round, commit: commitment(mine, "p", channel, round, digit).base64EncodedString()))
            let theirs = try await expect(channel, "digit", round).commit
            channel.send(CastMessage(t: "open", round: round, nonce: mine.base64EncodedString()))
            let opened = try await CastCrypto.base64(expect(channel, "open", round).nonce)
            guard opened.count == 32, try commitment(opened, "t", channel, round, digit) == CastCrypto.base64(theirs) else { throw CastError.wrongCode }
        }
        return CastCrypto.hkdf(channel.shared, salt: channel.transcript, info: "reel-cast pair" + code, count: 32)
    }

    private static func transcript(_ hello: Data, _ answer: Data) -> Data {
        func sized(_ data: Data) -> Data { withUnsafeBytes(of: UInt32(data.count).bigEndian) { Data($0) } + data }
        return CastCrypto.sha256(Data("reel-cast-1".utf8), sized(hello), sized(answer))
    }

    private static func expect(_ channel: CastChannel, _ type: String, _ round: Int) async throws -> CastMessage {
        let message = try await channel.receive(within: pairingSeconds)
        if message.t == "no" { throw CastError.wrongCode }
        if message.t == "cancel" { throw CastError(why: .refused, message: "Pairing was cancelled on the TV.".localized) }
        guard message.t == type, message.round == round else { throw CastError.protocolError }
        return message
    }

    private static func commitment(_ nonce: Data, _ side: Character, _ channel: CastChannel, _ round: Int, _ digit: UInt8) -> Data {
        var mac = HMAC<SHA256>(key: SymmetricKey(data: nonce))
        mac.update(data: Data([side.asciiValue ?? 0]))
        mac.update(data: channel.transcript)
        mac.update(data: Data([UInt8(round), digit]))
        return Data(mac.finalize())
    }
}
#endif
