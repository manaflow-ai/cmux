package dev.cmux.android

import androidx.compose.runtime.*
import androidx.compose.ui.geometry.Offset
import com.sun.jna.Memory
import org.json.JSONArray
import org.json.JSONObject
import uniffi.cmux_mobile_link_ffi.vncJson

internal data class StreamShortcut(val name: String, val usage: Int, val modifiers: List<Int>)

private const val COMMAND = 0xe3
private const val CONTROL = 0xe0

/** HID codes match MacShortcutsBar. Translation to VNC keysyms is shared with iOS. */
internal val streamShortcuts = listOf(
    StreamShortcut("Spotlight", 0x2c, listOf(COMMAND)),
    StreamShortcut("Escape", 0x29, emptyList()),
    StreamShortcut("Control-Option-Delete", 0x4c, listOf(CONTROL, 0xe2)),
    StreamShortcut("Mission Control", 0x52, listOf(CONTROL)),
    StreamShortcut("App Windows", 0x51, listOf(CONTROL)),
    StreamShortcut("Switch App", 0x2b, listOf(COMMAND)),
    StreamShortcut("Copy", 0x06, listOf(COMMAND)),
    StreamShortcut("Paste", 0x19, listOf(COMMAND)),
    StreamShortcut("Undo", 0x1d, listOf(COMMAND)),
    StreamShortcut("Select All", 0x04, listOf(COMMAND)),
    StreamShortcut("New Tab", 0x17, listOf(COMMAND)),
    StreamShortcut("Close Window", 0x1a, listOf(COMMAND)),
    StreamShortcut("Quit App", 0x14, listOf(COMMAND)),
    StreamShortcut("Screenshot", 0x21, listOf(COMMAND, 0xe1)),
    StreamShortcut("Force Quit", 0x29, listOf(COMMAND, 0xe2)),
    StreamShortcut("Lock Screen", 0x14, listOf(CONTROL, COMMAND)),
)

