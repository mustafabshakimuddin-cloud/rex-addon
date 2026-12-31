package community.reel.core

/** What the player needs to know about a title before it starts, the same on this screen and on a TV. */
object PlaybackPlan {
    data class Tracks(val audio: List<String>, val subtitles: List<String>)

    /**
     * Languages for the audio and subtitles, best first: the way this film or series was left last
     * time, then the choice for anime, then the settings.
     */
    fun tracks(target: PlaybackTarget, settings: AppSettings, library: Library): Tracks {
        val choice = ViewingPreferences.choice(target.item.id)
        // Anime: Japanese with subtitles or the English dub, unless this series was left another way.
        val anime = if (library.isAnimeTitle(target.item)) AnimeTracks.languages(settings.animeAudio, settings.preferredSubtitleLanguage) else null
        val audio = choice?.audioLanguage?.let { Languages.codes(it) } ?: anime?.first ?: Languages.codes(settings.preferredAudioLanguage)
        val subtitles = choice?.subtitleLanguage?.let { if (it.isEmpty()) emptyList() else Languages.codes(it) }
            ?: anime?.second ?: if (settings.autoplaySubtitles) Languages.codes(settings.preferredSubtitleLanguage) else emptyList()
        return Tracks(audio, subtitles)
    }

    /** The aired episode after this one, passing over filler when that's chosen. */
    suspend fun nextEpisode(target: PlaybackTarget, settings: AppSettings, library: Library): Episode? {
        val current = target.episode ?: return null
        val detail = runCatching {
            if (AnimeCatalog.anilistID(target.item) != null) AnimeCatalog.detail(target.item, library.contentFilter)
            else Cinemeta.detail(MediaKind.SERIES, target.item.id)
        }.getOrNull() ?: return null
        library.learnEpisodes(detail)
        val ordered = detail.episodes.filter { it.season > 0 }.sortedWith(compareBy({ it.season }, { it.number }))
        val index = ordered.indexOfFirst { it.id == current.id }
        // With "skip filler" on, anime Up Next passes over filler and recap episodes.
        val flags = if (settings.skipFiller && index >= 0 && library.isAnimeTitle(target.item))
            EpisodeFlags.forEpisodes(target.item, ordered.drop(index + 1).take(40)) else emptyMap()
        return EpisodeFlags.next(ordered, index, flags, settings.skipFiller)?.takeIf { it.hasAired }
    }
}
