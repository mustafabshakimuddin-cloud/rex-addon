package community.reel.core

import java.io.StringReader
import javax.xml.parsers.DocumentBuilderFactory
import org.w3c.dom.Element
import org.xml.sax.InputSource

/**
 * Release feeds: RSS from fansub groups and trackers (SubsPlease, nyaa…), read when the app opens.
 * A new release of something you're watching brings an alert: "Frieren 29 is out from SubsPlease".
 * A feed's first read only learns what's already there, so adding one never floods you.
 */
class ReleaseFeeds : Observed() {
    /** One release a feed lists. */
    data class FeedItem(val guid: String, val title: String, val link: String?, val infoHash: String?)

    /** A release matched to a title you follow. */
    data class NewRelease(val item: MediaItem, val episode: Int?, val group: String?, val release: String)

    private val defaults get() = Platform.defaults

    var feeds: List<String>
        get() = defaults.strings(FEEDS_KEY) ?: emptyList()
        set(value) { defaults.putStrings(FEEDS_KEY, value.map(String::trim).filter(String::isNotEmpty).distinct()); changed() }

    var lastChecked: java.time.Instant? = null; private set
    var lastError: String? = null; private set

    private var seen: Set<String>
        get() = (defaults.strings(SEEN_KEY) ?: emptyList()).toSet()
        set(value) { defaults.putStrings(SEEN_KEY, value.toList().takeLast(MAX_SEEN)) }
    private var known: Set<String>
        get() = (defaults.strings(KNOWN_KEY) ?: emptyList()).toSet()
        set(value) { defaults.putStrings(KNOWN_KEY, value.toList()) }

    fun add(url: String) { if (url.isNotBlank()) feeds = feeds + url.trim() }
    fun remove(url: String) { feeds = feeds - url; known = known - url }

    /**
     * Reads every feed and returns the releases that are new and match a title you follow. Each
     * release is reported once, ever.
     */
    suspend fun check(following: List<MediaItem>): List<NewRelease> {
        val titles = following.flatMap { item -> keys(item).map { it to item } }.toMap()
        val seen = this.seen.toMutableSet()
        // Every feed read for the first time is remembered, not just the last of them.
        val known = known.toMutableSet()
        val found = mutableListOf<NewRelease>()
        var error: String? = null
        for (url in feeds) {
            val items = try {
                parse(HTTP.getText(url, retries = 1))
            } catch (e: kotlinx.coroutines.CancellationException) {
                throw e
            } catch (e: Exception) {
                error = "%s: %s".format(hostOf(url), e.readable())
                continue
            }
            val firstRead = url !in known
            for (feedItem in items) {
                if (!seen.add(feedItem.guid) || firstRead) continue
                val item = titles[showKey(feedItem.title)] ?: continue
                val release = AnimeRelease.parse(feedItem.title)
                if (release.isBatch) continue
                found += NewRelease(item, release.episode, release.group, feedItem.title)
            }
            known += url
        }
        this.known = known
        this.seen = seen
        lastChecked = now()
        lastError = error
        changed()
        return found.distinctBy { it.item.id to it.episode }
    }

    companion object {
        private const val FEEDS_KEY = "anime.feeds"
        private const val SEEN_KEY = "anime.feeds.seen"
        private const val KNOWN_KEY = "anime.feeds.known"
        private const val MAX_SEEN = 3000

        /** Feeds offered in Settings, ready to add. */
        val suggestions = listOf(
            "SubsPlease (1080p)" to "https://subsplease.org/rss/?r=1080",
            "Nyaa, English-translated anime" to "https://nyaa.si/?page=rss&c=1_2&f=0",
        )

        /** RSS 2.0 items: title, link, guid, and nyaa's info hash when present. */
        fun parse(xml: String): List<FeedItem> {
            val factory = DocumentBuilderFactory.newInstance().apply {
                isNamespaceAware = false
                // Feeds are other people's files: no external entities, no DTDs.
                runCatching { setFeature("http://apache.org/xml/features/disallow-doctype-decl", true) }
                runCatching { setFeature("http://xml.org/sax/features/external-general-entities", false) }
                isExpandEntityReferences = false
            }
            val document = factory.newDocumentBuilder().parse(InputSource(StringReader(xml)))
            val nodes = document.getElementsByTagName("item")
            return (0 until nodes.length).mapNotNull { index ->
                val element = nodes.item(index) as? Element ?: return@mapNotNull null
                fun text(tag: String) = element.getElementsByTagName(tag).item(0)?.textContent?.trim()?.takeIf { it.isNotEmpty() }
                val title = text("title") ?: return@mapNotNull null
                val link = text("link")
                FeedItem(text("guid") ?: link ?: title, title, link, text("nyaa:infoHash")?.lowercase())
            }
        }

        private val brackets = Regex("""\[[^\]]*]|\([^)]*\)|【[^】]*】""")
        private val episodeTail = Regex("""(?:\s+-\s+\d{1,4}(?:v\d)?\b|\s+S\d{1,2}\s*E\d{1,4}\b|\s+E\d{1,4}\b|\s+\d{1,4}(?:v\d)?\s*$).*$""", RegexOption.IGNORE_CASE)
        private val extension = Regex("""\.(mkv|mp4|avi|ts|webm)$""", RegexOption.IGNORE_CASE)

        /** A release's show title, the way titles are compared: "[SubsPlease] Sousou no Frieren - 29 (1080p)" → "sousou no frieren". */
        fun showKey(release: String): String {
            val bare = release.replace(extension, "").replace(brackets, " ").replace(Regex("""\s+"""), " ").trim()
            return normalise(bare.replace(episodeTail, ""))
        }

        fun normalise(text: String): String =
            text.lowercase().replace(Regex("""[^\p{L}\p{N}]+"""), " ").trim()

        /** Every way a followed title might be written in a release name. */
        fun keys(item: MediaItem): Set<String> =
            listOfNotNull(item.name, item.anime?.titleRomaji, item.anime?.titleEnglish).map(::normalise).filter { it.length >= 2 }.toSet()
    }
}
