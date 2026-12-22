package community.reel.core

import kotlinx.coroutines.runBlocking
import okhttp3.Request
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Before
import org.junit.Test
import java.io.File
import java.io.IOException
import java.nio.file.Files
import java.util.Collections

/**
 * Source extensions, tested with a made-up extension that talks to a made-up host. Nothing here
 * reaches the network.
 */
class ExtensionTests {
    private val listURL = "https://lists.example.invalid/reel/manifest.json"
    private val hash = "0123456789abcdef0123456789abcdef01234567"

    private val manifest = """
    [
      {
        "manifestVersion": 2, "id": "sample-finder", "name": "Sample Finder", "version": "1.2.0",
        "description": "A test extension.", "type": "torrent", "accuracy": "high", "media": "sub",
        "languages": ["en", "ja"], "code": "sample.js", "icon": "https://lists.example.invalid/icon.png",
        "options": {
          "quality": { "type": "select", "description": "Quality", "values": ["1080", "720"], "default": "1080" },
          "strict": { "type": "boolean", "description": "Strict", "default": true },
          "limit": { "type": "number", "description": "Limit", "default": 1 }
        }
      },
      { "id": "usenet-thing", "name": "Not torrents", "version": "1", "type": "nzb", "code": "other.js" }
    ]
    """.trimIndent()

    /** The made-up extension: asks the made-up host, answers with one result per item. */
    private val script = """
    class SampleFinder {
      async single(query, options) {
        const url = new URL('https://search.example.invalid/api');
        url.searchParams.set('anilist', String(query.anilistId));
        url.searchParams.set('episode', String(query.episode));
        url.searchParams.set('quality', options.quality);
        await new Promise(resolve => setTimeout(resolve, 10));
        const response = await query.fetch(url.toString());
        const items = await response.json();
        return items.map(item => ({ title: item.name, link: item.magnet, hash: item.hash, size: item.bytes, seeders: item.seeds, accuracy: 'high', type: 'best' }));
      }
      async batch() { return []; }
      async movie() { return []; }
      async test() { return true; }
    }
    export default new SampleFinder();
    """.trimIndent()

    private val query = ExtensionQuery(anilistID = 101, titles = listOf("Example Show"), episode = 3, methods = listOf("single"))

    @Before fun setUp() { freshPlatform() }

    private fun folder(): File = Files.createTempDirectory("ext-tests").toFile()

    private fun extensionItem(): SourceExtension = ExtensionManifest.parse(manifest, listURL).first()

    private fun thrown(body: suspend () -> Unit): Throwable? = try { runBlocking { body() }; null } catch (e: Throwable) { e }

    // Manifest

    @Test fun readsOnlyTorrentExtensions() {
        val found = ExtensionManifest.parse(manifest, listURL)
        assertEquals(1, found.size)
        val item = found.first()
        assertEquals("sample-finder", item.id)
        assertEquals("https://lists.example.invalid/reel/sample.js", item.code)
        assertEquals("high", item.accuracy)
        assertEquals("sub", item.media)
        assertEquals(listOf("limit", "quality", "strict"), item.options.map { it.key })
        assertEquals(ExtensionValue.Flag(true), item.effectiveSettings["strict"])
        assertEquals(ExtensionValue.Number(1.0), item.effectiveSettings["limit"])
        assertEquals(ExtensionValue.Text("1080"), item.effectiveSettings["quality"])
        assertEquals("\uD83C\uDDEC\uD83C\uDDE7 \uD83C\uDDEF\uD83C\uDDF5", item.languageFlags)
    }

    @Test fun refusesListsWithoutTorrentExtensions() {
        val other = """[{"id": "x", "name": "X", "version": "1", "type": "nzb", "code": "x.js"}]"""
        assertTrue(thrown { ExtensionManifest.parse(other, listURL) } is ExtensionException.NoTorrentExtensions)
        assertTrue(thrown { ExtensionManifest.parse("{}", listURL) } is ExtensionException.NotAList)
        assertTrue(thrown { ExtensionManifest.address("not a link") } is ExtensionException.InvalidAddress)
    }

