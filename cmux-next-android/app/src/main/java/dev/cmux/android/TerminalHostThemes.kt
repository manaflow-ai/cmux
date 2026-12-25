package dev.cmux.android

import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import org.json.JSONObject

/** Only plain colors, bounded numbers and known renderer options may pass.
 * Never forward arbitrary config, local theme names, CSS or file paths. */
internal data class TerminalHostTheme private constructor(val colors: Map<String, String>) {
    private fun argb(key: String) = 0xff000000.toInt() or colors.getValue(key).drop(1).toInt(16)
    val backgroundArgb get() = argb("background")
    val foregroundArgb get() = argb("foreground")
    fun json() = JSONObject(colors).toString()

    companion object {
        private val keys = setOf(
            "background", "foreground", "cursor-color", "cursor-text", "selection-background",
            "selection-foreground", "bold-color", "search-background", "search-foreground",
            "search-selected-background", "search-selected-foreground",
        )
        private val cellColors = setOf("cell-foreground", "cell-background")

        private fun paletteIndex(text: String): Int? {
            val index = when (text.take(2).lowercase()) {
                "0x" -> text.drop(2).toIntOrNull(16)
                "0o" -> text.drop(2).toIntOrNull(8)
                "0b" -> text.drop(2).toIntOrNull(2)
                else -> text.toIntOrNull()
            }
            return index?.takeIf { it in 0..255 }
        }

        fun from(appearance: MacAppearance): TerminalHostTheme? =
            appearance.terminal?.let(::parse) ?: parse(appearance.theme.terminalLines())

        fun parse(lines: List<String>): TerminalHostTheme? {
            val values = mutableMapOf<String, String>()
            for (line in lines) {
                if (line.length > 128 || line.any { it.isISOControl() }) continue
                val key = line.substringBefore('=').trim()
                val value = line.substringAfter('=', "").trim()
                if (value.length > 64 || '=' !in line) continue
                if (value.isEmpty()) {
                    if (key == "palette") values.keys.removeAll { it.startsWith("palette-") && it.last().isDigit() }
                    else if (key in keys || key in setOf(
                        "cursor-opacity", "faint-opacity", "minimum-contrast", "palette-generate", "palette-harmonious",
                    )) values.remove(key)
                    continue
                }
                when (key) {
                    in keys -> when {
                        key == "bold-color" && value == "bright" -> values[key] = value
                        value in cellColors && (key.startsWith("cursor-") || key.startsWith("selection-") ||
                            key.startsWith("search-")) -> values[key] = value
                        else -> MacAppearance.color(value)?.let { values[key] = it }
                    }
                    "palette" -> {
                        val index = paletteIndex(value.substringBefore('=')) ?: continue
                        val color = MacAppearance.color(value.substringAfter('=', "")) ?: continue
                        values["palette-$index"] = color
                    }
                    "palette-generate", "palette-harmonious" ->
                        if (value == "true" || value == "false") values[key] = value
                    "minimum-contrast" -> value.toDoubleOrNull()?.takeIf { it.isFinite() }?.let {
                        values[key] = it.coerceIn(1.0, 21.0).toString()
                    }
                    "cursor-opacity", "faint-opacity" -> {
                        val opacity = value.toDoubleOrNull()?.takeIf { it in 0.0..1.0 } ?: continue
                        values[key] = if (key == "cursor-opacity") "${opacity * 100}%" else opacity.toString()
                    }
                }
            }
            if ("foreground" !in values || "background" !in values) return null
            return TerminalHostTheme(values)
        }
    }
}

/** One owner's last frame per Mac. A focus change in another workspace
 * never repaints a terminal belonging to a different host. */
internal class TerminalHostThemes(cached: MacAppearance? = null) {
    private val current = MutableStateFlow<Map<String?, TerminalHostTheme>>(
        cached?.let(TerminalHostTheme::from)?.let { mapOf<String?, TerminalHostTheme>(null to it) }.orEmpty(),
    )
    val frames = current.asStateFlow()

    fun apply(appearance: MacAppearance, macId: String) {
        val next = TerminalHostTheme.from(appearance) ?: return
        current.update { it + (macId to next) }
    }

    fun clear() { current.value = emptyMap() }
}
