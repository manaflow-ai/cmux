package dev.cmux.android

import java.time.Instant
import java.time.format.DateTimeFormatterBuilder
import java.util.Locale
import java.util.UUID
import kotlin.math.max
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow
import org.json.JSONArray
import org.json.JSONObject

/** The field types and wire encoding in CmuxTelemetryUplink/TelemetryRecord.swift. */
internal sealed interface TelemetryValue {
    data class Code(val value: String) : TelemetryValue
    data class Number(val value: Double) : TelemetryValue
    data class Flag(val value: Boolean) : TelemetryValue
    data class Histogram(val values: List<Double>) : TelemetryValue
}

private val code = Regex("[a-z0-9_-]{1,40}")
private fun safeCode(raw: String): String = if (code.matches(raw)) raw else "other"

internal data class TelemetryRecord(
    val kind: String,
    val atMs: Long,
    val fields: Map<String, TelemetryValue>,
    val windowMs: Long? = null,
    val id: UUID = UUID.randomUUID(),
) {
    fun json(): String {
        val encoded = JSONObject()
        for ((key, field) in fields) {
            when (field) {
                is TelemetryValue.Code -> encoded.put(key, JSONObject().put("code", safeCode(field.value)))
                is TelemetryValue.Number -> if (field.value.isFinite()) encoded.put(key, field.value)
                is TelemetryValue.Flag -> encoded.put(key, field.value)
                is TelemetryValue.Histogram -> {
                    val counts = IntArray(bounds.size + 1)
                    var largest = 0.0
                    for (value in field.values) {
                        if (!value.isFinite() || value < 0) continue
                        val index = bounds.indexOfFirst { it >= value }
                        counts[if (index == -1) bounds.size else index]++
                        largest = max(largest, value)
                    }
                    val histogram = JSONObject().put("version", 1)
                        .put("counts", JSONArray(counts.toList())).put("max", largest)
                    encoded.put(key, JSONObject().put("histogram", histogram))
                }
            }
        }
        return JSONObject().put("at", timestamp.format(Instant.ofEpochMilli(atMs)))
            .put("fields", encoded).put("id", id.toString()).put("kind", kind)
            .apply { if (windowMs != null) put("window_ms", windowMs) }.toString()
    }

    companion object {
        private val timestamp = DateTimeFormatterBuilder().appendInstant(3).toFormatter(Locale.ROOT)
        private val bounds = intArrayOf(1, 2, 5, 10, 20, 50, 100, 200, 500, 1_000, 2_000, 5_000, 10_000, 30_000)
    }
}

internal sealed interface LinkEventField {
    data class Code(val value: String) : LinkEventField
    data class Number(val value: Double) : LinkEventField
    data class Flag(val value: Boolean) : LinkEventField
    data class Text(val value: String) : LinkEventField
}

internal data class LinkEventInput(
    val atMs: Long,
    val area: String,
    val name: String,
    val outcome: String,
    val fields: Map<String, LinkEventField> = emptyMap(),
    val sampleRate: Int = 1,
    val droppedBefore: Int = 0,
)

/** Android equivalent of CmuxMobileLive/LinkEventTelemetry.swift.
 * Only fixed words and finite numbers cross this boundary. Text, IDs, endpoints and peer detail
 * are ignored. New transport or network cases collapse to the contract's unknown/other values.
 */
internal object LinkEventTelemetry {
    private val areas = setOf("link", "hub", "pairing", "phone_host", "cloud_link", "network")
    private val outcomes = setOf("info", "success", "failure")
    private val codeKeys = setOf("phase", "state", "error_code", "reason_code", "link_id")
    private val numberKeys = setOf("attempt", "rtt_ms", "retry_in_ms")
    private val transports = mapOf("wireguard" to "wireguard", "webrtc" to "webrtc", "tailscale" to "tailscale", "tailnet" to "tailscale", "websocket" to "websocket")
    private val paths = mapOf("direct" to "direct", "lan" to "lan", "tailnet" to "tailnet", "turn" to "turn", "turntls" to "turn_tls", "turn_tls" to "turn_tls", "relay" to "relay", "httpsrelay" to "relay", "https_relay" to "relay")
    private val networks = mapOf("wifi" to "wifi", "cellular" to "cellular", "other" to "other", "none" to "none")

