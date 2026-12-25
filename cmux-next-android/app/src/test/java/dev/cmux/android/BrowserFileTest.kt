package dev.cmux.android

import java.io.IOException
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Test

class BrowserFileTest {
    @Test fun decodesOnlyTheMacPath() {
        assertEquals("/tmp/one + two.HTML", browserHtmlPath("file:///tmp/one%20+%20two.HTML?view=2#detail"))
        assertEquals("/tmp/%2e.xhtml", browserHtmlPath("file:///tmp/%252e.xhtml"))
        assertEquals("/tmp/文.htm", browserHtmlPath("FILE:///tmp/%E6%96%87.htm"))
    }

    @Test fun rejectsOtherHostsAndAmbiguousPaths() {
        for (url in listOf(
            "https://example.com/report.html", "file://host/tmp/report.html", "file:report.html",
            "file:////host/tmp/report.html", "file:///tmp/report.html.txt", "file:///tmp/../../a.html",
            "file:///tmp/%2E%2e/report.html", "file:///tmp/a%2fb.html", "file:///tmp/a%5Cb.html",
            "file:///tmp/%00.html", "file:///tmp/%FF.html", "file:///tmp/report%Z.html",
        )) assertNull(url, browserHtmlPath(url))
    }

    private fun read(header: String, vararg chunks: ByteArray): String = runBlocking {
        val frames = ArrayDeque(listOf(header.toByteArray()) + chunks)
        readBrowserDocument { frames.removeFirstOrNull() }
    }

    @Test fun handlesOldAndNewHeadersAndSplitUnicode() {
        val bytes = "文".toByteArray()
        assertEquals("文", read("""{"size":3}""", bytes))
        assertEquals("文", read("""{"size":3,"offset":0,"modified":123,"tag":"v"}""",
            bytes.copyOfRange(0, 1), bytes.copyOfRange(1, 3)))
    }

    @Test fun rejectsMalformedMetadataBeforeAllocatingOrReadingTheBody() {
        for (header in listOf(
            """{"size":0}""", """{"size":-1}""", """{"size":25165825}""", """{"size":4294967297}""",
            """{"size":1.5}""", """{"size":"1"}""", """{"size":1,"offset":1}""",
            """{"size":1,"offset":0.5}""", "private data",
            """{"size":1}""" + " ".repeat(1024),
        )) {
            var calls = 0
            val error = assertThrows(IOException::class.java) {
                runBlocking { readBrowserDocument { calls++; header.toByteArray() } }
            }
            assertEquals(1, calls)
            assertFalse(error.toString().contains("private data"))
        }
    }

    @Test fun requiresExactlyThePromisedUtf8Bytes() {
        val header = """{"size":1}"""
        assertThrows(IOException::class.java) { read(header) }
        assertThrows(IOException::class.java) { read(header, byteArrayOf()) }
        assertThrows(IOException::class.java) { read(header, byteArrayOf(1, 2)) }
        assertThrows(IOException::class.java) { read(header, byteArrayOf(1), byteArrayOf(2)) }
        assertThrows(IOException::class.java) { read(header, byteArrayOf(-1)) }
    }
}
