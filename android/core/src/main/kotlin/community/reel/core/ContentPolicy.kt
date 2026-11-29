package community.reel.core

import kotlinx.serialization.Serializable

/**
 * Where a title stands. Only a title *labelled hentai* by a catalogue is [HENTAI]; adult, NSFW and
 * R18 flags also cover risqué series, so they are [NSFW]. [UNKNOWN] titles are shown: a title is
 * hidden only once it is known to be blocked.
 */
enum class ContentTier { UNKNOWN, SAFE, NSFW, HENTAI }

/**
 * Ids of titles known to be hentai or NSFW, shipped with the app and refreshed weekly, so a verdict
 * is instant and works offline. Keys are `anilist:N`, `mal:N`, `kitsu:N` and IMDb ids. A hit is a
 * known verdict; a miss proves nothing.
 */
@Serializable
data class ContentBlocklist(
    val version: Int = 1,
    /** When the lists were built, ISO-8601. */
    val built: String? = null,
    val hentai: Set<String> = emptySet(),
    val nsfw: Set<String> = emptySet(),
) {
    companion object {
        /** The lists in use: the shipped copy until a refresh replaces it. */
        @Volatile var current: ContentBlocklist = ContentBlocklist()

        /** Reads a lists file; `null` when it isn't one, so a bad download never empties the lists. */
        fun decode(text: String): ContentBlocklist? =
            runCatching { ReelJson.decodeFromString<ContentBlocklist>(text) }.getOrNull()
                ?.takeIf { it.hentai.isNotEmpty() }

        /** The copy inside the app (core's resources). */
        fun bundled(): ContentBlocklist? =
            ContentBlocklist::class.java.getResourceAsStream("/content-blocklist.json")
                ?.use { decode(it.readBytes().decodeToString()) }
    }
}

/** What a profile hides. Kids profiles keep their own rule and always block NSFW. */
data class ContentFilter(val kidsOnly: Boolean = false, val blockNSFW: Boolean = true) {
    val blocksNSFW: Boolean get() = blockNSFW || kidsOnly
}

object ContentPolicy {
    /** Tags at or above these ranks count; below, a tag is a passing mention. */
    const val NUDITY_RANK = 50
    const val SEXUAL_CONTENT_RANK = 60
    const val SEXUAL_CONTENT_CATEGORY = "Sexual Content"

    /**
     * Whether a title is known to be hentai. Takes no setting on purpose: nothing a user, a backup
     * or a build flag can change shows hentai.
     */
    fun isHentai(item: MediaItem, blocklist: ContentBlocklist = ContentBlocklist.current): Boolean {
        if (item.animeKeys.any { it in blocklist.hentai }) return true
        val labels = item.anime?.labels ?: return false
        if (labels.anilistGenres.any { it.equals("Hentai", ignoreCase = true) }) return true
        if (labels.malGenres.any { it.equals("Hentai", ignoreCase = true) }) return true
        if (labels.malRating?.let(::isMalHentaiRating) == true) return true
        return false
    }

    /** Whether a title is known to be NSFW (and not hentai, which [isHentai] answers first). */
    fun isNSFW(item: MediaItem, blocklist: ContentBlocklist = ContentBlocklist.current): Boolean {
        if (item.animeKeys.any { it in blocklist.nsfw }) return true
        // Cinemeta and addons have no hentai label; animation marked adult is a signal, not a label.
        if (item.genres.any { it.equals("Animation", true) } && item.genres.any { it.equals("Adult", true) }) return true
        val labels = item.anime?.labels ?: return false
        if (labels.anilistAdult == true) return true
        if (labels.anilistGenres.any { it.equals("Ecchi", ignoreCase = true) }) return true
        for (tag in labels.anilistTags) {
            if (tag.name.equals("Nudity", true) && tag.rank >= NUDITY_RANK) return true
            val sexual = tag.isAdult || tag.category?.equals(SEXUAL_CONTENT_CATEGORY, true) == true
            if (sexual && tag.rank >= SEXUAL_CONTENT_RANK) return true
        }
        if (labels.malGenres.any { it.equals("Erotica", ignoreCase = true) }) return true
        if (labels.malRating?.let(::isMalMildNudityRating) == true) return true
        if (labels.kitsuNSFW == true) return true
        return false
    }

    fun tier(item: MediaItem, blocklist: ContentBlocklist = ContentBlocklist.current): ContentTier = when {
        isHentai(item, blocklist) -> ContentTier.HENTAI
        isNSFW(item, blocklist) -> ContentTier.NSFW
        item.anime?.labels != null -> ContentTier.SAFE
        else -> ContentTier.UNKNOWN
    }

    /** Whether a profile sees this title. Unknown titles are shown. */
    fun isShown(item: MediaItem, filter: ContentFilter, blocklist: ContentBlocklist = ContentBlocklist.current): Boolean =
        when (tier(item, blocklist)) {
            ContentTier.HENTAI -> false
            ContentTier.NSFW -> !filter.blocksNSFW
            ContentTier.SAFE, ContentTier.UNKNOWN -> true
        }

    /** Titles a profile sees, in order. */
    fun shown(items: List<MediaItem>, filter: ContentFilter, blocklist: ContentBlocklist = ContentBlocklist.current): List<MediaItem> =
        items.filter { isShown(it, filter, blocklist) }

    /** MAL's own label for `rx` is "Rx - Hentai". */
    fun isMalHentaiRating(rating: String): Boolean = rating.trim().lowercase().let { it == "rx" || it.startsWith("rx ") || it.startsWith("rx-") }

    /** "R+ - Mild Nudity". */
    fun isMalMildNudityRating(rating: String): Boolean = rating.trim().lowercase().startsWith("r+")

    /** Torrent sites that only carry adult releases: never a provider or a feed. */
    val adultTrackerHosts = setOf("sukebei.nyaa.si", "sukebei.nyaa.se", "sukebei.pantsu.cat")

    fun isAdultTracker(text: String): Boolean {
        val lower = text.lowercase()
        return "sukebei" in lower || adultTrackerHosts.any { it in lower }
    }

    /**
     * A release that says it is hentai, from a tracker that only carries such releases. A guard
     * against a wrong id mapping: the title's verdict is what decides, this only drops strays.
     */
    fun isAdultRelease(source: StreamSource): Boolean {
        if (source.provider?.let(::isAdultTracker) == true) return true
        val text = listOfNotNull(source.release, source.file).joinToString(" ").lowercase()
        return Regex("""[\[(]\s*hentai\s*[\])]""").containsMatchIn(text)
    }
}
