package dev.cmux.android

import com.cmuxterm.mobile.ffi.TerminalGridSize
import com.cmuxterm.mobile.ffi.TerminalSizingMode
import com.cmuxterm.mobile.ffi.TerminalSizingState
import com.cmuxterm.mobile.ffi.terminalSizingPolicy
import com.cmuxterm.mobile.ffi.terminalSizingStateFromJson
import java.io.IOException
import java.util.concurrent.atomic.AtomicLong
import java.util.concurrent.atomic.AtomicReference
import kotlinx.coroutines.*
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.flow.*
import org.json.JSONObject

internal data class TerminalSend(
    val data: ByteArray,
    val submit: Boolean,
    val typeWithReturn: Boolean = false,
    val acknowledge: ((Boolean) -> Unit)? = null,
) {
    private val queued = System.nanoTime()
    val stale get() = System.nanoTime() - queued > 10_000_000_000L
}

internal enum class TerminalPhase {
    CONNECTING, READY, OFFLINE, RECONNECTING, CLOSED, REFUSED, ERROR, RENDER_ERROR,
}

/** The dimensions we measured, clamped by the same policy the daemon uses. */
internal fun TerminalGrid.hostSize(): TerminalGrid {
    val fixed = terminalSizingPolicy(
        TerminalSizingMode.FIXED, emptyList(), TerminalGridSize(cols.toUShort(), rows.toUShort()),
    ).fixed ?: return this
    return TerminalGrid(fixed.cols.toInt(), fixed.rows.toInt())
}

/**
 * Lifetime of one attach, pinned to the workspace's original Mac. Keystrokes use the
 * link's input lane once open, independent of the terminal's output backlog. Responses
 * can pass output, but the render queue never reorders events or silently drops bytes.
 */
