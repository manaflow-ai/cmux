package dev.cmux.android

import java.io.File
import android.content.SharedPreferences
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow
import androidx.compose.runtime.staticCompositionLocalOf
import kotlin.math.pow
import kotlin.math.roundToInt
import org.json.JSONArray
import org.json.JSONObject

/** The colors and metadata sent by one Mac's `appearance` service. */
internal data class MacAppearanceTheme(
    val background: String,
    val foreground: String,
    val palette: List<String>,
    val selectionBackground: String? = null,
    val selectionForeground: String? = null,
    val cursor: String? = null,
    val accent: String = "neutral",
    val accentColor: String? = null,
    val backgroundOpacity: Double = 1.0,
) {
    fun terminalLines(): List<String> = buildList {
        add("background = $background")
        add("foreground = $foreground")
        palette.forEachIndexed { index, color -> add("palette = $index=$color") }
        cursor?.let { add("cursor-color = $it") }
        selectionBackground?.let { add("selection-background = $it") }
        selectionForeground?.let { add("selection-foreground = $it") }
    }
}

internal data class MacAppearanceWallpaper(
    val id: String,
    val bytes: Int,
    val tintOpacity: Double,
)

internal data class MacAppearanceBubbles(
    val sent: String? = null,
    val sentText: String? = null,
    val received: String? = null,
    val receivedText: String? = null,
)

internal data class MacAppearanceChat(
    val background: String,
    val foreground: String,
    val backgroundOpacity: Double = 1.0,
    val wallpaper: String? = null,
    val bubbles: MacAppearanceBubbles? = null,
)

internal data class MacAppearance(
    val theme: MacAppearanceTheme,
    val wallpaper: MacAppearanceWallpaper? = null,
    val terminal: List<String>? = null,
    val chat: MacAppearanceChat? = null,
) {
    /** The wallpaper named by the chat look, if it is the frame's wallpaper. */
    val chatWallpaper: MacAppearanceWallpaper?
        get() = chat?.wallpaper?.let { id -> wallpaper?.takeIf { it.id == id } }

    fun encode(): ByteArray {
        val root = JSONObject().put("theme", theme.encode()).put("wallpaper", wallpaper?.encode() ?: JSONObject.NULL)
        terminal?.let { root.put("terminal", JSONArray(it)) }
        chat?.let { root.put("chat", it.encode()) }
        return root.toString().toByteArray(Charsets.UTF_8)
    }

    companion object {
        private val validAccents = setOf("neutral", "theme", "red", "green", "yellow", "blue", "magenta", "cyan", "art")

        fun decode(data: ByteArray): MacAppearance? = runCatching {
            decode(JSONObject(String(data, Charsets.UTF_8)))
        }.getOrNull()

        fun decode(root: JSONObject): MacAppearance? {
            val rawTheme = root.optJSONObject("theme") ?: return null
            val background = color(rawTheme, "background") ?: return null
            val foreground = color(rawTheme, "foreground") ?: return null
            val paletteJson = rawTheme.optJSONArray("palette") ?: return null
            if (paletteJson.length() != 8 && paletteJson.length() != 16) return null
            val palette = (0 until paletteJson.length()).map { color(paletteJson.optString(it)) ?: return null }
            val theme = MacAppearanceTheme(
                background = background,
                foreground = foreground,
                palette = palette,
                selectionBackground = colorOrNull(rawTheme, "selection_background"),
                selectionForeground = colorOrNull(rawTheme, "selection_foreground"),
                cursor = colorOrNull(rawTheme, "cursor"),
                accent = rawTheme.optString("accent", "neutral").takeIf(validAccents::contains) ?: "neutral",
                accentColor = colorOrNull(rawTheme, "accent_color"),
                backgroundOpacity = rawTheme.optDouble("background_opacity", 1.0).takeIf(Double::isFinite)?.coerceIn(0.0, 1.0) ?: 1.0,
            )
            val wallpaper = root.optJSONObject("wallpaper")?.let { value ->
                val id = value.optString("id").takeIf(::isHexId) ?: return@let null
                val bytes = value.optInt("bytes", -1).takeIf { it > 0 && it <= MacAppearanceFeed.maxWallpaperBytes } ?: return@let null
                val tint = value.optDouble("tint_opacity", 0.0).takeIf(Double::isFinite)?.coerceIn(0.0, 1.0) ?: 0.0
                MacAppearanceWallpaper(id, bytes, tint)
            }
            val terminal = root.optJSONArray("terminal")?.let { values ->
                (0 until values.length()).mapNotNull { values.optString(it).takeIf(String::isNotBlank) }
            }
            val chat = root.optJSONObject("chat")?.let { value ->
                val chatBackground = color(value, "background") ?: return@let null
                val chatForeground = color(value, "foreground") ?: return@let null
                val bubbles = value.optJSONObject("bubbles")?.let { b ->
                    MacAppearanceBubbles(
                        colorOrNull(b, "sent"), colorOrNull(b, "sent_text"),
                        colorOrNull(b, "received"), colorOrNull(b, "received_text"),
                    ).takeIf { it.sent != null || it.sentText != null || it.received != null || it.receivedText != null }
                }
                MacAppearanceChat(
                    chatBackground, chatForeground,
                    value.optDouble("background_opacity", 1.0).takeIf(Double::isFinite)?.coerceIn(0.0, 1.0) ?: 1.0,
                    value.optString("wallpaper").takeIf(::isHexId), bubbles,
                )
            }
            return MacAppearance(theme, wallpaper, terminal, chat)
        }

        internal fun isHexId(value: String): Boolean = value.isNotEmpty() && value.length <= 128 && value.all { it.code in 48..57 || it.lowercaseChar().code in 97..102 }
        internal fun color(value: String): String? = value.trim().takeIf { it.length == 7 && it[0] == '#' && it.drop(1).all { c -> c.code in 48..57 || c.lowercaseChar().code in 97..102 } }?.lowercase()
        private fun color(value: JSONObject, key: String): String? = color(value.optString(key))
        private fun colorOrNull(value: JSONObject, key: String): String? = value.optString(key).takeIf(String::isNotBlank)?.let(::color)
    }
}

