package dev.cmux.android

import org.junit.Assert.assertEquals
import org.junit.Test

class WorkspaceTabStripGeometryTest {
    @Test fun pagedStripPreservesNeighborPeeksAndCapsLongTitles() {
        // Same two fixtures as CmuxTabsKit StripPagingTests.aChipLeavesRoomForItsNeighbors.
        assertEquals(166f, workspaceStripChipMax(258f), .001f)
        assertEquals(200f, workspaceStripChipMax(600f), .001f)
        assertEquals(72f, workspaceStripChipMax(164f), .001f)
        assertEquals(60f, workspaceStripChipMax(110f), .001f)
    }
}
