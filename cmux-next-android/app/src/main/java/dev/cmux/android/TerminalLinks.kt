package dev.cmux.android

import android.content.ActivityNotFoundException
import android.content.ClipData
import android.content.ClipDescription
import android.content.ClipboardManager
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Bundle
import android.os.PersistableBundle
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import java.net.URI
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.launch
import org.json.JSONObject
import uniffi.cmux_mobile_link_ffi.LinkOpenSide
import uniffi.cmux_mobile_link_ffi.linkOpenSide

internal enum class TerminalLinkAction(val title: String) {
    TAB("Open Link"), PHONE("Open Link"), PREVIEW("Open Link"),
    COPY("Copy Link"), PATH("Copy Path"), BROWSER("Open in Browser"),
}

@Composable
private fun TerminalLinkAction.localizedTitle(): String = when (this) {
    TerminalLinkAction.TAB, TerminalLinkAction.PHONE, TerminalLinkAction.PREVIEW ->
        stringResource(R.string.ios_agentchat_mobile_agentchat_menu_openlink)
    TerminalLinkAction.COPY -> stringResource(R.string.ios_agentchat_mobile_agentchat_menu_copylink)
    TerminalLinkAction.PATH -> "Copy Path"
    TerminalLinkAction.BROWSER -> "Open in Browser"
}

// Keep the full address out of the menu title, saved state and diagnostics.
internal class TerminalLinkTarget(
    val value: String,
    val title: String,
    private val file: Boolean,
    private val phone: Boolean,
) {
    /** A tap can only open the destination. It never copies, opens a menu
     * item implicitly or forwards a private address to the system browser. */
    fun tapAction(hasTab: Boolean, hasMac: Boolean): TerminalLinkAction? = when {
        file -> TerminalLinkAction.PREVIEW.takeIf { hasMac }
        phone -> TerminalLinkAction.PHONE
        hasTab && hasMac -> TerminalLinkAction.TAB
        else -> null
    }

    fun actions(hasTab: Boolean, hasMac: Boolean): List<TerminalLinkAction> = buildList {
        if (file) {
            if (hasMac) add(TerminalLinkAction.PREVIEW)
            add(TerminalLinkAction.PATH)
        } else {
            when {
                hasTab && hasMac -> add(TerminalLinkAction.TAB)
                phone -> add(TerminalLinkAction.PHONE)
            }
            add(TerminalLinkAction.COPY)
            if (phone) add(TerminalLinkAction.BROWSER)
        }
    }

    fun phoneIntent(sheet: Boolean): Intent? {
        if (!phone) return null
        val intent = Intent(Intent.ACTION_VIEW, Uri.parse(value).normalizeScheme())
            .addCategory(Intent.CATEGORY_BROWSABLE)
        // A null session asks a supporting browser for a Custom Tab. Other
        // browsers can still handle this as an ordinary HTTPS navigation.
        if (sheet) intent.putExtras(Bundle().apply { putBinder("android.support.customtabs.extra.SESSION", null) })
        return intent
    }
}

private val bareServer = Regex("""^(?:localhost|127\.0\.0\.1|0\.0\.0\.0|\[::1]):\d+""", RegexOption.IGNORE_CASE)

private fun unsafeLinkChar(c: Char) = c.isISOControl() || c == '\\' || c == '\uFFFD' ||
    c in '\u202a'..'\u202e' || c in '\u2066'..'\u2069'

/** Only an explicit URL, a dev server or a Mac path can be a terminal link.
 * Never apply address bar search or resolve a path on the Android device. */
