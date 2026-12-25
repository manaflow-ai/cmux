package dev.cmux.android

import org.junit.Assert.*
import org.junit.Test

class TelemetryConnectionTest {
    @Test fun graceFailedUpAndDroppedIntervalsPartitionTheWholeWindow() {
        val ledger = TelemetryConnection(0)
        ledger.update(0, LiveStatus.CONNECTING, true, true)
        ledger.update(11_000, LiveStatus.FAILED, true, true)
        ledger.update(12_000, LiveStatus.CONNECTING, true, true)
        ledger.update(12_250, LiveStatus.CONNECTED, true, true)
        ledger.update(13_250, LiveStatus.CONNECTING, true, true)
        ledger.update(14_250, LiveStatus.CONNECTED, true, true)
        val records = ledger.flush(15_000, 15_000)
        val fields = records.first().fields
        fun number(key: String) = (fields.getValue(key) as TelemetryValue.Number).value.toLong()
        assertEquals(15_000L, number("foreground_ms"))
        assertEquals(10_000L, number("excused_grace_ms"))
        assertEquals(1_000L, number("down_dial_failed_ms"))
        assertEquals(1_250L, number("down_unknown_ms"))
        assertEquals(1_000L, number("down_dropped_ms"))
        assertEquals(1_750L, number("up_ms"))
        assertEquals(5_000L, number("expected_up_ms"))
        assertEquals(1L, number("drops"))
        assertEquals(1L, number("reconnects"))
        val latency = records.single { it.kind == "latency_window" }
        assertEquals(TelemetryValue.Histogram(listOf(250.0, 1_000.0)), latency.fields["latency_ms"])
        assertTrue(ledger.flush(15_000, 15_000).isEmpty())
        assertEquals(TelemetryValue.Number(1_000.0), ledger.flush(16_000, 16_000).single().fields["up_ms"])
    }

    @Test fun noNetworkAndOfflineIntervalsAreExcusedBeforeGrace() {
        val ledger = TelemetryConnection(500)
        ledger.update(500, LiveStatus.OFFLINE, false, false)
        ledger.update(1_500, LiveStatus.OFFLINE, true, false)
        ledger.update(2_500, LiveStatus.CONNECTING, true, true)
        val fields = ledger.flush(3_500, 5_000).single().fields
        for (key in listOf("excused_phone_network_ms", "excused_mac_offline_ms", "excused_grace_ms")) {
            assertEquals(TelemetryValue.Number(1_000.0), fields[key])
        }
        assertEquals(TelemetryValue.Number(0.0), fields["expected_up_ms"])
    }
}
