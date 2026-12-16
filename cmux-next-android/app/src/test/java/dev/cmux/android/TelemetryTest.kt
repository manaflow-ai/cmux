package dev.cmux.android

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
            ),
        ))!!
        assertEquals("link_event", record.kind)
        assertEquals("tailscale", (record.fields["transport"] as TelemetryValue.Code).value)
        assertEquals("turn_tls", (record.fields["path"] as TelemetryValue.Code).value)
        assertFalse(record.json().contains("alice"))
        assertFalse(record.json().contains("secret"))
        assertEquals("{\"kind\":\"link_event\",\"version\":1,\"at_ms\":100,\"fields\":{\"area\":\"link\",\"attempt\":3,\"dropped_before\":4,\"error_code\":\"offline\",\"name\":\"dial_failed\",\"network\":\"wifi\",\"outcome\":\"failure\",\"path\":\"turn_tls\",\"sample_rate\":10,\"transport\":\"tailscale\"}}", record.json())
    }

    @Test fun malformedNamesAndAreasAreRejectedAndNumbersAreFinite() {
        assertNull(LinkEventTelemetry.record(LinkEventInput(0, "link", "Dial Failed", "failure")))
        assertNull(LinkEventTelemetry.record(LinkEventInput(0, "private", "dial_failed", "failure")))
        val record = LinkEventTelemetry.record(LinkEventInput(0, "network", "up", "success", fields = mapOf(
            "rtt_ms" to LinkEventField.Number(Double.NaN),
            "retry_in_ms" to LinkEventField.Number(2.5),
        )))!!
        assertFalse(record.fields.containsKey("rtt_ms"))
        assertEquals(2.5, (record.fields["retry_in_ms"] as TelemetryValue.Number).value, 0.0)
    }

    @Test fun recorderIsOffByDefaultAndBoundedWhenOptedIn() {
        val record = TelemetryRecord("link_event", 1, emptyMap())
        val recorder = TelemetryRecorder(2)
        assertFalse(recorder.submit(record))
        recorder.enabled = true
        assertTrue(recorder.submit(record))
        assertTrue(recorder.submit(record))
        assertTrue(recorder.submit(record))
        assertEquals(2, recorder.snapshot().size)
        assertEquals(1, recorder.dropped)
        recorder.clear()
        assertTrue(recorder.snapshot().isEmpty())
        assertEquals(0, recorder.dropped)
    }
}
