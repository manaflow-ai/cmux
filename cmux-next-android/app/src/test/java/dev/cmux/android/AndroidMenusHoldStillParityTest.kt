package dev.cmux.android

import org.junit.Assert.assertEquals
import org.junit.Test

/** MenuSnapshot is the Android equivalent of iOS MenuSnapshot. */
class AndroidMenusHoldStillParityTest {
    @Test fun capturedRowsRemainStableWhenTheLiveSourceChanges() {
        val source = mutableListOf("Pin", "Mark as Read")
        val snapshot = MenuSnapshot.capture("ws-1", source)
        source[1] = "Mark as Unread"
        source += "Archive"
        assertEquals("ws-1", snapshot.ownerId)
        assertEquals(listOf("Pin", "Mark as Read"), snapshot.items)
    }
}
