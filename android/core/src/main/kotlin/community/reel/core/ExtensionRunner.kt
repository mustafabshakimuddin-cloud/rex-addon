package community.reel.core

import com.dokar.quickjs.QuickJs
import com.dokar.quickjs.binding.asyncFunction
import com.dokar.quickjs.binding.function
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put
import okhttp3.HttpUrl
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull
import okhttp3.MediaType.Companion.toMediaTypeOrNull
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import java.io.File
import java.io.IOException
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger

/**
 * The only way out of an extension: plain web requests through a client that keeps no cookies,
 * sends no credentials and never reaches this device or the local network.
 */
object ExtensionNetwork {
    /** What a request came back with, as an extension reads it. */
    data class Answer(val status: Int, val statusText: String, val headers: Map<String, String>, val body: String, val url: String,
                      /** The bytes as they came, when they aren't text (a .torrent, an image), for arrayBuffer(). */
                      val bytes: ByteArray? = null)

    fun interface Fetch { suspend fun fetch(request: Request): Answer }

    const val RESPONSE_LIMIT = 8 * 1_048_576

    /** For extensions' own requests: every hop of a redirect is checked too. */
    val client: OkHttpClient by lazy {
        OkHttpClient.Builder()
            .connectTimeout(15, TimeUnit.SECONDS)
            .readTimeout(15, TimeUnit.SECONDS)
            .callTimeout(30, TimeUnit.SECONDS)
            .followRedirects(true)
            .addNetworkInterceptor { chain ->
                val request = chain.request()
                if (!isAllowed(request.url.toString())) throw IOException("extensions can only reach web addresses")
                chain.proceed(request)
            }
            .addInterceptor { chain ->
                val request = chain.request()
                chain.proceed(if (request.header("User-Agent") == null) request.newBuilder().header("User-Agent", HTTP.userAgent).build() else request)
            }
            .build()
    }

    /** For installing and updating: the list's address is one you typed. */
    private val downloads: OkHttpClient by lazy {
        OkHttpClient.Builder().connectTimeout(15, TimeUnit.SECONDS).readTimeout(30, TimeUnit.SECONDS).followRedirects(true)
            .addInterceptor { chain -> chain.proceed(chain.request().newBuilder().header("User-Agent", HTTP.userAgent).build()) }
            .build()
    }

    val defaultFetch = Fetch { request ->
        withContext(Dispatchers.IO) {
            client.newCall(request).await().use { response ->
                val source = response.body.source()
                if (source.request(RESPONSE_LIMIT + 1L)) throw IOException("the answer is larger than Reel allows")
                val charset = response.body.contentType()?.charset() ?: Charsets.UTF_8
                val raw = source.readByteArray()
                val text = raw.toString(charset)
                val isText = runCatching { charset.newDecoder().decode(java.nio.ByteBuffer.wrap(raw)) }.isSuccess
                val headers = HashMap<String, String>()
                for (name in response.headers.names()) headers[name.lowercase()] = response.headers.values(name).joinToString(", ")
                Answer(response.code, response.message, headers, text, response.request.url.toString(), if (isText) null else raw)
            }
        }
    }

    suspend fun download(url: String, limit: Int): ByteArray = withContext(Dispatchers.IO) {
        val parsed = url.toHttpUrlOrNull() ?: throw ExtensionException.InvalidAddress()
        downloads.newCall(Request.Builder().url(parsed).build()).await().use { response ->
            if (!response.isSuccessful) throw HttpStatusException(response.code, url)
            val source = response.body.source()
            if (source.request(limit + 1L)) throw ExtensionException.CodeTooLarge()
            source.readByteArray()
        }
    }

    /** Web addresses only: not this device, not the local network, not other schemes. */
    fun isAllowed(url: String): Boolean {
        val parsed = url.toHttpUrlOrNull() ?: return false
        var host = parsed.host.lowercase()
        if (host.isEmpty()) return false
        if (host.startsWith("[") && host.endsWith("]")) host = host.drop(1).dropLast(1)
        host = host.removeSuffix(".")
        if (host == "localhost" || host.endsWith(".localhost") || host.endsWith(".local") || host.endsWith(".internal") ||
            host.endsWith(".lan") || host.endsWith(".home.arpa")) return false
        if (host.contains(':')) {
            // IPv6, read as the system reads it, so a long or mixed spelling can't slip past.
            val bytes = ipv6(host) ?: return false
            return if (bytes.size == 4) isPublicV4(toInt(bytes)) else isPublicV6(bytes)
        }
        // Every way the resolver reads an IPv4 address: "127.1", "2130706433", "0x7f.1", "0177.0.0.1".
        ipv4(host)?.let { return isPublicV4(it) }
        return true
    }