private fun MacAppearanceTheme.encode() = JSONObject().put("background", background).put("foreground", foreground)
    .put("palette", JSONArray(palette)).put("accent", accent).put("background_opacity", backgroundOpacity).apply {
        selectionBackground?.let { put("selection_background", it) }
        selectionForeground?.let { put("selection_foreground", it) }
        cursor?.let { put("cursor", it) }
        accentColor?.let { put("accent_color", it) }
    }

private fun MacAppearanceWallpaper.encode() = JSONObject().put("id", id).put("bytes", bytes).put("tint_opacity", tintOpacity)

private fun MacAppearanceChat.encode() = JSONObject().put("background", background).put("foreground", foreground)
    .put("background_opacity", backgroundOpacity).apply {
        wallpaper?.let { put("wallpaper", it) }
        bubbles?.let {
            put("bubbles", JSONObject().apply {
                it.sent?.let { value -> put("sent", value) }
                it.sentText?.let { value -> put("sent_text", value) }
                it.received?.let { value -> put("received", value) }
                it.receivedText?.let { value -> put("received_text", value) }
            })
        }
    }

/** The small set of colors the Android chrome can consume without importing the Mac UI layer. */
internal data class MacAppearancePalette(
    val isDark: Boolean,
    val background: String,
    val foreground: String,
    val surface: String,
    val accent: String,
) {
    companion object {
        fun derive(theme: MacAppearanceTheme): MacAppearancePalette {
            val dark = relativeLuminance(theme.background) < relativeLuminance(theme.foreground)
            val surface = mix(theme.background, theme.foreground, if (dark) .07 else .02)
            val accent = theme.accentColor ?: theme.foreground
            return MacAppearancePalette(dark, theme.background, theme.foreground, surface, accent)
        }

        private fun relativeLuminance(hex: String): Double {
            val rgb = components(hex).map { it / 255.0 }
            fun linear(value: Double) = if (value <= .04045) value / 12.92 else ((value + .055) / 1.055).pow(2.4)
            return .2126 * linear(rgb[0]) + .7152 * linear(rgb[1]) + .0722 * linear(rgb[2])
        }

        private fun mix(from: String, toward: String, amount: Double): String {
            val a = components(from)
            val b = components(toward)
            return "#" + a.indices.joinToString("") { index -> "%02x".format((a[index] + (b[index] - a[index]) * amount).roundToInt().coerceIn(0, 255)) }
        }

        private fun components(hex: String): IntArray = intArrayOf(
            hex.substring(1, 3).toInt(16), hex.substring(3, 5).toInt(16), hex.substring(5, 7).toInt(16),
        )
    }
}

/** Durable appearance and one-picture cache. The file names are content ids, never peer paths. */
internal class MacAppearanceCache(private val folder: File) {
    private val appearanceFile get() = File(folder, "appearance.json")

    fun load(): MacAppearance? = appearanceFile.takeIf { it.isFile }?.readBytes()?.let(MacAppearance::decode)

    fun save(appearance: MacAppearance) {
        folder.mkdirs()
        File(folder, "appearance.json.tmp").apply { writeBytes(appearance.encode()); if (!renameTo(appearanceFile)) {
            appearanceFile.writeBytes(appearance.encode())
            delete()
        } }
        folder.listFiles().orEmpty().filter { it.name.startsWith("wallpaper-") }.forEach(File::delete)
    }

