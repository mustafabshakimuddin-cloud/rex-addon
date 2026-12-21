package community.reel.app.ui

import android.net.Uri
import android.provider.OpenableColumns
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.background
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ExperimentalLayoutApi
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.rounded.Code
import androidx.compose.material.icons.rounded.Delete
import androidx.compose.material.icons.rounded.Extension
import androidx.compose.material.icons.rounded.LockOpen
import androidx.compose.material.icons.rounded.Settings
import androidx.compose.material.icons.rounded.Warning
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.SegmentedButton
import androidx.compose.material3.SegmentedButtonDefaults
import androidx.compose.material3.SingleChoiceSegmentedButtonRow
import androidx.compose.material3.Switch
import androidx.compose.material3.SwitchDefaults
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import coil3.compose.AsyncImage
import community.reel.core.AppConfig
import community.reel.core.AppSettings
import community.reel.core.ExtensionActivity
import community.reel.core.ExtensionException
import community.reel.core.ExtensionHost
import community.reel.core.ExtensionInstaller
import community.reel.core.ExtensionManifest
import community.reel.core.ExtensionOption
import community.reel.core.ExtensionRepository
import community.reel.core.ExtensionStore
import community.reel.core.ExtensionValue
import community.reel.core.SourceExtension
import community.reel.core.now
import community.reel.core.readable
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

/**
 * Source extensions: small scripts from lists the user imports that find torrents for an anime
 * episode or film. Reel has none built in, never downloads torrents itself, and only shows their
 * results when a debrid service can fetch them.
 */
