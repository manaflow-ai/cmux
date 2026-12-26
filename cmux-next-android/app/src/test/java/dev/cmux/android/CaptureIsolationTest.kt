package dev.cmux.android

import java.io.File
import java.util.concurrent.TimeUnit
import org.junit.Assert.assertEquals
import org.junit.Test

/** Exercise the host capture tool itself, with adb replaced at the subprocess boundary. */
class CaptureIsolationTest {
    @Test
    fun onlyExplicitEmulatorsCanBeConfiguredAndFailureRestoresTheirSettings() {
        val script = generateSequence(File(System.getProperty("user.dir"))) { it.parentFile }
            .map { it.resolve("cmux-next-android/scripts/test_capture_scenes.py") }
            .first { it.isFile }
        val process = ProcessBuilder("python3", "-IB", script.absolutePath)
            .redirectErrorStream(true)
            .start()
        if (!process.waitFor(30, TimeUnit.SECONDS)) {
            process.destroyForcibly()
            error("Capture isolation test timed out")
        }
        val output = process.inputStream.bufferedReader().use { it.readText() }
        assertEquals(output, 0, process.exitValue())
    }
}
