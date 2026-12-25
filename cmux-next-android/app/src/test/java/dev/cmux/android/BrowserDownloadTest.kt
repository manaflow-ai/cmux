package dev.cmux.android

import java.io.ByteArrayOutputStream
import java.io.IOException
import java.net.InetAddress
import kotlinx.coroutines.runBlocking
import org.junit.Assert.*
import org.junit.Test

class BrowserDownloadTest {
    @Test fun onlySameOriginRedirects() {
        val original = requireNotNull(BrowserDownload.target("https://example.org/a/file?q=1#section"))
        assertEquals("https://example.org/a/file?q=1", original.toString())
        assertEquals("https://example.org/b", BrowserDownload.redirect(original, "../b").toString())
        listOf("//other.org/b", "http://example.org/b", "//example.org:444/b",
            "https://name:password@example.org").forEach {
            assertNull(BrowserDownload.redirect(original, it))
        }
    }

    @Test fun rejectsLocalAndNonHttps() {
        listOf("file:///example", "http://example.org", "https://localhost", "https://127.0.0.1",
            "https://name@example.org").forEach { assertNull(BrowserDownload.target(it)) }
        listOf("127.0.0.1", "10.0.0.4", "192.168.1.1", "100.64.0.1", "169.254.1.2", "::1",
            "fd00::123", "fe80::3").forEach { assertFalse(BrowserDownload.publicAddress(InetAddress.getByName(it))) }
        assertTrue(BrowserDownload.publicAddress(InetAddress.getByName("8.8.8.8")))
    }

    @Test fun streamSizeLimitIsEnforcedWithoutContentLength() {
        val output = ByteArrayOutputStream()
        runBlocking { BrowserDownload.copyBounded("test".byteInputStream(), output, 4) }
        assertEquals("test", output.toString("UTF-8"))
        output.reset()
        assertThrows(IOException::class.java) {
            runBlocking { BrowserDownload.copyBounded(ByteArray(50000).inputStream(), output, 40000) }
        }
        assertTrue(output.size() <= 40000)
    }
}
