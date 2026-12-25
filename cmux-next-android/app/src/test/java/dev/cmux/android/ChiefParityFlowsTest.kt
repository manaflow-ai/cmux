package dev.cmux.android

import org.junit.Assert.*
import org.junit.Test

class ChiefParityFlowsTest {
    @Test fun chiefTabBadgeCountsOnlyThePrimaryUnreadConversationAndHonorsMute() {
        val rows = listOf(
            HomeConversation("other", "Other", chief = true, unreadCount = 9, unread = true),
            HomeConversation("main", "Chief", chief = true, main = true, unreadCount = 3, unread = true),
        )
        assertEquals(3, chiefTabBadge(rows))
        assertEquals(0, chiefTabBadge(rows.map { if (it.id == "main") it.copy(muted = true) else it }))
        assertEquals(3, chiefTabBadge(rows, activeId = "other"))
        assertEquals(0, chiefTabBadge(rows, activeId = "main"))
    }

    @Test fun chiefPhotoPickerConfirmClosesDrawerAndKeepsBothPickedPhotos() {
        val first = ChiefPhotoSelection(listOf("content://photos/1", "content://photos/2"))
        assertEquals(first.copy(drawerOpen = false), chiefPhotoPickerResult(first, first.uris))
        val changed = chiefPhotoPickerResult(first, listOf("content://photos/1", "content://photos/3"))
        assertTrue(changed.drawerOpen)
        assertEquals(listOf("content://photos/1", "content://photos/3"), changed.uris)
        assertTrue(chiefPhotoPickerResult(first, emptyList()).drawerOpen)
        assertEquals(listOf("content://photos/1", "content://photos/3"),
            chiefPhotoPickerResult(first, listOf("content://photos/1", "content://photos/3", "content://photos/3")).uris)
    }

    @Test fun chiefUnreadBadgeClearsOnOpenAndRelaunchReadCursorThenCountsNewReply() {
        val rows = listOf(
            ChiefBubble("r1", "one", seq = 1),
            ChiefBubble("r2", "two", seq = 2),
            ChiefBubble("mine", "sent", mine = true, seq = 3),
        )
        assertEquals(2, chiefUnreadReplyCount(rows, peerRead = 0))
        assertEquals(0, chiefUnreadReplyCount(rows, peerRead = 0, active = true))
        // A relaunch restores the read cursor, so opening Chief does not count the same replies again.
        assertEquals(0, chiefUnreadReplyCount(rows, peerRead = 2))
        val afterRelaunch = rows + ChiefBubble("r3", "new", seq = 4)
        assertEquals(1, chiefUnreadReplyCount(afterRelaunch, peerRead = 2))
        assertEquals(0, chiefUnreadReplyCount(afterRelaunch, peerRead = 2, muted = true))
    }

    @Test fun chiefTopTapsCoalesceWhileLandingAndReopenAfterThePageFinishes() {
        val gate = ChiefTopTapGate()
        assertTrue(gate.begin())
        assertFalse(gate.begin())
        gate.finish()
        assertTrue(gate.begin())
    }
}
