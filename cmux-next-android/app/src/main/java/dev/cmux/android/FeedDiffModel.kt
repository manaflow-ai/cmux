package dev.cmux.android

import java.text.Normalizer

/** A display line. No line number is inferred for snippets that lack a hunk header. */
internal data class FeedDiffLine(
    val marker: Char,
    val text: String,
    val old: Int?,
    val new: Int?,
) {
    val changed get() = marker == '+' || marker == '-'
    val display by lazy(LazyThreadSafetyMode.PUBLICATION) {
        if ('\t' !in text) text else buildString {
            for (ch in text) {
                if (ch == '\t') repeat(4 - length % 4) { append(' ') } else append(ch)
            }
        }
    }
}

internal data class FeedDiffFile(
    val path: String,
    val status: Char,
    val lines: List<FeedDiffLine>,
    val fullContext: Boolean = true,
) {
    val added = lines.count { it.marker == '+' }
    val removed = lines.count { it.marker == '-' }
    val name = path.substringAfterLast('/')
    val folder = path.dropLast(name.length)

    // Same content fingerprint as CmuxMobileDiff. Only hashes go to Android preferences,
    // so a path containing private workspace or project names is never stored there.
    val mark by lazy(LazyThreadSafetyMode.PUBLICATION) {
        var hash = 0xcbf29ce484222325UL
        fun mix(value: String) {
            for (byte in value.toByteArray()) hash = (hash xor byte.toUByte().toULong()) * 0x100000001b3UL
            hash = (hash xor 10UL) * 0x100000001b3UL
        }
        mix(status.toString())
        lines.forEach {
            mix(when (it.marker) { '+' -> "added"; '-' -> "removed"; else -> "context" })
            mix(it.text)
        }
        val fingerprint = hash.toString(16)
        hash = 0xcbf29ce484222325UL
        mix(path)
        hash.toString(16) + "#" + fingerprint
    }

    companion object {
        fun snippet(path: String, detail: String): FeedDiffFile {
            val parsed = feedDiffFiles(detail)
            parsed.firstOrNull { it.path == path }?.let { return it }
            if (parsed.size == 1) {
                val file = parsed.first()
                return if (file.path == "Changes" && path.isNotBlank()) file.copy(path = path) else file
            }
            val lines = detail.lineSequence().filter { it.isNotEmpty() }.map {
                if (it.first() in "+- ") FeedDiffLine(it.first(), it.drop(1), null, null)
                else FeedDiffLine(' ', it, null, null)
            }.toList()
            return FeedDiffFile(path.ifBlank { "Changes" }, 'M', lines, false)
        }
    }
}

private val hunk = Regex("""^@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@.*""")

/** Reads already-rendered unified patch text, without resolving paths or opening local files. */
internal fun feedDiffFiles(markdown: String): List<FeedDiffFile> {
    val files = mutableListOf<FeedDiffFile>()
    var fence: String? = null
    var diffBlock = false
    var file: String? = null
    var before: String? = null
    var status = 'M'
    var lines = mutableListOf<FeedDiffLine>()
    var old = 0
    var new = 0
    var remainingOld = 0
    var remainingNew = 0
    fun finish() {
        if (lines.any { it.changed } || status == 'R' && file != null) {
            files += FeedDiffFile(file ?: before ?: "Changes", status, lines, fullContext = false)
        }
        lines = mutableListOf()
        file = null
        before = null
        status = 'M'
        remainingOld = 0
        remainingNew = 0
    }
    for (raw in markdown.lineSequence()) {
        val trimmed = raw.trimStart()
        if (trimmed.startsWith("```") || trimmed.startsWith("~~~")) {
            val token = trimmed.take(3)
            if (fence == null) {
                finish()
                fence = token
                diffBlock = trimmed.drop(3).trim().substringBefore(' ').lowercase() in setOf("diff", "patch", "udiff")
                if (diffBlock) file = trimmed.drop(3).trim().substringAfter(' ', "").trim().ifBlank { null }
            } else if (fence == token && trimmed.drop(3).isBlank()) {
                finish()
                fence = null
                diffBlock = false
            }
            continue
        }
        if (fence != null && !diffBlock) continue
        val marker = raw.firstOrNull() ?: continue
        val numbered = remainingNew > 0 || remainingOld > 0
        when {
            raw.startsWith("diff --git ") -> {
                finish()
                val names = raw.removePrefix("diff --git ")
                before = names.substringBefore(" b/").removePrefix("a/")
                file = names.substringAfter(" b/", before.orEmpty())
            }
            raw.startsWith("@@") -> {
                val parts = hunk.matchEntire(raw)?.groupValues ?: continue
                old = parts[1].toIntOrNull() ?: continue
                new = parts[3].toIntOrNull() ?: continue
                remainingOld = parts[2].toIntOrNull() ?: 1
                remainingNew = parts[4].toIntOrNull() ?: 1
                if (file == null) file = before ?: "Changes"
                lines += FeedDiffLine('@', raw, null, null)
            }
            numbered && marker in "+- " -> {
                val oldNumber = if (marker != '+' && remainingOld > 0) { remainingOld--; old++ } else null
                val newNumber = if (marker != '-' && remainingNew > 0) { remainingNew--; new++ } else null
                lines += FeedDiffLine(marker, raw.drop(1), oldNumber, newNumber)
            }
            raw.startsWith("--- ") -> {
                if (lines.isNotEmpty()) finish()
                val path = raw.drop(4).substringBefore('\t').removePrefix("a/")
                if (path == "/dev/null") status = 'A' else before = path
            }
            raw.startsWith("+++ ") -> {
                val path = raw.drop(4).substringBefore('\t').removePrefix("b/")
                if (path == "/dev/null") { status = 'D'; file = before } else file = path
            }
            file != null && raw.startsWith("rename to ") -> { status = 'R'; file = raw.drop(10) }
            file != null && raw.startsWith("new file mode ") -> status = 'A'
            file != null && raw.startsWith("deleted file mode ") -> status = 'D'
            diffBlock && marker in "+- " -> lines += FeedDiffLine(marker, raw.drop(1), null, null)
        }
    }
    finish()
    return files
}

