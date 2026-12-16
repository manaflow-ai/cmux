package dev.cmux.android

import kotlin.math.min
import kotlin.math.roundToInt
import org.json.JSONArray
import org.json.JSONObject

/** Content coordinates exclude any black bars around the source. */
internal data class StreamRect(val width: Int, val height: Int) {
    fun fraction(x: Float, y: Float, picture: StreamRect): Pair<Float, Float> {
        if (width <= 0 || height <= 0 || picture.width <= 0 || picture.height <= 0) return 0f to 0f
        val scale = min(width.toFloat() / picture.width, height.toFloat() / picture.height)
        val dx = (x - width / 2f) / (picture.width * scale) + 0.5f
        val dy = (y - height / 2f) / (picture.height * scale) + 0.5f
        return dx.coerceIn(0f, 1f) to dy.coerceIn(0f, 1f)
    }

    fun cssSize(density: Float) = StreamRect(
        (width / density).roundToInt().coerceAtLeast(64),
        (height / density).roundToInt().coerceAtLeast(64),
    )

    fun screen(density: Float): JSONObject = with(cssSize(density)) {
        JSONObject().put("css_width", width).put("css_height", height)
    }
        .put("scale", density.coerceIn(1f, 2f).toDouble())
        .put("refresh_hz", 60)
        .put("color_space", "srgb")
}

/** Android input adapter for RemoteBrowserWire. BrowserStream owns delivery, retransmit and sequencing. */
internal object StreamWire {
    fun surface(tab: String) = if (tab.isNotEmpty() && tab.all { it in '0'..'9' }) "s$tab" else tab

    /** A Mac page may open its own source. Reject nested schemes, intents and credentials,
     * and keep the view-source prefix off Android's native WebView. */
    fun remoteAddress(raw: String): String? {
        val source = raw.startsWith("view-source:", ignoreCase = true)
        val address = if (source) raw.substringAfter(':') else raw
        if (!address.startsWith("https://", true) && !address.startsWith("http://", true)) return null
        val normalized = BrowserUrlPolicy.normalize(address) ?: return null
        return if (source) "view-source:$normalized" else normalized
    }

    // The host has already decided which tab requests to offer. user_gesture is metadata,
    // including on background windows launched by a page.
    fun newTabUrl(event: JSONObject): String? = remoteAddress(event.optString("url"))

    fun findResult(event: JSONObject, searching: Boolean, query: String): String? {
        if (!searching || query.isEmpty()) return null
        val matches = (event.opt("matches") as? Number)?.toInt()?.coerceAtLeast(0) ?: return null
        val active = (event.opt("active") as? Number)?.toInt()?.coerceIn(0, matches) ?: return null
        return "$active of $matches"
    }

    fun closesPage(event: JSONObject): Boolean = when (event.optString("t")) {
        "rb.state" -> event.optString("state") in setOf("crashed", "closed")
        "refused", "ended", "rb.closed" -> true
        else -> false
    }

    /** A cancel must match both the prompt's type and its token. */
    fun prompt(current: JSONObject?, event: JSONObject): JSONObject? {
        val token = (event.opt("token") as? Number)?.toLong() ?: return current
        val name = event.optString("t")
        return when (name) {
            "rb.dialog.show" -> if (event.optJSONObject("dialog")?.optString("kind") in
                setOf("prompt", "alert", "confirm", "beforeunload")) event else current
            "rb.menu.show" -> if (event.optJSONObject("menu")?.optString("kind") in
                setOf("context", "select")) event else current
            "rb.menu.cancel", "rb.dialog.cancel" -> current?.takeUnless {
                it.optLong("token") == token && it.optString("t") == name.removeSuffix(".cancel") + ".show"
            }
            else -> current
        }
    }

    fun visible(tabVisible: Boolean, appActive: Boolean): Boolean = tabVisible && appActive

    private fun event(name: String) = JSONObject().put("e", name).put("surface", 0)
    fun message(name: String) = JSONObject().put("t", "rb.$name")

    fun open(tab: String, screen: JSONObject) = message("open")
        .put("tab", tab).put("viewer", "phone").put("profile", "default")
        .put("screen", screen)
        .put("caps", JSONObject().put("codecs", JSONArray().put("h264"))
            .put("tile_codecs", JSONArray()).put("max_fps", 60))

    fun pointer(kind: String, x: Float, y: Float) = event("pointer")
        .put("kind", kind).put("x", x.toDouble()).put("y", y.toDouble())
        .put("button", 0).put("buttons", if (kind == "up") 0 else 1)
        .put("click_count", 1).put("modifiers", 0).put("pointer_type", "mouse")

    fun wheel(x: Float, y: Float, dx: Float, dy: Float, phase: String, momentum: String = "none") = event("wheel")
        .put("x", x.toDouble()).put("y", y.toDouble())
        .put("dx", dx.toDouble()).put("dy", dy.toDouble())
        .put("phase", phase).put("momentum_phase", momentum)
        .put("precise", true).put("modifiers", 0)

    fun pinch(phase: String, scale: Float, x: Float, y: Float) = event("pinch")
        .put("phase", phase).put("scale", scale.toDouble()).put("x", x.toDouble()).put("y", y.toDouble())

    fun button(name: String) = event("button").put("button", name)
    fun text(value: String) = event("ime_commit").put("text", value).put("replacement", JSONObject.NULL)
    fun key(name: String, down: Boolean): JSONObject {
        val text = when (name) {
            "Enter" -> "\r"
            "Tab" -> "\t"
            else -> ""
        }
        val key = when (name) {
            "SelectAll" -> "a"
            "Copy" -> "c"
            "Cut" -> "x"
            "Undo" -> "z"
            else -> null
        }
        val commands = JSONArray()
        if (down && key != null) commands.put(JSONObject().put("name", name).put("value", ""))
        return event("key").put("code", if (key == null) name else "Key${key.uppercase()}")
            .put("key", key ?: name).put("down", down)
            .put("text", text).put("unmodified_text", text).put("modifiers", if (key == null) 0 else 8)
            .put("repeat", false).put("location", 0).put("edit_commands", commands)
    }
}

internal fun screenRule(name: String, request: JSONObject = JSONObject()): JSONObject =
    JSONObject(RustMobileApi.screen("screen_stream_$name", request.toString()))
