package dev.cmux.android

import java.text.Normalizer
import java.util.Locale

/** Each search result opens the same stack as navigating through its parent rows. */
internal data class SettingsEntry(
    val id: String,
    val title: String,
    val keywords: String = "",
    val parent: String? = null,
    val group: Int = -1,
) {
    val path get() = listOfNotNull(parent, id).distinct()
}

internal data class SettingsFeatures(
    val team: String? = null,
    val demo: Boolean = false,
    val developer: Boolean = false,
    val internalPage: Boolean = false,
    val calls: Boolean = false,
    val cloud: Boolean = false,
    val screenSharing: Boolean = false,
    val billingDemo: Boolean = false,
    val matchMac: Boolean = false,
    val longPressMenus: Boolean = false,
)

internal fun settingsCatalog(features: SettingsFeatures) = buildList<SettingsEntry> {
    fun page(group: Int, id: String, title: String, keywords: String = "") {
        add(SettingsEntry(id, title, keywords, group = group))
    }
    fun row(parent: String, title: String, keywords: String = "", id: String = parent) {
        add(SettingsEntry(id, title, keywords, parent))
    }

    page(0, "account", "Account", "profile name email sign-in apple google github delete account")
    if (features.demo && features.billingDemo) page(1, "billing", "Plans", "billing subscription restore")
    features.team?.let { page(2, "team", it, "team members invite color icon") }
    page(3, "devices", "Devices", "mac macs phone android pair paired unpair qr scan remove remote hosts")
    row("devices", "Scan QR on your Mac", "pair a mac code camera")
    page(3, "transport", "Connection", "transport wireguard webrtc tailscale relay network vpn turn")
    row("transport", "Ultra mode", "packet loss repair fec")
    row("transport", "Align keepalives", "battery radio")
    row("transport", "Agent CLI Screen Changes", "claude code codex data")
    if (features.screenSharing) page(3, "screen-sharing", "Screen Sharing", "remote desktop vnc control")
    if (features.cloud) {
        page(4, "cloud-machines", "Cloud Machines", "vm machine")
        page(4, "cloud-automations", "Automations", "cloud schedule")
        page(4, "cloud-github", "Connect GitHub")
    }
    page(5, "general", "General", "preferences")
    row("general", "Compact workspace list", "density workspaces")
    row("general", "Horizontal tabs", "tab bar pages")
    row("general", "Haptic feedback", "vibration touch")
    if (features.longPressMenus) row("general", "Long-Press Menus", "context menu hidden items", "long-press")
    page(5, "appearance", "Appearance", "light dark system mode theme look")
    row("appearance", "App Icon", "home screen mono automatic tinted clear launcher")
    row("appearance", "Accent color", "tint colour", "accent")
    if (features.matchMac) row("appearance", "Match Mac theme")
    page(5, "terminal", "Terminal", "shell font ghostty")
    row("terminal", "Font size", "text size points zoom")
    row("terminal", "Terminal Size When Shared", "fit to phone resize columns rows", "sizing")
    row("terminal", "Predictive echo", "latency typing")
    row("terminal", "Jump to Bottom Button", "scroll")
    row("terminal", "Wrap code and diff lines")
    row("terminal", "Key clicks", "sound keyboard")
    row("terminal", "Key bar", "customize shortcuts", "key-bar")
    page(5, "browser", "Browser", "web pages stream mirror")
    row("browser", "Open New Pages", "automatic stream phone")
    row("browser", "Search engine", "google duckduckgo bing")
    row("browser", "Sign-ins from Macs", "cookies site data login")
    page(5, "composer", "Composer", "message send keyboard")
    row("composer", "Dismiss keyboard after sending")
    row("composer", "Follow-up while running", "queue steer")
    if (features.calls) page(5, "calls", "Chief Calls", "voice openai api key call")
    page(6, "notifications", "Notifications", "push alerts badges")
    row("notifications", "Allow notifications", "permission")
    row("notifications", "Show previews", "lock screen")
    page(6, "privacy", "Privacy & Security", "lock")
    row("privacy", "Require device unlock", "face id fingerprint passcode lock biometric touch id")
    row("privacy", "Folders on Macs", "files browse access", "folder-access")
    if (features.developer) {
        page(7, "developer", "Developer", "debug mock demo switches performance session timeline")
        row("developer", "Developer Switches", "experiments", "switches")
        row("developer", "Performance", "stress", "perf")
        row("developer", "Event Inspector", "events", "events")
        row("developer", "Session Timeline", "log", "timeline")
    }
    if (features.internalPage) page(7, "internal", "Internal", "testflight testing team")
    page(8, "help", "Help", "support troubleshooting faq")
    row("help", "Send feedback", "bug report issue")
    row("help", "Copy diagnostics", "diagnostic code logs support")
    page(8, "about", "About", "version build cmux")
    row("about", "Acknowledgements", "licenses open source credits", "acknowledgements")
    row("about", "Terms of Use", "legal terms of service")
    row("about", "Privacy Policy", "legal")
    row("about", "Join the cmux Discord", "community chat")
    row("about", "Follow @cmux on X", "twitter social")
    row("about", "cmux on GitHub", "source code")
}

private val accents = Regex("\\p{M}+")
private val boundary = Regex("[^\\p{L}\\p{N}]+")
private fun String.foldForSettings() =
    Normalizer.normalize(this, Normalizer.Form.NFKD).lowercase(Locale.getDefault()).replace(accents, "")

internal fun searchSettings(query: String, entries: List<SettingsEntry>): List<SettingsEntry> {
    val needle = query.trim().foldForSettings()
    if (needle.isEmpty()) return emptyList()
    val terms = needle.split(Regex("\\s+"))
    val pages = entries.filter { it.parent == null }.associate { it.id to it.title }
    return entries.mapNotNull { entry ->
        val title = entry.title.foldForSettings()
        val titleWords = title.split(boundary)
        val others = (pages[entry.parent].orEmpty() + " " + entry.keywords).foldForSettings().split(boundary)
        val rank = when {
            title.startsWith(needle) -> 0
            terms.all { term -> titleWords.any { it.startsWith(term) } } -> 1
            terms.all { term -> (titleWords + others).any { it.startsWith(term) } } -> 2
            else -> return@mapNotNull null
        }
        rank to entry
    }.sortedBy { it.first }.map { it.second }
}

internal data class SettingsSwatch(val label: String, val dark: Int, val light: Int)
internal val settingsSwatches = listOf(
    SettingsSwatch("Default", -1, 0xff000000.toInt()),
    SettingsSwatch("Blue", 0xff409cff.toInt(), 0xff0064d1.toInt()),
    SettingsSwatch("Magenta", 0xffff6fd8.toInt(), 0xffb5237f.toInt()),
    SettingsSwatch("Cyan", 0xff5ac8fa.toInt(), 0xff00718f.toInt()),
    SettingsSwatch("Green", 0xff30d158.toInt(), 0xff1e7a34.toInt()),
    SettingsSwatch("Yellow", 0xffffd60a.toInt(), 0xff8a6500.toInt()),
    SettingsSwatch("Red", 0xffff6961.toInt(), 0xffc4251b.toInt()),
)

internal fun settingsAccent(argb: Int, dark: Boolean): Int {
    val swatch = settingsSwatches.firstOrNull { it.dark == argb || it.light == argb } ?: return argb
    return if (dark) swatch.dark else swatch.light
}
