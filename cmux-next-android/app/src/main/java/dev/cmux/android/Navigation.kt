package dev.cmux.android

internal enum class RootTab(val title: String) {
    CHIEF("Chief"), WORKSPACES("Workspaces"), FEED("Feed"), SETTINGS("Settings");

    val route get() = name.lowercase()

    companion object {
        fun shown(feed: Boolean) = entries.filter { feed || it != FEED }

        // Search is a separate action on the workspaces list, never a selected tab.
        fun forRoute(route: String, feed: Boolean): RootTab = when (route.substringBefore(':').substringBefore('-')) {
            "chief", "home", "sidebar", "cloud", "conversation" -> CHIEF
            "artifacts", "artifact", "diff" -> FEED
            "feed" -> if (feed) FEED else CHIEF
            "settings", "appearance", "more", "account", "devices" -> SETTINGS
            "workspace", "workspaces", "search", "tab", "tabs", "overview", "new", "pane", "panes", "terminal",
            "agent", "browser", "simulator", "screen", "stream", "group" -> WORKSPACES
            else -> CHIEF
        }
    }
}

internal fun isOnboarding(route: String) = route.substringBefore('-') in setOf(
    "welcome", "onboarding", "setup", "pair", "pairing", "permissions", "email", "signin", "auth",
    "teams", "create", "notifications", "finale"
)

// Only a debug build can explicitly enter a demo. Never derive credentials or
// privileges from launch extras, saved navigation or links from other apps.
internal fun demoScene(debug: Boolean, scene: String?): String? =
    scene?.takeIf { debug && it.matches(Regex("[a-z][a-z0-9-]{0,65}")) }

// An unknown debug fixture must not fall through to the account restore path.
// Keep registration lazy because release packages have no scene catalog.
internal fun demoEntry(debug: Boolean, requested: String?, registered: (String) -> Boolean): String? {
    if (!debug || requested == null) return null
    return demoScene(debug, requested)?.takeIf(registered) ?: "welcome"
}

/** The vault decides who owns restored state. Saved routes alone grant no access. */
internal fun verifiedLaunchRoute(
    session: LaunchSession?,
    signedIn: Boolean,
    setupComplete: Boolean,
    savedMarker: String?,
    savedRoute: String?,
    lastTab: String?,
    currentMarker: String?,
): String {
    if (session == null) return "welcome"
    if (!setupComplete) return "setup"
    if (!signedIn && currentMarker != null && currentMarker == savedMarker && savedRoute != null &&
        savedRoute != "loading" && (!isOnboarding(savedRoute) || savedRoute == "pair-settings")
    ) return savedRoute
    return lastTab?.takeIf { name -> RootTab.entries.any { it.route == name } } ?: "chief"
}