    /**
     * An IPv4 address as the system's resolver reads one (inet_aton): one to four parts, each
     * decimal, octal (a leading 0) or hexadecimal (0x), the last filling the bytes that are left.
     */
    fun ipv4(host: String): Long? {
        val parts = host.split('.')
        if (parts.size !in 1..4) return null
        val values = parts.map { part ->
            val text = part.lowercase()
            when {
                text.startsWith("0x") -> if (text.length == 2) 0L else text.drop(2).toLongOrNull(16)
                text.length > 1 && text.startsWith("0") -> text.drop(1).toLongOrNull(8)
                else -> text.toLongOrNull(10)
            }?.takeIf { it >= 0 } ?: return null
        }
        var address = 0L
        values.dropLast(1).forEachIndexed { index, value ->
            if (value > 255) return null
            address = address or (value shl (24 - 8 * index))
        }
        val room = 8 * (5 - values.size)
        val last = values.last()
        if (last >= (1L shl room)) return null
        return address or last
    }

    fun isPublicV4(address: Long): Boolean {
        val a = (address shr 24) and 0xFF
        val b = (address shr 16) and 0xFF
        if (a == 0L || a == 10L || a == 127L || a >= 224L) return false
        if (a == 169L && b == 254L) return false
        if (a == 172L && b in 16L..31L) return false
        if (a == 192L && b == 168L) return false
        if (a == 100L && b in 64L..127L) return false
        return true
    }

    /** An IPv6 literal's bytes (no lookup: only an address is parsed); four bytes for an IPv4-mapped one. */
    private fun ipv6(host: String): ByteArray? =
        if (host.any { !(it.isLetterOrDigit() || it == ':' || it == '.') }) null
        else runCatching { java.net.InetAddress.getByName(host).address }.getOrNull()

    private fun toInt(bytes: ByteArray): Long = bytes.fold(0L) { acc, byte -> (acc shl 8) or (byte.toLong() and 0xFF) }

    /**
     * Loopback, unspecified, IPv4-mapped or -compatible, link-local, site-local, unique-local and
     * multicast addresses stay off limits; NAT64 addresses are judged by the IPv4 address inside.
     */
    fun isPublicV6(bytes: ByteArray): Boolean {
        if (bytes.size != 16) return false
        val b = bytes.map { it.toInt() and 0xFF }
        if (b.take(10).all { it == 0 }) return false
        if (b[0] == 0xFF) return false
        if (b[0] == 0xFE && (b[1] and 0x80) == 0x80) return false
        if ((b[0] and 0xFE) == 0xFC) return false
        if (b.take(12) == listOf(0x00, 0x64, 0xFF, 0x9B, 0, 0, 0, 0, 0, 0, 0, 0)) return isPublicV4(toInt(bytes.copyOfRange(12, 16)))
        return true
    }
}

/**
 * One extension's script, run in a JavaScript engine of its own for each search. The script sees
 * standard JavaScript, `fetch` for web requests, timers and a few web helpers, and nothing else:
 * no files, no settings, no debrid keys. Each call has a time limit, and a script that runs on
 * without answering is stopped.
 */
