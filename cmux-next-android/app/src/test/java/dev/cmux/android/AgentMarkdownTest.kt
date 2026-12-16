package dev.cmux.android

import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.LinkAnnotation
import androidx.compose.ui.text.style.TextAlign
import org.junit.Assert.*
import org.junit.Test

class AgentMarkdownTest {
    @Test fun streamingCodePreservesNewlinesAndIgnoresOtherFences() {
        val partial = "### Example\r\n~~~kt\r\n\r\n    val n = 42\r\n```"
        val expected = listOf(
            AgentBlock.Heading("Example", 3),
            AgentBlock.Code("\n    val n = 42\n```", "kt"),
        )
        assertEquals(expected, agentMarkdownBlocks(partial))
        assertEquals(expected + AgentBlock.Paragraph("Done"), agentMarkdownBlocks("$partial\n~~~\nDone"))
    }

    @Test fun tableCanInterruptProseAndPreservesPipeCharacters() {
        val blocks = agentMarkdownBlocks("Results\n| Source | Latency |\n| :---: | ---: |\n| `a|b` | 5\\|6 |")
        assertEquals(AgentBlock.Paragraph("Results"), blocks.first())
        val table = blocks.last() as AgentBlock.Table
        assertEquals(listOf(TextAlign.Center, TextAlign.End), table.alignment)
        assertEquals(listOf("`a|b`", "5|6"), table.rows.last())
        assertTrue(agentMarkdownBlocks("a | b\n--- | --- | ---").single() is AgentBlock.Paragraph)
    }

    @Test fun listKeepsChecksIndentationAndContinuationWithoutParsingOverflowingOrdinals() {
        val blocks = agentMarkdownBlocks("- [x] Read\n  * [ ] Write\n    more\n2. Test\n\n999999999999999999. End")
        val items = (blocks.first() as AgentBlock.Items).items
        assertEquals(listOf("☑", "☐", "2."), items.map { it.marker })
        assertEquals(AgentBlock.Item("Write more", "☐", 1), items[1])
        assertTrue(blocks.last() is AgentBlock.Paragraph)
    }

    @Test fun transcriptTextCannotAccessAndroidFilesOrLaunchArbitraryIntents() {
        for (target in listOf("file:///data/private", "content://private", "intent:settings", "javascript:test",
            "https://user@example.com", "//example.com", "#fragment", "https:opaque")) {
            assertFalse(target, agentLinkAllowed(target))
        }
        assertTrue(agentLinkAllowed("https://example.com/path"))
        assertTrue(agentLinkAllowed("mailto:user@example.com"))
        val marked = agentInline("![local](content://app/file) [public](https://example.com)", "", Color.Transparent)
        val links = marked.getLinkAnnotations(0, marked.length)
        assertEquals("local public", marked.text)
        assertEquals("https://example.com", (links.single().item as LinkAnnotation.Url).url)
    }

    @Test fun highlightUsesVisibleTextAndUtf16OffsetsAcrossInlineFormatting() {
        val marked = agentInline("İ **Build** *OK* ~~old~~ `a_b_c`", "build ok", Color.Transparent)
        assertEquals("İ Build OK old a_b_c", marked.text)
        assertTrue(marked.spanStyles.any { it.start == 2 && it.end == 10 })
        val end = agentInline("İZ", "z", Color.Transparent).spanStyles.single()
        assertEquals(1, end.start)
        assertEquals(2, end.end)
    }
}
