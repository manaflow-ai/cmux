package dev.cmux.android

import org.junit.Assert.assertEquals
import org.junit.Test

class StreamShortcutOrderTest {
    @Test fun standardMacShortcutsComeBeforeAdditionalSessionActions() {
        val standard = listOf(
            "Spotlight", "Mission Control", "App Windows", "Switch App",
            "Copy", "Paste", "Undo", "Select All", "New Tab", "Close Window",
            "Quit App", "Screenshot", "Force Quit", "Lock Screen",
        )
        assertEquals(standard + listOf("Escape", "Control-Option-Delete"), streamShortcuts.map { it.name })
    }
}