class ExtensionRunner(private val code: String, private val fetcher: ExtensionNetwork.Fetch = ExtensionNetwork.defaultFetch) {
    companion object {
        const val REQUEST_LIMIT = 60
        /** How long the script may run JavaScript in one search before the engine stops it. */
        const val EXECUTION_LIMIT_MS = 8_000L
        const val MEMORY_LIMIT = 64L * 1_048_576

        /**
         * The script as Reel can run it: an ES module's default export becomes `__reelExtension`.
         * Scripts that import other files aren't supported: an extension comes as one bundled file.
         */
        fun prepare(code: String): String {
            if (Regex("(?m)^\\s*import\\s+[\\w{*'\"]").containsMatchIn(code)) {
                throw ExtensionException.LoadFailed("it imports other files, which Reel can't load")
            }
            var source = Regex("\\bexport\\s*\\{([^}]*)\\}\\s*;?").replace(code) { match ->
                val exported = match.groupValues[1].split(',').map { it.trim() }.firstNotNullOfOrNull { entry ->
                    val parts = entry.split(Regex("\\s+")).filter { it.isNotEmpty() }
                    if (parts.size == 3 && parts[1] == "as" && parts[2] == "default") parts[0] else null
                }
                exported?.let { "globalThis.__reelExtension = $it;" } ?: ""
            }
            source = Regex("\\bexport\\s+default\\s+").replace(source, "globalThis.__reelExtension = ")
            source = Regex("(?m)^(\\s*)export\\s+(?=(async\\s+)?(const|let|var|function|class)\\b)").replace(source, "$1")
            return source
        }

        /** The parts of an address, as the script's `URL` reads them, or "" when it isn't a web address. */
        fun parseURL(href: String, base: String): String {
            val url: HttpUrl = (if (base.isEmpty()) href.trim().toHttpUrlOrNull() else base.trim().toHttpUrlOrNull()?.resolve(href.trim()))
                ?: return ""
            val defaultPort = HttpUrl.defaultPort(url.scheme)
            val parts = buildJsonObject {
                put("protocol", url.scheme + ":")
                put("hostname", if (url.host.contains(':')) "[${url.host}]" else url.host)
                put("port", if (url.port == defaultPort) "" else url.port.toString())
                put("pathname", url.encodedPath)
                put("search", url.encodedQuery?.let { if (it.isEmpty()) "" else "?$it" } ?: "")
                put("hash", url.encodedFragment?.let { if (it.isEmpty()) "" else "#$it" } ?: "")
                put("username", url.encodedUsername)
                put("password", url.encodedPassword)
            }
            return parts.toString()
        }

        private val PRELUDE = """
        (function () {
          const g = globalThis;
          const nativeFetch = g.__reelFetch, sleep = g.__reelSleep, clearNative = g.__reelClearTimer, parseURL = g.__reelParseURL, reportDone = g.__reelDone;
          delete g.__reelFetch; delete g.__reelSleep; delete g.__reelClearTimer; delete g.__reelParseURL; delete g.__reelDone;
          const quiet = function () {};
          g.console = { log: quiet, info: quiet, warn: quiet, error: quiet, debug: quiet, trace: quiet };
          let nextTimer = 1;
          const setTimer = function (fn, ms) { const id = nextTimer++; sleep(id, Math.min(Math.max(Number(ms) || 0, 0), 20000)).then(function (cleared) { if (!cleared) { try { fn(); } catch (e) {} } }, quiet); return id; };
          const clearTimer = function (id) { clearNative(Number(id) || 0); };
          g.setTimeout = function (fn, ms) { const args = Array.prototype.slice.call(arguments, 2); return setTimer(function () { if (typeof fn === 'function') fn.apply(undefined, args); }, Number(ms) || 0); };
          g.clearTimeout = function (id) { clearTimer(Number(id) || 0); };
          const intervals = {}; let nextInterval = 1;
          g.setInterval = function (fn, ms) { const args = Array.prototype.slice.call(arguments, 2); const handle = nextInterval++; const delay = Math.max(Number(ms) || 0, 50);
            const tick = function () { if (!intervals[handle]) return; intervals[handle] = setTimer(tick, delay); fn.apply(undefined, args); };
            intervals[handle] = setTimer(tick, delay); return handle; };
          g.clearInterval = function (handle) { if (intervals[handle]) { clearTimer(intervals[handle]); delete intervals[handle]; } };
          g.queueMicrotask = function (fn) { Promise.resolve().then(fn); };
          const chars = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/=';
          g.btoa = function (input) { const str = String(input); let output = '';
            for (let block = 0, charCode, i = 0, map = chars; str.charAt(i | 0) || (map = '=', i % 1); output += map.charAt(63 & block >> 8 - i % 1 * 8)) {
              charCode = str.charCodeAt(i += 3 / 4); if (charCode > 0xFF) throw new Error('btoa: character out of range'); block = block << 8 | charCode; }
            return output; };
          g.atob = function (input) { const str = String(input).replace(/[=\s]+$/, ''); let output = '';
            for (let bc = 0, bs = 0, buffer, i = 0; (buffer = str.charAt(i++)); ~buffer && (bs = bc % 4 ? bs * 64 + buffer : buffer, bc++ % 4) ? output += String.fromCharCode(255 & bs >> (-2 * bc & 6)) : 0) {
              buffer = chars.indexOf(buffer); }
            return output; };
          g.TextEncoder = class { encode(text) { const s = unescape(encodeURIComponent(String(text === undefined ? '' : text))); const out = new Uint8Array(s.length); for (let i = 0; i < s.length; i++) out[i] = s.charCodeAt(i); return out; } };
          g.TextDecoder = class { decode(bytes) { if (!bytes) return ''; const view = bytes instanceof Uint8Array ? bytes : new Uint8Array(bytes.buffer || bytes); let s = '';
            for (let i = 0; i < view.length; i += 8192) s += String.fromCharCode.apply(null, view.subarray(i, i + 8192));
            try { return decodeURIComponent(escape(s)); } catch (e) { return s; } } };
          const decode = function (s) { try { return decodeURIComponent(s.replace(/\+/g, ' ')); } catch (e) { return s; } };
          const encode = function (s) { return encodeURIComponent(s).replace(/%20/g, '+'); };
          class URLSearchParams {
            constructor(init) { this._list = []; if (init == null) return;
              if (typeof init === 'string') { const s = init.charAt(0) === '?' ? init.slice(1) : init;
                s.split('&').forEach(part => { if (!part) return; const i = part.indexOf('='); this._list.push([decode(i < 0 ? part : part.slice(0, i)), decode(i < 0 ? '' : part.slice(i + 1))]); }); }
              else if (init instanceof URLSearchParams) { this._list = init._list.map(p => p.slice()); }
              else if (typeof init[Symbol.iterator] === 'function') { for (const p of init) this._list.push([String(p[0]), String(p[1])]); }
              else { Object.keys(init).forEach(k => this._list.push([k, String(init[k])])); } }
            append(k, v) { this._list.push([String(k), String(v)]); }
            set(k, v) { k = String(k); const i = this._list.findIndex(p => p[0] === k); if (i < 0) { this._list.push([k, String(v)]); return; } this._list[i][1] = String(v); this._list = this._list.filter((p, j) => j <= i || p[0] !== k); }
            get(k) { const p = this._list.find(p => p[0] === String(k)); return p ? p[1] : null; }
            getAll(k) { return this._list.filter(p => p[0] === String(k)).map(p => p[1]); }
            has(k) { return this._list.some(p => p[0] === String(k)); }
            delete(k) { this._list = this._list.filter(p => p[0] !== String(k)); }
            forEach(fn, self) { this._list.forEach(p => fn.call(self, p[1], p[0], this)); }
            keys() { return this._list.map(p => p[0])[Symbol.iterator](); }
            values() { return this._list.map(p => p[1])[Symbol.iterator](); }
            entries() { return this._list.map(p => p.slice())[Symbol.iterator](); }
            [Symbol.iterator]() { return this.entries(); }
            get size() { return this._list.length; }
            toString() { return this._list.map(p => encode(p[0]) + '=' + encode(p[1])).join('&'); }
          }
          g.URLSearchParams = URLSearchParams;
          class URL {
            constructor(href, base) { const text = parseURL(String(href), base === undefined || base === null ? '' : String(base));
              if (!text) throw new TypeError('Invalid URL: ' + href); const p = JSON.parse(text);
              this.protocol = p.protocol; this.hostname = p.hostname; this.port = p.port; this.pathname = p.pathname; this.hash = p.hash;
              this.username = p.username; this.password = p.password; this.searchParams = new URLSearchParams(p.search); }
            get host() { return this.hostname + (this.port ? ':' + this.port : ''); }
            get origin() { return this.protocol + '//' + this.host; }
            get search() { const q = this.searchParams.toString(); return q ? '?' + q : ''; }
            set search(value) { this.searchParams = new URLSearchParams(String(value)); }
            get href() { const auth = this.username ? this.username + (this.password ? ':' + this.password : '') + '@' : ''; return this.protocol + '//' + auth + this.host + this.pathname + this.search + this.hash; }
            toString() { return this.href; }
            toJSON() { return this.href; }
          }
          g.URL = URL;
          class Headers {
            constructor(init) { this._map = {}; if (!init) return;
              if (init instanceof Headers) { init.forEach((v, k) => this.append(k, v)); }
              else if (Array.isArray(init)) { init.forEach(p => this.append(p[0], p[1])); }
              else { Object.keys(init).forEach(k => this.append(k, init[k])); } }
            append(k, v) { k = String(k).toLowerCase(); this._map[k] = this._map[k] ? this._map[k] + ', ' + String(v) : String(v); }
            set(k, v) { this._map[String(k).toLowerCase()] = String(v); }
            get(k) { const v = this._map[String(k).toLowerCase()]; return v === undefined ? null : v; }
            has(k) { return String(k).toLowerCase() in this._map; }
            delete(k) { delete this._map[String(k).toLowerCase()]; }
            forEach(fn, self) { Object.keys(this._map).forEach(k => fn.call(self, this._map[k], k, this)); }
            entries() { return Object.keys(this._map).map(k => [k, this._map[k]])[Symbol.iterator](); }
            keys() { return Object.keys(this._map)[Symbol.iterator](); }
            values() { return Object.keys(this._map).map(k => this._map[k])[Symbol.iterator](); }
            [Symbol.iterator]() { return this.entries(); }
          }
          g.Headers = Headers;
          class Response {
            constructor(body, init) { init = init || {}; this._body = body == null ? '' : String(body); this._bytes64 = init.bytes64 || null; this.status = init.status === undefined ? 200 : init.status;
              this.statusText = init.statusText || ''; this.headers = new Headers(init.headers); this.url = init.url || ''; this.ok = this.status >= 200 && this.status < 300;
              this.redirected = false; this.bodyUsed = false; this.type = 'basic'; }
            text() { this.bodyUsed = true; return Promise.resolve(this._body); }
            json() { this.bodyUsed = true; try { return Promise.resolve(JSON.parse(this._body)); } catch (e) { return Promise.reject(e); } }
            arrayBuffer() { this.bodyUsed = true;
              if (this._bytes64) { const bin = g.atob(this._bytes64); const out = new Uint8Array(bin.length); for (let i = 0; i < bin.length; i++) out[i] = bin.charCodeAt(i); return Promise.resolve(out.buffer); }
              return Promise.resolve(new g.TextEncoder().encode(this._body).buffer); }
            clone() { return new Response(this._body, { status: this.status, statusText: this.statusText, headers: this.headers, url: this.url, bytes64: this._bytes64 }); }
          }
          g.Response = Response;
          g.AbortController = class { constructor() { this.signal = { aborted: false, reason: undefined, addEventListener: quiet, removeEventListener: quiet, throwIfAborted: quiet }; } abort(reason) { this.signal.aborted = true; this.signal.reason = reason; } };
          g.AbortSignal = { timeout: function () { return { aborted: false, addEventListener: quiet, removeEventListener: quiet, throwIfAborted: quiet }; } };
          g.fetch = function (input, init) {
            init = init || {};
            const address = typeof input === 'string' ? input : (input && input.url) || (input && input.href) || String(input);
            const headers = new Headers(init.headers || (input && typeof input === 'object' && input.headers) || undefined);
            let body = init.body;
            if (body instanceof URLSearchParams) { if (!headers.has('content-type')) headers.set('content-type', 'application/x-www-form-urlencoded;charset=UTF-8'); body = body.toString(); }
            else if (body != null && typeof body !== 'string') { body = String(body); }
            const flat = {}; headers.forEach((v, k) => { flat[k] = v; });
            return new Promise(function (resolve, reject) {
              if (init.signal && init.signal.aborted) { reject(new Error('The operation was aborted.')); return; }
              nativeFetch(String(address), String(init.method || 'GET'), JSON.stringify(flat), body == null ? null : body).then(function (answer) {
                const r = JSON.parse(answer);
                resolve(new Response(r.body, { status: r.status, statusText: r.statusText, headers: r.headers, url: r.url, bytes64: r.bytes64 || null }));
              }, function (error) { reject(new TypeError(String((error && error.message) || error))); });
            });
          };
          g.__reelRun = function (method, queryJSON, optionsJSON) {
            let finished = false;
            const finish = function (error, value) { if (finished) return; finished = true; reportDone(error, value); };
            Promise.resolve().then(function () {
              let ext = g.__reelExtension;
              if (typeof ext === 'function' && ext.prototype && (typeof ext.prototype.single === 'function' || typeof ext.prototype.movie === 'function')) { ext = g.__reelExtension = new ext(); }
              if (!ext) throw new Error('the script exports nothing');
              const fn = ext[method];
              if (typeof fn !== 'function') return method === 'test' ? true : [];
              const query = JSON.parse(queryJSON);
              query.fetch = g.fetch;
              return fn.call(ext, query, JSON.parse(optionsJSON));
            }).then(function (value) {
              let text;
              try { text = JSON.stringify(value === undefined ? null : value); } catch (e) { text = 'null'; }
              finish(null, text === undefined ? 'null' : text);
            }, function (error) { finish(String((error && error.message) || error), null); });
          };
        })();
        """.trimIndent()

    }

