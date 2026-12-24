package dev.cmux.android

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class WorkspaceDialogsFoldersTest {
    @Test fun folderCaptureScenesStartWithConsentButProductionDoesNot() {
        assertTrue(workspaceDemoFolderFirstUse(true, "workspace-new-folders"))
        assertTrue(!workspaceDemoFolderConsent(true, "workspace-new-folders"))
        assertTrue(workspaceDemoFolderConsent(true, "workspace-new-folders-full-disk"))
        assertTrue(workspaceDemoFolderConsent(true, "workspace-new-folders-loading"))
        assertTrue(workspaceDemoFolderConsent(true, "workspace-new-folders-off"))
        assertTrue(workspaceDemoFolderConsent(true, "workspace-new-folders-terminal"))
        assertTrue(!workspaceDemoFolderConsent(true, "workspace-new-folders-older"))
        assertTrue(!workspaceDemoFolderFirstUse(false, "workspace-new-folders"))
        assertTrue(!workspaceDemoFolderConsent(false, "workspace-new-folders-full-disk"))
    }

    @Test fun typedFolderDropsSurroundingWhitespaceAndTrailingSlashes() {
        assertEquals("~/code/app", workspaceFolderPath("  ~/code/app/ "))
        assertEquals("/", workspaceFolderPath("///"))
        assertEquals("~", workspaceFolderPath("~/"))
        assertEquals("/Users/me/My Project", workspaceFolderPath("/Users/me/My Project///"))
        assertNull(workspaceFolderPath("  "))
    }

    @Test fun typedFolderAcceptsAbsoluteAndHomeRelativePaths() {
        for (path in listOf("~", "/", "~/code/my project", "/Users/me/x", "/Users/me/Pat’s Photos")) {
            assertNull(workspaceFolderRefusal(path, "Studio"))
        }
    }

    @Test fun typedFolderRefusesRelativePathsAndTerminalControlCharacters() {
        assertTrue(workspaceFolderRefusal("code", "Studio").orEmpty().contains("starting with / or ~/"))
        val refused = listOf(
            "/tmp/bang!", "/tmp/a\\b", "/tmp/a\u007fb", "/tmp/a\u0015b", "~/a\u200bb",
            "/tmp/a\u2028b", "/tmp/a\u2029b", "~/safe/../folder", "/tmp/a\udb40\udc01b",
        )
        refused.forEach { path ->
            assertTrue(workspaceFolderRefusal(path, "Studio").orEmpty().contains("Open it in cmux on Studio"))
        }
    }

    @Test fun displayPathReplacesOnlyTheHomeFolderAndItsChildren() {
        val home = "/Users/demo"
        assertEquals("~", workspaceFolderLabel(home, home))
        assertEquals("~/project", workspaceFolderLabel("$home/project", home))
        assertEquals("/Users/demo2", workspaceFolderLabel("/Users/demo2", home))
        assertEquals(home, workspaceFolderLabel(home, ""))
        assertEquals("/", workspaceFolderLabel("/", home))
    }

    @Test fun folderSearchMatchesNamesCaseAndDiacriticsInsensitively() {
        val entries = listOf(
            WorkspaceFolderEntry("cmux", "folder"),
            WorkspaceFolderEntry("Café", "folder"),
            WorkspaceFolderEntry("CMUX-next", "folder"),
            WorkspaceFolderEntry("notes.md", "file"),
        )
        val search = WorkspaceFolderSearch(entries, showHidden = false)
        assertEquals(listOf("cmux", "CMUX-next"), search.matching("cmux").map { it.name })
        assertEquals(listOf("Café"), search.matching(" cafe ").map { it.name })
        assertEquals(4, search.matching("  ").size)
        assertTrue(search.matching("zzz").isEmpty())
    }

    @Test fun folderSearchRespectsHiddenFilterAndKeepsLockedEntries() {
        val hidden = WorkspaceFolderEntry(".ssh", "folder", hidden = true, locked = true)
        val visible = WorkspaceFolderEntry("Documents", "folder", locked = true)
        assertEquals(listOf("Documents"), WorkspaceFolderSearch(listOf(hidden, visible), false).matching("").map { it.name })
        assertEquals(listOf(".ssh"), WorkspaceFolderSearch(listOf(hidden), true).matching("ssh").map { it.name })
        assertTrue(WorkspaceFolderSearch(emptyList(), false).emptyFolder)
    }
}
