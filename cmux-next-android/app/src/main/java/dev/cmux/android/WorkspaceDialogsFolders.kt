package dev.cmux.android

import android.content.SharedPreferences
import android.text.format.Formatter
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material.icons.filled.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.KeyboardCapitalization
import androidx.compose.ui.text.rememberTextMeasurer
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive
import uniffi.cmux_mobile_link_ffi.retryDelayMs
import java.text.DateFormat
import java.text.Normalizer
import java.util.Locale
import java.util.Date
import kotlin.math.roundToLong
import kotlin.random.Random

private val transientFolderFailures = setOf("offline", "timeout", "error", "protocol")

/** The one DEBUG first-use scene shows iOS's consent note. */
internal fun workspaceDemoFolderFirstUse(demo: Boolean, scene: String): Boolean =
    demo && scene == "workspace-new-folders"

/** Post-consent DEBUG scenes force consent so their captures begin in the requested
 * loaded/loading/error state, independent of persisted demo preferences. */
internal fun workspaceDemoFolderConsent(demo: Boolean, scene: String): Boolean =
    demo && scene.startsWith("workspace-new-folders-") && scene != "workspace-new-folders-older"

internal fun workspaceFolderPath(text: String): String? {
    val trimmed = text.trim()
    if (trimmed.isEmpty()) return null
    return trimmed.trimEnd('/').ifEmpty { "/" }
}

internal fun workspaceFolderRefusal(path: String, mac: String): String? {
    if (path != "~" && !path.startsWith("~/") && !path.startsWith("/")) {
        return "Type the folder’s full path on $mac, starting with / or ~/."
    }
    return try {
        // Validate with the same guard that the daemon uses when creating the terminal.
        workspaceDirectoryLine(path)
        null
    } catch (_: LiveError) {
        "This path can’t be entered from your phone. Open it in cmux on $mac."
    }
}

internal fun workspaceFolderLabel(path: String, home: String): String = when {
    home.isEmpty() -> path
    path == home -> "~"
    path.startsWith("$home/") -> "~" + path.removePrefix(home)
    else -> path
}

private val folderAccentMarks = Regex("\\p{M}+")
private fun String.foldedFolderName() =
    Normalizer.normalize(this, Normalizer.Form.NFD).replace(folderAccentMarks, "").lowercase(Locale.ROOT)

/** Search only the visible names. Keep the original entries, including their locks and exact paths. */
internal class WorkspaceFolderSearch(entries: List<WorkspaceFolderEntry>, showHidden: Boolean) {
    private val visible = if (showHidden) entries else entries.filterNot { it.hidden }
    private val names by lazy { visible.map { it.name.foldedFolderName() } }
    val emptyFolder get() = visible.isEmpty()

    fun matching(query: String): List<WorkspaceFolderEntry> {
        val term = query.trim().foldedFolderName()
        if (term.isEmpty()) return visible
        return visible.filterIndexed { index, _ -> term in names[index] }
    }
}

@Composable
internal fun WorkspaceFolderDialog(
    mac: WsMac,
    browse: Boolean,
    back: () -> Unit,
    open: (String) -> Unit,
    folders: suspend (String, Boolean, Boolean) -> WorkspaceFolderListing,
    openAgent: ((String) -> Unit)? = null,
    demoConsent: Boolean = false,
    demoFirstUse: Boolean = false,
) {
    if (!browse) {
        WorkspacePathEntry(mac.name, false, back, open)
        return
    }
    val prefs = LocalPrefs.current
    val accessKey = "folderAccess.${mac.id}"
    var demoConsentAnswered by rememberSaveable(mac.id, browse, demoConsent, demoFirstUse) {
        mutableStateOf(demoConsent)
    }
    fun access() = when {
        demoConsent -> "allow"
        demoFirstUse && !demoConsentAnswered -> "askFirst"
        else -> settingsFolderMode(mac.id, prefs.getString(accessKey, null), prefs.getBoolean("folderAllowAll", true), prefs.contains("folderAllowAll"))
    }
    var mode by remember(prefs, accessKey, demoConsent) { mutableStateOf(access()) }
    DisposableEffect(prefs, accessKey) {
        val listener = SharedPreferences.OnSharedPreferenceChangeListener { _, changed ->
            if (changed == null || changed == accessKey || changed == "folderAllowAll") mode = access()
        }
        prefs.registerOnSharedPreferenceChangeListener(listener)
        onDispose { prefs.unregisterOnSharedPreferenceChangeListener(listener) }
    }
    when (mode) {
        "askFirst" -> AlertDialog(
            onDismissRequest = back,
            title = { Text("“cmux” Can See Folders on “${mac.name}”") },
            text = { Text("Browse the folders cmux can open on ${mac.name} and start a workspace in any of them. You can change this in Settings > Folders on Macs.") },
            confirmButton = {
                TextButton({
                    if (access() == "askFirst") prefs.edit().putString(accessKey, "allow").apply()
                    demoConsentAnswered = true
                    mode = access()
                }, Modifier.testTag("folders.ask.ok")) { Text("OK") }
            },
        )
        "allow" -> key(mac.id) {
            WorkspaceBrowseSheet(mac, back, open, folders, openAgent)
        }
        else -> AlertDialog(
            onDismissRequest = back,
            title = { Text("Folder Browsing Is Off") },
            text = { Text("Allow folder access in Settings > Folders on Macs.") },
            confirmButton = { TextButton(back) { Text("OK") } },
        )
    }
}

