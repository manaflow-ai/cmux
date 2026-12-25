package dev.cmux.android

import android.content.Context
import android.content.Intent
import androidx.activity.compose.setContent
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.darkColorScheme
import androidx.compose.material3.lightColorScheme
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.createEmptyComposeRule
import androidx.compose.ui.text.TextLayoutResult
import androidx.compose.ui.unit.Density
import androidx.compose.ui.unit.dp
import androidx.test.core.app.ActivityScenario
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import java.util.UUID
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

/** FlowSuite workspaces-large-type. Inspect the displayed Compose paragraphs,
 * including actual line breaks and ellipses, without changing device settings. */
@OptIn(ExperimentalTestApi::class)
@RunWith(AndroidJUnit4::class)
class WorkspaceListLargeTypeDeviceTest {
    @get:Rule val ui = createEmptyComposeRule()

    private data class Look(
        val dark: Boolean = false,
        val scale: Float = 1f,
        val width: Int = 375,
        val banner: String? = "Offline · Retry",
        val compact: Boolean = false,
    )
    private val bare = WsItem("blank", "scratch", "studio", "", emptyList())
    private val rows = WorkspaceDemo.items.filter { !it.offline } + listOf(
        bare, bare.copy(id = "placed", name = "placed", branch = "main"),
        bare.copy(id = "long", name = "workspace_transport_refactor_with_no_spaces"),
    )

