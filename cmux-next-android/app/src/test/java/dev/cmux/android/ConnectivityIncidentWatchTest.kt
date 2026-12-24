package dev.cmux.android

import org.junit.Assert.*
import org.junit.Test

class ConnectivityIncidentWatchTest {
    private val watch = ConnectivityIncidentWatch(0)
    private fun up(at: Long) = watch.observe(at, 2_000_000 + at, true, LiveStatus.CONNECTED)
    private fun down(at: Long) = watch.observe(at, 2_000_000 + at, true, LiveStatus.FAILED)
    private fun quick(at: Long, recovery: Long = 1_000) {
        assertNull(down(at))
        assertNull(up(at + recovery))
    }

    @Test fun aReportIsOfferedOnlyAfterARealRecovery() {
        assertNull(watch.observe(0, 0, true, LiveStatus.CONNECTING))
        assertNull(down(15_000))
        val report = requireNotNull(up(30_000))
        assertEquals("mac_unreachable", report.kind)
        assertEquals(30_000L, report.durationMs)
        assertEquals(2_030_000L, report.observedAt)
        assertNull(up(30_001))
    }

    @Test fun slowDialSleepingMacAndAChangedPathCannotGenerateAnOutage() {
        quick(1_000, 29_999)
        down(32_000)
        assertNull(watch.observe(61_000, 0, false, LiveStatus.OFFLINE))
        assertNull(up(70_000))
        down(71_000)
        val replacement = ConnectivityIncidentWatch(100_000)
        assertNull(replacement.observe(101_000, 0, true, LiveStatus.CONNECTED))
    }

    @Test fun unstableLinkCountsOnlyQuickRecoveriesAfterSettlingAndRequiresTenStableMinutes() {
        up(0)
        quick(9_999)
        quick(12_000)
        quick(35_000, 20_001)
        quick(60_000, 20_000)
        quick(85_000)
        assertNull(up(684_999))
        val report = requireNotNull(up(685_000))
        assertEquals("link_unstable", report.kind)
        assertEquals(3, report.drops)
        assertEquals(673_000L, report.durationMs)
        quick(690_000)
        quick(695_000)
        quick(700_000)
        assertNull(up(1_300_000))
    }

    @Test fun staleDropsAndAMacOfflinePastGraceAreExcluded() {
        up(0)
        quick(10_000)
        quick(20_000)
        quick(311_000)
        assertNull(up(911_000))
        quick(920_000)
        quick(930_000)
        watch.observe(935_000, 0, false, LiveStatus.OFFLINE)
        up(995_000)
        quick(1_000_000)
        assertNull(up(1_600_000))
    }

    @Test fun longOutageSupersedesAnUnstableStretch() {
        up(0)
        quick(10_000)
        quick(20_000)
        quick(30_000)
        down(40_000)
        assertEquals("mac_unreachable", up(70_000)?.kind)
        assertNull(up(630_000))
    }
}
