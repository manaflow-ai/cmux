package dev.cmux.android

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class ChiefActionsTest {
    @Test fun workspaceTargetsUseSafeRoutes() {
        assertEquals("workspace:cmux-next-ios", chiefWorkspaceTarget("Open cmux://workspace/cmux-next-ios"))
        assertEquals("workspace:mobile_app", chiefWorkspaceTarget("workspace:mobile_app"))
        assertEquals("workspace:cmux-next-ios", chiefWorkspaceTarget("Build cmux-next-ios now"))
    }

    @Test fun workspaceTargetsRejectUntrustedPunctuation() {
        assertNull(chiefWorkspaceTarget("workspace:../secrets"))
        assertNull(chiefWorkspaceTarget("cmux://workspace/../../secrets"))
        assertNull(chiefWorkspaceTarget("workspace:foo/bar"))
        assertNull(chiefWorkspaceTarget("workspace:foo?path=bar"))
        assertNull(chiefWorkspaceTarget("cmux://workspace/foo#fragment"))
    }
}
