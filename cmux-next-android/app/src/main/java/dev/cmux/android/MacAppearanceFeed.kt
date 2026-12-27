package dev.cmux.android

import java.security.MessageDigest
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.withContext
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import org.json.JSONObject

/**
 * Mirrors iOS MacAppearanceFeed for Android. A frame is retained for every Mac,
 * the focused Mac drives the appearance store, and only the chat-named wallpaper
 * is fetched. Terminal application is exposed as a callback so it can be wired
 * into the Android terminal model without coupling this feed to a route.
 */
internal class MacAppearanceFeed(
    private val theme: MacAppearanceThemeStore,
    private val terminalSink: ((MacAppearance, String) -> Unit)? = null,
    private val scope: CoroutineScope = CoroutineScope(SupervisorJob() + Dispatchers.Default),
) : AutoCloseable {
    private val feedScope = CoroutineScope(scope.coroutineContext + SupervisorJob(scope.coroutineContext[Job]))
    companion object {
        const val service = "appearance"
        const val wallpaperService = "appearance-wallpaper"
        const val maxWallpaperBytes = 8 * 1024 * 1024

        fun verified(data: ByteArray, wallpaper: MacAppearanceWallpaper): ByteArray? {
            if (data.size != wallpaper.bytes || data.size > maxWallpaperBytes) return null
            val digest = MessageDigest.getInstance("SHA-256").digest(data)
                .joinToString("") { byte -> "%02x".format(byte.toInt() and 0xff) }
            return data.takeIf { digest.equals(wallpaper.id, ignoreCase = true) }
        }

        /** Read one wallpaper channel, bounded by the announced byte count. */
        suspend fun fetch(wallpaper: MacAppearanceWallpaper, link: MacLink): ByteArray? {
            if (wallpaper.bytes <= 0 || wallpaper.bytes > maxWallpaperBytes) return null
            val channel = try {
                link.openChannel(wallpaperService, JSONObject().put("id", wallpaper.id).toString())
            } catch (_: Exception) {
                return null
            }
            return try {
                val data = java.io.ByteArrayOutputStream(wallpaper.bytes)
                while (true) {
                    val chunk = channel.recv() ?: break
                    data.write(chunk)
                    if (data.size() > wallpaper.bytes) {
                        try { channel.close() } catch (_: Exception) { }
                        return null
                    }
                }
                data.toByteArray()
            } catch (_: Exception) {
                null
            } finally {
                try { channel.close() } catch (_: Exception) { }
            }
        }
    }

    val latest: MutableMap<String, MacAppearance> = linkedMapOf()
    var focusedMacId: String? = null
        private set
    var pictureFetch: Job? = null
        private set

    private val fetchers = mutableMapOf<String, suspend (MacAppearanceWallpaper) -> ByteArray?>()

    @Synchronized
    fun focus(macId: String?) {
        pictureFetch?.cancel()
        pictureFetch = null
        focusedMacId = macId
        val appearance = macId?.let(latest::get) ?: return
        theme.apply(appearance)
        fetchPicture(appearance, macId)
    }

    /** Drop frames and fetchers that no longer belong to the authenticated team's Mac set. */
    @Synchronized
    fun retain(macIds: Set<String>) {
        val stale = latest.keys - macIds
        stale.forEach { latest.remove(it); fetchers.remove(it) }
        if (focusedMacId != null && focusedMacId !in macIds) focus(null)
    }

    /** Applies one `appearance` frame and starts the focused Mac's picture fetch if necessary. */
    @Synchronized
    fun apply(
        message: ByteArray,
        macId: String,
        fetch: (suspend (MacAppearanceWallpaper) -> ByteArray?)? = null,
    ) {
        val appearance = MacAppearance.decode(message) ?: return
        latest[macId] = appearance
        if (fetch != null) fetchers[macId] = fetch
        terminalSink?.invoke(appearance, macId)
        if (macId != focusedMacId) return
        theme.apply(appearance)
        fetchPicture(appearance, macId)
    }

    /** Reads a Mac's appearance stream until the channel closes. */
    suspend fun read(session: LiveSession, macId: String, ready: () -> Unit) {
        val channel = session.channel(service, macId = macId)
        try {
            while (true) {
                val message = channel.recv() ?: break
                ready()
                apply(message, macId) { wallpaper -> fetch(wallpaper, session.link(macId)) }
            }
        } finally {
            withContext(NonCancellable) { runCatching { channel.close() } }
        }
    }

    @Synchronized
    private fun fetchPicture(appearance: MacAppearance, macId: String) {
        pictureFetch?.cancel()
        pictureFetch = null
        val wallpaper = appearance.chatWallpaper ?: return
        val fetch = fetchers[macId] ?: return
        if (!theme.needsChatWallpaper(appearance)) return
        pictureFetch = feedScope.launch {
            val bytes = fetch(wallpaper)?.let { verified(it, wallpaper) }
            if (!isActive || bytes == null) return@launch
            synchronized(this@MacAppearanceFeed) {
                if (macId != focusedMacId || latest[macId] != appearance) return@synchronized
                theme.apply(appearance, bytes)
            }
        }
    }

    override fun close() {
        pictureFetch?.cancel()
        pictureFetch = null
        feedScope.cancel()
    }
}