    @Test fun savesAndReadsBackExtensions() {
        val item = extensionItem().copy(enabled = false, settings = mapOf("quality" to ExtensionValue.Text("720"), "strict" to ExtensionValue.Flag(false)))
        val text = ReelJson.encodeToString(listOf(item))
        val back = parseJson(text).lossyList<SourceExtension>()
        assertEquals(listOf(item), back)
    }

    @Test fun importsAnExtensionFromAFile() = runBlocking {
        val folder = Files.createTempDirectory("ext-import").toFile()
        val item = ExtensionInstaller.importFile(script.toByteArray(), "My Finder.js", folder)
        assertEquals("file.my-finder", item.id)
        assertEquals("My Finder", item.name)
        assertTrue(item.isFromFile)
        assertEquals(script, ExtensionStore.code(item.id, folder))
        // The same file name again replaces it, and a changed script is a new version.
        val changed = ExtensionInstaller.importFile((script + "\n// v2").toByteArray(), "My Finder.js", folder)
        assertEquals(item.id, changed.id)
        assertTrue(changed.version != item.version)
        // There's no list to check: an update leaves it as it is, and doesn't count it as failed.
        val result = ExtensionInstaller.update(listOf(changed), loader = { throw IOException("offline") }, folder = folder)
        assertEquals(listOf(changed), result.extensions)
        assertEquals(0, result.updated)
        assertEquals(0, result.failed)
    }

    @Test fun filesNamedInOtherScriptsDontReplaceEachOther() {
        val folder = Files.createTempDirectory("ext-import").toFile()
        val first = ExtensionInstaller.importFile(script.toByteArray(), "日本語.js", folder)
        val second = ExtensionInstaller.importFile(script.toByteArray(), "中文.js", folder)
        assertTrue(first.id != second.id)
        assertTrue(first.id.startsWith("file.extension-"))
        assertEquals("日本語", first.name)
        // Plain names keep the ids they always had.
        assertEquals("file.my-finder", ExtensionInstaller.importFile(script.toByteArray(), "My Finder.js", folder).id)
    }

    @Test fun refusesFilesThatArentExtensions() {
        val folder = Files.createTempDirectory("ext-import").toFile()
        assertTrue(thrown { ExtensionInstaller.importFile(manifest.toByteArray(), "manifest.json", folder) } is ExtensionException.NotAScript)
        assertTrue(thrown { ExtensionInstaller.importFile("const a = 1;".toByteArray(), "a.js", folder) } is ExtensionException.NotAScript)
        assertTrue(thrown { ExtensionInstaller.importFile(byteArrayOf(0xFF.toByte(), 0xFE.toByte(), 0x00, 0xC3.toByte()), "b.js", folder) } is ExtensionException.NotAScript)
    }

    @Test fun comparesVersions() {
        assertTrue(ExtensionManifest.isNewer("1.10.0", "1.9.3"))
        assertFalse(ExtensionManifest.isNewer("1.2", "1.2.0"))
        assertFalse(ExtensionManifest.isNewer("1.0.0", "1.0.1"))
    }

    // Script

    @Test fun turnsModuleExportsIntoAGlobal() {
        assertTrue(ExtensionRunner.prepare("export default new A();").contains("globalThis.__reelExtension = new A();"))
        val listed = ExtensionRunner.prepare("var a = 1; class B {}; export { B as default, a };")
        assertTrue(listed.contains("globalThis.__reelExtension = B;"))
        assertFalse(listed.contains("export"))
        assertTrue(ExtensionRunner.prepare("export const x = 1;").startsWith("const x = 1;"))
        assertTrue(thrown { ExtensionRunner.prepare("import x from './x.js';\nexport default x;") } is ExtensionException)
    }

