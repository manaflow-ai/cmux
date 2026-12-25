package dev.cmux.android

import java.io.IOException
import java.util.Base64
import java.util.UUID
import org.json.JSONArray
import org.json.JSONObject

/** Surface numbers are local to both a Mac and one generation of its daemon. */
internal data class TerminalPlace(
    val mac: String,
    val surface: Int,
    val generation: String?,
    val terminal: String?,
    val cwd: String?,
    /** Durable tab id used by terminal-by-tab-v1 when slim-v2 omits identity. */
    val tabResource: String? = null,
) {
    companion object {
        fun from(rows: List<JSONObject>, mac: String?, id: String, pinned: String? = null): TerminalPlace? {
            val surface = id.removePrefix("s").toIntOrNull()?.takeIf { it >= 0 } ?: return null
            if (mac.isNullOrBlank()) return null
            for (workspace in rows) {
                if (workspace.text("macId") != mac) continue
                for (screen in workspace.objects("screens")) for (pane in screen.objects("panes")) {
                    for (tab in pane.objects("tabs")) {
                        val kind = tab.text("kind")
                        if (kind != "pty" && kind != "remote-terminal") continue
                        val slot = (tab.opt("surface") as? Number)?.toInt()?.takeIf { it >= 0 } ?: continue
                        val terminal = tab.text("terminal_resource_id") ?: tab.text("terminal_id")
                        val matches = when {
                            pinned == null -> slot == surface
                            pinned.startsWith("tab_") -> pinned == tab.text("tab_resource_id")
                            else -> terminal == pinned
                        }
                        if (!matches) continue
                        if (tab.optBoolean("dead") && (kind != "pty" || tab.optJSONObject("relaunch")?.optBoolean("on_show") != true)) return null
                        return TerminalPlace(
                            mac, slot, workspace.text("generation"), terminal,
                            tab.text("cwd")?.takeIf { it.startsWith("/") },
                            tab.text("tab_resource_id"),
                        )
                    }
                }
            }
            return null
        }

        private fun JSONObject.objects(key: String): List<JSONObject> {
            val items = optJSONArray(key) ?: return emptyList()
            return (0 until items.length()).mapNotNull { items.optJSONObject(it) }
        }
    }

    // A slim-v2 row omits the terminal id even after resolve-terminal returns
    // it. Only the same durable tab may vouch for that missing id. A generation
    // or surface change still requires a new attach before sending any input.
    fun matchesListing(listed: TerminalPlace?): Boolean {
        listed ?: return false
        if (listed.terminal == null && terminal != null && tabResource == null) return false
        return listed.copy(
            terminal = listed.terminal ?: terminal,
            generation = listed.generation ?: generation,
            cwd = cwd,
        ) == this
    }

    fun params(): JSONObject = JSONObject().put("surface", surface)

    val canResolve: Boolean get() = terminal?.startsWith("term_") == true || tabResource?.startsWith("tab_") == true

    // A daemon restart can move the same terminal to another surface. A
    // different terminal in the old slot must never receive the queued keys.
    fun sameTerminal(other: TerminalPlace): Boolean = mac == other.mac && when {
        terminal != null -> terminal == other.terminal
        else -> tabResource != null && tabResource == other.tabResource
    }

    fun resolve(reply: JSONObject): TerminalPlace {
        if (reply.text("lifecycle") in listOf("exited", "tombstoned")) throw TerminalEnded("Process exited")
        val resolved = reply.text("terminal_resource_id") ?: reply.text("terminal_id")
        if (resolved != null && terminal != null && resolved != terminal) throw TerminalEnded()
        val tab = reply.text("tab_resource_id")
        if (tab != null && tabResource != null && tab != tabResource) throw TerminalEnded()
        val current = (reply.opt("surface") as? Number)?.toInt()?.takeIf { it >= 0 }
            ?: throw LiveError("unknown_surface")
        return copy(
            surface = current,
            generation = reply.text("generation") ?: generation,
            terminal = resolved ?: terminal,
            tabResource = tab ?: tabResource,
        )
    }

    fun attach(
        features: Set<String>, history: Int?, size: TerminalGrid? = null, resume: TerminalHybridCursor? = null,
    ): JSONObject = params().apply {
        if (resume != null && "agent-cli-hybrid-v1" in features && (history == null || history == 0)) {
            put("hybrid_stream", resume.stream).put("hybrid_frame", resume.frame)
        }
        if ("attach-initial-size" in features && size != null) put("cols", size.cols).put("rows", size.rows)
        if ("attach-identity-v1" in features && terminal?.startsWith("term_") == true) {
            // Never allow a restored surface number with no corresponding generation to attach.
            if (generation == null) throw TerminalEnded()
            put("expected_generation", generation)
            put("expected_terminal_id", terminal)
        }
        if ("attach-replay-history-rows-v1" in features && history != null) {
            put("replay_history_rows", history)
        }
    }

    fun input(features: Set<String>, bytes: ByteArray, submit: Boolean): JSONObject = params().apply {
        if (submit && "send-expect-agent-v1" !in features && bytes.any { it == 10.toByte() || it == 13.toByte() }) {
            // A legacy daemon cannot protect embedded Returns from a shell interpreting
            // them as separate commands. Leave the draft intact instead.
            throw LiveError("unsupported_multiline")
        }
        if (submit && "send-expect-agent-v1" in features) {
            put("text", bytes.decodeToString()).put("paste", true).put("submit", true)
        } else {
            val value = if (submit) bytes + 13.toByte() else bytes
            put("bytes", Base64.getEncoder().encodeToString(value))
        }
        if ("send-key-v1" in features) put("key", UUID.randomUUID().toString())
    }
}

