package community.reel.core

/** How anime is watched: the original Japanese with subtitles, or an English dub. */
enum class AnimeAudio(val raw: String, val title: String) {
    SUB("sub", "Japanese with subtitles"),
    DUB("dub", "English dub");

    companion object {
        fun of(raw: String?) = entries.firstOrNull { it.raw == raw } ?: SUB
    }
}

/**
 * Audio and subtitle tracks for anime. With subtitles, the Japanese audio and the full subtitle
 * track in your language, not the "Signs & Songs" one. With a dub, the English audio and, if
 * there is one, the signs-only track, so on-screen text is still translated.
 */
object AnimeTracks {
    /** A track as both players list it. */
    data class Track(val key: String, val language: String?, val name: String, val forced: Boolean)

    private val signs = Regex("""\b(signs?|songs?|forced|s\s*&\s*s|karaoke only)\b""", RegexOption.IGNORE_CASE)

    fun isSignsOnly(track: Track): Boolean = track.forced || signs.containsMatchIn(track.name)

    /** The languages to ask the player for: audio first, then subtitles. */
    fun languages(audio: AnimeAudio, subtitleLanguage: String): Pair<List<String>, List<String>> {
        val subtitles = Languages.codes(subtitleLanguage.ifEmpty { "en" })
        return when (audio) {
            AnimeAudio.SUB -> Languages.codes("ja") to subtitles
            AnimeAudio.DUB -> Languages.codes("en") to subtitles
        }
    }

    /** The subtitle track to show, or `null` for none. Tracks with no language count as a match. */
    fun subtitle(tracks: List<Track>, subtitleLanguage: String, audio: AnimeAudio): String? {
        val wanted = subtitleLanguage.ifEmpty { "en" }
        val inLanguage = tracks.filter { track -> track.language.isNullOrEmpty() || Languages.matches(track.language, wanted) }
        val exact = inLanguage.filter { !it.language.isNullOrEmpty() }.ifEmpty { inLanguage }
        return when (audio) {
            AnimeAudio.SUB -> (exact.firstOrNull { !isSignsOnly(it) } ?: exact.firstOrNull())?.key
            AnimeAudio.DUB -> exact.firstOrNull(::isSignsOnly)?.key
        }
    }
}
