package dev.cmux.android

import org.junit.Assert.*
import org.junit.Test

class BrowserUrlPolicyTest {
    @Test fun iosDefaultOpenPagesPlacementIsAutomatic() {
        assertEquals("automatic", DEFAULT_BROWSER_OPEN_PLACEMENT)
        assertTrue(BrowserUrlPolicy.mirror("https://accounts.example.com", DEFAULT_BROWSER_OPEN_PLACEMENT))
        assertFalse(BrowserUrlPolicy.mirror("https://example.com", DEFAULT_BROWSER_OPEN_PLACEMENT))
    }

    @Test fun preservesDeepLinksAndSearchTerms() {
        assertEquals("https://cmux.app", BrowserUrlPolicy.normalize(" cmux.app "))
        assertEquals("https://example.com/p?x=1#frag", BrowserUrlPolicy.normalize("https://example.com/p?x=1#frag"))
        assertEquals("http://localhost:8080", BrowserUrlPolicy.normalize("localhost:8080"))
        assertEquals("https://duckduckgo.com/?q=hello+%26+world", BrowserUrlPolicy.addressOrSearch("hello & world", "DuckDuckGo"))
        assertEquals("https://www.bing.com/search?q=two+words", BrowserUrlPolicy.addressOrSearch("two words", "Bing"))
        assertNull(BrowserUrlPolicy.addressOrSearch("javascript:alert(1)", "Google"))
        assertNull(BrowserUrlPolicy.addressOrSearch("/Users/example/report.html", "Google"))
    }

    @Test fun rejectsNonWebAddressesAndCredentials() {
        for (url in listOf("file:///tmp/a", "about:blank", "data:text/plain,abc", "intent://example.com/",
            "https://example.com:0", "https://example.com:70000", "https://example.com:", "https://user@example.com",
            "https://has space.example", "https://host%40one.example", "https://a.org\\@b.org", "//a.org", ""))
            assertNull(url, BrowserUrlPolicy.normalize(url))
    }

    @Test fun networkNeverUsesPhoneLoopbackOrMacLocalServices() {
        for (host in listOf("localhost", "localhost.", "abc.localhost", "dev.local", "host.ts.net", "preview-0123.invalid",
            "127.1", "0177.0.0.1", "127.0.0.1", "2130706433", "0x7f000001", "[::1]", "[::ffff:127.0.0.1]",
            "10.0.0.20", "my-machine")) {
            assertFalse(host, BrowserUrlPolicy.isAllowed("https://$host"))
            assertTrue(host, BrowserUrlPolicy.mirror("https://$host", "phone"))
        }
        assertFalse(BrowserUrlPolicy.isAllowed("http://example.com"))
        assertTrue(BrowserUrlPolicy.isAllowed("https://example.com"))
    }

    @Test fun placementHonorsPreferenceAndMacFileBoundaries() {
        assertFalse(BrowserUrlPolicy.mirror("http://localhost:3000", "automatic"))
        assertTrue(BrowserUrlPolicy.mirror("http://localhost:3000", "stream"))
        assertTrue(BrowserUrlPolicy.mirror("https://example.com", "stream"))
        assertFalse(BrowserUrlPolicy.mirror("https://github.com", "phone"))
        assertTrue(BrowserUrlPolicy.mirror("https://www.github.com", "automatic"))
        assertTrue(BrowserUrlPolicy.mirror("https://sub.example.com/login/ok", "automatic"))
        assertFalse(BrowserUrlPolicy.mirror("https://github.com.example.com", "automatic"))
        assertFalse(BrowserUrlPolicy.mirror("https://example.com/login-example", "automatic"))
        assertFalse(BrowserUrlPolicy.mirror("file:///Users/example/report.HTML", "automatic"))
        assertTrue(BrowserUrlPolicy.mirror("file:///Users/example/image.png", "phone"))
        assertFalse(BrowserUrlPolicy.isHtmlFile("file://other/path.html"))
        assertFalse(BrowserUrlPolicy.isAllowed("file:///Users/example/report.HTML"))
        assertEquals("example.com", BrowserUrlPolicy.label("https://www.example.com/path?hidden=1"))
    }
}
