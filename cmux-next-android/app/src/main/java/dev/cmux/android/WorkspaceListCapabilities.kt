package dev.cmux.android

/** Client-side list-workspaces negotiation. The daemon chooses the strongest row
 * shape from these names. Row-digest/`have` stay out until Android owns a durable
 * held-row cache, because declaring them without that cache would lose rows. */
internal object WorkspaceListCapabilities {
    const val OMIT_EMPTY = "list-workspaces-omit-empty-v1"
    const val SLIM_V1 = "list-workspaces-slim-v1"
    const val SLIM_V2 = "list-workspaces-slim-v2"
    const val TERMINAL_BY_TAB = "terminal-by-tab-v1"
    const val LIMIT = "list-workspaces-limit-v1"
    const val PAGE = "list-workspaces-page-v1"
    const val SNAPSHOT = "list-workspaces-snapshot-v1"

    /** Mirrors iOS's Developer → Workspaces switches. Null means the default `auto`. */
    fun forSettings(omitEmpty: String?, slim: String?): List<String> = buildList {
        val omit = omitEmpty ?: "auto"
        val shape = slim ?: "auto"
        if (omit != "off") add(OMIT_EMPTY)
        if (shape != "off") {
            add(SLIM_V1)
            if (shape != "v1") {
                add(SLIM_V2)
                add(TERMINAL_BY_TAB)
            }
        }
        // Android's LiveTree already understands bounded pages and snapshots.
        add(LIMIT)
        add(PAGE)
        add(SNAPSHOT)
    }
}
