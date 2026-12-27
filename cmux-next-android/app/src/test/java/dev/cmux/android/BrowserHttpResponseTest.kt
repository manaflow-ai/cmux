package dev.cmux.android

import java.io.IOException
import kotlinx.coroutines.runBlocking
import org.junit.Assert.*
import org.junit.Test

class BrowserHttpResponseTest {
    private fun document(headers: String, body: String = "", status: Int = 200, split: Int = 5): BrowserHttpResponse {
        val response = "HTTP/1.1 $status status\r\nContent-Type: text/html; charset=utf-8\r\n$headers\r\n$body"
        val chunks = ArrayDeque(response.chunked(split).map { it.encodeToByteArray() })
        return runBlocking { readBrowserResponse { chunks.removeFirstOrNull() } }
    }

    @Test fun splitHeadersAndFrames() {
        val html = "<body>preview</body>"
        for (split in listOf(1, 2, 8, 1024)) {
            val response = document("Content-Length: ${html.length}\r\n", html, split = split)
            assertEquals("text/html", response.mime)
            assertEquals(html, response.bytes.decodeToString())
            assertEquals(html, document("", html, split = split).bytes.decodeToString())
            val chunked = "3\r\nabc\r\n5\r\ndefgh\r\n0\r\n\r\n"
            assertEquals("abcdefgh", document("Transfer-Encoding: chunked\r\n", chunked, split = split).bytes.decodeToString())
        }
    }

    @Test fun refusesPartialOversizedAndAmbiguousReplies() {
        for (header in listOf(
            "Content-Length: -1", "Content-Length: 2", "Content-Length: 8388609", "Content-Length: 1\r\nContent-Length: 1",
            "Transfer-Encoding: chunked\r\nContent-Length: 1", "Content-Encoding: gzip", "Content-Type: text/plain",
            "Upgrade: websocket", "X-Long: " + "x".repeat(32 * 1024), " Folded-Header: value"
        )) assertThrows(IOException::class.java) { document("$header\r\n", "a") }
        for (status in listOf(101, 204, 301, 302, 307, 401, 403, 404, 500))
            assertThrows(IOException::class.java) { document("", status = status) }
    }

    @Test fun refusesBadChunks() {
        for (body in listOf("3\r\nab", "-1\r\n", "2\r\nx\r\n0\r\n\r\n", "800001\r\n", "0\r\n", "0\r\nTrailer: 1\r\n"))
            assertThrows(IOException::class.java) { document("Transfer-Encoding: chunked\r\n", body) }
    }

    @Test fun assetsMustMatchTheirExtensionAndCannotWidenDocumentTypes() {
        fun read(mime: String, expected: BrowserAssetType?) = runBlocking {
            val header = "HTTP/1.1 200 OK\r\nContent-Type: $mime\r\nContent-Length: 3\r\n\r\n"
            val chunks = ArrayDeque(listOf(header.encodeToByteArray(), byteArrayOf(0, 1, -1)))
            readBrowserResponse(expected) { chunks.removeFirstOrNull() }
        }
        val image = read("image/png", BrowserAssetType.PNG)
        assertArrayEquals(byteArrayOf(0, 1, -1), image.bytes)
        assertEquals("text/css", read("text/css; charset=UTF-8", BrowserAssetType.CSS).mime)
        for (mime in listOf("text/html", "application/javascript", "image/svg+xml", "image/png")) {
            assertThrows(IOException::class.java) { read(mime, BrowserAssetType.CSS) }
        }
        assertThrows(IOException::class.java) { read("text/css", null) }
    }
}