@Composable
private fun WorkspacePathEntry(
    mac: String,
    browsing: Boolean,
    back: () -> Unit,
    submit: (String) -> Unit,
) {
    val focus = remember { FocusRequester() }
    var text by rememberSaveable { mutableStateOf("") }
    var refusal by rememberSaveable { mutableStateOf<String?>(null) }
    val path = workspaceFolderPath(text)
    fun confirm() {
        if (path == null) return
        refusal = workspaceFolderRefusal(path, mac)
        if (refusal == null) submit(path)
    }
    AlertDialog(
        onDismissRequest = back,
        title = { Text(if (browsing) "Go to Folder" else "Open Folder") },
        text = {
            Column(Modifier.verticalScroll(rememberScrollState()), verticalArrangement = Arrangement.spacedBy(12.dp)) {
                Text(if (browsing) "A folder on $mac, starting with / or ~/."
                     else "The new workspace’s terminal opens in this folder on $mac.")
                OutlinedTextField(
                    value = text,
                    onValueChange = { text = it; refusal = null },
                    modifier = Modifier.fillMaxWidth().focusRequester(focus)
                        .testTag(if (browsing) "folders.goTo.path" else "workspaces.openFolder.path"),
                    placeholder = { Text("~/code/project") },
                    singleLine = true,
                    isError = refusal != null,
                    keyboardOptions = KeyboardOptions(
                        capitalization = KeyboardCapitalization.None, autoCorrectEnabled = false, imeAction = ImeAction.Go,
                    ),
                    keyboardActions = KeyboardActions(onGo = { confirm() }),
                )
                refusal?.let { Text(it, color = MaterialTheme.colorScheme.error) }
                LaunchedEffect(Unit) { focus.requestFocus() }
            }
        },
        confirmButton = {
            TextButton(::confirm, enabled = path != null) { Text(if (browsing) "Go" else "Open") }
        },
        dismissButton = { TextButton(back) { Text(stringResource(R.string.ios_settings_mobile_signout_confirm_cancel)) } },
    )
}

