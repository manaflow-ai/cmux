package dev.cmux.android

import android.content.Context
import java.net.URI

/**
 * Debug-only Cloud backend handoff. The CLI writes the app-private file with
 * `run-as`, and this resolver reads it once when IdentityService starts. No
 * broadcast, intent extra, external storage, or environment value can select a
 * backend. Production uses the release stub, which never reads this path.
 */
internal object DeveloperBackend {
    private const val FILE_NAME = "cmux-review-backend"
    private const val DEVELOPMENT_API = "https://cmux-api-development.debussy.workers.dev"
    private const val TEAM_TAILNET_SUFFIX = ".tail137216.ts.net"

    @Volatile private var loaded = false
    @Volatile private var selected: String? = null
    @Volatile private var selectedMobile: String? = null
    @Volatile private var relayOnce = false

    /** One test process, never an account preference or a launch extra. */
    val relayOnly: Boolean get() = relayOnce

    /** Canonical selected Cloud origin, or null for the build's normal origin. */
    val overrideOrigin: String? get() = selected

    /** Derived mobile Worker for a private/public tag stack, or null for shared APIs. */
    internal val mobileOrigin: String? get() = selectedMobile

    /** Read once per process. Invalid or unreadable files fail closed and are not logged. */
    fun initialize(context: Context) {
        if (loaded) return
        synchronized(this) {
            if (loaded) return
            if (isTaggedDebugBuild()) {
                val file = context.applicationContext.filesDir.resolve(FILE_NAME)
                val relay = context.applicationContext.filesDir.resolve("cmux-review-relay-once")
                relayOnce = runCatching {
                    val fresh = relay.isFile && relay.length() == 0L &&
                        System.currentTimeMillis() - relay.lastModified() in 0L..120_000L
                    relay.delete() && fresh
                }.getOrDefault(false)
                val raw = runCatching {
                    if (!file.isFile || file.length() > 2048L) null
                    else file.readBytes().toString(Charsets.UTF_8)
                }.getOrNull()
                val origin = raw?.let(::allowedOrigin)
                selected = origin
                selectedMobile = origin?.let(::mobileFor)
            }
            loaded = true
        }
    }

    /** This is intentionally pure so the allowlist has unit coverage without filesystem access. */
    internal fun allowedOrigin(raw: String): String? {
        if (raw.isEmpty() || raw.any { it.isWhitespace() || it.code < 0x20 || it.code == 0x7f }) return null
        val uri = runCatching { URI(raw) }.getOrNull() ?: return null
        if (!uri.scheme.equals("https", ignoreCase = true) || uri.userInfo != null ||
            uri.rawQuery != null || uri.rawFragment != null || uri.rawPath !in listOf(null, "", "/") ||
            uri.host.isNullOrBlank() || uri.port == 0 || uri.port < -1 || uri.port > 65_535
        ) return null
        val host = uri.host.lowercase()
        val port = uri.port.takeIf { it >= 0 }
        if (host == "cmux-api-development.debussy.workers.dev" && port == null) return DEVELOPMENT_API
        val preview = Regex("^cmux-api-preview-([1-9][0-9]*)\\.debussy\\.workers\\.dev$").matchEntire(host)
        if (preview != null && port == null &&
            preview.groupValues[1].toLongOrNull()?.let { it <= 4_294_967_295L } == true) {
            return "https://$host"
        }
        val public = Regex("^api\\.s([0-9]{1,3})\\.wdev\\.cmux\\.dev$").matchEntire(host)
        if (public != null && port == null) return "https://$host"
        val machine = host.removeSuffix(TEAM_TAILNET_SUFFIX)
        if (host.endsWith(TEAM_TAILNET_SUFFIX) && isTailnetMachine(machine)) {
            return "https://$host" + (port?.let { ":$it" } ?: "")
        }
        return null
    }

    internal fun mobileFor(origin: String): String? {
        val uri = runCatching { URI(origin) }.getOrNull() ?: return null
        val host = uri.host?.lowercase() ?: return null
        val public = Regex("^api\\.(s[0-9]{1,3})\\.wdev\\.cmux\\.dev$").matchEntire(host)
        if (public != null) return "https://mobile.${public.groupValues[1]}.wdev.cmux.dev"
        if (host.endsWith(TEAM_TAILNET_SUFFIX) && uri.port in 1..65_534) {
            return "https://$host:${uri.port + 1}"
        }
        return null
    }

    internal fun isTaggedDebugBuild(buildSpace: String = BuildConfig.CMUX_BUILD_SPACE): Boolean =
        BuildConfig.DEBUG && buildSpace.startsWith("dev:") && buildSpace.removePrefix("dev:")
            .isNotBlank() && buildSpace != "dev:android-parity"

    private fun isTailnetMachine(name: String): Boolean =
        name.isNotEmpty() && name.all { it.isLetterOrDigit() || it == '-' }
}
