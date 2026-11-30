package community.reel.core

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.async
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.launch
import kotlinx.coroutines.withTimeout
import okhttp3.CacheControl
import okhttp3.Request
import java.io.IOException
import java.time.Instant
import java.time.ZoneId
import java.time.format.DateTimeFormatter
import java.time.format.FormatStyle

/**
 * Checks a debrid key without changing the account: the service's own account page says whether
 * the key is accepted and when the plan ends. Nothing is added to the account.
 */
object DebridCheck {
    data class Pass(val summary: String, val account: DebridAccountInfo?)

    suspend fun run(link: DebridLink): Result<Pass> = try {
        if (!link.isSet) throw IOException("Enter the API key first.")
        if (!DebridAccount.supports(link.service)) {
            Result.success(Pass("Saved; ${link.service.title} can't be checked from here", null))
        } else {
            val account = DebridAccount.info(link.service, link.key)
            var summary = "Working"
            account.daysLeft?.let { days -> summary += if (days <= 0) ", plan ends today" else ", $days day${if (days == 1) "" else "s"} left" }
            Result.success(Pass(summary, account))
        }
    } catch (e: CancellationException) {
        throw e
    } catch (e: Exception) {
        Result.failure(e)
    }
}

/** One line of the Status page: what was checked, how it went, and what to do about it. */
data class HealthCheck(
    val id: String,
    val title: String,
    val icon: String,
    val level: Level,
    val detail: String,
    val advice: String? = null,
    val fix: Fix? = null,
    val fixTitle: String? = null,
) {
    enum class Level(val label: String) { OK("OK"), NOT_SET("Not set"), WARNING("WARN"), PROBLEM("FAIL") }

    /** Where the fix lives. */
    sealed class Fix {
        data class Settings(val page: String) : Fix()
        data object SettingsHome : Fix()
        data object Setup : Fix()
        data object Downloads : Fix()
        data class Link(val url: String) : Fix()
    }
}

/** Runs every check at once, each with its own time limit, so one slow service never holds up the page. */
class HealthModel : Observed() {
    var checks: List<HealthCheck> = emptyList(); private set
    var isRunning = false; private set
    var ranAt: Instant? = null; private set

    val worst: HealthCheck.Level get() = checks.maxOfOrNull { it.level } ?: HealthCheck.Level.OK
    val problemCount get() = checks.count { it.level == HealthCheck.Level.PROBLEM }
    val warningCount get() = checks.count { it.level == HealthCheck.Level.WARNING }

    val summary: String
        get() {
            if (isRunning && checks.isEmpty()) return "Checking…"
            val p = problemCount
            val w = warningCount
            return when {
                p == 0 && w == 0 -> "Everything is working"
                p == 0 -> if (w == 1) "1 thing to look at" else "$w things to look at"
                w == 0 -> if (p == 1) "1 problem" else "$p problems"
                else -> "$p problem${if (p == 1) "" else "s"}, $w to look at"
            }
        }

    /** Plain text for sharing, one check per line, like a command-line doctor. */
    val report: String
        get() {
            val format = DateTimeFormatter.ofLocalizedDateTime(FormatStyle.MEDIUM, FormatStyle.SHORT).withZone(ZoneId.systemDefault())
            val lines = mutableListOf("${AppConfig.NAME} status, ${format.format(now())}", "Version ${AppConfig.version} (Android)", "")
            for (check in checks) {
                lines += "[${check.level.label}] ${check.title}: ${Redact.text(check.detail)}"
                if (check.advice != null && check.level != HealthCheck.Level.OK) lines += "       Fix: ${check.advice}"
            }
            val log = AppLog.entries.take(20)
            if (log.isNotEmpty()) {
                lines += ""
                lines += "Recent errors:"
                for (entry in log) lines += "  ${format.format(entry.date)} ${entry.area}: ${entry.message}"
            }
            return lines.joinToString("\n")
        }

    private fun replace(check: HealthCheck) {
        val index = checks.indexOfFirst { it.id == check.id }
        checks = if (index >= 0) checks.toMutableList().apply { set(index, check) } else checks + check
        changed()
    }

