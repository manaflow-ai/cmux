package dev.cmux.android

import java.util.concurrent.atomic.AtomicBoolean
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import uniffi.cmux_mobile_link_ffi.AcpmuxSplitHandle
import uniffi.cmux_mobile_link_ffi.ChannelMessage

/** The small surface used by the Kotlin transport seam and its JVM tests. */
internal interface AcpmuxSplitPort : AutoCloseable {
    val id: UInt
    val hasSecondConnection: Boolean
    val secondOnChatLane: Boolean
    val hasBodyConnection: Boolean
    val bodyOnBodyLane: Boolean
    suspend fun send(data: ByteArray)
    suspend fun receive(): ChannelMessage
    suspend fun setOnScreen(sessions: List<String>)
    suspend fun chatsToMove(): List<String>
    suspend fun close(code: String, reason: String)
    override fun close()
}

/** Generated UniFFI implementation. Closing a split handle drops all three Rust writers. */
private class GeneratedAcpmuxSplitPort(private val handle: AcpmuxSplitHandle) : AcpmuxSplitPort {
    override val id get() = handle.id()
    override val hasSecondConnection get() = handle.hasSecondConnection()
    override val secondOnChatLane get() = handle.secondOnChatLane()
    override val hasBodyConnection get() = handle.hasBodyConnection()
    override val bodyOnBodyLane get() = handle.bodyOnBodyLane()
    override suspend fun send(data: ByteArray) = handle.send(data)
    override suspend fun receive() = handle.recv()
    override suspend fun setOnScreen(sessions: List<String>) = handle.setOnScreen(sessions)
    override suspend fun chatsToMove() = handle.chatsToMove()
    override suspend fun close(code: String, reason: String) = handle.close(code, reason)
    override fun close() = handle.close()
}

/**
 * A whole-message split Acpmux channel.
 *
 * Every operation which can emit bytes uses one mutex. This preserves the order
 * between a set-on-screen handover and a request, even when two Compose jobs call
 * into the same handle at once. A cancelled waiter leaves the queue untouched.
 * `ownerStillCurrent` is checked immediately before every operation so a late
 * callback from an old account cannot use a newly connected account's link.
 */
internal class AcpmuxSplitChannel internal constructor(
    private val port: AcpmuxSplitPort,
    private val ownerStillCurrent: suspend () -> Boolean = { true },
) : AutoCloseable {
    private val closed = AtomicBoolean(false)
    private val order = Mutex()

    val id: UInt get() = port.id
    val hasSecondConnection: Boolean get() = port.hasSecondConnection
    val secondOnChatLane: Boolean get() = port.secondOnChatLane
    val hasBodyConnection: Boolean get() = port.hasBodyConnection
    val bodyOnBodyLane: Boolean get() = port.bodyOnBodyLane

    private suspend fun checkOwner() {
        currentCoroutineContext().ensureActive()
        if (!ownerStillCurrent()) throw LinkFailure("unauthorized")
        if (closed.get()) throw LinkFailure("closed")
    }

    suspend fun send(data: ByteArray) = order.withLock {
        checkOwner()
        port.send(data)
    }

    suspend fun setOnScreen(sessions: List<String>) = order.withLock {
        checkOwner()
        port.setOnScreen(sessions.distinct().filter(String::isNotBlank).sorted())
    }

    suspend fun chatsToMove(): List<String> = order.withLock {
        checkOwner()
        port.chatsToMove().distinct()
    }

    suspend fun receive(): ByteArray? {
        checkOwner()
        return when (val message = port.receive()) {
            is ChannelMessage.Data -> message.bytes
            is ChannelMessage.Closed -> {
                if (closed.compareAndSet(false, true)) port.close()
                when (message.code) {
                    "", "closed", "ok", "done", "eof", "normal" -> null
                    else -> throw LinkFailure(message.code)
                }
            }
        }
    }

    suspend fun close(code: String = "closed", reason: String = "") {
        if (!closed.compareAndSet(false, true)) return
        withContext(NonCancellable) {
            runCatching { port.close(code, reason) }
            port.close()
        }
    }

    override fun close() {
        if (!closed.compareAndSet(false, true)) return
        port.close()
    }
}

/** Build the production adapter around the UniFFI handle.  The owner check is
 * deliberately injected by the session that owns the Mac link, so a late
 * callback cannot cross an account, team or replacement-link boundary. */
internal fun generatedAcpmuxSplitChannel(
    handle: AcpmuxSplitHandle,
    ownerStillCurrent: suspend () -> Boolean,
): AcpmuxSplitChannel = AcpmuxSplitChannel(GeneratedAcpmuxSplitPort(handle), ownerStillCurrent)