    fun chatWallpaperFile(id: String): File? = id.takeIf { MacAppearance.isHexId(it) }?.let { File(folder, "chat-wallpaper-$it.img") }
    fun chatWallpaper(id: String): ByteArray? = chatWallpaperFile(id)?.takeIf { it.isFile }?.readBytes()
    fun hasChatWallpaper(id: String): Boolean = chatWallpaperFile(id)?.isFile == true

    fun saveChatWallpaper(data: ByteArray, id: String) {
        val file = chatWallpaperFile(id) ?: return
        folder.mkdirs()
        File(folder, "${file.name}.tmp").apply { writeBytes(data); if (!renameTo(file)) {
            file.writeBytes(data)
            delete()
        } }
        folder.listFiles().orEmpty().filter { it.name.startsWith("chat-wallpaper-") && it != file }.forEach(File::delete)
    }

    fun removeChatWallpaper(id: String) { chatWallpaperFile(id)?.delete() }

    fun clear() {
        appearanceFile.delete()
        folder.listFiles().orEmpty().filter { it.name.startsWith("chat-wallpaper-") }.forEach(File::delete)
    }
}

/** Keep appearance files in the verified account lease's namespace, never in a shared account path. */
internal fun macAppearanceCache(identity: IdentityService, prefs: SharedPreferences, demo: Boolean): MacAppearanceCache {
    val namespace = if (demo) "demo" else (prefs as? AccountPreferenceLease)?.marker ?: "unbound"
    return MacAppearanceCache(File(identity.app.filesDir, "cmux-mac-appearance/$namespace"))
}

internal data class MacAppearanceState(
    val matchesMac: Boolean,
    val appearance: MacAppearance?,
    val palette: MacAppearancePalette?,
    val chatLook: MacAppearanceChat?,
    val wallpaper: ByteArray?,
)

internal val LocalMacAppearance = staticCompositionLocalOf<MacAppearanceThemeStore> {
    error("Missing Mac appearance store")
}

/** Current appearance state. Android UI wiring can observe this store and keep its own chrome stock. */
internal class MacAppearanceThemeStore(
    private val cache: MacAppearanceCache,
    matchesMac: Boolean = true,
    private val onMatchesMacChanged: ((Boolean) -> Unit)? = null,
) {
    private val _state = MutableStateFlow(MacAppearanceState(false, null, null, null, null))
    val state = _state.asStateFlow()

    var matchesMac: Boolean = matchesMac
        set(value) { field = value; onMatchesMacChanged?.invoke(value); publish() }
    var appearance: MacAppearance? = cache.load()
        private set
    var macPalette: MacAppearancePalette? = appearance?.let { MacAppearancePalette.derive(it.theme) }
        private set
    var chatWallpaperBytes: ByteArray? = appearance?.let { verifiedWallpaper(it) }
        private set
    private var chatWallpaperId: String? = appearance?.chatWallpaper?.id?.takeIf { chatWallpaperBytes != null }
    private var heldWallpaperId: String? = chatWallpaperId

    init { publish() }

    val chatLook: MacAppearanceChat?
        get() = appearance?.chat?.takeIf { matchesMac && macPalette != null }

    fun needsChatWallpaper(next: MacAppearance): Boolean {
        val id = next.chatWallpaper?.id ?: return false
        return matchesMac && id != heldWallpaperId && !cache.hasChatWallpaper(id)
    }

    @Synchronized fun apply(next: MacAppearance, chatWallpaper: ByteArray? = null) {
        appearance = next
        macPalette = MacAppearancePalette.derive(next.theme)
        cache.save(next)
        val id = next.chatWallpaper?.id
        if (chatWallpaper != null && id != null) {
            heldWallpaperId = id
            cache.saveChatWallpaper(chatWallpaper, id)
        }
        val loaded = verifiedWallpaper(next)
        chatWallpaperBytes = loaded
        chatWallpaperId = loaded?.let { id }
        publish()
    }

    @Synchronized fun clear() {
        forgetCurrent()
        cache.clear()
    }

    @Synchronized fun forgetCurrent() {
        appearance = null
        macPalette = null
        chatWallpaperBytes = null
        chatWallpaperId = null
        heldWallpaperId = null
        publish()
    }

    private fun publish() {
        _state.value = MacAppearanceState(matchesMac, appearance, macPalette, chatLook, chatWallpaperBytes)
    }

    private fun verifiedWallpaper(value: MacAppearance?): ByteArray? {
        val wallpaper = value?.chatWallpaper ?: return null
        val data = cache.chatWallpaper(wallpaper.id) ?: return null
        return MacAppearanceFeed.verified(data, wallpaper) ?: run {
            cache.removeChatWallpaper(wallpaper.id)
            null
        }
    }
}
