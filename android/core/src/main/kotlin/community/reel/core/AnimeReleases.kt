package community.reel.core

/**
 * What an anime release's name says, beyond what [StremioStreams] reads for every release: the
 * fansub group in leading brackets, whether the torrent is a batch, its audio, its source, and the
 * episode a file in a pack is. Heuristic, and only ever adds facts: what it can't read stays null.
 */
data class AnimeRelease(
    /** "SubsPlease" in "[SubsPlease] Sousou no Frieren - 05 (1080p) [8E3F8FA5].mkv". */
    val group: String? = null,
    /** The torrent holds many episodes or seasons: "(01-28) [Batch]", "S01-04", "Complete". */
    val isBatch: Boolean = false,
    val audio: Audio? = null,
    val multiSubs: Boolean = false,
    val source: Source? = null,
    /** The CRC32 fansubbers put in file names, "8E3F8FA5". */
    val crc: String? = null,
    /** A re-release: 2 for "05v2". */
    val version: Int? = null,
    /** From the file's name: S03E13 gives season 3, episode 13; "- 05" gives episode 5. */
    val season: Int? = null,
    val episode: Int? = null,
) {
    enum class Audio { DUAL, DUB }
    enum class Source { BD, WEB }

    companion object {
        private val leadingGroup = Regex("""^\s*\[([^\[\]]{1,40})]""")
        private val crcPattern = Regex("""[\[(]([0-9A-Fa-f]{8})[\])]""")
        private val batchWords = Regex("""\b(batch|complete|collection|all seasons|full series)\b""", RegexOption.IGNORE_CASE)
        private val episodeRange = Regex("""(?<![\w.])(?:E|EP)?(\d{1,4})\s*(?:-|~|to)\s*(?:E|EP)?(\d{1,4})(?![\d.]|\s*-?bit|p\b)""", RegexOption.IGNORE_CASE)
        private val seasonOnly = Regex("""\b(?:S\d{1,2}(?:\s*[-+&]\s*S?\d{1,2})*|Season\s*\d{1,2})\b(?!\s*E\d|\s*-\s*\d|\s+\d{1,4}\b)""", RegexOption.IGNORE_CASE)
        private val singleEpisode = Regex("""\bS\d{1,2}\s*E\d{1,4}\b(?!\s*-\s*E?\d)|\s-\s\d{1,4}(?:v\d)?(?:\s|\.|$|\[|\()""", RegexOption.IGNORE_CASE)
        private val dual = Regex("""\bdual[\s._-]?audio\b|\bdual\b|\bmulti[\s._-]?audio\b|\beng\s*\+\s*jap|\bjap\s*\+\s*eng""", RegexOption.IGNORE_CASE)
        private val dub = Regex("""\b(dub|dubbed)\b""", RegexOption.IGNORE_CASE)
        private val multiSub = Regex("""\bmulti[\s._-]?subs?\b|\bmultiple\s+subtitles?\b|\bmulti[\s._-]?sub\b""", RegexOption.IGNORE_CASE)
        private val bd = Regex("""\b(bd|bdrip|bd[\s._-]?remux|blu[\s._-]?ray|bluray)\b|\bBD_""", RegexOption.IGNORE_CASE)
        private val web = Regex("""\b(web[\s._-]?dl|web[\s._-]?rip|web|cr|amzn|nf|b-global|iqiyi|hidive|dsnp)\b""", RegexOption.IGNORE_CASE)
        private val sxe = Regex("""\bS(\d{1,2})\s*E(\d{1,4})(?:v(\d))?\b""", RegexOption.IGNORE_CASE)
        private val dashEpisode = Regex("""(?:\s|_)-(?:\s|_)(\d{1,4})(?:v(\d))?(?=\s|_|\.|\[|\(|$)""")
        private val eEpisode = Regex("""(?<![A-Za-z])E(\d{1,4})(?:v(\d))?\b""")
        private val trailingNumber = Regex("""\s(\d{1,4})(?:v(\d))?\s*(?:[\[(][^\]\)]*[\])]\s*)*\.[A-Za-z0-9]{2,4}$""")
        private val seasonWord = Regex("""\b(?:S|Season\s*)(\d{1,2})\b""", RegexOption.IGNORE_CASE)

        /** Reads a release; [file] is the file inside it, when the addon names one. */
        fun parse(release: String, file: String? = null): AnimeRelease {
            val name = file ?: release
            val both = listOfNotNull(release, file).joinToString(" ")
            val group = leadingGroup.find(name)?.groupValues?.get(1)?.trim()
                ?: leadingGroup.find(release)?.groupValues?.get(1)?.trim()
            val (season, episode, version) = episodeOf(name)
            return AnimeRelease(
                group = group?.takeIf { it.isNotEmpty() && !it.matches(Regex("""\d{3,4}p|[0-9A-Fa-f]{8}""")) },
                isBatch = isBatch(release),
                audio = when {
                    dual.containsMatchIn(both) -> Audio.DUAL
                    dub.containsMatchIn(both) -> Audio.DUB
                    else -> null
                },
                multiSubs = multiSub.containsMatchIn(both),
                source = when {
                    bd.containsMatchIn(both) -> Source.BD
                    web.containsMatchIn(both) -> Source.WEB
                    else -> null
                },
                crc = crcPattern.findAll(name).lastOrNull()?.groupValues?.get(1)?.uppercase()?.takeIf { it.any(Char::isLetter) || it.length == 8 },
                version = version,
                season = season,
                episode = episode,
            )
        }

        /** A torrent of many episodes, judged from its name (not the file's). */
        fun isBatch(release: String): Boolean {
            if (batchWords.containsMatchIn(release)) return true
            val withoutYears = release.replace(Regex("""\b(19|20)\d{2}\s*-\s*(19|20)\d{2}\b"""), " ")
            if (episodeRange.findAll(withoutYears).any { it.groupValues[2].toInt() > it.groupValues[1].toInt() }) return true
            if (singleEpisode.containsMatchIn(release)) return false
            return seasonOnly.containsMatchIn(release)
        }

        /** How many episodes a batch's name says it holds: 28 for "(01-28)". Null when it gives no range. */
        fun episodeSpan(release: String): Int? {
            val withoutYears = release.replace(Regex("""\b(19|20)\d{2}\s*-\s*(19|20)\d{2}\b"""), " ")
            return episodeRange.findAll(withoutYears).mapNotNull { match ->
                val first = match.groupValues[1].toIntOrNull() ?: return@mapNotNull null
                val last = match.groupValues[2].toIntOrNull() ?: return@mapNotNull null
                if (last > first) last - first + 1 else null
            }.maxOrNull()
        }

        /** Season, episode and version from a file name; nulls where it doesn't say. */
        fun episodeOf(name: String): Triple<Int?, Int?, Int?> {
            val clean = name.substringAfterLast('/')
            sxe.find(clean)?.let { return Triple(it.groupValues[1].toInt(), it.groupValues[2].toInt(), it.groupValues[3].toIntOrNull()) }
            val season = seasonWord.find(clean)?.groupValues?.get(1)?.toIntOrNull()
            dashEpisode.find(clean)?.let { return Triple(season, it.groupValues[1].toInt(), it.groupValues[2].toIntOrNull()) }
            eEpisode.find(clean)?.let { return Triple(season, it.groupValues[1].toInt(), it.groupValues[2].toIntOrNull()) }
            trailingNumber.find(clean)?.let { return Triple(season, it.groupValues[1].toInt(), it.groupValues[2].toIntOrNull()) }
            return Triple(season, null, null)
        }
    }
}

/** The anime facts of a release's name. */
val StreamSource.animeRelease: AnimeRelease get() = AnimeRelease.parse(release, file)