    /** Calls one of the extension's methods (`single`, `batch`, `movie`, `test`) and answers with what it returned, as JSON. */
    suspend fun call(method: String, queryJSON: String, optionsJSON: String, timeoutMs: Long): String =
        withTimeoutOrNull(timeoutMs) { run(method, queryJSON, optionsJSON) } ?: throw ExtensionException.TimedOut()

    private suspend fun run(method: String, queryJSON: String, optionsJSON: String): String = coroutineScope {
        val source = prepare(code)
        val done = CompletableDeferred<String>()
        val timers = ConcurrentHashMap<Int, CompletableDeferred<Unit>>()
        val requests = AtomicInteger(0)
        val js = QuickJs.create(Dispatchers.IO)
        try {
            js.memoryLimit = MEMORY_LIMIT
            js.evaluationTimeoutMillis = EXECUTION_LIMIT_MS
            js.asyncFunction("__reelFetch") { args ->
                fetch(args.getOrNull(0) as? String ?: "", args.getOrNull(1) as? String ?: "GET",
                      args.getOrNull(2) as? String ?: "{}", args.getOrNull(3) as? String, requests)
            }
            js.asyncFunction("__reelSleep") { args ->
                val id = (args.getOrNull(0) as? Number)?.toInt() ?: 0
                val ms = (args.getOrNull(1) as? Number)?.toLong()?.coerceIn(0, 20_000) ?: 0
                val gate = CompletableDeferred<Unit>()
                timers[id] = gate
                val cleared = withTimeoutOrNull(ms) { gate.await(); true } ?: false
                timers.remove(id)
                cleared
            }
            js.function("__reelClearTimer") { args ->
                timers.remove((args.getOrNull(0) as? Number)?.toInt() ?: 0)?.complete(Unit)
                null
            }
            js.function("__reelParseURL") { args -> parseURL(args.getOrNull(0) as? String ?: "", args.getOrNull(1) as? String ?: "") }
            js.function("__reelDone") { args ->
                val error = args.getOrNull(0) as? String
                if (error != null) done.completeExceptionally(ExtensionException.SearchFailed(error))
                else done.complete(args.getOrNull(1) as? String ?: "null")
                null
            }
            try {
                js.evaluate<Any?>(PRELUDE, "reel-prelude.js", false)
                js.evaluate<Any?>(source, "extension.js", false)
                js.evaluate<Any?>("if (globalThis.__reelExtension == null) throw new Error('the script exports nothing');", "check.js", false)
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                throw ExtensionException.LoadFailed(e.message ?: "unknown error")
            }
            val call = "__reelRun(${JsonPrimitive(method)}, ${JsonPrimitive(queryJSON)}, ${JsonPrimitive(optionsJSON)});"
            val evaluation = launch {
                try {
                    js.evaluate<Any?>(call, "run.js", false)
                } catch (e: CancellationException) {
                    throw e
                } catch (e: Exception) {
                    done.completeExceptionally(ExtensionException.SearchFailed(e.message ?: "unknown error"))
                }
                if (!done.isCompleted) done.completeExceptionally(ExtensionException.SearchFailed("the script ended without answering"))
            }
            try {
                done.await()
            } finally {
                timers.values.forEach { it.complete(Unit) }
                evaluation.cancelAndJoin()
            }
        } finally {
            js.close()
        }
    }

