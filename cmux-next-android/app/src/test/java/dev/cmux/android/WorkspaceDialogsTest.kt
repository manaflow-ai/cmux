package dev.cmux.android

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class WorkspaceDialogsTest {
    private fun row(folder: String, kind: String = "agent") = WsItem(
        "w1", "Test", "m1", "Mac", listOf(WsTab("t1", "Tab", kind)), folder = folder,
    )

    @Test fun pillSkipsHomeAndPrivateRootsAndRespectsOpenFolderOrder() {
        val unsuitable = listOf("", "~", "/", "/Users", "/Users/me", "/var", "/var/root",
            "~/foo/../..", "relative").map { row(it) }
        assertNull(workspacePillFolder(unsuitable))
        assertEquals("~/code", workspacePillFolder(unsuitable + row("~/code") + row("/Users/Shared")))
        assertEquals("/Users/Shared", workspacePillFolder(listOf(row("/Users/Shared"))))
    }

    @Test fun pillFallsBackToTerminalWithoutUsableAgentOrFolder() {
        assertNull(workspacePillFolder(emptyList()))
        assertNull(workspacePillFolder(listOf(row("~/code", "terminal"))))
        assertNull(workspacePillFolder(listOf(row("~/code").copy(offline = true))))
        assertNull(workspacePillFolder(listOf(row("~/code").copy(isHome = true))))
    }
}
