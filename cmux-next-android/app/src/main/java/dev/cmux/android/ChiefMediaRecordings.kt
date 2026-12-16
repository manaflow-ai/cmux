package dev.cmux.android

import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.platform.LocalContext
import java.net.URI
import java.nio.file.Paths
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

private val movieLink = Regex(
    """!?\[[^\[\]]*\]\(\s*(<[^>]+>|[^)\s]+)(?:\s+[\"'][^)]*[\"'])?\s*\)""",
)
private val privateFolders = listOf("/.ssh/", "/.gnupg/", "/.aws/", "/library/keychains/", "/.config/gh/")

/** Recognize only a recording on a line by itself. A transcript is never
 * permission to read a path. The file-preview service is opened on tap. */
internal fun chiefRecordings(text: String): List<String> = text.lineSequence().mapNotNull { line ->
    if (line.length > 4096) return@mapNotNull null
    val source = line.trim()
    val target = movieLink.matchEntire(source)?.groupValues?.get(1)?.trim()
    var path = target ?: source
    if (path.startsWith('<') && path.endsWith('>')) {
        path = path.drop(1).dropLast(1)
        if ('<' in path || '>' in path) return@mapNotNull null
    } else if (target != null && path.any { it.isWhitespace() || it in "()[]<>" }) {
        return@mapNotNull null
    } else if (path.startsWith('`') && path.endsWith('`')) {
        path = path.trim('`')
    }
    val full = runCatching {
        val decoded = when {
            path.startsWith("file://", true) -> {
                val uri = URI(path)
                require(uri.rawAuthority.isNullOrEmpty() || uri.rawAuthority == "localhost")
                require(uri.rawFragment == null && uri.rawQuery == null)
                uri.path
            }
            target != null -> java.net.URLDecoder.decode(path.replace("+", "%2B"), "UTF-8")
            else -> path
        }
        require(decoded.startsWith("/") && !decoded.startsWith("//"))
        require(decoded.none { it.isISOControl() || it == '\\' } && decoded.toByteArray().size <= 4096)
        Paths.get(decoded).normalize().toString()
    }.getOrNull() ?: return@mapNotNull null
    if (!(full.startsWith("/tmp/") || full.startsWith("/private/tmp/") || full.startsWith("/Users/"))) return@mapNotNull null
    val lower = full.lowercase()
    if (privateFolders.any { it in lower } || lower.substringAfterLast('/').startsWith(".env")) return@mapNotNull null
    full.takeIf { lower.substringAfterLast('.') in setOf("mp4", "mov", "m4v") }
}.distinct().toList()

internal fun chiefMovieBytes(header: ByteArray): Boolean {
    if (header.size < 8) return false
    return when (header.decodeToString(4, 8)) {
        "ftyp" -> header.size >= 12 && header.decodeToString(8, 12) !in setOf("M4A ", "M4B ", "M4P ")
        "wide", "moov", "mdat", "free", "pnot", "skip" -> true
        else -> false
    }
}

@Composable
internal fun ChiefMacRecordings(session: ChiefSession, text: String) {
    if (session.demo || LocalDemo.current) return
    val mac = session.macId ?: return
    val selected by LocalLive.current.macId.collectAsState()
    if (selected != mac) return
    val paths = remember(text) { chiefRecordings(text) }
    for (path in paths) key(session, path) {
        val item = remember { FeedArtifact(path, FeedArtifactKind.Video, pathOnMac = path, macId = mac) }
        var opened by remember { mutableStateOf(false) }
        var attempt by remember { mutableIntStateOf(0) }
        if (!opened) {
            ChiefAttachmentCard(item, null) { opened = true }
        } else {
            val state by rememberResolvedArtifact(item, attempt)
            val file = state?.getOrNull()
            val resolver = LocalContext.current.contentResolver
            val valid by produceState<Boolean?>(null, file) {
                value = null
                val uri = file?.uri ?: return@produceState
                value = withContext(Dispatchers.IO) {
                    runCatching {
                        resolver.openInputStream(uri)?.use {
                            val header = ByteArray(12)
                            var count = 0
                            while (count < header.size) {
                                val next = it.read(header, count, header.size - count)
                                if (next <= 0) break
                                count += next
                            }
                            chiefMovieBytes(header.copyOf(count))
                        } == true
                    }.getOrDefault(false)
                }
            }
            when {
                state?.isFailure == true || valid == false -> TextButton({ attempt++ }) {
                    Text("Recording unavailable. Retry")
                }
                file != null && valid == true -> ChiefAttachmentCard(file, file.uri, showing = true,
                    close = { opened = false }) { opened = true }
                else -> {
                    ChiefAttachmentCard(item, null, loading = true) { opened = false }
                    TextButton({ opened = false }) { Text("Loading recording… Cancel") }
                }
            }
        }
    }
}