@Composable
fun ExtensionsScreen() {
    val settings = Env.stores.settings.observe()
    val activity = ExtensionActivity.observe()
    val scope = rememberCoroutineScope()
    var showLists by remember { mutableStateOf(false) }
    var address by remember { mutableStateOf("") }
    var importing by remember { mutableStateOf(false) }
    var updating by remember { mutableStateOf(false) }
    var error by remember { mutableStateOf<String?>(null) }
    var note by remember { mutableStateOf<String?>(null) }
    var testing by remember { mutableStateOf(setOf<String>()) }
    var codeShown by remember { mutableStateOf<SourceExtension?>(null) }
    var settingsShown by remember { mutableStateOf<String?>(null) }
    val context = LocalContext.current

    fun remove(ids: Collection<String>) {
        settings.sourceExtensions = settings.sourceExtensions.filter { it.id !in ids }
        ids.forEach { ExtensionStore.remove(it); ExtensionActivity.forget(it) }
    }

    /** Puts a new or newer extension in the list, keeping whether it was on and its settings. */
    fun add(current: MutableList<SourceExtension>, fresh: SourceExtension) {
        val index = current.indexOfFirst { it.id == fresh.id }
        if (index >= 0) {
            val old = current[index]
            current[index] = fresh.copy(enabled = old.enabled, settings = old.settings.filterKeys { key -> fresh.options.any { it.key == key } })
        } else {
            current += fresh
        }
        ExtensionActivity.forget(fresh.id)
    }

    fun importFile(uri: Uri) {
        importing = true
        error = null
        note = null
        scope.launch {
            try {
                val fresh = withContext(Dispatchers.IO) {
                    val name = context.contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use { cursor ->
                        if (cursor.moveToFirst()) cursor.getString(0) else null
                    } ?: uri.lastPathSegment?.substringAfterLast('/') ?: "extension.js"
                    val data = context.contentResolver.openInputStream(uri)?.use { stream ->
                        val out = java.io.ByteArrayOutputStream()
                        val buffer = ByteArray(64 * 1024)
                        while (true) {
                            val read = stream.read(buffer)
                            if (read < 0) break
                            out.write(buffer, 0, read)
                            if (out.size() > ExtensionManifest.MAX_CODE_BYTES) throw ExtensionException.CodeTooLarge()
                        }
                        out.toByteArray()
                    } ?: throw ExtensionException.NotAScript()
                    ExtensionInstaller.importFile(data, name)
                }
                val current = settings.sourceExtensions.toMutableList()
                val replacing = current.any { it.id == fresh.id }
                add(current, fresh)
                settings.sourceExtensions = current
                note = if (replacing) "Replaced %s with the new file.".tr(fresh.name) else "Added %s.".tr(fresh.name)
                showLists = false
            } catch (e: Exception) {
                error = e.readable()
            } finally {
                importing = false
            }
        }
    }

    val filePicker = rememberLauncherForActivityResult(ActivityResultContracts.OpenDocument()) { uri -> if (uri != null) importFile(uri) }

    fun importList() {
        val text = address
        importing = true
        error = null
        note = null
        scope.launch {
            try {
                val found = ExtensionInstaller.install(text)
                val list = found.firstOrNull()?.source ?: ExtensionManifest.address(text)
                val current = settings.sourceExtensions.toMutableList()
                for (fresh in found) add(current, fresh)
                settings.sourceExtensions = current
                val lists = settings.extensionRepositories
                settings.extensionRepositories = if (lists.any { it.url == list }) lists.map { if (it.url == list) it.copy(lastChecked = now()) else it }
                    else lists + ExtensionRepository(list, lastChecked = now())
                address = ""
                note = if (found.size == 1) "Added 1 extension.".tr() else "Added %d extensions.".tr(found.size)
                showLists = false
            } catch (e: Exception) {
                error = e.readable()
            } finally {
                importing = false
            }
        }
    }

    fun checkForUpdates() {
        updating = true
        error = null
        note = null
        val current = settings.sourceExtensions
        scope.launch {
            try {
                val result = ExtensionInstaller.update(current)
                val fresh = result.extensions.associateBy { it.id }
                settings.sourceExtensions = settings.sourceExtensions.map { item -> fresh[item.id]?.takeIf { it != item }?.copy(enabled = item.enabled) ?: item }
                settings.extensionRepositories = settings.extensionRepositories.map { it.copy(lastChecked = now()) }
                when {
                    result.updated == 0 && result.failed == 0 -> note = "Everything is up to date.".tr()
                    result.failed == 0 -> note = if (result.updated == 1) "Updated 1 extension.".tr() else "Updated %d extensions.".tr(result.updated)
                    else -> error = "Updated %d; %d couldn't be checked. Their lists may be down.".tr(result.updated, result.failed)
                }
            } finally {
                updating = false
            }
        }
    }

    fun test(item: SourceExtension) {
        testing = testing + item.id
        scope.launch {
            runCatching { ExtensionHost.shared.test(item) }
            testing = testing - item.id
        }
    }

    FormPage("Source Extensions") {
        SingleChoiceSegmentedButtonRow(Modifier.padding(horizontal = 16.dp, vertical = 4.dp).widthIn(max = 360.dp).fillMaxWidth()) {
            listOf(false to "Extensions", true to "Repositories").forEachIndexed { index, (value, title) ->
                SegmentedButton(showLists == value, { showLists = value }, SegmentedButtonDefaults.itemShape(index, 2)) { Text(title.tr()) }
            }
        }

        if (settings.fetchAccounts.isEmpty()) FormSection {
            ExtensionWarning("Extensions only find torrents, and %s never downloads torrents itself. Add a debrid service that can fetch releases, and their results appear with your other sources.".tr(AppConfig.NAME))
        }

        FormSection("Import", "Paste the address of an extension list, which ends in manifest.json, or import an extension's script (.js) from a file on this device. %s has none built in. Extensions run locked down: they can make web requests and nothing else, and never see your debrid keys. They only find torrents; your debrid service fetches and plays them.".tr(AppConfig.NAME)) {
            TextRow(address, { address = it }, "https://…/manifest.json", keyboard = KeyboardType.Uri)
            FormRow("Import Extensions", titleColor = Theme.accent, onClick = if (address.isBlank() || importing) null else ({ importList() })) {
                if (importing) CircularProgressIndicator(Modifier.size(20.dp), strokeWidth = 2.dp, color = Theme.accent)
            }
            FormDivider()
            FormRow("Import from File…", titleColor = Theme.accent, onClick = if (importing) null else ({
                filePicker.launch(arrayOf("application/javascript", "text/javascript", "application/x-javascript", "text/plain", "application/octet-stream", "*/*"))
            }))
            error?.let { ExtensionWarning(it) }
            note?.let { Text(it, color = Theme.secondaryText, fontSize = 13.sp, modifier = Modifier.padding(16.dp)) }
        }

        if (!showLists) {
            FormSection("Installed") {
                if (settings.sourceExtensions.isEmpty()) Text("None yet. Import a list above.".tr(), color = Theme.secondaryText, modifier = Modifier.padding(16.dp))
                settings.sourceExtensions.forEachIndexed { index, item ->
                    if (index > 0) FormDivider()
                    ExtensionRow(item, activity.outcomes[item.id], item.id in testing,
                        onCode = { codeShown = item },
                        onSettings = if (item.options.isEmpty()) null else ({ settingsShown = item.id }),
                        onCheck = { test(item) },
                        onRemove = { remove(listOf(item.id)) },
                        onToggle = { on -> settings.sourceExtensions = settings.sourceExtensions.map { if (it.id == item.id) it.copy(enabled = on) else it } })
                }
            }
        } else {
            FormSection("Lists", "Removing a list removes the extensions it added.") {
                if (settings.extensionRepositories.isEmpty()) Text("None yet. Import a list above.".tr(), color = Theme.secondaryText, modifier = Modifier.padding(16.dp))
                settings.extensionRepositories.forEachIndexed { index, repository ->
                    if (index > 0) FormDivider()
                    val count = settings.sourceExtensions.count { it.source == repository.url }
                    Row(Modifier.padding(horizontal = 16.dp, vertical = 10.dp), verticalAlignment = Alignment.CenterVertically) {
                        Column(Modifier.weight(1f)) {
                            Text(community.reel.core.hostOf(repository.url).ifEmpty { repository.url })
                            Text(repository.url, fontSize = 11.sp, color = Theme.secondaryText, maxLines = 2)
                            val checked = repository.lastChecked?.let { " · " + "checked %s".tr(shortTime(it)) } ?: ""
                            Text((if (count == 1) "1 extension".tr() else "%d extensions".tr(count)) + checked, fontSize = 11.sp, color = Theme.secondaryText)
                            if (repository.url.startsWith("http://")) Row(verticalAlignment = Alignment.CenterVertically) {
                                Icon(Icons.Rounded.LockOpen, null, Modifier.size(13.dp), tint = Theme.warning); Spacer(Modifier.width(4.dp))
                                Text("Not encrypted: what it sends can be changed on the way.".tr(), fontSize = 11.sp, color = Theme.warning)
                            }
                        }
                        IconButton({
                            settings.extensionRepositories = settings.extensionRepositories.filter { it.url != repository.url }
                            remove(settings.sourceExtensions.filter { it.source == repository.url }.map { it.id })
                        }) { Icon(Icons.Rounded.Delete, "Remove".tr(), tint = Theme.problem) }
                    }
                }
            }
        }

        FormSection(footer = "Downloads newer versions of your extensions from their lists. Each keeps whether it's on and its settings. One imported from a file changes only when you import its file again.") {
            FormRow("Check for Updates", titleColor = Theme.accent, onClick = if (updating || settings.sourceExtensions.isEmpty()) null else ({ checkForUpdates() })) {
                if (updating) CircularProgressIndicator(Modifier.size(20.dp), strokeWidth = 2.dp, color = Theme.accent)
            }
        }
    }

    codeShown?.let { item -> ExtensionCodeDialog(item) { codeShown = null } }
    settingsShown?.let { id -> ExtensionSettingsDialog(settings, id) { settingsShown = null } }
}