    fun record(input: LinkEventInput): TelemetryRecord? {
        val area = input.area.lowercase(Locale.US).takeIf(areas::contains) ?: return null
        val name = safeCode(input.name)
        val outcome = input.outcome.lowercase(Locale.US).takeIf(outcomes::contains) ?: return null
        val fields = linkedMapOf<String, TelemetryValue>(
            "area" to TelemetryValue.Code(area),
            "name" to TelemetryValue.Code(name),
            "outcome" to TelemetryValue.Code(outcome),
            "sample_rate" to TelemetryValue.Number(max(input.sampleRate, 1).toDouble()),
        )
        if (input.droppedBefore > 0) fields["dropped_before"] = TelemetryValue.Number(input.droppedBefore.toDouble())
        input.fields.forEach { (key, value) ->
            when {
                key in codeKeys && value is LinkEventField.Code -> fields[key] = TelemetryValue.Code(safeCode(value.value))
                key in numberKeys && value is LinkEventField.Number && value.value.isFinite() -> fields[key] = TelemetryValue.Number(value.value)
                key == "transport" && value is LinkEventField.Code -> fields[key] = TelemetryValue.Code(transports[value.value.lowercase(Locale.US)] ?: "unknown")
                key == "path" && value is LinkEventField.Code -> fields[key] = TelemetryValue.Code(paths[value.value.lowercase(Locale.US)] ?: "unknown")
                key == "network" && value is LinkEventField.Code -> fields[key] = TelemetryValue.Code(networks[value.value.lowercase(Locale.US)] ?: "other")
            }
        }
        return TelemetryRecord("link_event", input.atMs, fields)
    }

}

/** One account session, in memory only. Disabling collection destroys its records. */
internal class TelemetryRecorder(private val maxRecords: Int = 256) {
    private val held = ArrayDeque<TelemetryRecord>()
    val features = MutableStateFlow<Map<Any, String>>(emptyMap())
    /** Latest fixed-word link sample for the local Settings status surface. */
    val latestLink = MutableStateFlow<LinkDiagnosticsSample?>(null)
    private val consent = MutableStateFlow(false)
    private val timeline = MutableStateFlow(false)
    val timelineOn = timeline.asStateFlow()
    private val size = MutableStateFlow(0)
    val enabled = consent.asStateFlow()
    val count = size.asStateFlow()
    var dropped = 0
        private set

    @Synchronized
    fun setEnabled(value: Boolean) {
        consent.value = value
        if (!value) {
            timeline.value = false
            features.value = emptyMap()
            latestLink.value = null
            held.clear()
            size.value = 0
            dropped = 0
        }
    }

    @Synchronized
    fun submit(record: TelemetryRecord): Boolean {
        if (!consent.value) return false
        if (held.size >= maxRecords.coerceAtLeast(1)) {
            held.removeFirst()
            dropped++
        }
        held.addLast(record)
        size.value = held.size
        return true
    }

    /** Only a live account's explicit service check can grant verbose link
     * windows. A negative or unknown response immediately drops the sample. */
    @Synchronized
    fun setTimelineGrant(granted: Boolean?) {
        timeline.value = consent.value && granted == true
        if (!timeline.value) latestLink.value = latestLink.value?.copy(bandwidth = null)
    }

    @Synchronized
    fun publishLinkSample(sample: LinkDiagnosticsSample) {
        // A Rust callback may have read the previous grant before it was revoked.
        if (consent.value) latestLink.value = if (timeline.value || sample.bandwidth == null) sample
            else sample.copy(bandwidth = null)
    }

    @Synchronized
    fun snapshot(): List<TelemetryRecord> = held.toList()
}