    suspend fun run(settings: AppSettings, trakt: TraktStore, downloads: DownloadStore, memory: SourceMemory, trackers: List<TrackerStore> = emptyList()) {
        if (isRunning) return
        isRunning = true
        changed()
        try {
            // Instant checks first, so the page fills straight away.
            val instant = mutableListOf(streamingCheck(settings), rulesCheck(settings), historyCheck(memory), traktCheck(trakt))
            // Offline copies are an extra; their checks only appear once there are some.
            if (downloads.items.isNotEmpty()) instant += listOf(downloadsCheck(downloads), storageCheck(downloads))
            // Anime list services are checked once connected; nobody is asked to connect them.
            instant += trackers.filter { it.isConnected }.map(::trackerCheck)
            if (!settings.setupFinished) instant.add(0, HealthCheck("setup", "Setup", "setup", HealthCheck.Level.NOT_SET,
                "Setup was not finished.", "Run setup to choose how titles play.", HealthCheck.Fix.Setup, "Run Setup"))
            val accounts = settings.usableAccounts
            val addons = settings.addons.filter { it.enabled }
            checks = instant + pendingNetworkChecks(accounts, addons)
            changed()

            coroutineScope {
                accounts.forEachIndexed { index, account -> launch { replace(debridCheck(account, settings, primary = index == 0)) } }
                launch { replace(reachCheck("cinemeta", "Catalogue", "catalogue", "https://v3-cinemeta.strem.io/manifest.json", "Cinemeta")) }
                // Each row is filled in as its check finishes, not when the slowest one does.
                for (addon in addons) launch { replace(addonCheck(addon)) }
            }
        } finally {
            isRunning = false
            ranAt = now()
            changed()
        }
    }

    private fun pendingNetworkChecks(accounts: List<DebridLink>, addons: List<StreamAddon>): List<HealthCheck> {
        val pending = mutableListOf(HealthCheck("cinemeta", "Catalogue", "catalogue", HealthCheck.Level.OK, "Checking…"))
        pending += accounts.map { HealthCheck("debrid:${it.service.raw}", it.service.title, "key", HealthCheck.Level.OK, "Checking…") }
        pending += addons.map { HealthCheck("addon:${it.id}", it.name, "addon", HealthCheck.Level.OK, "Checking…") }
        return pending
    }

    private fun streamingCheck(settings: AppSettings): HealthCheck {
        val addons = settings.addons.count { it.enabled }
        if (!settings.canFindSources) return HealthCheck("streaming", "Streaming", "play", HealthCheck.Level.PROBLEM,
            "Nothing can play yet: there's no addon to find releases.",
            "Add a Stremio addon in Settings → Sources: paste the link from its configure page.", HealthCheck.Fix.Settings("addons"), "Addons")
        val found = if (addons == 1) "1 addon" else "$addons addons"
        val services = settings.usableAccounts.map { it.service.title }
        if (services.isEmpty()) return HealthCheck("streaming", "Streaming", "play", HealthCheck.Level.OK,
            "Releases come from $found. Without a debrid service, only addons that give direct links play.")
        return HealthCheck("streaming", "Streaming", "play", HealthCheck.Level.OK, "Releases come from $found and play through ${services.joinToString(", ")}.")
    }

    /** What decides which release plays, in a line. Warns when Play may pick an uncached release. */
    private fun rulesCheck(settings: AppSettings): HealthCheck {
        val parts = mutableListOf(if (settings.autoPlayBest) "Play starts the best source" else "Play lists sources to pick from")
        if (settings.maxSizeGB > 0) parts += "up to ${settings.maxSizeGB} GB"
        if (settings.excludedQualities.isNotEmpty()) parts += "hides " + settings.excludedQualities.joinToString(", ") { qualityLabel(it) }
        if (settings.isDebridConfigured && !settings.cachedOnly) {
            val fetcher = settings.fetchAccounts.firstOrNull()?.service?.title
            return HealthCheck("rules", "Pick rules", "rules", if (fetcher == null) HealthCheck.Level.WARNING else HealthCheck.Level.OK,
                if (fetcher != null) "Instant only is off: when no service has a release ready, $fetcher fetches it and it plays when done. " + parts.joinToString(", ") + "."
                else "Instant only is off, so the list includes releases your service hasn't cached. Those don't stream until the service has fetched them.",
                if (fetcher == null) "Turn on Instant sources only for streams that start straight away." else null, HealthCheck.Fix.Settings("pickRules"), "Pick Rules")
        }
        return HealthCheck("rules", "Pick rules", "rules", HealthCheck.Level.OK,
            (if (settings.isDebridConfigured) "Instant only; " else "") + parts.joinToString(", ") + ".", fix = HealthCheck.Fix.Settings("pickRules"), fixTitle = "Pick Rules")
    }

