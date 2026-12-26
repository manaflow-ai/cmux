package dev.cmux.android

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Test

class WorkspaceDaemonCreateTest {
    @Test
    fun defaultDirectoryDoesNotWriteToTheShell() {
        for (path in listOf("", "~", "~/")) assertNull(workspaceDirectoryLine(path))
    }

    @Test
    fun directoryIsOneLiteralArgumentWithOnlyTheHomePrefixExpanded() {
        assertEquals("cd '/' && clear\n", workspaceDirectoryLine("/"))
        assertEquals("cd ~/'猫/📁 summer' && clear\n", workspaceDirectoryLine("~/猫/📁 summer"))
        assertEquals("cd '/O'\\''Brien/\$HOME; *' && clear\n", workspaceDirectoryLine("/O'Brien/\$HOME; *"))
        assertEquals("cd ~/'a'\\''b'\\''c' && clear\n", workspaceDirectoryLine("~/a'b'c"))
    }

    @Test
    fun relativeAndParentSegmentsCannotEscapeTheSelectedFolder() {
        for (path in listOf(".", "..", "relative", "~user/code", "/a/../b", "~/..", "/../")) {
            val error = assertThrows(LiveError::class.java) { workspaceDirectoryLine(path) }
            assertEquals("invalid_directory", error.code)
        }
    }

    @Test
    fun rejectsLineEditorControlsAndShellHistoryCharacters() {
        for (part in listOf("\n", "\r", "\t", "\u0000", "\u001b", "\u007f", "\u0085", "\u2028",
            "\u2029", "\u202e", "\u200b", "\uDB40\uDC01", "\\", "!")) {
            val error = assertThrows(LiveError::class.java) { workspaceDirectoryLine("~/a" + part + "b") }
            assertEquals("invalid_directory", error.code)
        }
    }
}
