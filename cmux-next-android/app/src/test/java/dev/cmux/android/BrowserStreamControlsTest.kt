package dev.cmux.android

import androidx.compose.ui.graphics.toArgb
import org.junit.Assert.*
import org.junit.Test

class BrowserStreamControlsTest {
    @Test fun fadeOnlyWhereKeysExtendBeyondTheStrip() {
        assertEquals(0f to 0f, browserFade(0, 0, 24f, false))
        assertEquals(0f to 0f, browserFade(0, Int.MAX_VALUE, 24f, false))
        assertEquals(0f to 24f, browserFade(0, 100, 24f, false))
        assertEquals(3f to 24f, browserFade(3, 100, 24f, false))
        assertEquals(24f to 24f, browserFade(30, 100, 24f, false))
        assertEquals(24f to 0f, browserFade(100, 100, 24f, false))
        assertEquals(5f to 4f, browserFade(4, 9, 24f, true))
        assertEquals(24f to 0f, browserFade(0, 100, 24f, true))
    }

    @Test fun keyboardLeavesWithItsTab() {
        assertTrue(browserKeyboardShown("tab1", "tab1", true, true))
        assertFalse(browserKeyboardShown("tab1", "tab2", true, true))
        assertFalse(browserKeyboardShown("tab1", null, true, true))
        assertFalse(browserKeyboardShown("tab1", "tab1", false, true))
        assertFalse(browserKeyboardShown("tab1", "tab1", true, false))
    }

    @Test fun keyboardClipsTheOldFrameAtFullWidthUntilTheMacResizes() {
        val old = StreamRect(860, 1580)
        assertEquals(790, browserPageHeight(430, 790, null))
        assertEquals(790, browserPageHeight(430, 790, old))
        assertEquals(790, browserPageHeight(430, 454, old))
        assertEquals(448, browserPageHeight(430, 454, StreamRect(860, 896)))
        assertEquals(454, browserPageHeight(430, 454, StreamRect(860, 908)))
        assertEquals(454, browserPageHeight(430, 454, StreamRect(0, 0)))
        assertEquals(16384, browserPageHeight(430, 454, StreamRect(1, Int.MAX_VALUE)))
    }

    @Test fun pageBackgroundAcceptsOpaqueRgbOnly() {
        assertEquals(0xff12bCdE.toInt(), browserBackground("#12bCdE")?.toArgb())
        assertEquals(0xffffffff.toInt(), browserBackground("#ffffff")?.toArgb())
        assertEquals(0xff000000.toInt(), browserBackground("#000000")?.toArgb())
        for (bad in listOf(null, "", " #111111", "#123", "#abcdef00", "123456", "#12gh34", "red"))
            assertNull(browserBackground(bad))
    }
}