@Composable
private fun ExtensionWarning(text: String) {
    Row(Modifier.padding(16.dp)) { Icon(Icons.Rounded.Warning, null, tint = Theme.warning); Spacer(Modifier.width(6.dp)); Text(text, color = Theme.warning, fontSize = 13.sp) }
}

/** One extension: its icon, name, version, what it offers and how its last search went. */
@OptIn(ExperimentalLayoutApi::class)
@Composable
private fun ExtensionRow(
    item: SourceExtension, outcome: ExtensionActivity.Outcome?, testing: Boolean,
    onCode: () -> Unit, onSettings: (() -> Unit)?, onCheck: () -> Unit, onRemove: () -> Unit, onToggle: (Boolean) -> Unit,
) {
    var menu by remember { mutableStateOf(false) }
    Row(Modifier.padding(horizontal = 16.dp, vertical = 10.dp), verticalAlignment = Alignment.Top) {
        Box(Modifier.size(40.dp).clip(RoundedCornerShape(9.dp)).background(Theme.surfaceStrong), contentAlignment = Alignment.Center) {
            Icon(Icons.Rounded.Extension, null, tint = Theme.secondaryText)
            item.icon?.let { AsyncImage(model = it, contentDescription = null, modifier = Modifier.size(40.dp)) }
        }
        Spacer(Modifier.width(12.dp))
        Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(4.dp)) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                Text(item.name, fontWeight = FontWeight.SemiBold)
                Spacer(Modifier.width(6.dp))
                if (testing) CircularProgressIndicator(Modifier.size(10.dp), strokeWidth = 1.5.dp, color = Theme.secondaryText)
                else Box(Modifier.size(8.dp).clip(CircleShape).background(when {
                    outcome == null -> Theme.secondaryText.copy(alpha = 0.4f)
                    outcome.working -> Theme.cached
                    else -> Theme.problem
                }))
            }
            Text(if (item.isFromFile) "From a file".tr() else "%s · v%s".format(item.id, item.version), fontSize = 12.sp, color = Theme.secondaryText)
            FlowRow(horizontalArrangement = Arrangement.spacedBy(6.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
                ExtensionTag("Torrent".tr(), Theme.accent)
                item.accuracy?.let { accuracy ->
                    val label = when (accuracy) { "high" -> "High accuracy"; "low" -> "Low accuracy"; else -> "Medium accuracy" }
                    ExtensionTag(label.tr(), when (accuracy) { "high" -> Theme.cached; "low" -> Theme.warning; else -> Theme.secondaryText })
                }
                if (item.deprecated) ExtensionTag("Deprecated".tr(), Theme.problem)
                when (item.media) { "sub" -> "Sub"; "dub" -> "Dub"; "both" -> "Sub & Dub"; else -> null }?.let { ExtensionTag(it.tr(), Theme.secondaryText) }
                if (item.languageFlags.isNotEmpty()) Text(item.languageFlags, fontSize = 12.sp)
            }
            item.summary?.takeIf { it.isNotBlank() }?.let { Text(it, fontSize = 11.sp, color = Theme.secondaryText, maxLines = 2) }
            if (outcome != null && !outcome.working) outcome.message?.let { Text(it, fontSize = 11.sp, color = Theme.problem, maxLines = 2) }
        }
        IconButton(onCode) { Icon(Icons.Rounded.Code, "View Code".tr()) }
        Box {
            IconButton({ menu = true }) { Icon(Icons.Rounded.Settings, "Settings".tr()) }
            DropdownMenu(menu, { menu = false }) {
                onSettings?.let { DropdownMenuItem({ Text("Settings".tr()) }, { menu = false; it() }) }
                DropdownMenuItem({ Text("Check".tr()) }, { menu = false; onCheck() })
                DropdownMenuItem({ Text("Remove".tr(), color = Theme.problem) }, { menu = false; onRemove() })
            }
        }
        Switch(item.enabled, onToggle, colors = SwitchDefaults.colors(checkedTrackColor = Theme.accent))
    }
}

