package dev.cmux.android

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.json.JSONObject
import java.io.File

class SettingsDeveloperTest {
    @Test
    fun everyDeveloperChoiceMatchesTheIosCatalog() {
        val model = generateSequence(File(System.getProperty("user.dir"))) { it.parentFile }
            .map { it.resolve("cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileModel") }
            .first { it.isDirectory }
        val switches = model.resolve("DevSwitches")
        val ids = Regex("""(?m)^\s*\.(\w+),""").findAll(
            switches.resolve("DevSwitchCatalog.swift").readText().replace("FeedGate.devSwitch,", ".feed,")
        ).map { it.groupValues[1] }.toList()
        val declaration = Regex(
            """static let (\w+)\s*=\s*DevSwitch\("([^"]+)",\s*title:\s*"([^"]+)",\s*default:\s*"([^"]+)",\s*\[(.*?)\]\s*\)""",
            RegexOption.DOT_MATCHES_ALL,
        )
        val entries = switches.listFiles().orEmpty().filter { it.name.startsWith("DevSwitch+") }
            .flatMap { declaration.findAll(it.readText()).toList() }
            .associateBy { it.groupValues[1] }
        assertEquals(ids.size, ids.distinct().size)
        assertEquals(ids.size, developerVariants.size)
        ids.zip(developerVariants).forEach { (id, entry) ->
            if (id == "feed") {
                val feed = model.resolve("FeedGate.swift").readText()
                assertTrue(feed.contains("switchName = \"" + entry.name + "\""))
                assertEquals(if (feed.contains("feedShipped = true")) "on" else "off", entry.default)
            } else {
                val match = entries.getValue(id).groupValues
                assertEquals(match[2], entry.name)
                assertEquals(match[3], entry.title)
                assertEquals(match[4], entry.default)
                val options = Regex(""""([^"]+)"\s*:""").findAll(match[5]).map { it.groupValues[1] }.toList()
                assertEquals(options, entry.options.keys.toList())
            }
            assertTrue(entry.default in entry.options)
            assertEquals(entry.default, entry.selected("unsupported"))
            entry.options.keys.forEach { assertEquals(it, entry.selected(it)) }
        }
    }

    @Test
    fun switchUrlsRejectInvalidOrPrivilegedChoices() {
        listOf(
            "cmux-dev://switch?name=developer.mock&value=on",
            "cmux-dev://switch?name=perf.monitor&value=on",
            "cmux-dev://switch?name=billing.enabled&value=on",
            "cmux-dev://switch?name=features.feed&value=on",
            "cmux-dev://switch?name=tabs.history&value=missing",
            "cmux-dev://switch?name=terminal.knob&value=unknown",
            "cmux-dev://switch?name=tabs.history&value=hold&reset=1",
            "cmux-dev://switch?name=tabs.history&value=hold&value=hold",
            "cmux-dev://switch?name=tabs.history&value=hold&other=1",
            "cmux-dev://switch?name=tabs.history&reset=0",
            "cmux-dev://switch:8443?reset=1",
            "cmux-dev://other@switch?reset=1",
            "cmux-dev://switch?reset=1#fragment",
            "cmux-dev://switch/?reset=1&",
            "cmux-dev://switch/place?reset=1",
            "cmux-dev://switch?name=bad%",
            "https://switch?reset=1",
            "/switch?reset=1",
        ).forEach { assertNull(it, developerLink(it)) }
    }

    @Test
    fun switchUrlsAreTypedAndResetOnlyDisplayPreferences() {
        val edit = developerLink("cmux-dev://switch?name=tabs.history&value=today")!!.single()
        assertEquals("devswitch.tabs.history", edit.entry.key)
        assertEquals("today", edit.value)
        val knob = developerLink("cmux-dev://switch?name=terminal.knob&value=dial")!!.single()
        assertEquals("devswitch.terminal.knob", knob.entry.key)
        assertEquals("dial", knob.value)
        assertEquals("bloom", knob.entry.default)
        val reset = developerLink("cmux-dev://switch/?reset=1&name=tabs.history")!!.single()
        assertEquals(edit.entry, reset.entry)
        assertNull(reset.value)
        val all = developerLink("cmux-dev://switch?reset=1")!!
        assertTrue(reset in all)
        assertTrue(knob.copy(value = null) in all)
        assertTrue(all.all { it.value == null })
        assertFalse(all.any { it.entry.name.startsWith("features.") || it.entry.name.startsWith("perf.") })
    }