internal fun terminalLinkTarget(
    raw: String, classify: (String) -> LinkOpenSide = ::linkOpenSide,
): TerminalLinkTarget? {
    if (raw.length !in 1..8192 || raw.any(::unsafeLinkChar)) return null
    if (raw.startsWith('/') || raw.startsWith("~/") || raw.startsWith("file://", true)) {
        val path = if (raw.startsWith('/') || raw.startsWith("~/")) raw else {
            val url = runCatching { URI(raw) }.getOrNull() ?: return null
            // ls --hyperlink uses file://host/path. Only the path on this
            // terminal's Mac is meaningful, even when an authority is present.
            if (url.rawUserInfo != null || url.port >= 0 || (!url.rawAuthority.isNullOrEmpty() && url.host == null) ||
                url.rawPath.orEmpty().contains("%2f", true)
            ) return null
            val decoded = url.path ?: return null
            if (decoded.startsWith("/~/")) decoded.drop(1) else decoded
        }
        val absolute = path.removePrefix("~")
        if (!absolute.startsWith('/') || absolute.startsWith("//") || absolute.length < 2 || path.any(::unsafeLinkChar) ||
            path.split('/').any { it == "." || it == ".." }
        ) return null
        if (raw.startsWith('/') && '/' !in path.drop(1)) return null
        return TerminalLinkTarget(path, safeFeedArtifactName(path.trimEnd('/')), file = true, phone = false)
    }

    val address = when {
        raw.startsWith("https://", true) || raw.startsWith("http://", true) -> raw
        bareServer.containsMatchIn(raw) -> "http://$raw"
        else -> return null
    }
    val url = BrowserUrlPolicy.normalize(address) ?: return null
    val side = classify(url)
    if (side == LinkOpenSide.NOT_WEB) return null
    val phone = side == LinkOpenSide.PHONE && BrowserUrlPolicy.isAllowed(url)
    return TerminalLinkTarget(url, URI(url).rawAuthority, file = false, phone = phone)
}

/** Resolve the home marker only on explicit Open. The terminal's own home
 * wins over other folders on that Mac. Copy Path keeps the printed tilde. */
internal fun terminalMacPath(path: String, cwd: String?, mac: String, rows: List<JSONObject>): String? {
    val checked = terminalLinkTarget(path) { LinkOpenSide.NOT_WEB }?.value ?: return null
    if (checked.startsWith('/')) return checked
    if (!checked.startsWith("~/")) return null
    fun resolve(known: List<String>) = try {
        agentWorkspaceDirectory(checked, known)?.takeUnless { it.any(::unsafeLinkChar) }
    } catch (_: LiveError) { null }
    resolve(listOfNotNull(cwd))?.let { return it }
    val known = buildList {
        for (row in rows) if (row.text("macId") == mac) {
            for (screen in row.workspaceEntries("screens")) for (pane in screen.workspaceEntries("panes")) {
                for (tab in pane.workspaceEntries("tabs")) tab.text("cwd")?.let { add(it) }
            }
        }
    }
    return resolve(known)
}

internal fun terminalFileUrl(path: String): String = URI("file", "", path, null, null).toASCIIString()

/** A terminal is the only source of a Mac file tab. No web page, remote
 * stream, Android intent or local content provider can open this path. */
internal fun terminalMacFileAddress(origin: String, url: String): String? {
    if (origin !in setOf("terminal", "terminal-chat") || !url.startsWith("file:///")) return null
    val uri = runCatching { URI(url) }.getOrNull() ?: return null
    if (uri.rawAuthority != null || uri.rawQuery != null || uri.rawFragment != null) return null
    val path = terminalLinkTarget(url) { LinkOpenSide.NOT_WEB }?.value ?: return null
    return if (path.startsWith('/')) terminalFileUrl(path) else null
}

private fun copyTerminalLink(context: Context, value: String): Boolean {
    val manager = context.getSystemService(ClipboardManager::class.java) ?: return false
    val clip = ClipData.newPlainText("Terminal", value)
    clip.description.extras = PersistableBundle().apply { putBoolean(ClipDescription.EXTRA_IS_SENSITIVE, true) }
    manager.setPrimaryClip(clip)
    return true
}

