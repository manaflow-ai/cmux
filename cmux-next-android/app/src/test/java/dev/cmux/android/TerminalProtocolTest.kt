package dev.cmux.android

import java.util.Base64
import kotlinx.coroutines.runBlocking
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class TerminalProtocolTest {
    private val features = setOf("attach-identity-v1", "attach-replay-history-rows-v1", "attach-initial-size")
    private val addr = TerminalPlace("studio", 8, "run-A", "term_alpha", "/Users/ana")
    private val grid = TerminalGrid(57, 32)

    private fun row(mac: String = "studio", extra: String = "") =
        JSONObject("""{"macId":"$mac","generation":"run-A","screens":[{"panes":[{"tabs":[
            {"kind":"browser","surface":5},
            {"kind":"pty","surface":8,"cwd":"/Users/ana","terminal_id":"term_alpha"$extra}
        ]}]}]}""")

    @Test fun attachUsesTheDaemonGenerationAndDurableIdentity() {
        val selected = requireNotNull(TerminalPlace.from(listOf(row()), "studio", "s8"))
        assertEquals(addr, selected)
        val initial = selected.attach(features, 0, grid)
        assertEquals(8, initial.getInt("surface"))
        assertEquals("run-A", initial.getString("expected_generation"))
        assertEquals("term_alpha", initial.getString("expected_terminal_id"))
        assertEquals(0, initial.getInt("replay_history_rows"))
        assertEquals(57, initial.getInt("cols"))
        assertEquals(32, initial.getInt("rows"))

        val missing = selected.copy(generation = null)
        assertThrows(TerminalEnded::class.java) { missing.attach(features, 0) }
        val moved = missing.resolve(JSONObject("""{"surface":64,"generation":"run-B"}"""))
        val older = moved.attach(features, 2_000)
        assertEquals(64, older.getInt("surface"))
        assertEquals("run-B", older.getString("expected_generation"))
        assertEquals("term_alpha", older.getString("expected_terminal_id"))
        assertEquals(2_000, older.getInt("replay_history_rows"))
        assertThrows(LiveError::class.java) { missing.resolve(JSONObject("""{"surface":null}""")) }
        assertThrows(TerminalEnded::class.java) { selected.resolve(JSONObject("""{"lifecycle":"exited"}""")) }
    }

    @Test fun aReregisteredMacCannotUseAnOfflineMacsSlot() {
        val saved = row("old-registration")
        val active = row("new-registration").put("generation", "run-B")
        assertNull(TerminalPlace.from(listOf(saved), "new-registration", "8"))
        val chosen = TerminalPlace.from(listOf(saved, active), "new-registration", "8")
        assertEquals(addr.copy(mac = "new-registration", generation = "run-B"), chosen)
        assertNull(TerminalPlace.from(listOf(active), null, "8"))
        assertNull(TerminalPlace.from(listOf(active), "new-registration", "5"))
        assertNull(TerminalPlace.from(listOf(active), "new-registration", "-1"))
    }

    @Test fun aKeptTerminalFollowsItsResourceWithoutReusingTheOldNumber() {
        val oldSlot = row()
        fun tab(row: JSONObject) = row.getJSONArray("screens").getJSONObject(0)
            .getJSONArray("panes").getJSONObject(0).getJSONArray("tabs").getJSONObject(1)
        tab(oldSlot).put("terminal_resource_id", "term_replacement")
        val listing = listOf(oldSlot)
        assertNull(TerminalPlace.from(listing, "studio", "8", "term_alpha"))
        val moved = row()
        tab(moved).put("surface", 9)
        val updated = listing + moved
        assertEquals(addr.copy(surface = 9), TerminalPlace.from(updated, "studio", "8", "term_alpha"))
        val streamed = row()
        tab(streamed).put("kind", "remote-terminal")
        assertEquals(addr, TerminalPlace.from(listOf(streamed), "studio", "8"))
    }

    @Test fun slimRowsVerifyTheOriginalTabAfterResolvingATerminal() {
        val previous = addr.copy(tabResource = "tab_original")
        val slim = previous.copy(terminal = null)
        assertTrue(previous.matchesListing(slim))
        assertTrue(previous.matchesListing(slim.copy(cwd = "/tmp")))
        assertFalse(previous.matchesListing(slim.copy(generation = "run-B")))
        assertFalse(previous.matchesListing(slim.copy(tabResource = "tab_reused")))
        assertFalse(previous.matchesListing(slim.copy(surface = 9)))
        assertFalse(previous.matchesListing(slim.copy(terminal = "term_other")))
        assertFalse(addr.matchesListing(addr.copy(terminal = null)))
        assertFalse(previous.matchesListing(null))
    }

    @Test fun aKeptSlimTabFollowsItsIdWhenTheOldSlotIsReused() {
        val reused = row(extra = ""","tab_resource_id":"tab_other"""")
        val moved = row(extra = ""","tab_resource_id":"tab_original"""")
        val tab = moved.getJSONArray("screens").getJSONObject(0).getJSONArray("panes")
            .getJSONObject(0).getJSONArray("tabs").getJSONObject(1)
        tab.put("surface", 9)
        tab.remove("terminal_id")
        assertNull(TerminalPlace.from(listOf(reused), "studio", "8", "tab_original"))
        assertEquals(addr.copy(surface = 9, tabResource = "tab_original", terminal = null),
            TerminalPlace.from(listOf(reused, moved), "studio", "8", "tab_original"))
    }

    @Test fun aParkedShellCanStartWhenShown() {
        val parked = row(extra = ""","dead":true,"relaunch":{"on_show":true}""")
        assertEquals(addr, TerminalPlace.from(listOf(parked), "studio", "8"))
        assertNull(TerminalPlace.from(listOf(row(extra = ""","dead":true""")), "studio", "8"))
    }

    @Test fun newTabBecomesAttachableOnlyWhenListed() {
        assertNull(TerminalPlace.from(emptyList(), "studio", "8"))
        assertNull(TerminalPlace.from(listOf(row()), "studio", "new-8"))
        val tab = requireNotNull(TerminalPlace.from(listOf(row()), "studio", "8"))
        assertEquals(8, tab.attach(features, 0).getInt("surface"))
        assertFalse(tab.attach(emptySet(), 10, grid).has("replay_history_rows"))
        assertFalse(tab.attach(features, null).has("replay_history_rows"))
        assertFalse(tab.attach(emptySet(), null, grid).has("cols"))
        assertEquals("run-A", tab.attach(features, null).getString("expected_generation"))
    }

    @Test fun binaryInputAndComposerSubmissionsStayDistinct() {
        val bytes = byteArrayOf(0, 13, 0xff.toByte())
        val raw = addr.input(emptySet(), bytes, false)
        assertArrayEquals(bytes, Base64.getDecoder().decode(raw.getString("bytes")))
        assertFalse(raw.has("text"))
        val body = "two lines\n中文".toByteArray()
        val submission = addr.input(setOf("send-key-v1", "send-expect-agent-v1"), body, true)
        assertEquals(body.decodeToString(), submission.getString("text"))
        assertTrue(submission.getBoolean("paste"))
        assertTrue(submission.getBoolean("submit"))
        assertTrue(submission.getString("key").isNotEmpty())
        assertFalse(submission.has("bytes"))
        assertThrows(LiveError::class.java) { addr.input(emptySet(), body, true) }
    }

    @Test fun clearHistoryAddressesTheAttachedSurfaceWithoutSendingAFallbackKey() = runBlocking {
        val moved = addr.resolve(JSONObject("""{"surface":7,"generation":"run-B"}"""))
        val calls = mutableListOf<JSONObject>()
        val clear = TerminalHistoryClear(moved, setOf("clear-history-v1", "clear-history-key-v1"), { moved }) { method, params ->
            calls += LiveRpc.command("1", method, params)
            JSONObject()
        }
        assertTrue(clear.available(moved))
        assertTrue(clear.clear())
        val request = calls.single()
        assertEquals("clear-history", request.getString("cmd"))
        assertEquals(7, request.getInt("surface"))
        assertEquals(setOf("id", "cmd", "surface"), request.keys().asSequence().toSet())
    }

    @Test fun clearHistoryRechecksTheMacAndShellBeforeSending() = runBlocking {
        var listed: TerminalPlace? = addr
        fun command(capabilities: Set<String>) = TerminalHistoryClear(addr, capabilities, { listed }) { _, _ ->
            throw AssertionError("No command should reach an unsupported or replaced terminal")
        }
        for (unsupported in listOf(emptySet(), setOf("clear-history-key-v1"))) {
            val old = command(unsupported)
            assertFalse(old.available(addr))
            assertFalse(old.clear())
        }
        val held = command(setOf("clear-history-v1"))
        assertTrue(held.available(addr))
        for (changed in listOf(null, addr.copy(mac = "other"), addr.copy(generation = "run-B"),
            addr.copy(surface = 17), addr.copy(terminal = "term_new"))) {
            listed = changed
            assertFalse(held.available(changed))
            assertFalse(held.clear())
        }
    }

    @Test fun clearHistoryRefusalAndTimeoutNeverRetryOrSendKeys() = runBlocking {
        for (error in listOf("refused", "reply_timeout", "closed")) {
            var requests = 0
            val clear = TerminalHistoryClear(addr, setOf("clear-history-v1"), { addr }) { method, params ->
                requests++
                assertEquals("clear-history", method)
                assertFalse(params.has("fallback_key"))
                throw LiveError(error)
            }
            assertFalse(clear.clear())
            assertEquals(1, requests)
        }
    }

    @Test fun replayResetsOnceAndPrecedesPendingAndOutput() {
        val decoder = TerminalStream(8)
        val state = JSONObject("""{"surface":8,"event":"vt-state","cols":110,"rows":40,"data":"YQ==",
            "pending":"Yg==","history_rows_omitted":259}""")
        val replay = decoder.read(state) as TerminalEvent.Bytes
        assertEquals(TerminalGrid(110, 40), replay.reset)
        assertEquals("ab", replay.data.decodeToString())
        assertEquals(259, replay.omitted)
        val resize = state.put("event", "resized").put("replay", "Yw==")
        assertNull(decoder.read(resize))
        val changed = decoder.read(resize.put("cols", 90)) as TerminalEvent.Bytes
        assertEquals(TerminalGrid(90, 40), changed.reset)
        assertEquals("cb", changed.data.decodeToString())
        val output = JSONObject("""{"surface":8,"event":"output","data":"ZA=="}""")
        assertNull((decoder.read(output) as TerminalEvent.Bytes).reset)
        assertEquals("d", (decoder.read(output) as TerminalEvent.Bytes).data.decodeToString())
        assertNull(decoder.read(output.put("surface", 9)))
        assertEquals(TerminalEvent.Resync, decoder.read(JSONObject("""{"event":"overflow"}""")))
        assertEquals(TerminalEvent.Detached(TerminalDetach.Ended),
            decoder.read(JSONObject("""{"event":"detached","surface":8}""")))
    }

    @Test fun detachClassifiesTheReasonWithoutWritingIntoTheMirror() {
        val event = JSONObject("""{"event":"detached","surface":8}""")
        val old = TerminalStream(8)
        val pinned = TerminalStream(8, canResolve = true)
        fun classify(stream: TerminalStream) = (stream.read(event) as TerminalEvent.Detached).disposition
        for (reason in listOf(null, "new-reason")) {
            event.put("reason", reason)
            assertEquals(TerminalDetach.Ended, classify(old))
            assertEquals(TerminalDetach.Reattach, classify(pinned))
        }
        for (reason in listOf("network", "host-shutdown")) {
            event.put("reason", reason)
            assertEquals(TerminalDetach.Reattach, classify(old))
            assertEquals(TerminalDetach.Reattach, classify(pinned))
        }
        event.put("reason", "superseded")
        assertEquals(TerminalDetach.Held("Opened in another view"), classify(pinned))
        event.put("reason", "disconnected-by")
        assertEquals(TerminalDetach.Held("Taken over on another device"), classify(old))
        val by = JSONObject().put("device_name", "Laptop").put("display_name", "Backup")
        event.put("by", by)
        assertEquals(TerminalDetach.Held("Taken over by Laptop"), classify(pinned))
        by.put("device_name", " \n\u202E")
        assertEquals(TerminalDetach.Held("Taken over by Backup"), classify(pinned))
        assertNull(pinned.read(event.put("surface", 9)))
    }

    @Test fun aReplacementTerminalOrTabIsNeverAcceptedOnReattach() {
        assertThrows(TerminalEnded::class.java) {
            addr.resolve(JSONObject("""{"surface":8,"terminal_resource_id":"term_other"}"""))
        }
        assertThrows(TerminalEnded::class.java) {
            addr.copy(tabResource = "tab_first").resolve(JSONObject("""{"surface":8,"tab_resource_id":"tab_other"}"""))
        }
        val ended = assertThrows(TerminalEnded::class.java) {
            addr.resolve(JSONObject("""{"surface":null,"lifecycle":"tombstoned"}"""))
        }
        assertEquals("Process exited", ended.line)
        val slim = addr.copy(terminal = null, tabResource = "tab_first")
        assertTrue(slim.canResolve)
        assertFalse(addr.copy(terminal = null).canResolve)
        assertFalse(addr.sameTerminal(addr.copy(mac = "elsewhere")))
    }

    @Test fun retryBacksOffOnlyAfterRapidDropsOrFailedHandshakes() {
        val policy = TerminalRetries()
        val delays = listOf<Long?>(250, 500, 1_000, 2_000, 4_000, 8_000, null)
        assertEquals(delays, delays.map { policy.nextDelayMs(null) })
        assertEquals(0L, policy.nextDelayMs(0))
        assertFalse(policy.missingOnMac)
        assertEquals(delays, delays.map { policy.nextDelayMs(4_999_999_999L) })
        assertEquals(0L, policy.nextDelayMs(5_000_000_000L))
        assertEquals(250L, policy.nextDelayMs(0L))
        assertEquals(250L, policy.nextDelayMs(null))
        repeat(4) { policy.nextDelayMs(null) }
        assertTrue(policy.missingOnMac)
    }

    @Test fun detachedKeystrokesLeaveOnceAndOnlyForTheSameTerminal() {
        val held = DetachedTerminalKeys()
        val sent = mutableListOf<String>()
        fun accept(item: TerminalSend): Boolean = sent.add(item.data.decodeToString())
        assertTrue(held.append(addr, "echo".toByteArray(), 0))
        assertTrue(held.append(addr, " hello\r".toByteArray(), 100))
        val moved = addr.copy(surface = 19, generation = "run-B")
        assertTrue(held.drain(moved, 9_999_999_999L, ::accept))
        assertTrue(held.drain(moved, 10_000_000_001L, ::accept))
        assertEquals(listOf("echo hello\r"), sent)
        assertTrue(held.append(addr, "other".toByteArray(), 0))
        assertFalse(held.drain(addr.copy(terminal = "term_other"), 1, ::accept))
        assertTrue(held.append(addr, "unsure".toByteArray(), 0))
        assertFalse(held.drain(addr, 1) { false })
        assertTrue(held.drain(addr, 2, ::accept))
        assertEquals(1, sent.size)
    }

    @Test fun droppingACommandNeverSendsItsTail() {
        val held = DetachedTerminalKeys()
        assertTrue(held.append(addr, "prefix".toByteArray(), 0))
        assertFalse(held.expire(9_999_999_999L))
        assertTrue(held.expire(10_000_000_000L))
        assertFalse(held.discard(keepRefusing = true))
        assertFalse(held.append(addr, byteArrayOf(13), 10_000_000_001L))
        assertTrue(held.drain(addr, 10_000_000_002L) { error("expired command") })
        assertTrue(held.append(addr, ByteArray(16 * 1024), 0))
        assertFalse(held.append(addr, byteArrayOf(13), 1))
        assertTrue(held.drain(addr, 2) { error("oversize command") })
        assertFalse(held.append(addr.copy(terminal = null), byteArrayOf(13), 3))
    }

    @Test fun invalidFramesNeverBecomeShellInput() {
        val decoder = TerminalStream(8)
        assertThrows(IllegalArgumentException::class.java) {
            decoder.read(JSONObject("""{"event":"output","data":"!?!"}"""))
        }
        assertThrows(IllegalArgumentException::class.java) { TerminalGrid(2048, 2048) }
        assertThrows(IllegalArgumentException::class.java) { TerminalGrid(-4, 17) }
    }

    @Test fun aHostReplayCannotChangeTheMeasuredPhoneClaim() {
        val info = terminalClientInfo()
        assertTrue("host-grid-view-v1" in terminalCapabilities(info))
        val stream = TerminalStream(8)
        val wide = stream.read(JSONObject("""{"event":"vt-state","surface":8,"cols":120,"rows":20}"""))
        assertEquals(TerminalGrid(120, 20), (wide as TerminalEvent.Bytes).reset)
        val own = terminalClaim(grid, true, false, true, true, true, false)
        assertEquals("57×32", terminalHostContext(own, null, null).getString("claim"))
        assertEquals(57, addr.attach(features, 0, own).getInt("cols"))
    }

    @Test fun backgroundAndLockReleaseTheClaimAndResumeReclaims() {
        fun size(active: Boolean) = terminalClaim(grid, true, false, active, true, true, false)
        assertEquals(listOf(grid, null, null, grid), listOf(true, false, false, true).map(::size))
    }

    @Test fun onlyTheVisibleFocusedTerminalFaceCanClaim() {
        assertNull(terminalClaim(grid, true, false, true, false, true, false))
        assertNull(terminalClaim(grid, true, false, true, true, false, false))
        assertNull(terminalClaim(grid, true, false, true, true, true, true))
        assertNull(terminalClaim(grid, false, false, true, true, true, false))
        assertEquals(grid, terminalClaim(grid, false, true, true, true, true, false))
        assertNull(terminalClaim(grid, false, true, true, true, true, true))
    }

    @Test fun findUsesSoftWrapsButStopsAtHardLineBreaks() {
        val lines = listOf(
            TerminalSearchRow("alpha be"), TerminalSearchRow("ta gamma", true),
            TerminalSearchRow(" delta", true), TerminalSearchRow("zeta"),
        )
        assertEquals(listOf(TerminalMatch(0, 6, 3, 2)), TerminalFind("beta gamma de").matchesRows(lines))
        assertEquals(listOf(TerminalMatch(0, 6, 2, 1)), TerminalFind("b.ta", word = true, regex = true).matchesRows(lines))
        assertEquals(listOf(TerminalMatch(1, 3, 8)), TerminalFind("gamma").matchesRows(lines))
        assertTrue(TerminalFind("deltazeta").matchesRows(lines)!!.isEmpty())
        assertTrue(TerminalFind("be", word = true).matchesRows(lines)!!.isEmpty())
    }

    @Test fun findOffsetsIncludeSurrogatePairsAndTrailingSpacesAtWraps() {
        val lines = listOf(
            TerminalSearchRow("😛 do "), TerminalSearchRow("it", true),
            TerminalSearchRow("do"), TerminalSearchRow(" it", true),
        )
        assertEquals(
            listOf(TerminalMatch(0, 3, 2, 1), TerminalMatch(2, 0, 3, 3)),
            TerminalFind("DO IT").matchesRows(lines),
        )
        assertTrue(TerminalFind("DO IT", matchCase = true).matchesRows(lines)!!.isEmpty())
        assertNull(TerminalFind("(", regex = true).matchesRows(lines))
    }

    @Test fun searchAcceptsLiteralUnicodeCaseWholeWordAndBoundedRegex() {
        val lines = listOf("MATch match matched", "f[0] 中文")
        assertEquals(3, TerminalFind("match").matches(lines)?.size)
        assertEquals(2, TerminalFind("match", word = true).matches(lines)?.size)
        assertEquals(1, TerminalFind("match", matchCase = true, word = true).matches(lines)?.size)
        assertEquals(listOf(TerminalMatch(1, 0, 4)), TerminalFind("f[0]").matches(lines))
        assertEquals(listOf(TerminalMatch(1, 5, 7)), TerminalFind("中文", regex = true).matches(lines))
        assertNull(TerminalFind("[", regex = true).matches(lines))
        assertEquals(10_000, TerminalFind("z").matches(listOf("z".repeat(11_000)))?.size)
    }
}