    private suspend fun fetch(address: String, method: String, headersJSON: String, body: String?, requests: AtomicInteger): String {
        if (requests.incrementAndGet() > REQUEST_LIMIT) throw IOException("Reel allows $REQUEST_LIMIT requests per search")
        val url = address.trim().toHttpUrlOrNull()?.takeIf { ExtensionNetwork.isAllowed(it.toString()) }
            ?: throw IOException("extensions can only reach web addresses")
        val verb = method.uppercase().ifEmpty { "GET" }
        val builder = Request.Builder().url(url)
        var contentType: String? = null
        (parseJson(headersJSON) as? JsonObject)?.forEach { (name, value) ->
            val text = value.string() ?: return@forEach
            if (name.equals("cookie", ignoreCase = true)) return@forEach
            if (name.equals("content-type", ignoreCase = true)) contentType = text
            runCatching { builder.header(name, text) }
        }
        val requestBody = if (verb == "GET" || verb == "HEAD") null else (body ?: "").toRequestBody(contentType?.toMediaTypeOrNull())
        val request = runCatching { builder.method(verb, requestBody).build() }.getOrElse { throw IOException("that request method isn't allowed") }
        val answer = fetcher.fetch(request)
        if (answer.body.length > ExtensionNetwork.RESPONSE_LIMIT) throw IOException("the answer is larger than Reel allows")
        return buildJsonObject {
            put("status", answer.status)
            put("statusText", answer.statusText)
            put("headers", JsonObject(answer.headers.mapKeys { it.key.lowercase() }.mapValues { JsonPrimitive(it.value) }))
            put("body", answer.body)
            put("url", answer.url)
            answer.bytes?.let { put("bytes64", java.util.Base64.getEncoder().encodeToString(it)) }
        }.toString()
    }
}