    @Test fun readsHashesFromResults() {
        fun result(key: String, value: String) = kotlinx.serialization.json.JsonObject(mapOf(key to kotlinx.serialization.json.JsonPrimitive(value)))
        assertEquals(hash, ExtensionResults.infoHash(result("hash", hash.uppercase())))
        assertEquals(hash, ExtensionResults.infoHash(result("link", "magnet:?xt=urn:btih:$hash&dn=x")))
        // The same hash in base32.
        assertEquals(hash, ExtensionResults.infoHash(result("link", "magnet:?xt=urn:btih:AERUKZ4JVPG66AJDIVTYTK6N54ASGRLH&dn=x")))
        assertNull(ExtensionResults.infoHash(result("link", "https://files.example.invalid/x.torrent")))
    }

    // Running

    @Test fun runsTheExtensionAndGivesTorrentsForDebrid() = runBlocking {
        val folder = folder()
        val item = extensionItem()
        ExtensionStore.save(script.toByteArray(), item.id, folder)
        val seen = Collections.synchronizedList(mutableListOf<Request>())
        val host = ExtensionHost(folder = { folder }, fetcher = { request ->
            seen += request
            val body = """[{"name": "Example Show - 03 [1080p].mkv", "magnet": "magnet:?xt=urn:btih:$hash", "bytes": 1400000000, "seeds": 12}]"""
            ExtensionNetwork.Answer(200, "OK", mapOf("Content-Type" to "application/json"), body, request.url.toString())
        }, records = false)
        val sources = host.search(item, query, timeoutMs = 10_000)
        assertEquals(1, sources.size)
        val source = sources.first()
        assertEquals(hash, source.infoHash)
        assertTrue(source.isBareTorrent)
        assertEquals("Sample Finder", source.addon)
        assertEquals("1080p", source.quality)
        assertEquals(12, source.seeders)
        val request = seen.first()
        assertEquals("search.example.invalid", request.url.host)
        assertEquals("101", request.url.queryParameter("anilist"))
        assertEquals("3", request.url.queryParameter("episode"))
        assertEquals("1080", request.url.queryParameter("quality"))
    }

    @Test fun stopsAnExtensionThatNeverAnswers() {
        val folder = folder()
        val item = extensionItem()
        ExtensionStore.save("export default { single() { return new Promise(() => {}); } };".toByteArray(), item.id, folder)
        val host = ExtensionHost(folder = { folder }, fetcher = { throw IOException("offline") }, records = false)
        val started = System.currentTimeMillis()
        // With nothing left that could answer, the engine reports it at once rather than at the time limit.
        val error = thrown { host.search(item, query, timeoutMs = 1_000) }
        assertTrue(error is ExtensionException.TimedOut || error is ExtensionException.SearchFailed)
        assertTrue(System.currentTimeMillis() - started < 5_000)
    }

    @Test fun stopsAnExtensionStuckInALoop() {
        val folder = folder()
        val item = extensionItem()
        ExtensionStore.save("export default { single() { while (true) {} } };".toByteArray(), item.id, folder)
        val host = ExtensionHost(folder = { folder }, fetcher = { throw IOException("offline") }, records = false)
        val started = System.currentTimeMillis()
        assertNotNull(thrown { host.search(item, query, timeoutMs = 1_000) })
        assertTrue(System.currentTimeMillis() - started < 10_000)
    }

    @Test fun keepsTheExtensionLockedDown() = runBlocking {
        val folder = folder()
        val item = extensionItem()
        // Reports what it can see as a result title.
        val probe = """
        export default {
          async single(query) {
            let local = 'refused';
            try { await fetch('http://127.0.0.1:8080/'); local = 'reached'; } catch (e) {}
            const seen = [typeof __reelFetch, typeof __reelSleep, typeof require, typeof process, local, Object.keys(query).sort().join(','), typeof __reelDone].join('|');
            return [{ title: seen, hash: '$hash' }];
          }
        };
        """.trimIndent()
        ExtensionStore.save(probe.toByteArray(), item.id, folder)
        val host = ExtensionHost(folder = { folder }, fetcher = { request ->
            fail("the local address should never be asked: $request")
            throw IOException("never")
        }, records = false)
        val seen = host.search(item, query, timeoutMs = 10_000).first().release.split("|")
        assertEquals("undefined", seen[0])
        assertEquals("undefined", seen[1])
        assertEquals("undefined", seen[2])
        assertEquals("undefined", seen[3])
        assertEquals("refused", seen[4])
        assertFalse(seen[5].contains("key", ignoreCase = true))
        assertFalse(seen[5].contains("debrid", ignoreCase = true))
        assertEquals("undefined", seen[6])
    }

