package dev.cmux.android

import android.view.MotionEvent
import dev.cmux.android.TerminalLinkAction.*
import org.json.JSONObject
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
        assertEquals(PHONE, target.tapAction(hasTab = true, hasMac = true))
        assertEquals(PHONE, target.tapAction(hasTab = false, hasMac = false))
        assertEquals(listOf(TAB, COPY, BROWSER), target.actions(hasTab = true, hasMac = true))
        assertEquals(listOf(PHONE, COPY, BROWSER), target.actions(hasTab = false, hasMac = false))
    }

    @Test fun aMacServerNeverFallsBackToAnAndroidIntent() {
        for (server in listOf("localhost:5173/", "127.0.0.1:8888", "[::1]:3000/app", "0.0.0.0:4000")) {
            val target = checkNotNull(terminalLinkTarget(server) { LinkOpenSide.MAC })
            assertEquals("http://$server", target.value)
            assertEquals(TAB, target.tapAction(hasTab = true, hasMac = true))
            assertNull(target.tapAction(hasTab = true, hasMac = false))
            assertNull(target.tapAction(hasTab = false, hasMac = true))
            assertEquals(listOf(TAB, COPY), target.actions(hasTab = true, hasMac = true))
            assertEquals(listOf(COPY), target.actions(hasTab = true, hasMac = false))
            assertEquals(listOf(COPY), target.actions(hasTab = false, hasMac = false))
            assertNull(target.phoneIntent(sheet = false))
        }
        // Both the mobile router and the Android browser policy must agree.
        val privateHost = checkNotNull(terminalLinkTarget("https://dev.lan") { LinkOpenSide.MAC })
        val cleartext = checkNotNull(terminalLinkTarget("http://example.com") { LinkOpenSide.PHONE })
        for (target in listOf(privateHost, cleartext)) {
            assertEquals(listOf(TAB, COPY), target.actions(true, true))
            assertNull(target.phoneIntent(sheet = true))
        }
    }

    @Test fun copyPathDecodesOnceAndPreviewNeedsTheSourceMac() {
        for (raw in listOf("/Users/me/My App.swift", "file:///Users/me/My%20App.swift",
            "file://machine.local/Users/me/My%20App.swift")) {
            val target = checkNotNull(terminalLinkTarget(raw) { error("Files bypass web routing") })
            assertEquals("/Users/me/My App.swift", target.value)
            assertEquals("My App.swift", target.title)
            assertEquals(PREVIEW, target.tapAction(hasTab = true, hasMac = true))
            assertNull(target.tapAction(hasTab = true, hasMac = false))
            assertEquals(listOf(PREVIEW, PATH), target.actions(true, true))
            assertEquals(listOf(PATH), target.actions(false, false))
            assertNull(target.phoneIntent(sheet = false))
        }
        val literal = terminalLinkTarget("file:///tmp/100%2520.txt") { error("Not a web URL") }
        assertEquals("/tmp/100%20.txt", literal?.value)
    }

    @Test fun navigationRequiresASingleRecentUnobscuredTap() {
        val gate = TerminalLinkTap(slop = 8, longPressMs = 450)
        fun down() = gate.observe(MotionEvent.ACTION_DOWN, 10f, 20f, 100, false)
        fun up(time: Long = 150, obscured: Boolean = false) =
            gate.observe(MotionEvent.ACTION_UP, 12f, 20f, time, obscured)
        assertFalse(gate.consume(150))
        down()
        up()
        assertEquals(true, gate.consume(151))
        assertFalse(gate.consume(152))
        down()
        up(obscured = true)
        assertFalse(gate.consume(151))
        down()
        up(550)
        assertFalse(gate.consume(551))
        down()
        up()
        assertFalse(gate.consume(651))
        for (action in listOf(MotionEvent.ACTION_CANCEL, MotionEvent.ACTION_POINTER_DOWN, MotionEvent.ACTION_MOVE)) {
            down()
            gate.observe(action, 19f, 20f, 120, false)
            up()
            assertFalse(gate.consume(151))
        }
    }

    @Test fun tildeIsCopiedAsPrintedAndResolvedFromOnlyTheSourceMacOnOpen() {
        fun listed(mac: String, cwd: String) = JSONObject(
            """{"macId":"$mac","screens":[{"panes":[{"tabs":[{"cwd":"$cwd"}]}]}]}""",
        )
        val known = listOf(
            listed("other", "/Users/elsewhere"),
            listed("studio", "/Users/b/repo"), listed("studio", "/Users/b/docs"),
            listed("studio", "/Users/a/repo"), listed("studio", "/Users/Shared/files"),
        )
        for (raw in listOf("~/reports/App.html", "file:///~/reports/App.html")) {
            val link = checkNotNull(terminalLinkTarget(raw) { error("Mac paths bypass web routing") })
            assertEquals("~/reports/App.html", link.value)
            assertNull(link.phoneIntent(sheet = true))
            assertEquals("/Users/a/reports/App.html", terminalMacPath(link.value, "/Users/a/own", "studio", known))
            assertEquals("/home/me/reports/App.html", terminalMacPath(link.value, "/home/me", "studio", known))
            assertEquals("/Users/b/reports/App.html", terminalMacPath(link.value, "/tmp", "studio", known))
            assertNull(terminalMacPath(link.value, "/Users/Shared/work", "unknown", known))
        }
        assertEquals("/Users/a/report.html", terminalMacPath("~/report.html", null, "studio", known.drop(2)))
    }

    @Test fun onlyATerminalCanOpenAnEncodedMacFileTab() {
        val path = "/Users/me/A #1 ? 20%.html"
        val url = terminalFileUrl(path)
        assertEquals("file:///Users/me/A%20%231%20%3F%2020%25.html", url)
        assertEquals(url, terminalMacFileAddress("terminal", url))
        assertEquals(path, browserHtmlPath(url))
        assertNull(StreamWire.remoteAddress(url))
        assertFalse(BrowserUrlPolicy.isAllowed(url))
        for (kind in listOf("agent", "browser", "stream-browser", "simulator")) {
            assertNull(terminalMacFileAddress(kind, url))
        }
        for (bad in listOf("file:///~/app.html", "file://phone/tmp/app.html", "file:////server/share",
            "file:///tmp/%2e%2e/x", "file:///tmp/a%2fb", "file:///tmp/file?next", "file:///tmp/file#anchor",
            "content://provider/file", "javascript:alert(1)", "/Users/me/a.html")) {
            assertNull(bad, terminalMacFileAddress("terminal", bad))
        }
    }

    @Test fun noMenuForAmbiguousOrUnsafeTargets() {
        val invalid = listOf(
            "", "not a URL", "example.org", "app://cmd", "javascript:alert(1)", "data:text/html,hi",
            "content://provider/item", "intent://example.org", "ftp://example.org", "//example.org/file",
            "https://user@example.org/", "https://example.org\\@localhost/", "https://example.org:65536/",
            "https://example.org/\n", "https://example.org/" + "a".repeat(8192),
            "/", "/s", "/tmp/../outside", "~", "~/", "~//share/file", "~user/foo", "~/../outside",
            "file:///~/../secret", "file:///tmp/%2e%2e/secret", "file:///tmp/path%00file",
            "file:////server/share", "file:///tmp/x%2fy", "file://user@computer/tmp/file",
            "file:///tmp/%E2%80%AEfile", "file:///tmp/%5Cfile",
        )
        for (raw in invalid) assertNull(terminalLinkTarget(raw) { LinkOpenSide.PHONE })
        assertNull(terminalLinkTarget("https://example.org") { LinkOpenSide.NOT_WEB })
    }
}
