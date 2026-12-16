package dev.cmux.android

import java.io.File
import java.util.concurrent.atomic.AtomicReference
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class TelemetryResourcesTest {
    @Test fun diskReadRunsOffTheMainThreadAndReportsOnlyCapacity() = runBlocking {
        val thread = AtomicReference<String>()
        val sample = TelemetryResourceProbe.freeBytes(File(".")) { thread.set(Thread.currentThread().name) }
        assertTrue(sample >= 0)
        assertTrue(thread.get().orEmpty().contains("DefaultDispatcher"))
    }
}
