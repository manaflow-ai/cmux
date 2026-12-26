package dev.cmux.android

import org.junit.Assert.*
import org.junit.Test

class BrowserPreviewTest {
    @Test fun forwardsOnlyTheExplicitLoopbackDocument() {
        for (host in listOf("localhost", "127.0.0.1", "[::1]")) {
            val request = BrowserPreview.parse("http://$host:3000/path?color=blue#fragment")!!
            assertEquals(3000, request.port)
            assertEquals(
                "GET /path?color=blue HTTP/1.1\r\nHost: localhost:3000\r\n" +
                    "Accept: text/html, text/plain\r\nAccept-Encoding: identity\r\nConnection: close\r\n\r\n",
                request.request().decodeToString(),
            )
        }
    }

    @Test fun noRemoteHostImplicitPortCredentialsOrAmbiguousTarget() {
        for (url in listOf("http://localhost", "http://localhost:0/", "http://localhost:65536",
            "https://localhost:3000", "http://dev.localhost:3000/", "http://localhost.example.org:3000/",
            "http://example.org@localhost:3000/", "http://localhost:3000//example.org",
            "http://localhost:3000/\r\nOther: 1", "file:///tmp/index.html"))
            assertNull(url, BrowserPreview.parse(url))
    }
}
