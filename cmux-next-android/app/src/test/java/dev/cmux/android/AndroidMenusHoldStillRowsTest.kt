package dev.cmux.android

import org.junit.Assert.*
import org.junit.Test

/** The menu keeps plain display values for one presentation. Taps revalidate live identity. */
class AndroidMenusHoldStillRowsTest {
    @Test fun promptAndReplyKeepTheCommandsOfferedWhenOpened() {
        val prompt = AgentRow("p", AgentRowKind.PROMPT, "Original question")
        val answer = AgentRow("r", AgentRowKind.RESPONSE, "Answer")
        val held = agentRowMenu(prompt, false, true, true, false)
        val pinned = agentRowMenu(answer, true, true, true, false)
        assertEquals(listOf("Copy", "Select text", "Share", "Reply", "Edit and resend", "Retry",
            "Bookmark", "Read aloud"), held.items)
        assertTrue("Unpin reply" in pinned.items)
        assertFalse("Edit and resend" in pinned.items)
        val reopened = agentRowMenu(prompt, true, true, true, false)
        assertTrue("Remove bookmark" in reopened.items)
        assertTrue("Bookmark" in held.items)
        assertEquals(listOf("Copy", "Select text", "Share", "Read aloud"),
            agentRowMenu(answer, false, true, false, true).items)
    }

    @Test fun agentDirectoryUpdatesKeepTheTargetButCannotInvertArchive() {
        val row = AgentListing("one", "Chat", "codex", "/tmp", "running")
        val held = AgentDirectoryMenu(row.id, row.archived, openNew = true, canArchive = true)
        repeat(20) { tick ->
            assertTrue(held.matches(row.copy(title = "Changed $tick", updatedAt = tick.toLong(), unread = tick % 2 == 0)))
        }
        assertEquals("Archive", held.archiveLabel)
        assertFalse(held.matches(row.copy(archived = true)))
        assertFalse(held.matches(row.copy(id = "two")))
        assertEquals("Unarchive", held.copy(archived = true).archiveLabel)
    }

    @Test fun artifactsKeepIdentityAcrossMetadataButRejectNewMacAndPath() {
        val file = FeedArtifact("notes.txt", FeedArtifactKind.Text, pathOnMac = "/a/notes.txt", macId = "m1")
        val owner = file.menuOwner()
        repeat(20) { tick ->
            assertEquals(owner, file.copy(size = tick.toLong(), detail = "Updated $tick", text = "Line $tick").menuOwner())
        }
        assertNotEquals(owner, file.copy(macId = "m2").menuOwner())
        assertNotEquals(owner, file.copy(pathOnMac = "/b/notes.txt").menuOwner())
        assertNotEquals(owner, file.copy(reference = "other.txt").menuOwner())
        val held = ArtifactPreviewMenu(available = false, hasLink = false, hasUri = false, hasText = false)
        val resolved = held.copy(available = true, hasText = true)
        assertFalse(held.copyContents || held.save || held.open || held.share)
        assertTrue(resolved.copyContents && resolved.save && resolved.share)
        assertFalse(resolved.open)
        val link = held.copy(available = true, hasLink = true)
        assertTrue(link.share && link.open)
        assertFalse(link.save || link.copyContents)
    }

    @Test fun tabHistoryKeepsTitlesAndOrderButSelectsOnlyTheSameLiveTab() {
        val a = WsTab("a", "A", "agent", publicId = "tab-a", surface = "1", agentSession = "first")
        val b = WsTab("b", "B", "browser", surface = "2")
        val tabs = mutableListOf(a, b)
        val order = mutableListOf("b", "missing", "a")
        val shown = workspaceHistoryVisits(tabs, order)
        order.reverse()
        repeat(20) { tick -> tabs[0] = a.copy(title = "A $tick") }
        assertEquals(listOf("B", "A"), shown.map { it.title })
        assertEquals("A 19", currentHistoryTab(shown.last(), tabs)?.title)
        assertNull(currentHistoryTab(a, listOf(b)))
        assertNull(currentHistoryTab(a, listOf(a.copy(agentSession = "other"))))
        assertNull(currentHistoryTab(a, listOf(a.copy(surface = "9"))))
        assertNull(currentHistoryTab(a, listOf(a.copy(publicId = "different"))))
        assertNull(currentHistoryTab(a, listOf(a, a)))
    }

    @Test fun pageHistoryUsesFreshCursorAndRejectsReplacedEntries() {
        val page = "https://example.org/docs"
        assertEquals(-2, browserHistoryMove(2, 4, page, page))
        assertEquals(1, browserHistoryMove(2, 1, page, page))
        assertNull(browserHistoryMove(2, 2, page, page))
        assertNull(browserHistoryMove(2, 1, page, "https://example.org/other"))
        assertNull(browserHistoryMove(2, 1, page, null))
        assertNull(browserHistoryMove(-1, 1, page, page))
        assertNull(browserHistoryMove(0, -1, page, page))
    }

    @Test fun pageHistoryReadsOnlyOneDirectionNearestFirstAndHandlesBothEnds() {
        fun pages(side: BrowserDirection, cursor: Int): List<Int> {
            val reads = mutableListOf<Int>()
            val pages = browserHistoryPages(side, 6, cursor) { index ->
                reads += index
                BrowserHistoryPage(index, "Page $index", "https://example.org/$index")
            }
            assertEquals(reads, pages.map { it.index })
            return reads
        }
        assertEquals(listOf(2, 1, 0), pages(BrowserDirection.Back, 3))
        assertEquals(listOf(4, 5), pages(BrowserDirection.Forward, 3))
        assertTrue(pages(BrowserDirection.Back, 0).isEmpty())
        assertTrue(pages(BrowserDirection.Forward, 5).isEmpty())
        assertTrue(pages(BrowserDirection.Forward, -1).isEmpty())
        assertTrue(pages(BrowserDirection.Back, 6).isEmpty())
    }
}
