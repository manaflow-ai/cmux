package dev.cmux.android

import java.io.File
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class TelemetryTest {
    @Test fun linkEventKeepsOnlyTheSharedContractVocabulary() {
        val record = LinkEventTelemetry.record(LinkEventInput(
            atMs = 100, area = "link", name = "dial_failed", outcome = "failure",
            sampleRate = 10, droppedBefore = 4,
            fields = mapOf(
                "transport" to LinkEventField.Code("tailnet"),
                "path" to LinkEventField.Code("turn_tls"),
                "network" to LinkEventField.Code("wifi"),
                "attempt" to LinkEventField.Number(3.0),
                "error_code" to LinkEventField.Code("offline"),
                "secret" to LinkEventField.Text("/Users/alice/private"),
                "link_id" to LinkEventField.Text("raw-mac-id"),
            ),
        ))!!
        val wire = JSONObject(record.json())
        val fields = wire.getJSONObject("fields")
        assertEquals("link_event", wire.getString("kind"))
        assertEquals("1970-01-01T00:00:00.100Z", wire.getString("at"))
        assertEquals(record.id.toString(), wire.getString("id"))
        assertFalse(wire.has("window_ms"))
        assertEquals("tailscale", fields.getJSONObject("transport").getString("code"))
        assertEquals("turn_tls", fields.getJSONObject("path").getString("code"))
        assertEquals(10, fields.getInt("sample_rate"))
        assertFalse(wire.toString().contains("alice"))
        assertFalse(fields.has("secret"))
        assertFalse(fields.has("link_id"))
        val schema = generateSequence(File(System.getProperty("user.dir"))) { it.parentFile }
            .map { it.resolve("cmux-next-ios/contract/telemetry/link_event.json") }.first { it.isFile }
        val catalog = JSONObject(schema.readText()).getJSONObject("fields")
        for (key in fields.keys()) {
            val rule = catalog.getJSONObject(key)
            when (rule.getString("type")) {
                "number" -> assertTrue(fields.getDouble(key).isFinite())
                "code" -> {
                    val word = fields.getJSONObject(key).getString("code")
                    rule.optJSONArray("values")?.let { values ->
                        assertTrue((0 until values.length()).any { values.getString(it) == word })
                    }
                }
                else -> fail("Unexpected field type")
            }
        }
    }

    @Test fun malformedNamesAreScrubbedAndNumbersAreFinite() {
        assertNull(LinkEventTelemetry.record(LinkEventInput(0, "private", "dial_failed", "failure")))
        for (name in listOf("Dial Failed", "UP", "x".repeat(41), "á", "")) {
            val record = LinkEventTelemetry.record(LinkEventInput(0, "network", name, "success"))!!
            assertEquals(TelemetryValue.Code("other"), record.fields["name"])
        }
        val record = LinkEventTelemetry.record(LinkEventInput(0, "network", "retry-1", "success", fields = mapOf(
            "rtt_ms" to LinkEventField.Number(Double.NaN),
            "retry_in_ms" to LinkEventField.Number(2.5),
        )))!!
        assertEquals(TelemetryValue.Code("retry-1"), record.fields["name"])
        assertFalse(record.fields.containsKey("rtt_ms"))
        assertEquals(2.5, (record.fields["retry_in_ms"] as TelemetryValue.Number).value, 0.0)
    }

    @Test fun histogramMatchesTheSharedBoundsAndOverflowBucket() {
        val values = listOf(-1.0, Double.NaN, 0.0, 1.0, 1.5, 30_000.0, 30_001.0)
        val wire = JSONObject(TelemetryRecord("latency_window", 100,
            mapOf("latency_ms" to TelemetryValue.Histogram(values)), 95).json())
        assertEquals(95, wire.getInt("window_ms"))
        val histogram = wire.getJSONObject("fields").getJSONObject("latency_ms").getJSONObject("histogram")
        assertEquals(1, histogram.getInt("version"))
        assertEquals(30_001, histogram.getInt("max"))
        val counts = histogram.getJSONArray("counts")
        assertEquals(listOf(2, 1) + List(11) { 0 } + listOf(1, 1), (0 until counts.length()).map { counts.getInt(it) })
    }

    @Test fun usageKeepsOnlyFeatureTimeAndSessionsAcrossWindows() {
        assertNull(telemetryFeature("secret-title"))
        val usage = TelemetryUsageWindow(0)
        usage.change(100, telemetryFeature("terminal:opaque-id"))
        usage.change(1_100, telemetryFeature("chief"))
        val first = usage.flush(3_100, 4_000)
        assertEquals(TelemetryValue.Number(1.0), first.fields["terminal_s"])
        assertEquals(TelemetryValue.Number(2.0), first.fields["chat_s"])
        assertEquals(TelemetryValue.Number(1.0), first.fields["chat_sessions"])
        assertFalse(first.json().contains("opaque-id"))
        val next = usage.flush(4_100, 5_000)
        assertEquals(TelemetryValue.Number(1.0), next.fields["chat_s"])
        assertFalse(next.fields.containsKey("chat_sessions"))
    }

    @Test fun recorderIsOffByDefaultAndBoundedWhenOptedIn() {
        val record = TelemetryRecord("link_event", 1, emptyMap())
        val recorder = TelemetryRecorder(2)
        assertFalse(recorder.submit(record))
        recorder.setEnabled(true)
        assertTrue(recorder.submit(record))
        assertTrue(recorder.submit(record))
        assertTrue(recorder.submit(record))
        assertEquals(2, recorder.snapshot().size)
        assertEquals(1, recorder.dropped)
        recorder.setEnabled(false)
        assertFalse(recorder.submit(record))
        assertTrue(recorder.snapshot().isEmpty())
        assertEquals(0, recorder.dropped)
    }
}
