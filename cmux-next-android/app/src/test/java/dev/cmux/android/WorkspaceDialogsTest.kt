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

    @Test fun recentFoldersUseActivityOrderAndAtMostFiveDistinctOnlineFolders() {
        val active = (1L..7L).map { row("~/code/$it").copy(lastActivityAt = it) }
        val excluded = listOf(row("~/home").copy(isHome = true), row("~/offline").copy(offline = true), row(""))
            .map { it.copy(lastActivityAt = 100L) }
        val duplicate = row("~/code/2").copy(lastActivityAt = 10L)
        assertEquals(listOf("~/code/2", "~/code/7", "~/code/6", "~/code/5", "~/code/4"),
            workspaceRecentFolders(active + excluded + duplicate))
    }
}