@Composable
private fun WorkspaceBrowseSheet(
    mac: WsMac,
    back: () -> Unit,
    open: (String) -> Unit,
    folders: suspend (String, Boolean, Boolean) -> WorkspaceFolderListing,
    openAgent: ((String) -> Unit)?,
) {
    var stack by rememberSaveable { mutableStateOf(listOf("~")) }
    val path = stack.last()
    var query by rememberSaveable(path) { mutableStateOf("") }
    var showHidden by rememberSaveable { mutableStateOf(false) }
    var typing by rememberSaveable { mutableStateOf(false) }
    var menu by remember { mutableStateOf(false) }
    val read by rememberUpdatedState(folders)
    var listing by remember(path) { mutableStateOf<WorkspaceFolderListing?>(null) }
    var failure by remember(path) { mutableStateOf<WorkspaceFolderError?>(null) }
    var prolonged by remember(path) { mutableStateOf(false) }
    fun go(to: String) {
        if (to != path) stack = stack + to
    }
    fun up() {
        if (stack.size > 1) stack = stack.dropLast(1) else back()
    }
    val transient = failure?.let { it.code in transientFolderFailures } == true
    LaunchedEffect(path, transient) {
        prolonged = false
        if (transient) {
            delay(10_000)
            prolonged = true
        }
    }
    LaunchedEffect(path, showHidden) {
        var attempt = 0u
        while (true) {
            val problem = try {
                val result = read(path, showHidden, stack.size == 1)
                coroutineContext.ensureActive()
                listing = result
                failure = null
                break
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (error: WorkspaceFolderError) {
                error
            } catch (_: Exception) {
                WorkspaceFolderError("protocol")
            }
            failure = problem
            if (problem.code !in transientFolderFailures) listing = null
            val wait = if (attempt == 0u) 1_000L else retryDelayMs(attempt).toLong()
            attempt++
            delay((wait * Random.nextDouble(0.8, 1.2)).roundToLong())
        }
    }
    val loaded = listing
    val current = loaded?.path ?: path
    val title = when {
        current == "~" || current == loaded?.home -> "Home"
        current == "/" -> mac.name
        else -> current.substringAfterLast('/')
    }
    Dialog(
        onDismissRequest = ::up,
        properties = DialogProperties(usePlatformDefaultWidth = false),
    ) {
        Surface(
            Modifier.widthIn(max = 620.dp).fillMaxWidth().fillMaxHeight(.93f).testTag("folders.sheet"),
            color = MaterialTheme.colorScheme.background, shape = RoundedCornerShape(24.dp),
        ) {
            Column(Modifier.fillMaxSize().padding(horizontal = 16.dp, vertical = 10.dp)) {
                Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                    if (stack.size > 1) {
                        IconButton(::up) { Icon(Icons.AutoMirrored.Filled.ArrowBack, "Back") }
                    } else {
                        TextButton(back, Modifier.testTag("folders.cancel")) { Text(stringResource(R.string.ios_settings_mobile_signout_confirm_cancel)) }
                    }
                    Text(title, Modifier.weight(1f), fontWeight = FontWeight.SemiBold, fontSize = 17.sp,
                        textAlign = TextAlign.Center, maxLines = 1, overflow = TextOverflow.Ellipsis)
                    Box {
                        IconButton({ menu = true }, Modifier.testTag("folders.more")) {
                            Icon(Icons.Default.MoreHoriz, stringResource(R.string.ios_chief_mobile_chief_menu_more))
                        }
                        DropdownMenu(expanded = menu, onDismissRequest = { menu = false }) {
                            DropdownMenuItem(
                                text = { Text("Go to Folder…") },
                                onClick = { menu = false; typing = true },
                                modifier = Modifier.testTag("folders.goTo"),
                            )
                            DropdownMenuItem(
                                text = { Text("Show Hidden Items") },
                                onClick = { showHidden = !showHidden; menu = false },
                                trailingIcon = { Checkbox(showHidden, onCheckedChange = null) },
                                modifier = Modifier.testTag("folders.showHidden"),
                            )
                        }
                    }
                }
                key(path) {
                    val focus = LocalFocusManager.current
                    OutlinedTextField(
                        value = query, onValueChange = { query = it }, singleLine = true,
                        modifier = Modifier.fillMaxWidth().testTag("folders.search"),
                        placeholder = { Text("Search $title", maxLines = 1, overflow = TextOverflow.Ellipsis) },
                        leadingIcon = { Icon(Icons.Default.Search, null) },
                        trailingIcon = {
                            if (query.isNotEmpty()) {
                                IconButton({ query = "" }, Modifier.testTag("folders.search.clear")) {
                                    Icon(Icons.Default.Close, "Clear search")
                                }
                            }
                        },
                        keyboardOptions = KeyboardOptions(autoCorrectEnabled = false, imeAction = ImeAction.Search),
                        keyboardActions = KeyboardActions(onSearch = { focus.clearFocus() }),
                    )
                }
                Box(Modifier.weight(1f).fillMaxWidth(), contentAlignment = Alignment.Center) {
                    val error = failure
                    when {
                        loaded != null -> key(path) {
                            WorkspaceFolderRows(loaded, mac.name, showHidden, query, ::go)
                        }
                        error == null || transient && !prolonged ->
                            Spacer(Modifier.fillMaxSize().testTag("folders.loading"))
                        else -> WorkspaceFolderMessage(
                            when (error.code) {
                                "off" -> "Folder Browsing Is Off"
                                "unknown_service" -> "Update cmux on Your Mac"
                                "privacy" -> "Needs Full Disk Access"
                                "not_found" -> "Folder Not Found"
                                "offline", "timeout" -> "Can’t Reach Your Mac"
                                else -> "Can’t Open This Folder"
                            },
                            error.message.orEmpty(), "folders.error.${error.code}",
                        )
                    }
                }
                val refusal = loaded?.let { workspaceFolderRefusal(it.path, mac.name) }
                if (refusal != null) Text("A terminal can’t open this path from your phone.", color = MaterialTheme.colorScheme.error)
                WorkspaceFolderActions(loaded?.path, refusal == null, open, openAgent)
            }
        }
        if (typing) {
            WorkspacePathEntry(mac.name, true, { typing = false }) { typing = false; go(it) }
        }
    }
}

