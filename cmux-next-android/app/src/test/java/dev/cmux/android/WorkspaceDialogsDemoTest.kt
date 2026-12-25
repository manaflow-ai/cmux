package dev.cmux.android

import org.junit.Assert.*
import org.junit.Test

class WorkspaceDialogsDemoTest {
    @Test fun homeUsesTheSameVisibleNamesAndProtectionAsThePhoneFixture() {
        val home = WorkspaceFolderDemo.listing("~", hidden = false)
        assertEquals("/Users/aziz", home.path)
        assertEquals(listOf("Desktop", "Developer", "Documents", "Downloads", "Library", "Projects", "notes.md"),
            home.entries.map { it.name })
        assertEquals(listOf("Desktop", "Documents", "Downloads"), home.entries.filter { it.locked }.map { it.name })
        assertEquals(8712L, home.entries.last().size)
        val expanded = WorkspaceFolderDemo.listing(home.path, hidden = true)
        assertEquals(listOf(".aws", ".config", ".oh-my-zsh", ".ssh", ".zshrc"),
            expanded.entries.filter { it.hidden }.map { it.name })
        assertFalse(expanded.entries.first { it.name == ".ssh" }.locked)
    }

    @Test fun documentsNeedFullDiskAccessForTypedPathsToo() {
        val denied = assertThrows(WorkspaceFolderError::class.java) {
            WorkspaceFolderDemo.listing("~/Documents/Taxes", hidden = false)
        }
        assertEquals("privacy", denied.code)
        val allowed = WorkspaceFolderDemo.listing("~/Documents", hidden = false, fullDisk = true)
        assertEquals(listOf("Taxes", "plan.pages"), allowed.entries.map { it.name })
        assertTrue(WorkspaceFolderDemo.listing("~/Documents/Taxes", false, true).entries.isEmpty())
        val missing = assertThrows(WorkspaceFolderError::class.java) {
            WorkspaceFolderDemo.listing("~/Missing", hidden = true)
        }
        assertEquals("not_found", missing.code)
    }

    @Test fun nestedFolderNamesResolveUnderTheCanonicalMacHome() {
        val project = WorkspaceFolderDemo.listing("~/Developer/cmux", true)
        assertEquals("/Users/aziz/Developer/cmux", project.path)
        assertTrue(project.entries.first().hidden)
        assertTrue(project.entries.any { it.name == "Packages" && it.kind == "folder" })
        assertTrue(WorkspaceFolderDemo.listing(project.path + "/Packages/macOS", false).entries.isEmpty())
    }
}
