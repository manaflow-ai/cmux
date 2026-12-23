package dev.cmux.android

import androidx.compose.runtime.*
import androidx.compose.ui.platform.LocalView
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.findViewTreeLifecycleOwner
import kotlinx.coroutines.delay

/** Width and height belong to this window. A phone in landscape keeps its stack. */
internal data class WorkspaceLayout(
    val width: Int,
    val height: Int,
    val selected: WsItem?,
    val sidebar: Boolean,
) {
    val wide = width >= 600 && height >= 480
    val showList = selected == null || wide && sidebar
    val showDetail = selected != null || wide
    val immersive = selected != null && !wide
    // The balanced iPad sidebar is 320 pt in an 820 pt portrait window.
    // Give smaller split windows more detail room, keeping title actions visible.
    val listWidth = (width * .4f).toInt().coerceIn(252, 320)

    fun highlights(row: WsItem) = wide && selected?.macId == row.macId && selected.id == row.id
}

internal class WorkspaceListToggle(shown: Boolean, val toggle: () -> Unit) {
    val label = if (shown) "Hide Workspaces" else "Show Workspaces"
}

internal enum class WorkspaceInbox {
    Rows, Loading, Error, NoSearchResults, NoMacs, Offline, Empty
}

internal fun workspaceInbox(
    content: Boolean,
    loading: Boolean,
    failed: Boolean,
    searching: Boolean,
    hasMacs: Boolean,
    selectedOffline: Boolean,
    knownEmpty: Boolean,
): WorkspaceInbox = when {
    content -> WorkspaceInbox.Rows
    loading && !knownEmpty -> WorkspaceInbox.Loading
    failed -> WorkspaceInbox.Error
    searching -> WorkspaceInbox.NoSearchResults
    !hasMacs -> WorkspaceInbox.NoMacs
    selectedOffline -> WorkspaceInbox.Offline
    else -> WorkspaceInbox.Empty
}

internal const val WORKSPACE_UPDATE_DELAY = 10_000L
internal fun workspaceNotice(
    connection: String?,
    loading: Boolean,
    hasRows: Boolean,
    pulling: Boolean,
    elapsedMs: Long,
): String? = when {
    connection != null -> connection
    hasRows && loading && !pulling && elapsedMs >= WORKSPACE_UPDATE_DELAY -> "Updating…"
    else -> null
}

internal fun workspaceClosed(
    selectedMac: String?,
    selectedId: String?,
    rows: List<WsItem>,
    loading: Boolean,
    failed: Boolean,
): Boolean = selectedMac != null && selectedId != null && !loading && !failed &&
    rows.none { it.id == selectedId && it.macId == selectedMac }

/** One visible list needs one timer. The scope is cancelled on navigation, and
 * the lifecycle stops its clock even when Android retains a background view. */
internal class WorkspaceMinuteClock(start: Long) {
    var now by mutableLongStateOf(start)
        private set

    fun update(shown: Boolean, at: Long): Long? {
        if (!shown) return null
        now = at
        return 60_000L - at % 60_000L
    }
}

@Composable
internal fun workspaceMinuteClock(): WorkspaceMinuteClock {
    val clock = remember { WorkspaceMinuteClock(System.currentTimeMillis()) }
    val lifecycle = checkNotNull(LocalView.current.findViewTreeLifecycleOwner()).lifecycle
    var shown by remember(lifecycle) { mutableStateOf(lifecycle.currentState.isAtLeast(Lifecycle.State.STARTED)) }
    DisposableEffect(lifecycle) {
        val observer = LifecycleEventObserver { _, _ ->
            shown = lifecycle.currentState.isAtLeast(Lifecycle.State.STARTED)
        }
        lifecycle.addObserver(observer)
        onDispose { lifecycle.removeObserver(observer) }
    }
    LaunchedEffect(shown) {
        while (true) delay(clock.update(shown, System.currentTimeMillis()) ?: break)
    }
    return clock
}

internal fun WsItem.currentAge(now: Long): String {
    val timestamp = lastActivityAt?.takeIf { it > 0L } ?: return age
    val minutes = (now - timestamp).coerceAtLeast(0) / 60_000
    return when {
        minutes < 1 -> "now"
        minutes < 60 -> "${minutes}m"
        minutes < 1440 -> "${minutes / 60}h"
        else -> "${minutes / 1440}d"
    }
}

internal val WsItem.listKey: String get() = "row/$macId/$id"

/** LazyColumn keeps a live key stable during inserts. Back after a period off
 * screen needs the saved row as well, since index-only restoration can drift. */
internal fun workspaceReaderIndex(
    sections: List<WsSection>, folds: Set<String>, key: String,
): Int? {
    var index = 0
    for (section in sections) {
        if (section.title.isNotEmpty()) {
            if (key == "section/${section.id}") return index
            index++
        }
        if (!section.isFolded(folds)) {
            val offset = section.rows.indexOfFirst { it.listKey == key }
            if (offset >= 0) return index + offset
            index += section.rows.size
        }
    }
    return null
}

/** New Tab is provisional. Only a positive surface reply can replace the
 * selection. Never retry an uncertain write or publish its provisional id. */
internal sealed interface WorkspaceTabResult {
    data class Applied(val surface: String?) : WorkspaceTabResult
    data class Refused(val reason: String) : WorkspaceTabResult
}

internal suspend fun workspaceTabUpdate(
    old: WsItem,
    next: WsItem,
    timeoutMillis: Long = 15_000L,
    send: suspend () -> String?,
): WorkspaceTabResult {
    if (next.tabs.size <= old.tabs.size) return WorkspaceTabResult.Applied(send())
    val uncertain = WorkspaceTabResult.Refused("Check Tabs before trying again.")
    return try {
        val reply = kotlinx.coroutines.withTimeoutOrNull(timeoutMillis) { send() }
        if (reply.isNullOrBlank()) uncertain else WorkspaceTabResult.Applied(reply)
    } catch (e: kotlinx.coroutines.CancellationException) {
        throw e
    } catch (e: Exception) {
        if (e is LiveError && e.code in setOf("closed", "reply_timeout")) uncertain
        else WorkspaceTabResult.Refused("Couldn’t open the tab. Try again.")
    }
}