@Composable
private fun ExtensionTag(text: String, tint: Color) {
    Text(text, fontSize = 11.sp, color = tint, fontWeight = FontWeight.Medium,
        modifier = Modifier.clip(RoundedCornerShape(5.dp)).background(tint.copy(alpha = 0.15f)).padding(horizontal = 6.dp, vertical = 2.dp))
}

/** How much of a script the code view shows. */
private const val SHOWN_CODE_LIMIT = 200_000

/** The extension's script as it is on this device, to read. */
@Composable
private fun ExtensionCodeDialog(item: SourceExtension, onDismiss: () -> Unit) {
    var code by remember(item.id) { mutableStateOf<String?>(null) }
    LaunchedEffect(item.id) {
        code = withContext(Dispatchers.IO) {
            // As on iPhone: a very long script is cut for showing, or the dialog stalls drawing it.
            runCatching { ExtensionStore.code(item.id) }.map { text ->
                if (text.length <= SHOWN_CODE_LIMIT) text
                else text.take(SHOWN_CODE_LIMIT) + "\n\n… " + "(%d more characters)".tr(text.length - SHOWN_CODE_LIMIT)
            }.getOrElse { it.readable() }
        }
    }
    AlertDialog(onDismissRequest = onDismiss, title = { Text(item.name) },
        text = {
            Column(Modifier.heightIn(max = 480.dp).verticalScroll(rememberScrollState())) {
                Text(item.code, fontSize = 11.sp, color = Theme.secondaryText)
                Spacer(Modifier.size(8.dp))
                code?.let {
                    Box(Modifier.horizontalScroll(rememberScrollState())) { Text(it, fontFamily = FontFamily.Monospace, fontSize = 11.sp) }
                } ?: CircularProgressIndicator(Modifier.size(20.dp), strokeWidth = 2.dp, color = Theme.accent)
            }
        },
        confirmButton = { TextButton(onDismiss) { Text("Done".tr()) } })
}

