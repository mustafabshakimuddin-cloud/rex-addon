#if os(iOS)
import Foundation

/// A TV this phone knows. The key they share is kept in the Keychain.
struct CastPeer: Codable, Equatable, Identifiable, Sendable {
    let id: String
    var name: String
    /// Where it answered last, for when the network doesn't announce it.
    var host: String?
    var port = 0
    /// The certificate of its own remote service, once this phone was paired with that to wake it.
    var remote: String?
}

/// The TVs this phone is paired with. Not part of a backup: a pairing belongs to two devices.
@MainActor
final class CastPairings {
    private let defaults: UserDefaults
    private let secrets: SecretStore
    private static let list = "cast.tvs"
    private static let ownID = "cast.id"

    init(defaults: UserDefaults = .standard, secrets: SecretStore = .keychain) {
        self.defaults = defaults
        self.secrets = secrets
        peers = defaults.data(forKey: Self.list).flatMap { try? JSONDecoder().decode([CastPeer].self, from: $0) } ?? []
    }

    var myID: String {
        if let id = defaults.string(forKey: Self.ownID) { return id }
        let id = UUID().uuidString.lowercased()
        defaults.set(id, forKey: Self.ownID)
        return id
    }

    private(set) var peers: [CastPeer] {
        didSet { defaults.set(try? JSONEncoder().encode(peers), forKey: Self.list) }
    }

    func peer(_ id: String?) -> CastPeer? { peers.first { $0.id == id } }

    func key(_ id: String) -> Data? {
        guard peer(id) != nil, let text = secrets.read(Self.keyName(id)), let key = Data(base64Encoded: text), key.count == 32 else { return nil }
        return key
    }

    func add(_ peer: CastPeer, key: Data) {
        secrets.write(key.base64EncodedString(), Self.keyName(peer.id))
        peers = peers.filter { $0.id != peer.id } + [peer]
    }

    func update(_ id: String, _ change: (inout CastPeer) -> Void) {
        guard let index = peers.firstIndex(where: { $0.id == id }) else { return }
        change(&peers[index])
    }

    func remove(_ id: String) {
        secrets.write("", Self.keyName(id))
        peers.removeAll { $0.id == id }
    }

    private static func keyName(_ id: String) -> String { "\(list).key.\(id)" }
}
#endif