    @Test
    fun generatedBenchRowsHaveStableIndependentWorkspaceAndTabIds() {
        val load = DeveloperLoad("Test", 2000, 45, 2f, groups = 6)
        val rows = List(load.rows) { load.row(it) }
        assertEquals(load.rows, rows.map { it.id }.distinct().size)
        assertEquals(load.rows, rows.map { it.tabs.single().id }.distinct().size)
        assertEquals(load.workers, rows.count { it.busy })
        assertEquals(load.groups, rows.map { it.group }.distinct().size)
        assertTrue(rows.all { it.tabs.single().id == it.active })
        assertEquals(rows[99], load.row(99))
        assertNull(load.copy(groups = 0).row(33).group)
    }

    @Test
    fun spinnerResolvesRolesAndGlobalChoicesLikeTheSharedStyle() {
        val roles = mapOf("page" to "spokes", "inline" to "spokes", "button" to "spokes",
            "thinking" to "dots", "connecting" to "spokes")
        for ((role, standard) in roles) {
            val entry = developerVariants.single { it.name == "ui.spinner.$role" }
            assertEquals(standard, entry.default)
            assertEquals(standard, spinnerStyle(role, null, null, true))
            assertEquals(standard, spinnerStyle(role, "auto", "obsolete", true))
            assertEquals(standard, spinnerStyle(role, "chevron", "classic", false))
            for (style in entry.options.keys) {
                assertEquals(style, spinnerStyle(role, "auto", style, true))
                assertEquals(style, spinnerStyle(role, "unknown", style, true))
                assertEquals(style, spinnerStyle(role, style, "dots", true))
            }
        }
        assertEquals("spokes", spinnerStyle("unsupported", null, "dots", true))
    }

    @Test
    fun performanceRecordingRequiresMonitorAndExportsOnlyNumbers() {
        val samples = List(601) { DeveloperSample(it.toLong(), 10L, 84L, 26L, 1L) }
        assertNull(performanceExport(false, true, samples))
        assertNull(performanceExport(true, false, samples))
        assertNull(performanceExport(true, true, emptyList()))
        val document = JSONObject(requireNotNull(performanceExport(true, true, samples)))
        assertEquals(setOf("samples"), document.keys().asSequence().toSet())
        val data = document.getJSONArray("samples")
        assertEquals(600, data.length())
        assertEquals(1L, data.getJSONObject(0).getLong("at"))
        val allowed = setOf("at", "cpuMs", "heapMB", "frames", "over50ms")
        for (index in 0 until data.length()) {
            val sample = data.getJSONObject(index)
            assertEquals(allowed, sample.keys().asSequence().toSet())
            allowed.forEach { field -> assertTrue(sample.get(field) is Number) }
        }
    }

    @Test
    fun localTimelineOnlyRecordsOptedInDemoDataAndForgetsOnExit() {
        val timeline = DemoTimeline()
        timeline.configure(demo = false, optedIn = true)
        timeline.note(DemoMetric.OPEN, 1)
        assertEquals("", timeline.export())
        timeline.configure(demo = true, optedIn = true)
        repeat(257) { timeline.note(DemoMetric.WORKSPACES, it, it.toLong()) }
        assertEquals(256, timeline.size)
        assertEquals(1, timeline.dropped)
        val lines = timeline.export().lines()
        assertEquals(1, JSONObject(lines.first()).getInt("count"))
        assertEquals(256, JSONObject(lines.last()).getInt("count"))
        for (line in lines) {
            val event = JSONObject(line)
            assertEquals(setOf("kind", "count", "at"), event.keys().asSequence().toSet())
            assertEquals("WORKSPACES", event.getString("kind"))
        }
        timeline.configure(demo = true, optedIn = false)
        assertEquals(0, timeline.dropped)
        assertEquals(0, timeline.size)
        timeline.configure(demo = true, optedIn = true)
        timeline.note(DemoMetric.OPEN, 1)
        timeline.configure(demo = false, optedIn = true)
        assertEquals("", timeline.export())
    }

    @Test
    fun benchmarkPagesNearTheEndWithoutOvershootingOrLosingRows() {
        assertEquals(0, benchWindow(0, 0, -1, false))
        assertEquals(50, benchWindow(50, 0, -1, false))
        assertEquals(100, benchWindow(545, 0, -1, false))
        assertEquals(100, benchWindow(545, 100, 79, false))
        assertEquals(200, benchWindow(545, 100, 80, false))
        assertEquals(200, benchWindow(545, 200, 0, false))
        assertEquals(545, benchWindow(545, 500, 483, false))
        assertEquals(545, benchWindow(545, 545, 544, false))
        assertEquals(545, benchWindow(545, 0, -1, true))
    }
}