    @Test fun refusesTheLocalNetwork() {
        assertFalse(ExtensionNetwork.isAllowed("http://localhost/"))
        assertFalse(ExtensionNetwork.isAllowed("http://192.168.1.20/"))
        assertFalse(ExtensionNetwork.isAllowed("http://10.0.0.2/"))
        assertFalse(ExtensionNetwork.isAllowed("http://[::1]/"))
        assertFalse(ExtensionNetwork.isAllowed("file:///etc/hosts"))
        assertTrue(ExtensionNetwork.isAllowed("https://search.example.invalid/api"))
    }

    /** The resolver reads short, decimal, octal and hex IPv4 forms and long IPv6 forms: none of them gets through. */
    @Test fun otherSpellingsOfLocalAddressesStayBlocked() {
        for (address in listOf("http://127.1/", "http://2130706433/", "http://0x7f000001/", "http://0177.0.0.1/", "http://0x7f.0.0.1/",
            "http://192.168.258/", "http://10.1/", "http://[0:0:0:0:0:0:0:1]/", "http://[::ffff:7f00:1]/",
            "http://[::ffff:192.168.1.1]/", "http://[fe80::1]/", "http://[fd12:3456::1]/", "http://[::]/",
            "http://[64:ff9b::a00:1]/", "http://localhost./", "http://printer.local./")) {
            assertFalse(address, ExtensionNetwork.isAllowed(address))
        }
        for (address in listOf("https://1.1.1.1/", "https://16843009/", "https://[2606:4700:4700::1111]/", "https://123.example.invalid/")) {
            assertTrue(address, ExtensionNetwork.isAllowed(address))
        }
        assertEquals(0x7F000001L, ExtensionNetwork.ipv4("127.1"))
        assertEquals(0x7F000001L, ExtensionNetwork.ipv4("0x7f.0.0.1"))
        assertNull(ExtensionNetwork.ipv4("1.2.3.256"))
        assertNull(ExtensionNetwork.ipv4("example"))
    }

    @Test fun readsAddressesLikeABrowser() {
        val parts = parseJson(ExtensionRunner.parseURL("../b?x=1 2#top", "https://a.example.invalid:8443/one/two"))
        assertEquals("https:", parts["protocol"].string())
        assertEquals("a.example.invalid", parts["hostname"].string())
        assertEquals("8443", parts["port"].string())
        assertEquals("/b", parts["pathname"].string())
        assertEquals("?x=1%202", parts["search"].string())
        assertEquals("#top", parts["hash"].string())
        assertEquals("", ExtensionRunner.parseURL("not a link", ""))
    }

    // Installing

    @Test fun installsAndUpdatesKeepingYourChoices() = runBlocking {
        val folder = folder()
        val served = Collections.synchronizedMap(mutableMapOf(
            listURL to manifest.toByteArray(),
            "https://lists.example.invalid/reel/sample.js" to script.toByteArray(),
        ))
        val loader = ExtensionInstaller.Loader { url -> served[url] ?: throw IOException("not found") }
        val installed = ExtensionInstaller.install(listURL, loader, folder)
        assertEquals(listOf("sample-finder"), installed.map { it.id })
        assertTrue(ExtensionStore.code("sample-finder", folder).contains("SampleFinder"))

        val mine = installed.first().copy(enabled = false, settings = mapOf("quality" to ExtensionValue.Text("720")))
        served[listURL] = manifest.replace("\"1.2.0\"", "\"1.3.0\"").toByteArray()
        val result = ExtensionInstaller.update(listOf(mine), loader, folder)
        assertEquals(1, result.updated)
        assertEquals("1.3.0", result.extensions.first().version)
        assertFalse(result.extensions.first().enabled)
        assertEquals(ExtensionValue.Text("720"), result.extensions.first().settings["quality"])

        assertEquals(0, ExtensionInstaller.update(result.extensions, loader, folder).updated)
    }