internal sealed interface FeedDiffRow {
    data class Code(val left: Int?, val right: Int? = null) : FeedDiffRow
    data class Header(val text: String) : FeedDiffRow
    data class Fold(val range: IntRange, val count: Int) : FeedDiffRow
}

internal fun FeedDiffFile.visibleDiffIndices(hideWhitespace: Boolean) = lines.indices.filter {
    !hideWhitespace || !lines[it].changed || lines[it].text.isNotBlank()
}

internal fun FeedDiffFile.hunkStarts(indices: List<Int>) = indices.filterIndexed { i, id ->
    lines[id].changed && (i == 0 || !lines[indices[i - 1]].changed)
}

/** Keep source indices stable through whitespace filters, expansion, search and rotation. */
internal fun FeedDiffFile.diffRows(
    indices: List<Int>,
    split: Boolean,
    expanded: Set<Int>,
): List<FeedDiffRow> = buildList {
    val visible = BooleanArray(indices.size) { !fullContext || indices[it] in expanded }
    if (fullContext) {
        if (indices.none { lines[it].changed }) visible.fill(true)
        for (i in indices.indices) if (lines[indices[i]].changed) {
            visible.fill(true, (i - 3).coerceAtLeast(0), (i + 4).coerceAtMost(indices.size))
        }
    }
    var cursor = 0
    while (cursor < indices.size) {
        val start = cursor
        if (!visible[cursor]) {
            while (cursor < indices.size && !visible[cursor]) cursor++
            add(FeedDiffRow.Fold(indices[start]..indices[cursor - 1], cursor - start))
            continue
        }
        var end = cursor
        while (end < indices.size && visible[end]) end++
        val block = indices.subList(start, end)
        if (fullContext && block.any { lines[it].changed }) {
            val firstOld = block.firstNotNullOfOrNull { lines[it].old } ?: 0
            val firstNew = block.firstNotNullOfOrNull { lines[it].new } ?: 0
            val oldCount = block.count { lines[it].marker != '+' }
            val newCount = block.count { lines[it].marker != '-' }
            add(FeedDiffRow.Header("@@ -$firstOld,$oldCount +$firstNew,$newCount @@"))
        }
        while (cursor < end) {
            val id = indices[cursor]
            val line = lines[id]
            when {
                line.marker == '@' -> { add(FeedDiffRow.Header(line.text.ifEmpty { "…" })); cursor++ }
                !split -> { add(FeedDiffRow.Code(id)); cursor++ }
                !line.changed -> { add(FeedDiffRow.Code(id, id)); cursor++ }
                else -> {
                    val old = cursor
                    while (cursor < end && lines[indices[cursor]].marker == '-') cursor++
                    val new = cursor
                    while (cursor < end && lines[indices[cursor]].marker == '+') cursor++
                    repeat(maxOf(new - old, cursor - new)) { offset ->
                        add(FeedDiffRow.Code(
                            if (old + offset < new) indices[old + offset] else null,
                            if (new + offset < cursor) indices[new + offset] else null,
                        ))
                    }
                }
            }
        }
    }
}

private val accents = Regex("\\p{M}+")
private fun String.foldForDiff() = Normalizer.normalize(this, Normalizer.Form.NFD).replace(accents, "").lowercase()

internal fun FeedDiffFile.diffMatches(indices: List<Int>, query: String): List<Int> {
    val term = query.trim().foldForDiff()
    if (term.isEmpty()) return emptyList()
    return indices.filter { lines[it].marker != '@' && lines[it].text.foldForDiff().contains(term) }
}

internal fun updateViewedDiffs(viewed: List<String>, mark: String): List<String> =
    if (mark in viewed) viewed - mark else (viewed + mark).takeLast(2000)
