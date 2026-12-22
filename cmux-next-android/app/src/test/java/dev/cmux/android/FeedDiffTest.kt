package dev.cmux.android

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class FeedDiffTest {
    @Test
    fun patchSupportsSpacesInPathsAndKeepsHeaderLikeSource() {
        val changes = feedDiffFiles("""
            diff --git a/src/a b.kt b/src/a b.kt
            --- a/src/a b.kt
            +++ b/src/a b.kt
            @@ -17,2 +21,2 @@ fun run()
             context
            --- actual source
            +++ actual source
            @@ -25,0 +30 @@
            +one line
        """.trimIndent())
        val file = changes.single()
        assertEquals("a b.kt", file.name)
        assertEquals("src/", file.folder)
        assertEquals(2, file.added)
        assertEquals(1, file.removed)
        assertEquals(FeedDiffLine('-', "-- actual source", 18, null), file.lines[2])
        assertEquals(FeedDiffLine('+', "++ actual source", null, 22), file.lines[3])
        assertEquals(30, file.lines.last().new)
        assertEquals(listOf(2, 5), file.hunkStarts(file.visibleDiffIndices(false)))
    }

    @Test
    fun fencedPatchAndOrdinaryMarkdownAreDistinct() {
        assertTrue(feedDiffFiles("- list\n+ more").isEmpty())
        assertTrue(feedDiffFiles("```text\n+ ordinary\n```").isEmpty())
        val file = feedDiffFiles("Review\n```diff main.css\n- old\n+ new\n```\n- more").single()
        assertEquals("main.css", file.path)
        assertEquals(2, file.lines.size)
        assertEquals(null, file.lines.last().new)
        val rows = file.diffRows(file.visibleDiffIndices(false), split = true, expanded = emptySet())
        assertEquals(listOf(FeedDiffRow.Code(0, 1)), rows)
        assertEquals(1, FeedDiffFile.snippet("file", "-a\n+b").added)
    }

    @Test
    fun addDeleteRenameAndMultipleFiles() {
        val changes = feedDiffFiles("""
            --- /dev/null
            +++ b/New
            @@ -0,0 +1 @@
            +line
            --- a/Old
            +++ /dev/null
            @@ -1 +0,0 @@
            -line
            diff --git a/Before b/After
            rename from Before
            rename to After
        """.trimIndent())
        assertEquals(listOf('A', 'D', 'R'), changes.map { it.status })
        assertEquals(listOf("New", "Old", "After"), changes.map { it.path })
    }

    @Test
    fun mixedEditsPairInOrderAndHideWhitespaceKeepsSourceIndices() {
        val file = FeedDiffFile.snippet("a", "-a\n-b\n+c\n+ \n stays\n+again\n-last")
        val visible = file.visibleDiffIndices(true)
        assertEquals(listOf(0, 1, 2, 4, 5, 6), visible)
        assertEquals(listOf(0, 5), file.hunkStarts(visible))
        assertEquals(
            listOf(
                FeedDiffRow.Code(0, 2), FeedDiffRow.Code(1, null), FeedDiffRow.Code(4, 4),
                FeedDiffRow.Code(null, 5), FeedDiffRow.Code(6, null),
            ),
            file.diffRows(visible, split = true, expanded = emptySet()),
        )
    }

    @Test
    fun hiddenContextCanBeSearchedAndExpanded() {
        val file = FeedDiffFile("test", 'M', List(30) {
            when (it) {
                3 -> FeedDiffLine('+', "edit", null, it + 1)
                21 -> FeedDiffLine(' ', "\tCafé", it, it + 1)
                else -> FeedDiffLine(' ', "line $it", it, it + 1)
            }
        })
        val lines = file.visibleDiffIndices(false)
        assertEquals(listOf(21), file.diffMatches(lines, " CAFE "))
        assertTrue(file.diffMatches(lines, " ").isEmpty())
        assertEquals("    Café", file.lines[21].display)
        val collapsed = file.diffRows(lines, false, emptySet())
        assertEquals(FeedDiffRow.Fold(7..29, 23), collapsed.last())
        assertFalse(FeedDiffRow.Code(21) in collapsed)
        assertTrue(FeedDiffRow.Code(21) in file.diffRows(lines, false, (18..24).toSet()))
    }

    @Test
    fun viewedMarksAreBoundToEditAndPathAndBoundedToTwoThousand() {
        val first = FeedDiffFile.snippet("a", "-old\n+new")
        assertEquals(first.mark, first.copy().mark)
        assertNotEquals(first.mark, first.copy(path = "b").mark)
        assertNotEquals(first.mark, FeedDiffFile.snippet("a", "-old\n+different").mark)
        val marked = updateViewedDiffs(List(2000) { it.toString() }, first.mark)
        assertEquals(2000, marked.size)
        assertEquals("1", marked.first())
        assertTrue(first.mark in marked)
        assertFalse(first.mark in updateViewedDiffs(marked, first.mark))
    }

    @Test
    fun transportReportMatchesCountInDemoTranscript() {
        val report = feedDemoDiff(true).single()
        assertEquals("transport-report.html", report.name)
        assertEquals(29, report.added)
        assertEquals(0, report.removed)
        assertTrue(feedDemoDiff(false).any { it.removed > 0 && it.added > 0 })
    }
}
