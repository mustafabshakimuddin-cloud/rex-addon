import Foundation

/// The keys and client IDs you register yourself for the services that need one. Reel ships none:
/// each is entered in Settings, kept in the Keychain, and shared by every profile (each profile
/// still signs in to its own account).
enum ServiceKeys {
    private static let anilist = "anilist.clientID"
    private static let mal = "mal.clientID"
    /// Where they're kept: the Keychain in the app, memory in tests.
    nonisolated(unsafe) static var read: (String) -> String? = { Keychain.read($0) }
    nonisolated(unsafe) static var write: (String, String) -> Void = { Keychain.write($0, for: $1) }

    /// Your AniList API client's ID (anilist.co/settings/developer, redirect `reel://anilist`).
    static var anilistClientID: String {
        get { read(anilist)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "" }
        set { write(newValue.trimmingCharacters(in: .whitespacesAndNewlines), anilist) }
    }

    /// Your MyAnimeList API client's ID (myanimelist.net/apiconfig, type "other", redirect `reel://mal`).
    static var malClientID: String {
        get { read(mal)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "" }
        set { write(newValue.trimmingCharacters(in: .whitespacesAndNewlines), mal) }
    }

    static let anilistRegistration = URL(string: "https://anilist.co/settings/developer")!
    static let malRegistration = URL(string: "https://myanimelist.net/apiconfig")!
}
