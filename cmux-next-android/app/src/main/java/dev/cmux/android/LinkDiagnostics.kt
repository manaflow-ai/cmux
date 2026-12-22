package dev.cmux.android

import java.util.concurrent.atomic.AtomicBoolean
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.launch
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.collect
import uniffi.cmux_mobile_link_ffi.LinkEvent
import uniffi.cmux_mobile_link_ffi.BandwidthWindow
import uniffi.cmux_mobile_link_ffi.LinkProofWindow
import uniffi.cmux_mobile_link_ffi.RepairLine
import uniffi.cmux_mobile_link_ffi.RepairNotes

/** The handle surface needed by the iOS LinkController equivalent. No account or peer id lives here. */
internal interface LinkDiagnosticsApi {
    fun isClosed(): Boolean
    fun peerScope(): String
    fun receivedAgoMs(): ULong
    fun trafficAgoMs(): ULong
    fun bandwidthTick(): BandwidthWindow?
    fun bandwidthFlush(): BandwidthWindow?
    fun bandwidthReset()
    fun takeProof(): LinkProofWindow
    fun repairNotes(): RepairNotes?
}

/** A fixed-word, numeric snapshot suitable for local status or telemetry. */
internal data class LinkDiagnosticsSample(
    val peerScope: String,
    val receivedAgoMs: Long?,
    val trafficAgoMs: Long?,
    val proof: LinkProofWindow,
    val bandwidth: BandwidthWindow?,
)

/** Repair notes contain only the Rust fixed word and counters. Text from the link is discarded. */
internal data class LinkRepairSample(
    val turned: Boolean,
    val on: Boolean,
    val why: String,
    val resent: ULong,
    val lost: ULong,
    val gaps: ULong,
    val turnedOn: ULong,
    val rebuilt: ULong,
    val repairBytes: ULong,
    val dataBytes: ULong,
) {
    fun safeLine(): String = "turned=$turned on=$on why=$why resent=$resent lost=$lost gaps=$gaps " +
        "turned_on=$turnedOn rebuilt=$rebuilt repair_bytes=$repairBytes data_bytes=$dataBytes"

    companion object {
        private val whyWords = setOf("resent", "lost", "gap", "clean")

        fun from(note: RepairLine): LinkRepairSample = LinkRepairSample(
            turned = note.turned,
            on = note.on,
            why = note.why.takeIf(whyWords::contains) ?: "other",
            resent = note.resent,
            lost = note.lost,
            gaps = note.gaps,
            turnedOn = note.turnedOn,
            rebuilt = note.rebuilt,
            repairBytes = note.repairBytes,
            dataBytes = note.dataBytes,
        )
    }
}

private fun safePeerScope(raw: String): String = when (raw) {
    "lan", "tailnet", "wan" -> raw
    else -> "unknown"
}

private val safeVerdicts = setOf("idle", "app_limited", "link_limited", "queue_limited", "peer_limited")
private val safeLanes = setOf("bulk", "input", "chat", "body", "list")

private fun safeLane(raw: String?): String? = raw?.let { it.takeIf(safeLanes::contains) ?: "other" }

private fun safeBandwidth(window: BandwidthWindow): BandwidthWindow = window.copy(
    verdict = window.verdict.takeIf(safeVerdicts::contains) ?: "other",
    waited = safeLane(window.waited),
    behind = safeLane(window.behind),
    lanes = window.lanes.map { lane -> lane.copy(lane = lane.lane.takeIf(safeLanes::contains) ?: "other") },
)

private fun boundedAge(raw: ULong): Long? = raw.takeIf { it <= Long.MAX_VALUE.toULong() }?.toLong()

/**
 * Owns the diagnostic reads for exactly one MacLink generation.
 *
 * The iOS controller reads proof at heartbeat wake and on close. Bandwidth is ticked only while
 * the diagnostics/timeline gate is on, reset immediately when it is off, and flushed on path
 * changes or retirement. RepairNotes has one reader and is cancelled with this generation.
 */
internal class LinkDiagnosticsSession(
    private val api: LinkDiagnosticsApi,
    private val scope: CoroutineScope,
    private val timelineOn: () -> Boolean,
    private val onSample: (LinkDiagnosticsSample) -> Unit,
    private val onRepair: (LinkRepairSample) -> Unit = {},
    private val events: Flow<LinkEvent>? = null,
    private val onRetire: () -> Unit = {},
) {
    private val stateLock = Any()
    private val retired = AtomicBoolean(false)
    private var repairJob: Job? = null
    private var eventJob: Job? = null
    val isRetired: Boolean get() = retired.get()

    fun start() {
        if (retired.get()) return
        eventJob = events?.let { stream ->
            scope.launch(Dispatchers.Default) {
                stream.collect { event ->
                    when (event) {
                        is LinkEvent.PathChanged -> pathChanged()
                        is LinkEvent.Rtt -> heartbeat()
                        is LinkEvent.Disconnected -> retire(flush = true)
                        else -> Unit
                    }
                }
            }
        }

        if (retired.get()) return
        val notes = synchronized(stateLock) { if (retired.get()) null else api.repairNotes() } ?: return
        repairJob = scope.launch(Dispatchers.IO) {
            try {
                while (!retired.get()) {
                    val note = notes.next() ?: break
                    val sample = LinkRepairSample.from(note)
                    val deliver = synchronized(stateLock) {
                        if (retired.get()) false else {
                            onRepair(sample)
                            true
                        }
                    }
                    if (!deliver) break
                }
            } finally {
                notes.close()
            }
        }
    }

    /** Called by the link heartbeat. This does not create a timer or network traffic. */
    fun heartbeat(): LinkDiagnosticsSample? = synchronized(stateLock) {
        if (retired.get() || api.isClosed()) return@synchronized null
        val enabled = timelineOn()
        val sample = readSample(if (enabled) api.bandwidthTick()?.let(::safeBandwidth) else null)
        if (!enabled) api.bandwidthReset()
        onSample(sample)
        sample
    }

    /** Called after the path label changes. A window never spans two paths. */
    fun pathChanged(): LinkDiagnosticsSample? = synchronized(stateLock) {
        if (retired.get() || api.isClosed()) return@synchronized null
        val bandwidth = if (timelineOn()) api.bandwidthFlush()?.let(::safeBandwidth) else {
            api.bandwidthReset()
            null
        }
        readSample(bandwidth).also(onSample)
    }

    /** Called before LinkHandle.close. The final sample is emitted once at most. */
    fun retire(flush: Boolean = true) {
        var first = false
        val final = synchronized(stateLock) {
            if (!retired.compareAndSet(false, true)) return@synchronized null
            first = true
            if (flush && !api.isClosed()) {
                val bandwidth = if (timelineOn()) api.bandwidthFlush()?.let(::safeBandwidth) else null
                readSample(bandwidth)
            } else null
        }
        if (!first) return
        repairJob?.cancel()
        eventJob?.cancel()
        try {
            final?.let(onSample)
        } finally {
            // Only the first retirement owns the reset. A second close/disconnect callback must
            // be a no-op and must never touch a handle that the owner may already have closed.
            try {
                if (!api.isClosed()) api.bandwidthReset()
            } finally {
                onRetire()
            }
        }
    }

    private fun readSample(bandwidth: BandwidthWindow?): LinkDiagnosticsSample = LinkDiagnosticsSample(
        peerScope = safePeerScope(api.peerScope()),
        receivedAgoMs = boundedAge(api.receivedAgoMs()),
        trafficAgoMs = boundedAge(api.trafficAgoMs()),
        proof = api.takeProof(),
        bandwidth = bandwidth,
    )
}
