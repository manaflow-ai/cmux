package dev.cmux.android

import org.junit.Assert.*
import org.junit.Test

class TerminalHostThemesTest {
    private val defaults = MacAppearanceTheme(
        "#111111", "#dddddd", List(8) { "#123456" }, cursor = "#999999",
    )

    @Test fun terminalLinesWinAndNoArbitraryConfigReachesTheRenderer() {
        val frame = MacAppearance(defaults, terminal = listOf(
            "background = #AABBCC", "foreground=#020202", "palette = 0=#010203",
            "palette=255=#FEFEFE", "palette = 256=#ffee11", "palette = -1=#ffffff",
            "cursor-opacity = 0.75", "faint-opacity = 1.01", "cursor-color = true",
            "foreground = red", "background = #445566\ncommand = no",
            "selection-background = url(local)", "theme = unknown", "command = no",
        ))
        val theme = checkNotNull(TerminalHostTheme.from(frame))
        assertEquals(mapOf(
            "background" to "#aabbcc", "foreground" to "#020202", "palette-0" to "#010203",
            "palette-255" to "#fefefe", "cursor-opacity" to "75.0%",
        ), theme.colors)
        assertEquals(0xffaabbcc.toInt(), theme.backgroundArgb)
        assertEquals(0xff020202.toInt(), theme.foregroundArgb)
    }

    @Test fun missingOrInvalidTerminalLinesUseTheMacChromeColors() {
        for (lines in listOf(null, emptyList(), listOf("foreground = #abcdef"))) {
            val theme = checkNotNull(TerminalHostTheme.from(MacAppearance(defaults, terminal = lines)))
            assertEquals("#111111", theme.colors["background"])
            assertEquals("#dddddd", theme.colors["foreground"])
            assertEquals("#123456", theme.colors["palette-7"])
            assertEquals("#999999", theme.colors["cursor-color"])
        }
    }

    @Test fun onlyKnownPaletteFlagsAndCellRolesReachTheWebView() {
        val lines = listOf("background=#010203", "foreground=#ffeedd")
        fun parse(vararg extra: String) = checkNotNull(TerminalHostTheme.parse(lines + extra)).colors
        val values = parse(
            "palette-generate=true", "palette-harmonious=false", "minimum-contrast=1.2",
            "cursor-color=cell-foreground", "cursor-text=cell-background", "bold-color=bright",
            "selection-background=cell-foreground", "search-selected-foreground=cell-background",
            "palette=0xff=#abcdef", "palette=0o11=#060708", "palette=0b10=#0f0f0f",
        )
        assertEquals("true", values["palette-generate"])
        assertEquals("false", values["palette-harmonious"])
        assertEquals("1.2", values["minimum-contrast"])
        assertEquals("cell-foreground", values["cursor-color"])
        assertEquals("cell-background", values["cursor-text"])
        assertEquals("bright", values["bold-color"])
        assertEquals("cell-foreground", values["selection-background"])
        assertEquals("cell-background", values["search-selected-foreground"])
        assertEquals("#abcdef", values["palette-255"])
        assertEquals("#060708", values["palette-9"])
        assertEquals("#0f0f0f", values["palette-2"])
        assertEquals("21.0", parse("minimum-contrast=100")["minimum-contrast"])
        assertEquals("1.0", parse("minimum-contrast=-2")["minimum-contrast"])
        assertEquals(parse(), parse(
            "palette=0x100=#112233", "palette-generate=1", "palette-harmonious=var(--bad)",
            "minimum-contrast=NaN", "minimum-contrast=Infinity", "cursor-color=cell-text",
            "bold-color=cell-foreground", "foreground=cell-foreground", "search-background=url(local)",
        ))
        assertEquals(parse("palette-generate=true"), parse(
            "palette-generate=true", "palette=16=#111111", "palette=17=#222222", "palette=",
            "minimum-contrast=4", "minimum-contrast=", "bold-color=bright", "bold-color=",
        ))
    }

    @Test fun updatesAffectOnlyTheSourceMacAndClearWithTheAccount() {
        val store = TerminalHostThemes(MacAppearance(defaults))
        assertEquals("#111111", store.frames.value[null]?.colors?.get("background"))
        store.apply(MacAppearance(defaults.copy(background = "#222222")), "first")
        store.apply(MacAppearance(defaults.copy(background = "#333333")), "second")
        store.apply(MacAppearance(defaults.copy(background = "#444444")), "first")
        assertEquals("#444444", store.frames.value["first"]?.colors?.get("background"))
        assertEquals("#333333", store.frames.value["second"]?.colors?.get("background"))
        store.clear()
        assertTrue(store.frames.value.isEmpty())
    }
}