/** How each extension's last search went, for the dot beside it in Settings. */
object ExtensionActivity : Observed() {
    data class Outcome(val working: Boolean, val message: String?, val found: Int, val at: Date)

    private val map = ConcurrentHashMap<String, Outcome>()
    val outcomes: Map<String, Outcome> get() = map.toMap()

    fun record(id: String, outcome: Outcome) { map[id] = outcome; changed() }
    fun forget(id: String) { map.remove(id); changed() }
}

/** Runs installed extensions and asks them for releases. */
class ExtensionHost(
    private val folder: () -> File = { ExtensionStore.folder },
    private val fetcher: ExtensionNetwork.Fetch = ExtensionNetwork.defaultFetch,
    private val records: Boolean = true,
) {
    companion object {
        val shared = ExtensionHost()

        /**
         * Only for a script that has broken and will never answer, so the list can still finish.
         * A working extension is never cut off: a real search ends long before this.
         */
        const val SEARCH_SAFETY_LIMIT_MS = 180_000L
    }

    private fun runner(item: SourceExtension) = ExtensionRunner(ExtensionStore.code(item.id, folder()), fetcher)

    /** The extension's releases for one episode or film: each search it supports, at once. */
    suspend fun search(item: SourceExtension, query: ExtensionQuery, timeoutMs: Long = SEARCH_SAFETY_LIMIT_MS): List<StreamSource> {
        try {
            val runner = runner(item)
            val queryJSON = query.json.toString()
            val optionsJSON = JsonObject(item.effectiveSettings.mapValues { it.value.json }).toString()
            val answers = coroutineScope {
                query.methods.map { method ->
                    async {
                        try {
                            Result.success(runner.call(method, queryJSON, optionsJSON, timeoutMs))
                        } catch (e: CancellationException) {
                            throw e
                        } catch (e: Exception) {
                            Result.failure(e)
                        }
                    }
                }.awaitAll()
            }
            val seen = HashSet<String>()
            val found = answers.flatMap { answer -> answer.getOrNull()?.let { ExtensionResults.sources(parseJson(it), item) } ?: emptyList() }
                .filter { seen.add(it.id) }
            if (found.isEmpty()) answers.firstNotNullOfOrNull { it.exceptionOrNull() }?.let { throw it }
            record(item.id, true, null, found.size)
            return found
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            record(item.id, false, e.message, 0)
            throw e
        }
    }

    /** Runs the extension's own check, when it has one. */
    suspend fun test(item: SourceExtension, timeoutMs: Long = 20_000) {
        try {
            val options = JsonObject(item.effectiveSettings.mapValues { it.value.json }).toString()
            val answer = runner(item).call("test", "{}", options, timeoutMs)
            if (answer == "false") throw ExtensionException.SearchFailed("its own check failed")
            record(item.id, true, null, 0)
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            record(item.id, false, e.message, 0)
            throw e
        }
    }

    private fun record(id: String, working: Boolean, message: String?, found: Int) {
        if (records) ExtensionActivity.record(id, ExtensionActivity.Outcome(working, message, found, now()))
    }
}
