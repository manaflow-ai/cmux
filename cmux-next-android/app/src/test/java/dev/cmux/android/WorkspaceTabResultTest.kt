package dev.cmux.android

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.runBlocking
import org.junit.Assert.*
import org.junit.Test

class WorkspaceTabResultTest {
    private val original = WorkspaceDemo.items.first()
    private val pending = original.insertingTab(WsTab("new-pending", "Terminal", "terminal"))

    @Test fun refusedNewTabKeepsTheRealSelectionWithoutRetrying() = runBlocking {
        val source = WorkspaceSource("team", false)
        source.rows = listOf(original)
        source.rememberTab(original)
        var sends = 0
        val rejected = workspaceTabUpdate(original, pending) {
            sends++
            throw LiveError("forbidden")
        }
        assertEquals(WorkspaceTabResult.Refused("Couldn’t open the tab. Try again."), rejected)
        assertEquals(1, sends)
        assertEquals(original.active, source.selectedTabs[original.macId to original.id])
        assertFalse(source.rows.single().tabs.any { it.id == "new-pending" })
    }

    @Test fun unansweredCreateReturnsWithoutPublishingTheTemporarySurface() = runBlocking {
        val timedOut = workspaceTabUpdate(original, pending, timeoutMillis = 20) { awaitCancellation() }
        assertTrue(timedOut is WorkspaceTabResult.Refused)
        assertTrue((timedOut as WorkspaceTabResult.Refused).reason.contains("Check Tabs"))
        assertEquals(timedOut, workspaceTabUpdate(original, pending) { null })
        assertEquals(WorkspaceTabResult.Applied("42"), workspaceTabUpdate(original, pending) { "42" })
    }

    @Test fun cancellationsAndErrorsForOtherCommandsStayDistinct() {
        assertThrows(CancellationException::class.java) {
            runBlocking { workspaceTabUpdate(original, pending) { throw CancellationException() } }
        }
        assertThrows(LiveError::class.java) {
            runBlocking { workspaceTabUpdate(pending, original) { throw LiveError("forbidden") } }
        }
    }
}
