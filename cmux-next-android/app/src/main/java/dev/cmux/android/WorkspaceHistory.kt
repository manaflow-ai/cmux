package dev.cmux.android

import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue

internal const val RECENT_FOLDERS = 5

/** A fold is local to this phone and this Mac. Rust's stable group key may
 * itself contain slashes. Never persist the optimistic group's temporary id. */
internal fun persistentWorkspaceFold(id: String): Boolean {
    if (id.length > 8192 || id.any { it.isISOControl() }) return false
    val parts = id.split('/', limit = 3)
    if (parts.size != 3 || parts[1].isBlank()) return false
    return when (parts[0]) {
        "group" -> parts[2].removePrefix("itm_g_").let { it.isNotBlank() && !it.startsWith("pending-") }
        "folder" -> true
        else -> false
    }
}

internal fun workspaceHistoryPath(path: String) =
    path.length in 1..4096 && path.none { it.isISOControl() } &&
        (path == "~" || path.startsWith("~/") || path.startsWith("/"))

internal data class WorkspaceHistoryState(
    val folds: Set<String> = emptySet(),
    val folders: Map<String, List<String>> = emptyMap(),
)

internal data class WorkspaceHistoryChange(
    val folds: Map<String, Boolean> = emptyMap(),
    val learned: Boolean = false,
    val directory: Pair<String, String>? = null,
)

/** A team may receive its first frame or a tap before the database opens. Replay
 * local choices over the disk read, but never let a Mac overwrite a phone fold. */
internal class WorkspaceHistory(private val demo: Boolean) {
    var state by mutableStateOf(WorkspaceHistoryState())
        private set
    private val pending = mutableListOf<WorkspaceHistoryChange>()
    private var write: ((WorkspaceHistoryChange) -> Unit)? = null

    fun restore(saved: WorkspaceHistoryState, persist: (WorkspaceHistoryChange) -> Unit) {
        if (demo || write != null) return
        write = persist
        state = saved
        pending.forEach(::record)
        pending.clear()
    }

    fun learn(sections: List<WsSection>) {
        if (demo) return
        val folds = state.folds
        val unseen = buildMap {
            for (section in sections) {
                val id = section.id
                if (id in folds || "open/$id" in folds || !id.startsWith("group/${section.macId}/") ||
                    !persistentWorkspaceFold(id)) continue
                put(id, section.folded)
            }
        }
        if (unseen.isNotEmpty()) record(WorkspaceHistoryChange(unseen, learned = true))
    }

    fun setFolds(next: Set<String>) {
        val changes = (next - state.folds).associate { it.removePrefix("open/") to !it.startsWith("open/") }
        if (changes.isNotEmpty()) record(WorkspaceHistoryChange(changes))
    }

    fun use(mac: String, path: String) {
        if (mac.isNotBlank() && workspaceHistoryPath(path)) record(WorkspaceHistoryChange(directory = mac to path))
    }

    private fun record(change: WorkspaceHistoryChange) {
        val before = state
        val changed = change.folds.filter { (id, closed) ->
            if (change.learned) id !in before.folds && "open/$id" !in before.folds
            else (if (closed) id else "open/$id") !in before.folds
        }
        val folds = if (changed.isEmpty()) before.folds else before.folds.toMutableSet().apply {
            for ((id, closed) in changed) {
                remove(if (closed) "open/$id" else id)
                add(if (closed) id else "open/$id")
            }
        }
        val folders = change.directory?.let { (mac, path) ->
            val recent = (listOf(path) + before.folders[mac].orEmpty()).distinct().take(RECENT_FOLDERS)
            before.folders + (mac to recent)
        } ?: before.folders
        if (folds == before.folds && folders == before.folders) return
        state = WorkspaceHistoryState(folds, folders)
        if (demo) return
        val durable = changed.filterKeys(::persistentWorkspaceFold)
        if (durable.isEmpty() && change.directory == null) return
        val update = change.copy(folds = durable)
        write?.invoke(update) ?: pending.add(update)
    }
}
