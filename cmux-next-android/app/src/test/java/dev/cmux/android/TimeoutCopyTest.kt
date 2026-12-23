package dev.cmux.android

import java.io.File
import org.junit.Assert.assertTrue
import org.junit.Test

// Keep in sync with the iOS package's NoRawTimeoutCopyTests.
class TimeoutCopyTest {
    private val forbidden = listOf(
        "didn't answer", "didn’t answer", "did not answer", "didnt answer", "timed out. try",
    )

    private fun violatesPolicy(line: String): Boolean {
        val start = line.trimStart()
        if (start.startsWith("//") || start.startsWith("/*") || start.startsWith("*")) return false
        var inLiteral = false
        var escaped = false
        val literal = StringBuilder()
        for ((i, c) in line.withIndex()) {
            if (!inLiteral && c == '/' && line.getOrNull(i + 1) == '/') break
            if (c == '"' && !escaped) {
                if (inLiteral && forbidden.any { literal.contains(it, ignoreCase = true) }) return true
                literal.clear()
                inLiteral = !inLiteral
            } else if (inLiteral) literal.append(c)
            escaped = !escaped && c == '\\'
        }
        return inLiteral && forbidden.any { literal.contains(it, ignoreCase = true) }
    }

    @Test fun connectionFailuresDescribeRecovery() {
        val root = File("src/main/java/dev/cmux/android")
        val files = root.walkTopDown().filter { it.extension == "kt" }.toList()
        assertTrue("Did not find Android production sources", files.size > 100)
        val failures = mutableListOf<String>()
        for (file in files) {
            file.readLines().forEachIndexed { index, line ->
                if (violatesPolicy(line)) failures.add("${file.name}:${index + 1}")
            }
        }
        assertTrue(failures.joinToString(), failures.isEmpty())
    }

    @Test fun commentsAreIgnoredAndQuotedCopyIsChecked() {
        assertTrue(!violatesPolicy("""connect() // "did not answer" """))
        assertTrue(violatesPolicy("""send("The Mac didn’t answer.")"""))
        assertTrue(violatesPolicy("""send("Try https://example.org. Timed out. Try again.")"""))
    }
}
