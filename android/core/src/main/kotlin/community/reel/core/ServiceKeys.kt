package community.reel.core

/**
 * The keys and client IDs you register yourself for the services that need one. Reel ships none:
 * each is entered in Settings, kept encrypted on the device, and shared by every profile (each
 * profile still signs in to its own account).
 */
object ServiceKeys {
    private const val ANILIST = "anilist.clientID"
    private const val MAL = "mal.clientID"

    /** Your AniList API client's ID (anilist.co/settings/developer, redirect `reel://anilist`). */
    var anilistClientID: String
        get() = Platform.secrets.read(ANILIST)?.trim().orEmpty()
        set(value) = Platform.secrets.write(value.trim(), ANILIST)

    /** Your MyAnimeList API client's ID (myanimelist.net/apiconfig, type "other", redirect `reel://mal`). */
    var malClientID: String
        get() = Platform.secrets.read(MAL)?.trim().orEmpty()
        set(value) = Platform.secrets.write(value.trim(), MAL)

    /** Where each service's own app registration is made. */
    const val ANILIST_REGISTRATION = "https://anilist.co/settings/developer"
    const val MAL_REGISTRATION = "https://myanimelist.net/apiconfig"
}