    private suspend fun debridCheck(link: DebridLink, settings: AppSettings, primary: Boolean): HealthCheck {
        val id = "debrid:${link.service.raw}"
        val title = link.service.title
        return DebridCheck.run(link).fold(
            onSuccess = { pass ->
                if (primary && pass.account != null) settings.debridAccount = pass.account
                var detail = if (pass.account == null) "Key saved; this service can't be checked from here." else "Key accepted."
                if (link.service.canFetch) detail += " Reel can fetch releases on it."
                pass.account?.expires?.let { detail += " Plan ends ${DateTimeFormatter.ofLocalizedDate(FormatStyle.MEDIUM).withZone(ZoneId.systemDefault()).format(it)}." }
                val days = pass.account?.daysLeft
                if (days != null && days <= 7) HealthCheck(id, title, "key", HealthCheck.Level.WARNING, detail,
                    "Renew the plan, or streams stop when it ends.", link.service.accountPage?.let { HealthCheck.Fix.Link(it) }, "Renew")
                else HealthCheck(id, title, "key", HealthCheck.Level.OK, detail)
            },
            onFailure = { error ->
                HealthCheck(id, title, "key", HealthCheck.Level.PROBLEM, error.readable(),
                    "Check the API key in Settings. If it is right, the service may be down or your plan may have ended.",
                    link.service.keyPage?.let { HealthCheck.Fix.Link(it) } ?: HealthCheck.Fix.SettingsHome,
                    if (link.service.keyPage == null) "Settings" else "Get Key")
            },
        )
    }

    private suspend fun reachCheck(id: String, title: String, icon: String, url: String, service: String): HealthCheck {
        val failure = reach(url) ?: return HealthCheck(id, title, icon, HealthCheck.Level.OK, "$service is answering.")
        return HealthCheck(id, title, icon, HealthCheck.Level.PROBLEM, "$service didn't answer: $failure",
            "Check your internet connection. If it works elsewhere, $service may be down for a while.")
    }

    private suspend fun addonCheck(addon: StreamAddon): HealthCheck {
        val started = System.currentTimeMillis()
        val failure = reach("${addon.base}/manifest.json")
        val id = "addon:${addon.id}"
        if (failure == null) {
            val ms = System.currentTimeMillis() - started
            return HealthCheck(id, addon.name, "addon", HealthCheck.Level.OK,
                "Answering at ${hostOf(addon.base).ifEmpty { "its address" }} in $ms ms." + if (addon.base.startsWith("http://")) " Its address isn't encrypted." else "")
        }
        return HealthCheck(id, addon.name, "addon", HealthCheck.Level.WARNING, "Didn't answer: ${Redact.text(failure)}",
            "Turn it off under Stremio Addons, or install it again from its configure page.", HealthCheck.Fix.Settings("addons"), "Addons")
    }

    private fun trackerCheck(store: TrackerStore): HealthCheck {
        val key = store.tracker.key
        val title = store.tracker.title
        store.syncError?.let { return HealthCheck(key, title, "sync", HealthCheck.Level.WARNING, it,
            "Sync again, or connect $title again if the sign-in ended.", HealthCheck.Fix.Settings(key), title) }
        store.token?.takeIf { it.refreshToken == null && it.expiresWithin(14) }?.let { token ->
            val day = java.time.format.DateTimeFormatter.ofLocalizedDate(java.time.format.FormatStyle.MEDIUM).withZone(java.time.ZoneId.systemDefault())
            return HealthCheck(key, title, "sync", HealthCheck.Level.WARNING, "The sign-in ends ${day.format(token.expiresAt)}.",
                "Connect $title again to keep syncing.", HealthCheck.Fix.Settings(key), title)
        }
        val time = java.time.format.DateTimeFormatter.ofLocalizedTime(java.time.format.FormatStyle.SHORT).withZone(java.time.ZoneId.systemDefault())
        val whenText = store.lastSync?.let { "Last synced ${time.format(it)}." } ?: "Connected."
        return HealthCheck(key, title, "sync", HealthCheck.Level.OK, whenText)
    }

