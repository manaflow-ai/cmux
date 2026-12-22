package dev.cmux.android

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class StreamVideoConfigTest {
    private val short = byteArrayOf(0, 0, 1)
    private val long = byteArrayOf(0, 0, 0, 1)

    @Test fun matchesIosMixedPrefixAccessUnit() {
        // CmuxMobileBrowserStreamTests.AnnexBTests.splitsStartCodesAndBuildsAVCC
        val aud = long + byteArrayOf(9, 0xf0.toByte())
        val sps = byteArrayOf(0x67, 1, 2)
        val pps = byteArrayOf(0x68, 3)
        val idr = byteArrayOf(0x65, 9, 9, 9)
        val access = checkNotNull(StreamVideoConfig.parse(aud + long + sps + short + pps + long + idr))
        assertTrue(access.picture)
        assertTrue(access.idr)
        assertArrayEquals(long + sps, access.sps)
        assertArrayEquals(long + pps, access.pps)
        val delta = checkNotNull(StreamVideoConfig.parse(short + byteArrayOf(0x41, 7, 7)))
        assertTrue(delta.picture)
        assertFalse(delta.idr)
        assertNull(delta.sps)
        assertNull(delta.pps)
    }

    @Test fun acceptsSeparateConfigurationAndPreservesEscapedBytes() {
        val escaped = byteArrayOf(0x67, 0, 0, 3, 1, 4)
        val access = checkNotNull(StreamVideoConfig.parse(byteArrayOf(0) + long + escaped + byteArrayOf(0, 0)))
        assertFalse(access.picture)
        assertFalse(access.idr)
        assertArrayEquals(long + escaped, access.sps)
        assertNull(access.pps)
        val pps = checkNotNull(StreamVideoConfig.parse(short + byteArrayOf(0x68, 5)))
        assertArrayEquals(long + byteArrayOf(0x68, 5), pps.pps)
        assertFalse(pps.picture)
    }

    @Test fun rejectsMissingOrTruncatedUnitsAndInvalidHeaders() {
        listOf(
            byteArrayOf(), byteArrayOf(0), byteArrayOf(0, 0), short, long,
            byteArrayOf(0x65, 1), byteArrayOf(1) + long + byteArrayOf(0x65, 1),
            short + short + byteArrayOf(0x65, 1), short + byteArrayOf(0x65, 1) + long,
            long + byteArrayOf(0x67), short + byteArrayOf(0x68), short + byteArrayOf(0x41),
            short + byteArrayOf(-1, 2), long + byteArrayOf(0x18, 1),
        ).forEach { assertNull(StreamVideoConfig.parse(it)) }
    }

    @Test fun rejectsOversizedParameterSetsWithoutLimitingSlices() {
        val bytes = ByteArray(65536) { 1 }
        assertNull(StreamVideoConfig.parse(short + byteArrayOf(0x67) + bytes))
        assertNull(StreamVideoConfig.parse(short + byteArrayOf(0x68) + bytes))
        assertTrue(checkNotNull(StreamVideoConfig.parse(short + byteArrayOf(0x41) + bytes)).picture)
    }

    private fun sps(hex: String) = long + hex.chunked(2).map { it.toInt(16).toByte() }.toByteArray()

    @Test fun readsEncoderSizesIncludingPortraitAndCroppedMacroblocks() {
        // libx264 samples in baseline, main and high profile.
        assertEquals(320 to 240, StreamVideoConfig.dimensions(sps("6742c00dd90141fb011000000300100000030320f142a480")))
        assertEquals(360 to 640, StreamVideoConfig.dimensions(sps("674d401eeca0b828f2f808800000030080000019078b16cb")))
        assertEquals(1920 to 1080, StreamVideoConfig.dimensions(sps("67640028acd940780227e5c044000003000400000300c83c60c658")))
    }

    @Test fun invalidOrTruncatedConfigurationLeavesSizeToCodec() {
        assertNull(StreamVideoConfig.dimensions(short))
        assertNull(StreamVideoConfig.dimensions(sps("6742000d00")))
        assertNull(StreamVideoConfig.dimensions(sps("6742000d" + "00".repeat(40))))
        assertNull(StreamVideoConfig.dimensions(sps("6842c00dd90141fb0110")))
    }
}
