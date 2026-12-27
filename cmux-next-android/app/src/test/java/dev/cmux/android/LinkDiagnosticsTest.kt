package dev.cmux.android

import java.util.concurrent.atomic.AtomicInteger
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.runBlocking
import uniffi.cmux_mobile_link_ffi.BandwidthLane
import uniffi.cmux_mobile_link_ffi.BandwidthWindow
import uniffi.cmux_mobile_link_ffi.LinkProofWindow
import uniffi.cmux_mobile_link_ffi.RepairLine

/** JVM-only proposal tests. They use no account, endpoint, Mac or network fixture. */
class LinkDiagnosticsTest {
    @org.junit.Test fun observerDropsDisconnectReasonTextBeforeReplay() {
        val observer = AndroidLinkObserver()
        observer.onEvent(uniffi.cmux_mobile_link_ffi.LinkEvent.Disconnected("peer id and endpoint"))
        val event = observer.events.replayCache.single()
        check(event is uniffi.cmux_mobile_link_ffi.LinkEvent.Disconnected)
        check(event.reason == "other")
    }

    @org.junit.Test fun heartbeatUsesSharedRustCountersAndRedactsPeerScope() {
        val api = FakeApi(peer = "private-peer")
        val samples = mutableListOf<LinkDiagnosticsSample>()
        val session = LinkDiagnosticsSession(api, CoroutineScope(Job()), { true }, samples::add)
        session.heartbeat()
        check(samples.single().peerScope == "unknown")
        check(api.ticks == 1 && api.proofs == 1 && api.resets == 0)
        check(samples.single().receivedAgoMs == 42L)
        check(samples.single().trafficAgoMs == 99L)
        check(!samples.single().toString().contains("private-peer"))
    }

    @org.junit.Test fun pathChangeFlushesTheCurrentWindowIntoTheLocalDisplaySample() {
        val api = FakeApi(peer = "wan")
        val samples = mutableListOf<LinkDiagnosticsSample>()
        val session = LinkDiagnosticsSession(api, CoroutineScope(Job()), { true }, samples::add)
        val sample = session.pathChanged()
        check(sample != null && samples.single() == sample)
        check(sample.bandwidth?.verdict == "idle")
        check(api.resets == 0)
        session.retire(flush = false)
    }

    @org.junit.Test fun timelineOffResetsBandwidthButStillReadsProofAndAges() {
        val api = FakeApi(peer = "lan")
        val session = LinkDiagnosticsSession(api, CoroutineScope(Job()), { false }, {})
        session.heartbeat()
        check(api.ticks == 0 && api.resets == 1 && api.proofs == 1)
        check(session.heartbeat() != null)
        check(api.resets == 2)
    }

    @org.junit.Test fun bandwidthNeedsLocalConsentAndALiveTimelineGrant() {
        val recorder = TelemetryRecorder()
        val api = FakeApi(peer = "lan")
        val session = LinkDiagnosticsSession(api, CoroutineScope(Job()), { recorder.timelineOn.value },
            recorder::publishLinkSample)
        recorder.setTimelineGrant(true)
        recorder.setEnabled(true)
        session.heartbeat()
        check(api.ticks == 0 && recorder.latestLink.value?.bandwidth == null)
        recorder.setTimelineGrant(true)
        val sample = checkNotNull(session.heartbeat())
        check(api.ticks == 1 && recorder.latestLink.value?.bandwidth != null)
        recorder.setTimelineGrant(null)
        check(recorder.latestLink.value?.bandwidth == null)
        recorder.publishLinkSample(sample)
        check(recorder.latestLink.value?.bandwidth == null)
        session.heartbeat()
        check(api.ticks == 1 && api.resets == 2)
        recorder.setTimelineGrant(true)
        recorder.setEnabled(false)
        recorder.setEnabled(true)
        check(!recorder.timelineOn.value && recorder.latestLink.value == null)
        session.retire(flush = false)
    }

    @org.junit.Test fun retirementPreventsStaleCallbacksAndIsIdempotent() = runBlocking {
        val api = FakeApi(peer = "tailnet")
        val repairs = AtomicInteger()
        val session = LinkDiagnosticsSession(api, this, { true }, {}, { repairs.incrementAndGet() })
        session.start()
        session.retire()
        check(session.heartbeat() == null)
        check(repairs.get() == 0)
        session.retire()
        check(api.resets == 1)
    }

    @org.junit.Test fun repairLineKeepsOnlyFixedWhyWordsAndCounters() {
        val sample = LinkRepairSample.from(RepairLine(
            turned = true, on = true, why = "secret endpoint", resent = 2u, lost = 3u, gaps = 4u,
            turnedOn = 5u, rebuilt = 6u, repairBytes = 7u, dataBytes = 8u,
        ))
        check(sample.why == "other")
        check(!sample.safeLine().contains("secret"))
        check(sample.safeLine().contains("rebuilt=6"))
    }

    private class FakeApi(private val peer: String) : LinkDiagnosticsApi {
        var ticks = 0
        var resets = 0
        var proofs = 0
        override fun isClosed() = false
        override fun peerScope() = peer
        override fun receivedAgoMs() = 42uL
        override fun trafficAgoMs() = 99uL
        override fun bandwidthTick(): BandwidthWindow? { ticks++; return window() }
        override fun bandwidthFlush(): BandwidthWindow? = window()
        override fun bandwidthReset() { resets++ }
        override fun takeProof(): LinkProofWindow { proofs++; return proof() }
        override fun repairNotes() = null
        private fun window() = BandwidthWindow(
            ms = 1u, bytesOut = 0u, bytesIn = 0u, txKbps = null, txKbpsP50 = null, txKbpsPeak = null,
            txSamples = 0u, txBusyMs = 0u, txKbpsSeen = 0u, rxKbpsPeak = 0u, rxKbpsP50 = null,
            rttMs = null, rttVarMs = null, rttMinMs = null, rttMaxMs = null, rttSamples = 0u,
            pings = 0uL, lost = 0uL, peerWaitMs = null, gaps = 0u, verdict = "idle", waited = null,
            behind = null, lanes = emptyList<BandwidthLane>(),
        )
        private fun proof() = LinkProofWindow(
            busyRttMillis = emptyList(), busyGivenUp = 0uL, movedMillis = emptyList(), movedGivenUp = 0uL,
            probes = 0uL, probesLate = 0uL, probesLane = 0uL, heldMillis = 0uL, heldBytes = 0uL,
            peakSendBytes = 0uL, peakReceiveBytes = 0uL, repairTurnOns = 0uL, repairRebuilt = 0uL,
            closed = false, closedBusy = false, closedAfterProbe = false,
        )
    }
}