@Composable
internal fun TerminalLinkMenu(
    link: String,
    dismiss: () -> Unit,
    notice: (String) -> Unit,
    tapped: Boolean = false,
    cwd: String? = null,
) {
    val target = remember(link) { terminalLinkTarget(link) }
    if (target == null) {
        LaunchedEffect(link) { dismiss(); notice("This link can’t be opened.") }
        return
    }
    val context = LocalContext.current
    val openTab = LocalOpenStreamTab.current
    val workspace = LocalWorkspaceMac.current
    val source = remember(link) { workspace }
    val live = LocalLive.current
    val demo = LocalDemo.current
    val scope = rememberCoroutineScope()
    var preview by remember(link) { mutableStateOf<String?>(null) }
    var busy by remember(link) { mutableStateOf(false) }

    preview?.let { path ->
        val file = remember(path, source) {
            FeedArtifact(path, feedArtifactKind(path), pathOnMac = path, macId = source)
        }
        Dialog(dismiss, properties = DialogProperties(usePlatformDefaultWidth = false)) {
            Surface(Modifier.fillMaxSize()) { FeedArtifactPager(listOf(file), 0, dismiss) }
        }
        return
    }

    fun choose(action: TerminalLinkAction) {
        if (busy) return
        busy = true
        scope.launch {
            val ok = try {
                when (action) {
                    TerminalLinkAction.PREVIEW -> {
                        if (source != null && source == workspace && (demo || live.macId.value == source)) {
                            val path = terminalMacPath(target.value, cwd, source, live.workspaces.value)
                            if (path == null) {
                                dismiss()
                                notice("cmux couldn't tell which folder on the Mac ~ stands for.")
                                return@launch
                            }
                            if (openTab == null) {
                                preview = path
                                return@launch
                            }
                            openTab(terminalFileUrl(path), false) != null
                        } else false
                    }
                    TerminalLinkAction.TAB -> source != null && source == workspace &&
                        (demo || live.macId.value == source) && openTab?.invoke(target.value, false) != null
                    TerminalLinkAction.COPY, TerminalLinkAction.PATH -> copyTerminalLink(context, target.value)
                    TerminalLinkAction.PHONE, TerminalLinkAction.BROWSER -> {
                        val intent = checkNotNull(target.phoneIntent(sheet = action == TerminalLinkAction.PHONE))
                        context.startActivity(intent)
                        true
                    }
                }
            } catch (e: CancellationException) {
                throw e
            } catch (_: ActivityNotFoundException) {
                dismiss()
                notice("No browser is available.")
                return@launch
            } catch (_: Exception) { false }
            dismiss()
            if (!ok) notice(when (action) {
                TerminalLinkAction.COPY, TerminalLinkAction.PATH -> "Couldn’t copy this selection."
                TerminalLinkAction.PREVIEW -> "Select this Mac to preview its files."
                else -> "Couldn’t open this link."
            })
        }
    }

    // Selection and accessibility fallbacks retain the menu. A verified tap
    // goes straight to the Rust-classified phone or Mac destination.
    if (tapped) {
        LaunchedEffect(target) {
            val action = target.tapAction(openTab != null, source != null)
            if (action != null) choose(action) else {
                dismiss()
                notice("Select this Mac to open this link.")
            }
        }
        return
    }
    AlertDialog(
        modifier = Modifier.testTag("terminal.link"),
        onDismissRequest = dismiss,
        title = { Text(target.title) },
        text = {
            Column(Modifier.verticalScroll(rememberScrollState())) {
                for (action in target.actions(openTab != null, source != null)) {
                    val icon = when (action) {
                        TerminalLinkAction.TAB -> Icons.Default.Tab
                        TerminalLinkAction.PHONE -> Icons.Default.PhoneAndroid
                        TerminalLinkAction.PREVIEW -> Icons.Default.InsertDriveFile
                        TerminalLinkAction.COPY, TerminalLinkAction.PATH -> Icons.Default.ContentCopy
                        TerminalLinkAction.BROWSER -> Icons.Default.OpenInBrowser
                    }
                    DropdownMenuItem(
                        text = {
                            Column {
                                Text(action.localizedTitle())
                                val destination = when (action) {
                                    TerminalLinkAction.PHONE -> "On this phone"
                                    TerminalLinkAction.TAB -> "New tab in this workspace"
                                    TerminalLinkAction.PREVIEW -> if (openTab != null) "New tab in this workspace" else "Preview from your Mac"
                                    else -> null
                                }
                                if (destination != null) Text(
                                    destination, style = MaterialTheme.typography.bodySmall,
                                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                                )
                            }
                        },
                        leadingIcon = { Icon(icon, null) },
                        onClick = { choose(action) },
                        modifier = Modifier.testTag("terminal.link." + action.name.lowercase()),
                        enabled = !busy,
                    )
                }
                if (busy) CmuxSpinner(Modifier.size(20.dp))
            }
        },
        confirmButton = { TextButton(onClick = dismiss) { Text(stringResource(R.string.ios_settings_mobile_signout_confirm_cancel)) } },
    )
}