internal class StreamInput(
    private val viewOnly: Boolean,
    private val imageDelivery: (suspend (String) -> Boolean)? = null,
    private val deliver: (String) -> Unit,
) {
    var pointer by mutableStateOf(Offset(0.5f, 0.5f))
        private set
    var displays by mutableStateOf<List<String>>(emptyList())
        private set
    var selected by mutableIntStateOf(0)
        private set
    var state by mutableStateOf("")
        private set
    var supportsImage by mutableStateOf(false)
        private set
    var pasteStatus by mutableStateOf("")
        private set
    private var pasteId: String? = null
    private var capabilities = JSONArray()

    fun receive(text: String) {
        val result = screenRule("host_read", JSONObject().put("text", text))
        val message = result.optJSONObject("message") ?: return
        when (message.optString("t")) {
            "displays" -> {
                val list = message.optJSONArray("displays") ?: return
                displays = List(list.length()) { index ->
                    val item = list.optJSONObject(index)
                    "Display ${index + 1} · ${item?.optInt("w")} × ${item?.optInt("h")}"
                }
                selected = message.optInt("current")
            }
            "caps" -> {
                capabilities = result.optJSONArray("capabilities") ?: JSONArray()
                supportsImage = !viewOnly && (0 until capabilities.length()).any { capabilities.optString(it) == "paste-image" }
            }
            "paste-image" -> if (pasteId != null && message.optString("id") == pasteId) {
                pasteStatus = when (result.optString("pasteImageOutcome")) {
                    "pasted" -> "Image pasted on Mac"
                    "refused" -> "The Mac couldn’t paste this image."
                    else -> "The image didn’t finish sending."
                }
                pasteId = null
            }
            "source" -> state = result.text("sourceState").orEmpty()
            "telepointers" -> message.optJSONObject("person")?.let { point ->
                pointer = Offset(point.optDouble("x", 0.5).toFloat().coerceIn(0f, 1f),
                    point.optDouble("y", 0.5).toFloat().coerceIn(0f, 1f))
            }
        }
    }

    fun dismissPaste() {
        pasteStatus = ""
        pasteId = null
    }

    suspend fun paste(packets: List<JSONObject>) {
        if (viewOnly || pasteId != null) return
        if (packets.isEmpty()) {
            pasteStatus = "Couldn’t read that text or image."
            return
        }
        if (packets.all { it.optString("t") == "text" }) {
            packets.forEach(::submit)
            return
        }
        if (!supportsImage || imageDelivery == null) {
            pasteStatus = "This Mac doesn’t support image paste."
            return
        }
        val id = packets.first().optString("id").takeIf { it.isNotBlank() } ?: return
        pasteId = id
        pasteStatus = "Sending image…"
        for (packet in packets) {
            if (pasteId != id) return
            if (!supportsImage || packet.optString("t") != "paste-image" || packet.optString("id") != id ||
                !imageDelivery.invoke(packet.toString())) {
                pasteStatus = "The image didn’t finish sending."
                pasteId = null
                return
            }
        }
        kotlinx.coroutines.delay(15_000)
        if (pasteId == id) {
            pasteStatus = "The Mac hasn’t confirmed the paste."
            pasteId = null
        }
    }

    private fun submit(input: JSONObject) {
        val result = screenRule("input_read", JSONObject().put("text", input.toString())
            .put("backendCapabilities", capabilities).put("viewOnly", viewOnly))
        if (result.optString("delivery") in setOf("handle", "selectDisplay")) {
            deliver(result.getJSONObject("input").toString())
        }
    }

    fun move(at: Offset, buttons: Int) {
        if (viewOnly) return
        pointer = Offset(at.x.coerceIn(0f, 1f), at.y.coerceIn(0f, 1f))
        submit(JSONObject().put("t", "move").put("x", pointer.x.toDouble())
            .put("y", pointer.y.toDouble()).put("b", buttons))
    }

    private var remainder = Offset.Zero

    fun scroll(delta: Offset, pixelsPerPoint: Float = 1f) {
        if (viewOnly) return
        val pixels = (0 until capabilities.length()).any { capabilities.optString(it) == "scroll-px" }
        val translation = StreamDelta().apply {
            x = delta.x.toDouble()
            y = delta.y.toDouble()
        }
        Memory(32).use { buffer ->
            buffer.setDouble(0, remainder.x.toDouble())
            buffer.setDouble(8, remainder.y.toDouble())
            val result = trackpadABI.cmux_screen_scroll_quantize(buffer, translation, if (pixels) 1 else 0,
                pixelsPerPoint.toDouble(), buffer.share(16), buffer.share(24))
            if (result != 0) return
            remainder = Offset(buffer.getDouble(0).toFloat(), buffer.getDouble(8).toFloat())
            val dx = buffer.getLong(16)
            val dy = buffer.getLong(24)
            if (dx == 0L && dy == 0L) return
            val input = screenRule("scroll_input", JSONObject().put("x", pointer.x.toDouble())
                .put("y", pointer.y.toDouble()).put("dx", dx).put("dy", dy).put("pixels", pixels))
            submit(JSONObject(input.getString("text")))
        }
    }

    private fun keySymbol(usage: Int): Long =
        JSONObject(vncJson("vnc_keysym", JSONObject().put("hidUsage", usage).toString())).getLong("keysym")

    fun shortcut(command: StreamShortcut) {
        if (viewOnly) return
        submit(JSONObject().put("t", "chord").put("k", keySymbol(command.usage))
            .put("m", JSONArray(command.modifiers.map(::keySymbol))))
    }

    fun key(name: String) {
        val usage = when (name) {
            "Tab" -> 0x2b
            "Enter" -> 0x28
            "Backspace" -> 0x2a
            else -> return
        }
        shortcut(StreamShortcut(name, usage, emptyList()))
    }

    fun type(text: String) = submit(JSONObject().put("t", "text").put("s", text))
    fun refresh() = submit(JSONObject().put("t", "refresh"))
    fun display(index: Int) = submit(JSONObject().put("t", "display").put("i", index))
    fun quality(id: String) = deliver(JSONObject().put("t", "quality").put("s", id).toString())

    fun frameRate(fps: Int) {
        deliver(screenRule("frame_rate_input", JSONObject().put("fps", fps)).getString("text"))
    }

    fun viewport(edge: Int, pinch: Boolean) {
        val event = screenRule("view_input", JSONObject().put("longEdge", edge).put("pinch", pinch))
        deliver(event.getString("text"))
    }
}
