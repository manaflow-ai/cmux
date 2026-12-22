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

    @Test fun shellTextStaysLiteralAndEquationsDoNotBecomeScripts() {
        for (value in listOf("\$PWD; F=a/b/c\$", "\$HOME/x\$", "\$a && b\$", "\$a/b/c\$")) {
            assertEquals(value, agentInline(value, "", Color.Transparent).text)
        }
        val payload = "</script><img src='https://example.invalid'>"
        val html = equationDocument("", payload, 0x123456, 18f)
        assertFalse(html.contains(payload))
        assertTrue(html.contains("default-src 'none'"))
        assertTrue(html.contains("trust:false"))
        assertTrue(html.contains("#123456"))
        val encoded = java.util.Base64.getEncoder().encodeToString(payload.encodeToByteArray())
        assertTrue(html.contains(encoded))
    }

    @Test fun equationLoaderAllowsPackagedPageAndFontAndBlocksExternalAccess() {
        assertTrue(allowEquationResource(main = true, "about"))
        assertTrue(allowEquationResource(main = true, "data"))
        assertTrue(allowEquationResource(main = false, "data"))
        assertFalse(allowEquationResource(main = false, "about"))
        for (scheme in listOf("http", "https", "file", "content", "javascript", null)) {
            assertFalse(allowEquationResource(true, scheme))
            assertFalse(allowEquationResource(false, scheme))
        }
    }

    @Test fun displayMathRendersCommonLatexAndKeepsScriptsStyled() {
        val source = "Backoff:\n\n${'$'}${'$'}\n" +
            "d_n = \\min\\left(d_{\\max},\\; d_0 \\cdot 2^{n}\\right) " +
            "\\cdot (1 + \\epsilon), \\quad \\epsilon \\sim \\mathcal{U}(-0.2, 0.2)\n${'$'}${'$'}"
        val blocks = agentMarkdownBlocks(source)
        assertEquals(AgentBlock.Paragraph("Backoff:"), blocks.first())
        val math = blocks[1] as AgentBlock.Math
        assertEquals("dn = min(dmax,  d0 · 2n) · (1 + ε),   ε ∼ U(-0.2, 0.2)", agentMathPlainText(math.source))
        assertTrue(agentMathRuns(math.source).any { it.script == AgentMathScript.SUBSCRIPT })
        assertTrue(agentMathRuns(math.source).any { it.script == AgentMathScript.SUPERSCRIPT })
    }

    @Test fun inlineMathMapsTextAndCodeButDoesNotRewriteCodeOrQuotes() {
        val marked = agentInline("value ${'$'}d_0${'$'} and ${'$'}x^2${'$'}", "", Color.Transparent)
        assertEquals("value d0 and x2", marked.text)
        assertEquals("value dn", agentInline("value \\(d_n\\)", "", Color.Transparent).text)
        assertEquals("d0", agentMathPlainText("d_0"))

        val blocks = agentMarkdownBlocks("> ${'$'}${'$'}\n> a_b\n> ${'$'}${'$'}\n\n```\n${'$'}${'$'}\nraw\\_code\n${'$'}${'$'}\n```")
        assertTrue(blocks[0] is AgentBlock.Quote)
        assertTrue(blocks[1] is AgentBlock.Code)
        assertTrue((blocks[1] as AgentBlock.Code).text.contains("${'$'}${'$'}"))
    }

    @Test fun spacingCommandsConsumeTheirDelimitersOnly() {
        assertEquals("a  b", agentMathPlainText("a\\quad   b"))
        assertEquals("a    b", agentMathPlainText("a\\qquad\nb"))
        assertEquals("a  +b", agentMathPlainText("a\\quad+b"))
    }

    @Test fun partialDisplayMathRemainsVisibleWhileStreaming() {
        val source = "${'$'}${'$'}\nd_n = \\min(d_0"
        assertEquals(listOf(AgentBlock.Paragraph("${'$'}${'$'}\nd_n = \\min(d_0")), agentMarkdownBlocks(source))
    }
    @Test fun mathParserBoundsDeepNestingAndLargeRemoteInput() {
        val deep = (1..128).joinToString("") { "^{" } + "x" + (1..128).joinToString("") { "}" }
        val deepText = agentMathPlainText(deep)
        assertTrue(deepText.isNotEmpty())
        val commands = "\\sqrt".repeat(2_000) + "x"
        assertTrue(agentMathPlainText(commands).endsWith("x"))
        val large = agentMathPlainText("x".repeat(100_000))
        assertTrue(large.length <= 16_384)
    }
}
