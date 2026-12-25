package dev.cmux.android

import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.buildAnnotatedString
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.style.BaselineShift
import androidx.compose.ui.text.withStyle
import androidx.compose.ui.unit.sp

/** The small, deterministic TeX subset used by agent/feed replies. */
internal enum class AgentMathScript { NORMAL, SUPERSCRIPT, SUBSCRIPT }

internal data class AgentMathRun(
    val text: String,
    val script: AgentMathScript = AgentMathScript.NORMAL,
)

private const val MAX_MATH_SOURCE = 16_384
private const val MAX_MATH_DEPTH = 48
private class MathCursor(raw: String) {
    // Markdown can arrive from an untrusted remote peer. Keep parsing bounded while preserving
    // the beginning of a long equation for copy and review.
    private val source = raw.take(MAX_MATH_SOURCE)
    var index: Int = 0

    fun peek(): Char? = source.getOrNull(index)
    fun take(): Char? = if (index < source.length) source[index++] else null

    private fun remainder(script: AgentMathScript): List<AgentMathRun> {
        val rest = source.substring(index)
        index = source.length
        return listOf(AgentMathRun(rest, script))
    }

    fun parse(until: Char? = null, script: AgentMathScript = AgentMathScript.NORMAL, depth: Int = 0): List<AgentMathRun> {
        if (depth >= MAX_MATH_DEPTH) return remainder(script)
        val out = mutableListOf<AgentMathRun>()
        while (index < source.length) {
            val ch = peek() ?: break
            if (until != null && ch == until) {
                index++
                break
            }
            when (ch) {
                '^' -> {
                    index++
                    out += parseArgument(AgentMathScript.SUPERSCRIPT, depth + 1)
                }
                '_' -> {
                    index++
                    out += parseArgument(AgentMathScript.SUBSCRIPT, depth + 1)
                }
                '{' -> {
                    index++
                    out += parse('}', script, depth + 1)
                }
                '}' -> {
                    // A malformed stream should remain visible and never throw.
                    index++
                    out += AgentMathRun("}", script)
                }
                '\\' -> out += command(script, depth + 1)
                '~' -> {
                    index++
                    out += AgentMathRun(" ", script)
                }
                else -> {
                    index++
                    out += AgentMathRun(ch.toString(), script)
                }
            }
        }
        return out.coalesce()
    }

    private fun parseArgument(script: AgentMathScript, depth: Int): List<AgentMathRun> {
        while (peek() == ' ') index++
        return if (peek() == '{') {
            index++
            parse('}', script, depth + 1)
        } else {
            parseOne(script, depth + 1)
        }
    }

    private fun parseOne(script: AgentMathScript, depth: Int): List<AgentMathRun> {
        if (index >= source.length) return emptyList()
        return if (peek() == '\\') command(script, depth + 1) else listOf(AgentMathRun(take().toString(), script))
    }

    private fun command(script: AgentMathScript, depth: Int): List<AgentMathRun> {
        // A chain of commands without braces can recurse via parseOne alone.
        if (depth >= MAX_MATH_DEPTH) return remainder(script)
        index++ // slash
        val start = index
        while (source.getOrNull(index)?.isLetter() == true) index++
        val name = source.substring(start, index)
        if (name.isEmpty()) {
            val escaped = take()?.toString() ?: "\\"
            return when (escaped) {
                ",", ";", ":" -> listOf(AgentMathRun(" ", script))
                "!" -> emptyList()
                else -> listOf(AgentMathRun(escaped, script))
            }
        }
        return when (name) {
            "left", "right", "big", "Big", "bigg", "Bigg", "displaystyle", "limits",
            "mathcal", "mathbb", "mathbf", "mathrm", "textnormal", "textstyle" -> {
                if (peek() == '{') parseArgument(script, depth + 1) else parseOne(script, depth + 1)
            }
            "text", "textrm", "textit", "operatorname" -> parseArgument(script, depth + 1)
            "frac", "dfrac", "tfrac" -> {
                val numerator = parseArgument(script, depth + 1)
                val denominator = parseArgument(script, depth + 1)
                numerator + AgentMathRun("⁄", script) + denominator
            }
            "sqrt" -> listOf(AgentMathRun("√", script)) + parseArgument(script, depth + 1)
            "quad", "qquad" -> {
                // The delimiter following a TeX control word is not additional glue.
                while (peek()?.isWhitespace() == true) index++
                listOf(AgentMathRun(if (name == "quad") "  " else "    ", script))
            }
            "enspace", ",", ";", ":", "!" -> listOf(AgentMathRun(if (name == "!") "" else " ", script))
            else -> listOf(AgentMathRun(mathSymbols[name] ?: name, script))
        }
    }
}

private val mathSymbols = mapOf(
    "alpha" to "α", "beta" to "β", "gamma" to "γ", "delta" to "δ", "epsilon" to "ε",
    "varepsilon" to "ϵ", "theta" to "θ", "lambda" to "λ", "mu" to "μ", "pi" to "π",
    "sigma" to "σ", "phi" to "φ", "varphi" to "ϕ", "omega" to "ω", "Delta" to "Δ",
    "Gamma" to "Γ", "Lambda" to "Λ", "Sigma" to "Σ", "Phi" to "Φ", "Omega" to "Ω",
    "cdot" to "·", "times" to "×", "pm" to "±", "mp" to "∓", "approx" to "≈",
    "sim" to "∼", "simeq" to "≃", "in" to "∈", "notin" to "∉", "subset" to "⊂",
    "leq" to "≤", "geq" to "≥", "neq" to "≠", "to" to "→", "rightarrow" to "→",
    "leftarrow" to "←", "infty" to "∞", "sum" to "∑", "prod" to "∏", "int" to "∫",
    "min" to "min", "max" to "max", "log" to "log", "ln" to "ln", "forall" to "∀",
    "exists" to "∃", "emptyset" to "∅", "and" to "∧", "or" to "∨", "land" to "∧",
    "lor" to "∨", "mid" to "∣", "Vert" to "‖", "partial" to "∂", "nabla" to "∇",
)

private fun List<AgentMathRun>.coalesce(): List<AgentMathRun> {
    if (size < 2) return this
    val out = mutableListOf<AgentMathRun>()
    var start = 0
    while (start < size) {
        val script = this[start].script
        val text = StringBuilder()
        do {
            text.append(this[start++].text)
        } while (start < size && this[start].script == script)
        out += AgentMathRun(text.toString(), script)
    }
    return out
}

internal fun agentMathRuns(source: String): List<AgentMathRun> = MathCursor(source.trim()).parse()

internal fun agentMathPlainText(source: String): String = agentMathRuns(source).joinToString("") { it.text }

internal fun agentMathAnnotated(source: String): AnnotatedString = buildAnnotatedString {
    for (run in agentMathRuns(source)) {
        val style = when (run.script) {
            AgentMathScript.NORMAL -> SpanStyle(fontFamily = FontFamily.Serif)
            AgentMathScript.SUPERSCRIPT -> SpanStyle(
                fontFamily = FontFamily.Serif, fontSize = 12.sp, baselineShift = BaselineShift.Superscript,
            )
            AgentMathScript.SUBSCRIPT -> SpanStyle(
                fontFamily = FontFamily.Serif, fontSize = 12.sp, baselineShift = BaselineShift.Subscript,
            )
        }
        withStyle(style) { append(run.text) }
    }
}