    // Finding sources

    @Test fun extensionsNeedADebridServiceThatFetches() = runBlocking {
        val item = extensionItem()
        var calls = 0
        val search: suspend (SourceExtension, ExtensionQuery) -> List<StreamSource> = { _, _ ->
            calls += 1
            listOf(StreamSource(id = "ext:x:$hash", addon = "Sample Finder", quality = "1080p", release = "Example Show - 03",
                                sizeBytes = 1.0, seeders = 0, cached = false, infoHash = hash))
        }
        // No seeders counted (SeaDex can't count them) still lists the release.
        val withoutDebrid = SourceQuery(SourceRules(cachedOnly = false), emptyList(), emptyList(), includesUncached = true, extensions = listOf(item))
        val error = thrown { SourceFinder.find(MediaKind.SERIES, "anilist:101:3", withoutDebrid, query, searchExtension = search) { _, _ -> emptySet() } }
        assertTrue(error is NoAddonsException)
        assertEquals(0, calls)

        val withDebrid = withoutDebrid.copy(accounts = listOf(DebridLink(DebridService.REALDEBRID, "test-key")))
        val found = SourceFinder.find(MediaKind.SERIES, "anilist:101:3", withDebrid, query, searchExtension = search) { _, _ -> emptySet() }
        assertEquals(1, calls)
        assertEquals(listOf(hash), found.map { it.infoHash })
        assertTrue(found.all { it.isBareTorrent })
    }

    @Test fun asksWithAniListNumbering() {
        val item = MediaItem(id = "anilist:101", kind = MediaKind.SERIES, name = "Example Show",
            anime = AnimeInfo(anilistID = 101, malID = 55, format = "TV", status = "FINISHED", episodes = 12, titleRomaji = "Example Show"))
        val target = PlaybackTarget(item, Episode(id = "anilist:101:3", season = 1, number = 3, title = "E3"))
        val made = ExtensionQuery.make(target, index = null)
        assertEquals(101, made?.anilistID)
        assertEquals(3, made?.episode)
        assertEquals(listOf("single", "batch"), made?.methods)
        assertEquals(101, made?.json?.get("anilistId").int())

        val film = MediaItem(id = "anilist:202", kind = MediaKind.MOVIE, name = "Example Film", anime = AnimeInfo(anilistID = 202, format = "MOVIE"))
        assertEquals(listOf("movie"), ExtensionQuery.make(PlaybackTarget(film, null), index = null)?.methods)
        assertNull(ExtensionQuery.make(PlaybackTarget(MediaItem(id = "tt0000001", kind = MediaKind.SERIES, name = "Not anime"), null), index = null))
    }

    @Test fun listShowsEachExtensionAsItAnswers() = runBlocking {
        val fast = extensionItem()
        val slow = fast.copy(id = "slow-finder", name = "Slow Finder")
        val other = "fedcba9876543210fedcba9876543210fedcba98"
        val search: suspend (SourceExtension, ExtensionQuery) -> List<StreamSource> = { item, _ ->
            val found = if (item.id == slow.id) other else hash
            if (item.id == slow.id) kotlinx.coroutines.delay(300)
            listOf(StreamSource(id = "ext:${item.id}:$found", addon = item.name, quality = "1080p", release = "Example Show - 03",
                                sizeBytes = 1.0, seeders = 5, cached = false, infoHash = found))
        }
        val sourceQuery = SourceQuery(SourceRules(cachedOnly = false), emptyList(), listOf(DebridLink(DebridService.REALDEBRID, "test-key")),
                                      includesUncached = true, extensions = listOf(fast, slow))
        val updates = Collections.synchronizedList(mutableListOf<List<String?>>())
        val found = SourceFinder.find(MediaKind.SERIES, "anilist:101:3", sourceQuery, query, onUpdate = { list -> updates += list.map { it.infoHash } },
                                      searchExtension = search) { _, _ -> emptySet() }
        assertEquals(listOf(listOf<String?>(hash)), updates.toList())
        assertEquals(setOf(hash, other), found.mapNotNull { it.infoHash }.toSet())
    }

