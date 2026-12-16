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
