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
    fun actions(tapped: Boolean, hasTab: Boolean, hasMac: Boolean): List<TerminalLinkAction> = buildList {
        if (file) {
            if (hasMac) add(TerminalLinkAction.PREVIEW)
            add(TerminalLinkAction.PATH)
        } else {
            when {
                phone && (tapped || !hasTab) -> add(TerminalLinkAction.PHONE)
                hasTab -> add(TerminalLinkAction.TAB)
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
    if (raw.startsWith('/') || raw.startsWith("file://", true)) {
        val path = if (raw.startsWith('/')) raw else {
            val url = runCatching { URI(raw) }.getOrNull() ?: return null
            // ls --hyperlink uses file://host/path. Only the path on this
            // terminal's Mac is meaningful, even when an authority is present.
            if (url.rawUserInfo != null || url.port >= 0 || (!url.rawAuthority.isNullOrEmpty() && url.host == null) ||
                url.rawPath.orEmpty().contains("%2f", true)
            ) return null
            url.path ?: return null
        }
        if (!path.startsWith('/') || path.startsWith("//") || path.length < 2 || path.any(::unsafeLinkChar) ||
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
    var preview by remember(link) { mutableStateOf(false) }
    var busy by remember(link) { mutableStateOf(false) }

    if (preview) {
        val file = remember(target, source) {
            FeedArtifact(target.value, feedArtifactKind(target.value), pathOnMac = target.value, macId = source)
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
                            preview = true
                            return@launch
                        }
                        false
                    }
                    TerminalLinkAction.TAB -> source == workspace && openTab?.invoke(target.value, false) != null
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

    // A WebView callback can only request this menu. Each action, including a
    // normal tap's default destination, requires an explicit user choice here.
    AlertDialog(
        modifier = Modifier.testTag("terminal.link"),
        onDismissRequest = dismiss,
        title = { Text(target.title) },
        text = {
            Column(Modifier.verticalScroll(rememberScrollState())) {
                for (action in target.actions(tapped, openTab != null, source != null)) {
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
                                    TerminalLinkAction.PREVIEW -> "Preview from your Mac"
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
