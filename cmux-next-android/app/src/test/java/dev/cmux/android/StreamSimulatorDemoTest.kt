package dev.cmux.android

import java.io.EOFException
import java.io.File
import java.nio.ByteBuffer
import org.junit.Assert.*
import org.junit.Test

class StreamSimulatorDemoTest {
    @Test fun onlyTheOfflineDebugSimulatorHasALoop() {
        for (debug in listOf(false, true)) for (demo in listOf(false, true)) {
            assertEquals(debug && demo, simulatorDemoEnabled(debug, demo, "simulator"))
            for (scene in listOf("simulator-loading", "simulator-error", "stream-browser", "screen-sharing")) {
                assertFalse(simulatorDemoEnabled(debug, demo, scene))
            }
        }
    }

    private val asset get() = File("src/debug/assets/simulator-demo.avc").readBytes()

    @Test fun everyAccessUnitDecodesAsAPictureAndRecoveryStartsWithAnIdr() {
        val frames = readSimulatorDemo(asset.inputStream())
        assertEquals(180, frames.size)
        frames.forEachIndexed { index, bytes ->
            val unit = requireNotNull(StreamVideoConfig.parse(bytes))
            assertTrue(unit.picture)
            assertEquals(index % 60 == 0, unit.idr)
            if (unit.idr) assertEquals(390 to 760, unit.sps?.let(StreamVideoConfig::dimensions))
        }
    }

    @Test fun corruptOrIncompleteFixtureFailsClosed() {
        for (size in listOf(-1, 0, 65_537, Int.MAX_VALUE)) {
            assertThrows(IllegalArgumentException::class.java) {
                readSimulatorDemo(ByteBuffer.allocate(4).putInt(size).array().inputStream())
            }
        }
        val bytes = asset
        assertThrows(EOFException::class.java) { readSimulatorDemo(bytes.copyOf(bytes.size - 1).inputStream()) }
        assertThrows(IllegalArgumentException::class.java) { readSimulatorDemo((bytes + 0.toByte()).inputStream()) }
        assertThrows(IllegalArgumentException::class.java) { readSimulatorDemo(byteArrayOf(0, 0, 0, 1, 0).inputStream()) }
    }
}
