package dev.cmux.android

import java.io.File
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicReference
import kotlinx.coroutines.runBlocking
import org.junit.Assert.*
import org.junit.Test

class TelemetryResourcesTest {
    @Test fun diskReadRunsOffTheMainThreadAndReportsOnlyCapacity() = runBlocking {
        val caller = Thread.currentThread()
        val thread = AtomicReference<Thread>()
        val reads = AtomicInteger()
        val probe = TelemetryResourceProbe(true) {
            reads.incrementAndGet()
            thread.set(Thread.currentThread())
            File(".").usableSpace
        }
        assertNull(probe.sample(this, 0))
        probe.diskRead!!.join()
        assertNotSame(caller, thread.get())
        val bytes = probe.sample(this, 1)
        assertTrue(checkNotNull(bytes) > 0)
        assertEquals(bytes, probe.sample(this, 299_999))
        assertEquals(1, reads.get())
        assertEquals(bytes, probe.sample(this, 300_000))
        probe.diskRead!!.join()
        assertEquals(2, reads.get())
        val disabled = TelemetryResourceProbe(false) { error("No capacity reads in release builds") }
        assertNull(disabled.sample(this, 0))
        assertNull(disabled.diskRead)
    }
}