@Composable
private fun WorkspaceFolderMessage(title: String, message: String, tag: String) {
    Column(
        Modifier.verticalScroll(rememberScrollState()).padding(16.dp).testTag(tag),
        horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(8.dp),
    ) {
        val icon = when (tag) {
            "folders.empty" -> Icons.Default.Folder
            "folders.noMatches" -> Icons.Default.Search
            else -> Icons.Default.ErrorOutline
        }
        Icon(icon, null, Modifier.size(44.dp), tint = MaterialTheme.colorScheme.onSurfaceVariant)
        Text(title, fontWeight = FontWeight.SemiBold, fontSize = 20.sp, textAlign = TextAlign.Center)
        Text(message, color = MaterialTheme.colorScheme.onSurfaceVariant, textAlign = TextAlign.Center)
    }
}

@Composable
private fun WorkspaceFolderRows(
    listing: WorkspaceFolderListing,
    mac: String,
    showHidden: Boolean,
    query: String,
    go: (String) -> Unit,
) {
    val search = remember(listing, showHidden) {
        WorkspaceFolderSearch(listing.entries, showHidden)
    }
    if (search.emptyFolder) {
        WorkspaceFolderMessage(
            "Empty Folder", if (showHidden) "This folder has no items." else "This folder has no visible items.",
            "folders.empty",
        )
        return
    }
    val entries = remember(search, query) { search.matching(query) }
    if (entries.isEmpty()) {
        WorkspaceFolderMessage(
            "No Results for “${query.trim()}”", "Check the spelling or try a new search.", "folders.noMatches",
        )
        return
    }
    val colors = MaterialTheme.colorScheme
    val date = remember { DateFormat.getDateInstance(DateFormat.MEDIUM) }
    val context = LocalContext.current
    val scroll = rememberLazyListState()
    LazyColumn(Modifier.fillMaxSize().testTag("folders.list"), state = scroll, contentPadding = PaddingValues(vertical = 12.dp)) {
        item {
            Text(workspaceFolderLabel(listing.path, listing.home),
                Modifier.padding(horizontal = 12.dp, vertical = 6.dp).testTag("folders.path"),
                color = colors.onSurfaceVariant, style = MaterialTheme.typography.labelLarge)
        }
        items(entries) { entry ->
            val folder = entry.kind == "folder"
            val navigate = folder && !entry.locked
            val tag = if (entry.locked) "folders.locked" else "folders.row"
            val glyph = when (entry.kind) {
                "folder" -> Icons.Default.Folder
                "file" -> Icons.Default.Description
                "link" -> Icons.Default.OpenInNew
                else -> Icons.Default.HelpOutline
            }
            val detail = when {
                entry.locked -> "Needs Full Disk Access"
                else -> listOfNotNull(
                    entry.size?.takeIf { entry.kind == "file" }?.let { Formatter.formatFileSize(context, it) },
                    entry.modifiedMs?.let { date.format(Date(it)) },
                ).joinToString(" · ")
            }
            Row(
                Modifier.fillMaxWidth().background(colors.surface).testTag("$tag.${entry.name}")
                    .semantics(mergeDescendants = true) {}
                    .then(if (navigate) Modifier.clickable {
                        go(listing.path.trimEnd('/') + "/" + entry.name)
                    } else Modifier)
                    .alpha(if (entry.hidden) .75f else 1f)
                    .heightIn(min = 48.dp).padding(horizontal = 12.dp, vertical = 10.dp),
                horizontalArrangement = Arrangement.spacedBy(12.dp), verticalAlignment = Alignment.CenterVertically,
            ) {
                Icon(glyph, entry.kind, tint = if (navigate) colors.primary else colors.onSurfaceVariant)
                Column(Modifier.weight(1f)) {
                    Text(entry.name, maxLines = 2, overflow = TextOverflow.Ellipsis,
                        color = if (entry.locked) colors.onSurfaceVariant else colors.onSurface)
                    if (detail.isNotEmpty()) {
                        Text(detail, color = colors.onSurfaceVariant, style = MaterialTheme.typography.bodySmall)
                    }
                }
                if (entry.locked) Icon(Icons.Default.Lock, "Locked", Modifier.size(16.dp), tint = colors.onSurfaceVariant)
                else if (navigate) Icon(Icons.Default.ChevronRight, null, Modifier.size(18.dp), tint = colors.onSurfaceVariant)
            }
            HorizontalDivider(Modifier.padding(start = 48.dp), color = colors.onSurface.copy(alpha = .12f))
        }
        item {
            val footer = buildList {
                if (listing.entries.any { it.locked }) {
                    add("To open folders protected by macOS, give cmux Full Disk Access on $mac in System Settings > Privacy & Security > Full Disk Access.")
                }
                if (listing.truncated) add("Showing the first ${listing.entries.size} items.")
            }
            if (footer.isNotEmpty()) {
                Text(footer.joinToString("\n\n"), Modifier.padding(12.dp).testTag("folders.footer"),
                    style = MaterialTheme.typography.bodySmall, color = colors.onSurfaceVariant)
            }
        }
    }
}

