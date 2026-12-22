package dev.cmux.android

import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertThrows
import org.junit.Test

class WorkspaceDaemonDuplicateTest {
    private fun workspace(vararg screens: JSONObject) =
        JSONObject().put("screens", JSONArray(screens.toList()))

    private fun leaf(id: Int) = JSONObject().put("type", "leaf").put("pane", id)

    private fun split(a: JSONObject, b: JSONObject) =
        JSONObject().put("type", "split").put("split", 8).put("dir", "right")
            .put("ratio", 0.37).put("a", a).put("b", b)

    private fun screen() = JSONObject("""{
        "panes": [
            {"id":1,"tabs":[{"surface":10,"kind":"pty","cwd":"/Users/test/a b"},
                {"surface":11,"kind":"conversation","conversation":{"agent_session":{"session":"ignore"}}},
                {"surface":12,"kind":"remote-terminal","cwd":"/Users/test/b"}]},
            {"id":2,"tabs":[{"surface":13,"kind":"browser","url":"https://example.com/"},
                {"surface":14,"kind":"browser","dead":true,"url":"https://discard.example.com/"}]},
            {"id":3,"tabs":[{"surface":15,"kind":"pty"}]}
        ]}""")

    private val shells = CopyNode.Pane(listOf(
        CopyTab(line = "cd '/Users/test/a b' && clear\n"),
        CopyTab(line = "cd '/Users/test/b' && clear\n"),
    ))
    private val page = CopyNode.Pane(listOf(CopyTab(url = "https://example.com/")))
    private val blank = CopyNode.Pane(listOf(CopyTab()))

    @Test fun noLayoutCopiesEachTerminalFolderAndSkipsChats() {
        val source = screen()
        source.getJSONArray("panes").remove(2)
        source.getJSONArray("panes").remove(1)
        assertEquals(listOf(listOf(CopyColumn(null, shells))), workspaceCopyPlan(workspace(source), true))
    }

    @Test fun preservesSplitAndCollapsesOnlyBrowserBranchWhenExcluded() {
        val source = workspace(screen().put("layout", split(leaf(1), leaf(2))))
        val full = CopyNode.Split("right", 0.37, shells, page)
        assertEquals(listOf(listOf(CopyColumn(null, full))), workspaceCopyPlan(source, true))
        assertEquals(listOf(listOf(CopyColumn(null, shells))), workspaceCopyPlan(source, false))
    }

    @Test fun preservesScreenAndColumnOrderAndWidthsExcludingDocks() {
        val columns = JSONArray()
            .put(JSONObject().put("width", 0.2).put("layout", leaf(1)))
            .put(JSONObject().put("width", 0.3).put("layout", leaf(2))
                .put("dock", JSONObject().put("edge", "right")))
            .put(JSONObject().put("width", 0.5).put("layout", leaf(3)))
        val source = workspace(screen().put("columns", columns), screen().put("layout", leaf(2)))
        assertEquals(listOf(
            listOf(CopyColumn(0.2, shells), CopyColumn(0.5, blank)),
            listOf(CopyColumn(null, page)),
        ), workspaceCopyPlan(source, true))
    }

    @Test fun stackUsesEqualSharesAfterFiltering() {
        val layout = JSONObject("""{"type":"stack","panes":[1,2,3],"expanded":2}""")
        val source = workspace(screen().put("layout", layout))
        val expected = CopyNode.Split("down", 1.0 / 3, shells, CopyNode.Split("down", 0.5, page, blank))
        assertEquals(expected, workspaceCopyPlan(source, true).single().single().root)
        assertEquals(CopyNode.Split("down", 0.5, shells, blank),
            workspaceCopyPlan(source, false).single().single().root)
    }

    @Test fun noCopyableTabsLeavesOneFreshShell() {
        val source = JSONObject("""{"panes":[{"id":1,"tabs":[
            {"kind":"conversation","surface":1,"conversation":{"page":"phone"}},
            {"kind":"conversation","surface":2,"conversation":{"agent_session":{"session":"ignore"}}}
        ]}]}""")
        assertEquals(listOf(listOf(CopyColumn(null, blank))), workspaceCopyPlan(workspace(source), true))
        assertEquals(listOf(listOf(CopyColumn(null, blank))), workspaceCopyPlan(workspace(), false))
    }

    @Test fun excessiveDepthFailsBeforeReconstruction() {
        var layout = leaf(1)
        repeat(65) { layout = split(layout, leaf(2)) }
        val failure = assertThrows(LiveError::class.java) {
            workspaceCopyPlan(workspace(screen().put("layout", layout)), true)
        }
        assertEquals("invalid_layout", failure.code)
    }
}
