package dev.cmux.android

import org.junit.Assert.*
import org.junit.Test

class SettingsCatalogTest {
    private val standard = settingsCatalog(SettingsFeatures())

    @Test fun rootTilesFollowTheirDisplayOrder() {
        assertEquals(
            listOf("account", "devices", "transport", "general", "appearance", "terminal", "browser",
                "composer", "notifications", "privacy", "help", "about"),
            standard.filter { it.group >= 0 }.map { it.id },
        )
    }

    @Test fun hiddenPagesDoNotLeakThroughSearch() {
        for (query in listOf("chief calls", "developer", "menu", "timeline", "cloud", "plan")) {
            assertTrue(searchSettings(query, standard).isEmpty())
        }
        assertTrue(searchSettings("billing", settingsCatalog(SettingsFeatures(billingDemo = true))).isEmpty())
        val debug = settingsCatalog(SettingsFeatures(team = "Example", demo = true, developer = true, calls = true,
            longPressMenus = true, cloud = true, billingDemo = true))
        assertEquals("team", searchSettings("invite", debug).first().id)
        assertEquals("billing", searchSettings("plan", debug).first().id)
        assertEquals("calls", searchSettings("chief calls", debug).first().id)
        assertEquals("cloud-machines", searchSettings("vm", debug).first().id)
        assertEquals(listOf("developer", "timeline"), searchSettings("timeline", debug).first().path)
    }

    @Test fun searchFoldsCaseAccentsAndWidthAndRanksDirectMatchesFirst() {
        assertEquals("appearance", searchSettings("  ＡＰＰÉＡ  ", standard).first().id)
        assertEquals("Font size", searchSettings("size font", standard).first().title)
        assertEquals("Connection", searchSettings("wireg", standard).first().title)
        assertEquals("Terminal", searchSettings("terminal", standard).first().title)
        assertEquals(listOf("appearance", "accent"), searchSettings("colour", standard).first().path)
        assertEquals(listOf("terminal", "sizing"), searchSettings("fit to ph", standard).first().path)
        assertEquals(listOf("terminal"), searchSettings("pred echo", standard).first().path)
        assertTrue(searchSettings("     ", standard).isEmpty())
        assertTrue(searchSettings("no such option", standard).isEmpty())
    }

    @Test fun appIconSearchLandsOnAppearanceWithNoExtraPage() {
        for (query in listOf("App Icon", "mono", "home screen", "launcher")) {
            val icon = searchSettings(query, standard).first { it.title == "App Icon" }
            assertEquals(listOf("appearance"), icon.path)
        }
        assertTrue(standard.none { it.id == "appIcon" })
    }

    @Test fun accentsPreserveTheirMeaningWhenAppearanceChanges() {
        assertEquals(0, settingsAccent(0, dark = false))
        assertEquals(7, settingsSwatches.size)
        for (accent in settingsSwatches) {
            assertEquals(accent.dark, settingsAccent(accent.light, dark = true))
            assertEquals(accent.light, settingsAccent(accent.dark, dark = false))
            assertTrue(accent.dark != accent.light)
        }
    }

    @Test fun keyBarRecoversFromMissingOrStalePreferencesAndPreservesOrder() {
        assertEquals(defaultSettingsKeys.split(','), settingsKeys(null))
        assertEquals(settingsKeys(null), settingsKeys(defaultSettingsKeys))
        assertEquals(terminalExtraKeyNames.keys.toList(), settingsKeys(terminalExtraKeyNames.keys.joinToString(",")))
        assertEquals(settingsKeys(null), settingsKeys("obsolete"))
        val keys = settingsKeys("up,down,up,invalid,esc")
        assertEquals(listOf("up", "down", "esc"), keys)
        assertEquals(listOf("down", "esc", "up"), moveSettingsKey(keys, 0, 2))
        assertEquals(keys, moveSettingsKey(keys, -1, 2))
        assertEquals(keys, moveSettingsKey(keys, 1, 3))
    }

    @Test fun connectionReportsMatchIosDemo() {
        assertTrue(demoSettingsLinks(null).isEmpty())
        assertTrue(demoSettingsLinks("offline").isEmpty())
        assertEquals("Measuring…", settingsTiming(null, null))
        assertEquals("9 ms", settingsTiming(null, 9u))
        assertEquals("9 ms", settingsTiming(9u, null))
        assertEquals("9 ms (median 11 ms)", settingsTiming(9u, 11u))
        val two = demoSettingsLinks("two")
        assertEquals(listOf("Direct LAN", "TURN relay"), two.map { it.routeLabel })
        assertTrue("Loss repair" !in two.first().more.toMap())
        assertEquals("Turned on 2 · Rebuilt 40", two.last().more.toMap()["Loss repair"])
        for (scene in listOf("direct-lan", "direct-internet", "direct-tailnet", "turn", "turn-tls", "https-relay", "none")) {
            assertEquals(scene, demoSettingsLinks(scene).single().path)
        }
        assertEquals("No keystrokes yet", demoSettingsLinks("none").single().echo)
    }

    @Test fun contextMenuChoicesKeepCloseWorkspaceAvailable() {
        val ids = settingsMenuGroups.values.flatMap { it.keys }
        assertEquals(ids.size, ids.distinct().size)
        assertEquals(listOf("homeRow.pin", "homeRow.read", "homeRow.delete"), ids.filter { it.startsWith("homeRow.") })
        assertEquals(6, ids.count { it.startsWith("workspaceRow.") })
        assertFalse("workspaceRow.close" in ids)
        assertTrue(searchSettings("long press", standard).isEmpty())
        val debug = settingsCatalog(SettingsFeatures(longPressMenus = true))
        assertEquals(listOf("general", "long-press"), searchSettings("long press", debug).single().path)
    }
}