    private fun withList(test: ((Look) -> Unit) -> Unit) {
        check(BuildConfig.DEBUG)
        val app = InstrumentationRegistry.getInstrumentation().targetContext
        val keyName = "workspace-large-type-${UUID.randomUUID()}"
        val prefs = app.getSharedPreferences(keyName, Context.MODE_PRIVATE)
        val session = LiveSession(IdentityService(app), prefs, demo = true)
        val look = mutableStateOf(Look())
        val mac = WorkspaceDemo.macs.first()
        val sections = listOf(WsSection("priority", "Needs You", rows))
        val intent = Intent(app, MainActivity::class.java).apply {
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TASK)
            putExtra("screen", "welcome")
        }
        try {
            ActivityScenario.launch<MainActivity>(intent).use { scenario ->
                scenario.onActivity { host ->
                    host.setContent {
                        val config = look.value
                        val density = Density(LocalDensity.current.density, config.scale)
                        CompositionLocalProvider(
                            LocalPrefs provides prefs, LocalLive provides session, LocalDemo provides true,
                            LocalDensity provides density,
                        ) {
                            MaterialTheme(colorScheme = if (config.dark) darkColorScheme() else lightColorScheme()) {
                                key(config) {
                                    Box(Modifier.width(config.width.dp).fillMaxHeight()) {
                                        WorkspaceList(
                                            state = rememberLazyListState(), macs = listOf(mac), selectedMac = null,
                                            byFolder = false, layout = WorkspaceLayout(config.width, 720, null, false),
                                            sections = sections, offline = emptyMap(), folds = emptySet(),
                                            searching = false, query = "", loading = false, failed = false,
                                            notice = config.banner, menu = {}, onFilter = {}, onFolder = {},
                                            onSearch = {}, onQuery = {}, onRefresh = {}, onFold = {}, onOpen = {},
                                            onDialog = { _, _ -> }, onPair = {}, onGroup = {},
                                        )
                                    }
                                }
                            }
                        }
                    }
                }
                test { next ->
                    ui.runOnIdle {
                        prefs.edit().putBoolean("compactWorkspaceList", next.compact).apply()
                        look.value = next
                    }
                    ui.waitForIdle()
                }
            }
        } finally {
            app.deleteSharedPreferences(keyName)
        }
    }

    private fun row(item: WsItem) = ui.onNodeWithTag("workspaces.${item.listKey}")
    private fun reveal(item: WsItem) {
        ui.onNodeWithTag("workspaces.list").performScrollToIndex(1 + rows.indexOf(item))
    }

    private fun textLayout(label: String): TextLayoutResult {
        val layouts = mutableListOf<TextLayoutResult>()
        ui.onNodeWithText(label, useUnmergedTree = true).assertIsDisplayed()
            .performSemanticsAction(SemanticsActions.GetTextLayoutResult) { read ->
                assertTrue("No rendered layout for $label", read(layouts))
            }
        return layouts.single()
    }

    private fun checkHeader(look: Look) {
        val title = ui.onNodeWithText("Needs You").assertIsDisplayed().fetchSemanticsNode().boundsInRoot
        val first = row(rows.first()).assertIsDisplayed().fetchSemanticsNode().boundsInRoot
        val list = ui.onNodeWithTag("workspaces.list").fetchSemanticsNode().boundsInRoot
        assertTrue("$look first row overlaps heading", first.top >= title.bottom - 1)
        if (look.banner != null) {
            val banner = ui.onNodeWithText(look.banner).assertIsDisplayed().fetchSemanticsNode().boundsInRoot
            assertTrue("$look banner covers list", banner.bottom <= list.top + 1)
            assertTrue("$look banner covers heading", banner.bottom <= title.top + 1)
            assertTrue("$look banner covers first row", banner.bottom <= first.top + 1)
        } else {
            ui.onNodeWithText("Offline · Retry").assertDoesNotExist()
            ui.onNodeWithText("Reconnecting…").assertDoesNotExist()
        }
    }

    @Test fun connectionBannerReservesSpaceAtEveryTextSize() = withList { show ->
        for (dark in listOf(false, true)) {
            for (scale in listOf(1f, 1.05f, 1.15f, 1.25f, 1.3f, 1.5f, 1.7f, 1.85f, 2f)) {
                val look = Look(dark, scale)
                show(look)
                checkHeader(look)
            }
            for (banner in listOf("Reconnecting…", null)) {
                val look = Look(dark, 2f, 320, banner)
                show(look)
                checkHeader(look)
            }
        }
    }

    @Test fun largeNamesPreserveWholeWordsWhenScrolling() = withList { show ->
        for (dark in listOf(false, true)) {
            for (scale in listOf(1.3f, 1.5f, 1.7f, 1.85f, 2f)) {
                val look = Look(dark, scale, width = if (dark) 320 else 375)
                show(look)
                for (item in rows.filter { it.id in setOf("cmux", "ghostty", "web", "ios", "design", "release", "long") }) {
                    reveal(item)
                    val frame = row(item).assertIsDisplayed().fetchSemanticsNode().boundsInRoot
                    val title = ui.onNodeWithText(item.name, useUnmergedTree = true).fetchSemanticsNode().boundsInRoot
                    val layout = textLayout(item.name)
                    val context = "$look ${item.name}"
                    assertTrue("$context exceeds row", title.left >= frame.left - 1 && title.right <= frame.right + 1)
                    assertTrue("$context title clipped", title.height >= layout.size.height - 1)
                    if (item.id == "long") {
                        assertEquals(context, 1, layout.lineCount)
                        continue
                    }
                    assertFalse("$context text overflow", layout.hasVisualOverflow)
                    for (line in 0 until layout.lineCount) {
                        assertFalse("$context hidden suffix", layout.isLineEllipsized(line))
                        if (line == 0) continue
                        val offset = layout.getLineStart(line)
                        val prior = item.name[offset - 1]
                        assertTrue("$context word split at $offset", prior.isWhitespace() ||
                            (prior == '-' && item.name[offset].isLetter()))
                    }
                    val time = ui.onNode(hasText(item.age) and hasAnyAncestor(hasTestTag("workspaces.${item.listKey}")),
                        useUnmergedTree = true).fetchSemanticsNode().boundsInRoot
                    assertTrue("$context age overlaps title", time.top >= title.bottom - 1 || time.left >= title.right - 1)
                }
            }
        }
    }

    @Test fun blankDetailTakesNoExtraLine() = withList { show ->
        val placed = rows.first { it.id == "placed" }
        fun height(item: WsItem): Float {
            reveal(item)
            return row(item).assertIsDisplayed().fetchSemanticsNode().boundsInRoot.height
        }
        for (scale in listOf(1f, 1.25f, 1.7f, 2f)) {
            val look = Look(scale = scale)
            show(look)
            val blankHeight = height(bare)
            assertTrue("Detail missing at $scale", height(placed) > blankHeight)
            show(look.copy(compact = true))
            assertEquals("Blank line at $scale", blankHeight, height(placed), 1f)
        }
    }
}