    @Test fun aSlowExtensionIsWaitedFor() = kotlinx.coroutines.test.runTest {
        // SeaDex often takes longer than the 12 seconds Reel used to allow: its results still arrive.
        val fast = extensionItem()
        val slow = fast.copy(id = "slow-finder", name = "Slow Finder")
        val other = "fedcba9876543210fedcba9876543210fedcba98"
        val search: suspend (SourceExtension, ExtensionQuery) -> List<StreamSource> = { item, _ ->
            val found = if (item.id == slow.id) other else hash
            if (item.id == slow.id) kotlinx.coroutines.delay(45_000)
            listOf(StreamSource(id = "ext:${item.id}:$found", addon = item.name, quality = "1080p", release = "Example Show - 03",
                                sizeBytes = 1.0, seeders = 5, cached = false, infoHash = found))
        }
        val sourceQuery = SourceQuery(SourceRules(cachedOnly = false), emptyList(), listOf(DebridLink(DebridService.REALDEBRID, "test-key")),
                                      includesUncached = true, extensions = listOf(fast, slow))
        val updates = Collections.synchronizedList(mutableListOf<List<String?>>())
        val timings = Collections.synchronizedList(mutableListOf<SourceTiming>())
        val found = SourceFinder.find(MediaKind.SERIES, "anilist:101:3", sourceQuery, query, onUpdate = { list -> updates += list.map { it.infoHash } },
                                      searchExtension = search, onTiming = { timings += it }) { _, _ -> emptySet() }
        assertEquals(listOf(listOf<String?>(hash)), updates.toList())
        assertEquals(setOf(hash, other), found.mapNotNull { it.infoHash }.toSet())
        // Each source's time is kept for the list to show.
        assertEquals(setOf("Slow Finder", fast.name), timings.map { it.source }.toSet())
        assertTrue(timings.all { it.answered })
        val merged = SourceTiming.adding(SourceTiming("Torrentio", 3.0, false), listOf(SourceTiming("Torrentio", 1.0, true)))
        assertEquals(listOf(SourceTiming("Torrentio", 3.0, true)), merged)
    }

    @Test fun refusedReleasesAreLeftOutWhereRefused() {
        val other = "fedcba9876543210fedcba9876543210fedcba98"
        val bare = StreamSource(id = "ext:x:$hash", addon = "Sample Finder", quality = "1080p", release = "Example Show - 03",
                                sizeBytes = 1.0, seeders = 5, cached = false, infoHash = hash)
        val second = bare.copy(id = "ext:x:$other", infoHash = other)
        RefusedReleases.note(hash, DebridService.REALDEBRID)
        // Real-Debrid alone: the refused release is left out.
        assertEquals(listOf(other), RefusedReleases.filter(listOf(bare, second), listOf(DebridService.REALDEBRID)).map { it.infoHash })
        // Another service that hasn't refused it can still play it.
        assertEquals(2, RefusedReleases.filter(listOf(bare, second), listOf(DebridService.REALDEBRID, DebridService.TORBOX)).size)
        RefusedReleases.note(hash, DebridService.TORBOX)
        assertEquals(1, RefusedReleases.filter(listOf(bare, second), listOf(DebridService.REALDEBRID, DebridService.TORBOX)).size)
        assertTrue(PlaybackCenter.isRefusal(DebridError("taken down", DebridError.REFUSED_CODE)))
        assertTrue(PlaybackCenter.isRefusal(ResolveException(ResolveError.Infringement)))
        assertFalse(PlaybackCenter.isRefusal(DebridError("full", 9)))
    }
}
