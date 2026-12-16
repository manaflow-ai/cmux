package dev.cmux.android

import dev.cmux.android.TerminalLinkAction.*
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Test
import uniffi.cmux_mobile_link_ffi.LinkOpenSide

class TerminalLinksTest {
    @Test fun aPublicTapPrefersThePhoneAndSelectionPrefersTheAdjacentTab() {
        val url = "https://example.org:8443/path?q=private#section"
        val target = checkNotNull(terminalLinkTarget(url) { LinkOpenSide.PHONE })
        assertEquals(url, target.value)
        assertEquals("example.org:8443", target.title)
        assertFalse(target.toString().contains("private"))
        assertEquals(listOf(PHONE, COPY, BROWSER), target.actions(tapped = true, hasTab = true, hasMac = true))
        assertEquals(listOf(TAB, COPY, BROWSER), target.actions(tapped = false, hasTab = true, hasMac = true))
        assertEquals(listOf(PHONE, COPY, BROWSER), target.actions(tapped = false, hasTab = false, hasMac = false))
    }

    @Test fun aMacServerNeverFallsBackToAnAndroidIntent() {
        for (server in listOf("localhost:5173/", "127.0.0.1:8888", "[::1]:3000/app", "0.0.0.0:4000")) {
            val target = checkNotNull(terminalLinkTarget(server) { LinkOpenSide.MAC })
            assertEquals("http://$server", target.value)
            for (tap in listOf(true, false)) {
                assertEquals(listOf(TAB, COPY), target.actions(tap, hasTab = true, hasMac = true))
                assertEquals(listOf(COPY), target.actions(tap, hasTab = false, hasMac = false))
            }
            assertNull(target.phoneIntent(sheet = false))
        }
        // Both the mobile router and the Android browser policy must agree.
        val privateHost = checkNotNull(terminalLinkTarget("https://dev.lan") { LinkOpenSide.MAC })
        val cleartext = checkNotNull(terminalLinkTarget("http://example.com") { LinkOpenSide.PHONE })
        for (target in listOf(privateHost, cleartext)) {
            assertEquals(listOf(TAB, COPY), target.actions(true, true, true))
            assertNull(target.phoneIntent(sheet = true))
        }
    }

    @Test fun copyPathDecodesOnceAndPreviewNeedsTheSourceMac() {
        for (raw in listOf("/Users/me/My App.swift", "file:///Users/me/My%20App.swift",
            "file://machine.local/Users/me/My%20App.swift")) {
            val target = checkNotNull(terminalLinkTarget(raw) { error("Files bypass web routing") })
            assertEquals("/Users/me/My App.swift", target.value)
            assertEquals("My App.swift", target.title)
            assertEquals(listOf(PREVIEW, PATH), target.actions(false, true, true))
            assertEquals(listOf(PATH), target.actions(false, false, false))
            assertNull(target.phoneIntent(sheet = false))
        }
        val literal = terminalLinkTarget("file:///tmp/100%2520.txt") { error("Not a web URL") }
        assertEquals("/tmp/100%20.txt", literal?.value)
    }

    @Test fun noMenuForAmbiguousOrUnsafeTargets() {
        val invalid = listOf(
            "", "not a URL", "example.org", "app://cmd", "javascript:alert(1)", "data:text/html,hi",
            "content://provider/item", "intent://example.org", "ftp://example.org", "//example.org/file",
            "https://user@example.org/", "https://example.org\\@localhost/", "https://example.org:65536/",
            "https://example.org/\n", "https://example.org/" + "a".repeat(8192),
            "/", "/s", "/tmp/../outside", "file:///tmp/%2e%2e/secret", "file:///tmp/path%00file",
            "file:////server/share", "file:///tmp/x%2fy", "file://user@computer/tmp/file",
            "file:///tmp/%E2%80%AEfile", "file:///tmp/%5Cfile",
        )
        for (raw in invalid) assertNull(terminalLinkTarget(raw) { LinkOpenSide.PHONE })
        assertNull(terminalLinkTarget("https://example.org") { LinkOpenSide.NOT_WEB })
    }
}