internal const val TERMINAL_GONE = "This terminal is no longer open on the Mac"
internal class TerminalEnded(val line: String = TERMINAL_GONE) : IOException()
internal class TerminalHybridLost : IOException()

/** A detached view and an ended process have separate lifetimes on the Mac. */
internal sealed interface TerminalDetach {
    data object Reattach : TerminalDetach
    data class Held(val line: String) : TerminalDetach
    data object Ended : TerminalDetach

    companion object {
        fun from(event: JSONObject, canResolve: Boolean): TerminalDetach = when (event.text("reason")) {
            "network", "host-shutdown" -> Reattach
            "superseded" -> Held("Opened in another view")
            "disconnected-by" -> {
                val by = event.optJSONObject("by")
                val name = sequenceOf("device_name", "display_name").mapNotNull { key ->
                    by?.text(key)?.filterNot { it.isISOControl() || it in '\u202a'..'\u202e' || it in '\u2066'..'\u2069' }
                        ?.trim()?.take(80)?.takeIf(String::isNotBlank)
                }.firstOrNull()
                Held(if (name == null) "Taken over on another device" else "Taken over by $name")
            }
            else -> if (canResolve) Reattach else Ended
        }
    }
}

/** A channel that held for five seconds earns an immediate retry. Repeated
 * short-lived attaches back off independently of failed handshakes. */
internal class TerminalRetries {
    private var failures = 0
    private var quickDrops = 0
    private val backoff = longArrayOf(250, 500, 1_000, 2_000, 4_000, 8_000)
    val missingOnMac get() = failures + 1 >= backoff.size

    fun nextDelayMs(attachedForNs: Long?): Long? {
        if (attachedForNs == null) return backoff.getOrNull(failures++)
        failures = 0
        if (attachedForNs >= 5_000_000_000L) quickDrops = 0
        if (quickDrops++ == 0) return 0L
        return backoff.getOrNull(quickDrops - 2)
    }
}

internal data class TerminalGrid(val cols: Int, val rows: Int) {
    init {
        require(cols in 1..2048 && rows in 1..2048 && cols * rows <= 262_144)
    }
}

/** Claims belong to the page that is both visible and receiving input. */
internal fun terminalClaim(
    view: TerminalGrid?, fit: Boolean, alternate: Boolean,
    resumed: Boolean, focused: Boolean, tabVisible: Boolean, chat: Boolean,
): TerminalGrid? = view?.takeIf { (fit || alternate) && resumed && focused && tabVisible && !chat }

internal sealed interface TerminalEvent {
    data class Bytes(
        val data: ByteArray,
        val reset: TerminalGrid? = null,
        val omitted: Int = 0,
        val resize: TerminalGrid? = null,
        val hybridCursor: TerminalHybridCursor? = null,
    ) : TerminalEvent
    data class Sizing(val data: JSONObject) : TerminalEvent
    data class Detached(val disposition: TerminalDetach) : TerminalEvent
    data object Resync : TerminalEvent
}

