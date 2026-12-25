package dev.cmux.android

/** One selected link. Every foreground millisecond belongs to exactly one ledger bucket. */
internal class TelemetryConnection(initialMs: Long) {
    private var start = initialMs
    private var last = initialMs
    private var grace = initialMs + 10_000
    private var state = LiveStatus.OFFLINE
    private var network = true
    private var online = false
    private var dropped = false
    private var seenUp = false
    private var reconnects = 0
    private var drops = 0
    private var dialStart: Long? = null
    private val dials = mutableListOf<Double>()
    private val totals = mutableMapOf<String, Long>()

    fun update(nowMs: Long, status: LiveStatus, phoneOnline: Boolean, macOnline: Boolean) {
        accrue(nowMs)
        if (network != phoneOnline) grace = last + 10_000
        if (state == LiveStatus.CONNECTED && status != state) {
            dropped = macOnline && phoneOnline && last >= grace
            if (dropped) drops++
        }
        if (status == LiveStatus.CONNECTED && status != state) {
            if (seenUp) reconnects++
            seenUp = true
            dropped = false
            dialStart?.let { dials += (last - it).toDouble() }
        }
        if (status != LiveStatus.CONNECTING) dialStart = null
        else if (dialStart == null) dialStart = last
        state = status
        network = phoneOnline
        online = macOnline
    }

    private fun accrue(now: Long) {
        while (last < now) {
            val end = if (last < grace) minOf(grace, now) else now
            val bucket = when {
                state == LiveStatus.CONNECTED -> "up_ms"
                !network -> "excused_phone_network_ms"
                !online -> "excused_mac_offline_ms"
                last < grace -> "excused_grace_ms"
                state == LiveStatus.FAILED -> "down_dial_failed_ms"
                dropped -> "down_dropped_ms"
                else -> "down_unknown_ms"
            }
            totals[bucket] = (totals[bucket] ?: 0L) + end - last
            last = end
        }
    }

    fun flush(nowMs: Long, atMs: Long): List<TelemetryRecord> {
        accrue(nowMs)
        val duration = last - start
        if (duration == 0L) return emptyList()
        val fields = mutableMapOf<String, TelemetryValue>()
        totals.forEach { (key, ms) -> fields[key] = TelemetryValue.Number(ms.toDouble()) }
        val expected = totals.filterKeys { !it.startsWith("excused_") }.values.sum()
        fields["classifier_version"] = TelemetryValue.Number(1.0)
        fields["foreground_ms"] = TelemetryValue.Number(duration.toDouble())
        fields["expected_up_ms"] = TelemetryValue.Number(expected.toDouble())
        fields["up_ms"] = TelemetryValue.Number((totals["up_ms"] ?: 0L).toDouble())
        fields["drops"] = TelemetryValue.Number(drops.toDouble())
        fields["reconnects"] = TelemetryValue.Number(reconnects.toDouble())
        val records = mutableListOf(TelemetryRecord("connection_window", atMs, fields, duration))
        if (dials.isNotEmpty()) {
            records += TelemetryRecord("latency_window", atMs, mapOf(
                "surface" to TelemetryValue.Code("dial"),
                "latency_ms" to TelemetryValue.Histogram(dials.toList()),
                "count" to TelemetryValue.Number(dials.size.toDouble()),
            ), duration)
        }
        start = last
        totals.clear()
        dials.clear()
        drops = 0
        reconnects = 0
        return records
    }
}