@Composable
private fun WorkspaceFolderActions(
    path: String?,
    typable: Boolean,
    open: (String) -> Unit,
    openAgent: ((String) -> Unit)?,
) {
    val measurer = rememberTextMeasurer()
    val style = MaterialTheme.typography.labelLarge
    val newAgentChat = stringResource(R.string.ios_workspaces_mobile_folders_newagentchat)
    val newTerminal = stringResource(R.string.ios_workspaces_mobile_folders_newterminal)
    val width = maxOf(
        measurer.measure(newAgentChat, style, maxLines = 1).size.width,
        measurer.measure(newTerminal, style, maxLines = 1).size.width,
    )
    val terminal: @Composable (Modifier) -> Unit = { modifier ->
        Button(
            onClick = { if (typable) path?.let(open) }, enabled = path != null && typable,
            modifier = modifier.heightIn(min = 48.dp).testTag("folders.open"),
            contentPadding = PaddingValues(12.dp),
        ) { Text(stringResource(R.string.ios_workspaces_mobile_folders_newterminal), textAlign = TextAlign.Center) }
    }
    val agent: @Composable (Modifier) -> Unit = { modifier ->
        if (openAgent != null) {
            FilledTonalButton(
                onClick = { path?.let(openAgent) }, enabled = path != null,
                modifier = modifier.heightIn(min = 48.dp).testTag("folders.openAgent"),
                contentPadding = PaddingValues(12.dp),
            ) { Text(stringResource(R.string.ios_workspaces_mobile_folders_newagentchat), textAlign = TextAlign.Center) }
        }
    }
    val requiredWidth = 2 * width + with(LocalDensity.current) { 60.dp.roundToPx() }
    BoxWithConstraints(Modifier.fillMaxWidth().padding(top = 8.dp)) {
        if (openAgent == null || requiredWidth <= constraints.maxWidth) {
            Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(12.dp)) {
                agent(Modifier.weight(1f))
                terminal(Modifier.weight(1f))
            }
        } else {
            Column(Modifier.fillMaxWidth(), verticalArrangement = Arrangement.spacedBy(10.dp)) {
                terminal(Modifier.fillMaxWidth())
                agent(Modifier.fillMaxWidth())
            }
        }
    }
}