    private fun traktCheck(trakt: TraktStore): HealthCheck {
        if (!trakt.isConnected) return HealthCheck("trakt", "Trakt", "sync", HealthCheck.Level.NOT_SET, "Not connected.",
            "Connect Trakt to keep My List and resume points in step across apps.", HealthCheck.Fix.Settings("trakt"), "Connect")
        trakt.syncError?.let { return HealthCheck("trakt", "Trakt", "sync", HealthCheck.Level.WARNING, it,
            "Sync again, or connect Trakt again if the sign-in expired.", HealthCheck.Fix.Settings("trakt"), "Trakt") }
        val time = DateTimeFormatter.ofLocalizedTime(FormatStyle.SHORT).withZone(ZoneId.systemDefault())
        val whenText = trakt.lastSync?.let { "Last synced ${time.format(it)}." } ?: "Connected."
        return HealthCheck("trakt", "Trakt", "sync", HealthCheck.Level.OK, whenText)
    }

    private fun downloadsCheck(downloads: DownloadStore): HealthCheck {
        val failed = downloads.problems.size
        if (failed > 0) return HealthCheck("downloads", "Offline copies", "download", HealthCheck.Level.WARNING,
            if (failed == 1) "1 download failed." else "$failed downloads failed.",
            "Retry them in Downloads; a fresh link is fetched if the old one expired.", HealthCheck.Fix.Downloads, "Downloads")
        val parts = mutableListOf("${downloads.finished.size} saved")
        if (downloads.active.isNotEmpty()) parts += "${downloads.active.size} downloading"
        if (downloads.paused.isNotEmpty()) parts += "${downloads.paused.size} paused"
        return HealthCheck("downloads", "Offline copies", "download", HealthCheck.Level.OK, parts.joinToString(", ") + ".",
            fix = HealthCheck.Fix.Downloads, fixTitle = "Downloads")
    }

    private fun storageCheck(downloads: DownloadStore): HealthCheck {
        val used = formatBytes(downloads.usedBytes)
        val free = downloads.freeBytes ?: return HealthCheck("storage", "Storage", "storage", HealthCheck.Level.OK, "$used used by downloads.")
        if (free < 3L shl 30) return HealthCheck("storage", "Storage", "storage", HealthCheck.Level.WARNING,
            "Only ${formatBytes(free)} free on this device.",
            "Delete downloads you have watched, or free space in Android Settings, before saving more.", HealthCheck.Fix.Downloads, "Downloads")
        return HealthCheck("storage", "Storage", "storage", HealthCheck.Level.OK, "${formatBytes(free)} free; downloads use $used.")
    }

    private fun historyCheck(memory: SourceMemory): HealthCheck {
        val files = memory.records.keys.count { it.startsWith("file:") }
        val checked = memory.verified.size
        val detail = if (files == 0) "Nothing learned yet. Picks improve as you play."
        else "Learned from $files release${if (files == 1) "" else "s"}" + if (checked > 0) ", $checked checked for format." else "."
        return HealthCheck("memory", "Source ranking", "ranking", HealthCheck.Level.OK, detail)
    }

    companion object {
        /** null when the address answered, otherwise why not. */
        suspend fun reach(address: String): String? = try {
            withTimeout(15_000) {
                val request = Request.Builder().url(HTTP.parse(address)).cacheControl(CacheControl.FORCE_NETWORK).build()
                val status = kotlinx.coroutines.withContext(kotlinx.coroutines.Dispatchers.IO) { HTTP.client.newCall(request).await().use { it.code } }
                if (status in 200..399) null else "HTTP $status"
            }
        } catch (e: kotlinx.coroutines.TimeoutCancellationException) {
            "no answer in 15 seconds"
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            e.readable()
        }

        /** The label for an excluded-quality name, as Settings shows it. */
        fun qualityLabel(raw: String) = mapOf("4k" to "4K", "scr" to "Screener", "cam" to "Cam", "unknown" to "Unknown",
            "dolbyvision" to "Dolby Vision", "hdrall" to "HDR", "threed" to "3D")[raw] ?: raw
    }
}