/** The options the extension's list declares; they go to the extension with each search. */
@Composable
private fun ExtensionSettingsDialog(settings: AppSettings, id: String, onDismiss: () -> Unit) {
    val item = settings.sourceExtensions.firstOrNull { it.id == id } ?: return onDismiss()
    fun write(key: String, value: ExtensionValue) {
        settings.sourceExtensions = settings.sourceExtensions.map { if (it.id == id) it.copy(settings = it.settings + (key to value)) else it }
    }
    // Moves on with Reset to Defaults, so the text fields show the defaults again.
    var resets by remember(id) { mutableIntStateOf(0) }
    AlertDialog(onDismissRequest = onDismiss, title = { Text(item.name) },
        text = {
            Column(Modifier.heightIn(max = 480.dp).verticalScroll(rememberScrollState()), verticalArrangement = Arrangement.spacedBy(10.dp)) {
                Text("These go to the extension with each search.".tr(), fontSize = 12.sp, color = Theme.secondaryText)
                androidx.compose.runtime.key(resets) {
                    item.options.forEach { option -> OptionField(option, item.effectiveSettings[option.key]) { write(option.key, it) } }
                }
            }
        },
        dismissButton = { TextButton({
            settings.sourceExtensions = settings.sourceExtensions.map { if (it.id == id) it.copy(settings = emptyMap()) else it }
            resets++
        }) { Text("Reset to Defaults".tr(), color = Theme.problem) } },
        confirmButton = { TextButton(onDismiss) { Text("Done".tr()) } })
}

@Composable
private fun OptionField(option: ExtensionOption, value: ExtensionValue?, onChange: (ExtensionValue) -> Unit) {
    when (option.kind) {
        ExtensionOption.Kind.BOOLEAN -> Row(verticalAlignment = Alignment.CenterVertically) {
            Text(option.label, Modifier.weight(1f))
            Switch((value as? ExtensionValue.Flag)?.value ?: false, { onChange(ExtensionValue.Flag(it)) }, colors = SwitchDefaults.colors(checkedTrackColor = Theme.accent))
        }
        ExtensionOption.Kind.SELECT -> {
            var open by remember { mutableStateOf(false) }
            Box {
                Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                    Text(option.label, Modifier.weight(1f))
                    TextButton({ open = true }) { Text(value?.text?.ifEmpty { null } ?: "—") }
                }
                DropdownMenu(open, { open = false }) {
                    option.choices.forEach { choice -> DropdownMenuItem({ Text(choice) }, { open = false; onChange(ExtensionValue.Text(choice)) }) }
                }
            }
        }
        ExtensionOption.Kind.NUMBER -> {
            var text by remember(option.key) { mutableStateOf(value?.text ?: "") }
            OutlinedTextField(text, { new -> text = new; new.toDoubleOrNull()?.let { onChange(ExtensionValue.Number(it)) } },
                label = { Text(option.label) }, singleLine = true, modifier = Modifier.fillMaxWidth(),
                keyboardOptions = androidx.compose.foundation.text.KeyboardOptions(keyboardType = KeyboardType.Decimal))
        }
        ExtensionOption.Kind.STRING -> {
            var text by remember(option.key) { mutableStateOf(value?.text ?: "") }
            OutlinedTextField(text, { new -> text = new; onChange(ExtensionValue.Text(new)) },
                label = { Text(option.label) }, singleLine = true, modifier = Modifier.fillMaxWidth())
        }
    }
}