/** Control adapter for DaemonTerminalEvents. Ghostty owns all byte/escape interpretation. */
internal class TerminalStream(
    private val surface: Int,
    resume: TerminalHybridCursor? = null,
    private val wantsHybrid: Boolean = resume != null,
    private val canResolve: Boolean = false,
) {
    private var size: TerminalGrid? = null
    private var hybrid = TerminalHybridStream(resume)
    private var last = resume
    private var prelude = byteArrayOf()
    var drawingHybrid = false
        private set

    private companion object {
        // ScreenModes::changes emits one DEC sequence per mode. A terminal can
        // also group modes in a single CSI. Only input modes preserve old cells.
        val numbers = listOf(1, 1000, 1002, 1003, 1004, 1005, 1006, 1015, 2004)
        val resetInputModes = ("\u001b[?" + numbers.joinToString(";") + "l").toByteArray()
        fun modes(allowed: List<Int>): Regex {
            val mode = allowed.joinToString("|", "(?:", ")")
            return Regex("""(?:\x1b\[\?$mode(?:;$mode)*[hl])+""")
        }
        val inputModes = modes(numbers)
        val screenModes = modes(numbers + 1049)
    }

    fun read(event: JSONObject): TerminalEvent? {
        if (event.has("surface") && event.optInt("surface", -1) != surface) return null
        return when (val kind = event.text("event")) {
            "vt-state", "resized" -> {
                val next = TerminalGrid(event.getInt("cols"), event.getInt("rows"))
                if (kind == "resized" && size == next) return null
                hybrid = TerminalHybridStream()
                prelude = byteArrayOf()
                drawingHybrid = false
                last = null
                size = next
                val body = if (kind == "resized" && event.has("replay")) "replay" else "data"
                val bytes = event.bytes(body)
                val pending = event.bytes("pending")
                TerminalEvent.Bytes(
                    if (pending.isEmpty()) bytes else bytes + pending,
                    next, event.optInt("history_rows_omitted", 0).coerceAtLeast(0),
                )
            }
            "output" -> {
                val bytes = event.bytes("data")
                if (bytes.isEmpty()) return null
                val data = if (prelude.isEmpty()) bytes else prelude + bytes
                if (wantsHybrid && size == null && data.size <= 256 && screenModes.matches(data.decodeToString())) {
                    // Reset before applying the first screen and mode sequences,
                    // even when several came together or in separate packets.
                    prelude = data
                    return null
                }
                prelude = byteArrayOf()
                if (last != null && (data.size > 256 || !inputModes.matches(data.decodeToString()))) last = null
                TerminalEvent.Bytes(data, hybridCursor = last)
            }
            "size-state" -> event.optJSONObject("state")?.let { TerminalEvent.Sizing(it) }
            "detached" -> TerminalEvent.Detached(TerminalDetach.from(event, canResolve))
            "overflow" -> TerminalEvent.Resync
            "agent-cli-frame", "agent-cli-lean" -> {
                val frame = hybrid.decode(event) ?: throw TerminalHybridLost()
                val next = TerminalGrid(frame.columns, frame.rows)
                val first = size == null
                // A switch or raw PTY output destroys the cell base even if the
                // decoder still has a matching frame number and style dictionary.
                if (frame.base != null && (last == null ||
                        prelude.isNotEmpty() && !inputModes.matches(prelude.decodeToString()))) throw TerminalHybridLost()
                val bytes = frame.terminalBytes() ?: throw TerminalHybridLost()
                // On resume the daemon reasserts enabled input modes only.
                val prefix = if (first && frame.base != null) resetInputModes + prelude else prelude
                val data = if (prefix.isEmpty()) bytes else prefix + bytes
                prelude = byteArrayOf()
                drawingHybrid = true
                val cursor = TerminalHybridCursor(frame.stream, frame.frame, next)
                // A rejected resume starts over. An accepted resume must keep the old
                // grid and alternate screen. Later keyframes keep the input modes.
                val reset = next.takeIf { first && frame.base == null }
                val resize = next.takeIf { !first && it != size }
                size = next
                last = cursor
                TerminalEvent.Bytes(data, reset = reset, resize = resize, hybridCursor = cursor)
            }
            null -> if (drawingHybrid) throw TerminalHybridLost() else null
            else -> null
        }
    }

    private fun JSONObject.bytes(field: String): ByteArray {
        val encoded = text(field) ?: return byteArrayOf()
        return Base64.getDecoder().decode(encoded)
    }
}

internal fun terminalCapabilities(info: JSONObject): Set<String> {
    val list = info.optJSONArray("capabilities") ?: return emptySet()
    return (0 until list.length()).map { list.getString(it) }.toSet()
}

internal fun terminalClientInfo(hybrid: Boolean = false): JSONObject = JSONObject()
    .put("name", "cmux Android").put("kind", "android").put("device_kind", "android")
    .put("capabilities", JSONArray(listOf(
        "size-lease-v2", "size-lease-v1", "shared-sizing-v1", "host-grid-view-v1",
        "terminal-pending-sequence-v1", "open-device-kinds-v1",
    ) + if (hybrid) listOf("agent-cli-hybrid-v1", "agent-cli-hybrid-v2") else emptyList()))