internal class TerminalSession(
    private val session: LiveSession,
    private val requested: TerminalPlace,
    private val history: Int?,
    private val deviceId: String,
    private val hybrid: Boolean = false,
    private val resume: TerminalHybridCursor? = null,
    private val reattaching: Boolean = false,
) {
    val viewport = MutableStateFlow<TerminalGrid?>(null)
    val sizing = MutableStateFlow<TerminalSizingState?>(null)
    val selfParticipant = MutableStateFlow<String?>(null)
    val phase = MutableStateFlow(TerminalPhase.CONNECTING)
    private val input = Channel<TerminalSend>(256, onUndeliveredElement = { it.acknowledge?.invoke(false) })

    fun submit(item: TerminalSend): Boolean =
        phase.value == TerminalPhase.READY && input.trySend(item).isSuccess

    private fun updateSizing(packet: JSONObject) {
        val state = try {
            terminalSizingStateFromJson(packet.toString())
        } catch (_: Exception) {
            // An older host may publish only a partial state. Its bytes are still authoritative.
            return
        }
        sizing.update { previous ->
            if (previous != null && previous.generation > state.generation) previous else state
        }
    }

    private suspend fun openInput(current: AtomicReference<LiveDaemon?>) {
        // Input is a second channel only after the authenticated attach succeeded. A
        // legacy link can still send on the original channel if the lane is unavailable.
        val channel = try {
            session.channel("daemon", lane = "input", macId = requested.mac)
        } catch (_: Exception) {
            currentCoroutineContext().ensureActive()
            return
        }
        val lane = LiveDaemon(LiveLines(channel))
        current.set(lane)
        try {
            lane.listen {}
        } catch (_: Exception) {
            currentCoroutineContext().ensureActive()
        } finally {
            current.compareAndSet(lane, null)
            withContext(NonCancellable) { runCatching { channel.close() } }
        }
    }

    suspend fun attach(write: suspend (TerminalPlace, TerminalEvent.Bytes) -> Unit) = withContext(Dispatchers.IO) {
        var place = requested
        val channel = session.channel("daemon", lane = "chat", macId = place.mac)
        val daemon = LiveDaemon(LiveLines(channel))
        val stream = AtomicReference(TerminalStream(place.surface))
        val events = Channel<TerminalEvent.Bytes>(512)
        val waiting = AtomicLong()
        val reader = launch {
            try {
                daemon.listen { line ->
                    when (val event = stream.get().read(line)) {
                        TerminalEvent.Ended -> throw TerminalEnded()
                        TerminalEvent.Resync -> throw IOException("Terminal needs a new replay")
                        is TerminalEvent.Sizing -> updateSizing(event.data)
                        is TerminalEvent.Bytes -> {
                            // A slow renderer must not wedge the reader behind a pending RPC reply.
                            if ((waiting.addAndGet(event.data.size.toLong()) > 4L * 1024 * 1024 && event.reset == null) ||
                                events.trySend(event).isFailure) {
                                throw IOException("Terminal buffer full")
                            }
                        }
                        null -> Unit
                    }
                }
            } catch (failure: LiveError) {
                // A lost lean frame may define styles or a cursor used by every
                // frame that follows it. Treat unreadable input as a failed frame.
                if (stream.get().drawingHybrid && failure.code == "invalid_reply") throw TerminalHybridLost()
                throw failure
            }
        }
        var claimed = false
        try {
            daemon.request("set-client-info", terminalClientInfo(hybrid).put("device_id", deviceId))
            val features = terminalCapabilities(daemon.request("identify"))
            val identity = requested.terminal?.takeIf { it.startsWith("term_") && "attach-identity-v1" in features }
            val tabIdentity = requested.tabResource?.takeIf { WorkspaceListCapabilities.TERMINAL_BY_TAB in features }
            suspend fun resolve() {
                val params = if (identity != null) JSONObject().put("terminal_id", identity)
                else JSONObject().put("tab", tabIdentity)
                val answer = daemon.request("resolve-terminal", params)
                place = requested.resolve(answer)
                stream.set(TerminalStream(place.surface))
                if (place != requested) session.refresh()
            }
            // A fresh list can name a parked shell that starts only at first attach.
            // Reattachments must verify the surface before accepting a replay.
            if ((identity != null || tabIdentity != null) && (reattaching || place.generation == null)) resolve()
            suspend fun attachPage(allowance: Int?, cursor: TerminalHybridCursor? = null): JSONObject {
                val initial = viewport.value?.hostSize()
                val eligible = cursor?.takeIf { hybrid && requested == place }
                val params = place.attach(features, allowance, initial, eligible)
                // Attach events can precede the RPC response. Set up the decoder before sending.
                stream.set(TerminalStream(place.surface, eligible?.takeIf { params.has("hybrid_frame") }, hybrid))
                if (params.has("cols")) claimed = true
                return daemon.request("attach-surface", params)
            }
            val attached = try {
                attachPage(history, resume)
            } catch (error: LiveError) {
                val rejected = error.code in setOf("refused", "attachment_generation_mismatch", "attachment_terminal_mismatch")
                if (!rejected) throw error
                // A terminal may have moved when the Mac restarted. Never strip its
                // identity on retry. A legacy lane can also refuse the history field.
                if (identity != null || tabIdentity != null) resolve()
                else if (resume == null && (history == null || "attach-replay-history-rows-v1" !in features)) throw error
                attachPage(null)
            }
            val participant = attached.text("participant")
            selfParticipant.value = participant
            attached.optJSONObject("size_state")?.let(::updateSizing)
            phase.value = TerminalPhase.READY
            coroutineScope {
                val inputLane = AtomicReference<LiveDaemon?>(null)
                launch { openInput(inputLane) }
                launch {
                    var lastActive = 0L
                    for (item in input) {
                        var accepted = false
                        try {
                            // Never send the surviving tail of an expired command.
                            if (item.stale) throw LiveError("input_expired")
                            val listed = TerminalPlace.from(session.workspaces.value, place.mac, place.surface.toString())
                            if (!place.matchesListing(listed)) {
                                throw TerminalEnded()
                            }
                            val params = try {
                                place.input(features, item.data, item.submit && !item.typeWithReturn)
                            } catch (failure: LiveError) {
                                if (failure.code == "unsupported_multiline") continue
                                throw failure
                            }
                            val target = inputLane.get() ?: daemon
                            target.request("send", params)
                            if (item.typeWithReturn) {
                                // One-line TUI commands such as :q are typed, never bracketed
                                // pastes. Return follows outside the program’s paste burst.
                                delay(250)
                                if (TerminalPlace.from(session.workspaces.value, place.mac, place.surface.toString()) != listed) {
                                    throw TerminalEnded()
                                }
                                target.request("send", place.input(features, byteArrayOf(13), false))
                            }
                            accepted = true
                        } finally {
                            // No blind retries of unacknowledged keystrokes or submissions.
                            item.acknowledge?.invoke(accepted)
                        }
                        val now = System.nanoTime()
                        if (participant != null && sizing.value?.owners?.contains(participant) == false &&
                            now - lastActive >= 1_000_000_000L) {
                            lastActive = now
                            daemon.request("note-size-activity", place.params())
                        }
                    }
                }
                launch {
                    viewport.collectLatest { view ->
                        if (view == null) {
                            if (claimed) daemon.request("release-surface-size", place.params())
                            claimed = false
                        } else {
                            val grid = view.hostSize()
                            while (isActive) {
                                claimed = true
                                val reply = daemon.request(
                                    "resize-surface", place.params().put("cols", grid.cols).put("rows", grid.rows),
                                )
                                if (reply.text("outcome") == "superseded") throw IOException("Terminal lease retired")
                                when {
                                    "size-lease-v2" in features -> delay(2_000)
                                    "size-lease-v1" in features -> delay(15_000)
                                    else -> break
                                }
                            }
                        }
                    }
                }
                for (event in events) {
                    waiting.addAndGet(-event.data.size.toLong())
                    write(place, event)
                }
            }
        } finally {
            input.cancel()
            events.cancel()
            // Disconnecting the daemon channel also releases a claim when the link died.
            withContext(NonCancellable) {
                if (claimed && reader.isActive) {
                    withTimeoutOrNull(750) { runCatching { daemon.request("release-surface-size", place.params()) } }
                }
                reader.cancel()
                runCatching { channel.close() }
            }
        }
        Unit
    }
}
