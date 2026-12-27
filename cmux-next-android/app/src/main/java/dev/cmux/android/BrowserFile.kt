package dev.cmux.android

import java.io.IOException
import java.net.URI
import java.net.URISyntaxException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeout
import org.json.JSONObject

// Same inline limit and idle timeout as LinkFileArtifactSource on iOS. Larger
// documents use the Mac's mirrored page instead of inflating the WebView heap.
private const val MAX_HTML_BYTES = 24 shl 20
private const val FRAME_TIMEOUT_MS = 20_000L

/** Only a workspace tab on the authenticated Mac can supply this URL. Decode once.
 * Query strings and fragments are browser state and never part of the file path. */
internal fun browserHtmlPath(url: String): String? {
    val uri = try {
        URI(url)
    } catch (_: URISyntaxException) {
        return null
    }
    if (!uri.scheme.equals("file", true) || !uri.rawAuthority.isNullOrEmpty()) return null
    val path = uri.path ?: return null
    if (!path.startsWith('/') || path.startsWith("//") || uri.rawPath.contains("%2f", ignoreCase = true)) return null
    if (path.any { it.isISOControl() || it == '\\' || it == '\uFFFD' }) return null
    if (path.split('/').any { it == "." || it == ".." }) return null
    return path.takeIf { it.substringAfterLast('.', "").lowercase() in setOf("html", "htm", "xhtml") }
}

internal suspend fun LiveSession.readBrowserHtml(macId: String, url: String): String = withContext(Dispatchers.IO) {
    val path = browserHtmlPath(url) ?: throw IOException()
    if (macId.isBlank()) throw IOException()
    val channel = channel("file-preview", JSONObject().put("path", path), "body", macId)
    try {
        readBrowserDocument { channel.recv() }
    } finally {
        withContext(NonCancellable) { runCatching { channel.close() } }
    }
}

/** Assemble the whole file before decoding. A Unicode scalar may straddle two
 * frames. A short or overlong stream indicates the file changed during the read. */
internal suspend fun readBrowserDocument(receive: suspend () -> ByteArray?): String {
    suspend fun nextFrame(): ByteArray? = withTimeout(FRAME_TIMEOUT_MS) { receive() }
    try {
        val header = nextFrame() ?: throw IOException()
        if (header.size !in 1..1024) throw IOException()
        val metadata = JSONObject(header.decodeToString(throwOnInvalidSequence = true))
        val size = when (val value = metadata.get("size")) {
            is Int -> value.toLong()
            is Long -> value
            else -> throw IOException()
        }
        if (size !in 1L..MAX_HTML_BYTES.toLong()) throw IOException()
        // This request always asks for the complete file, never a resumed range.
        if (metadata.has("offset") && metadata.get("offset") !in listOf<Any>(0, 0L)) throw IOException()
        val bytes = ByteArray(size.toInt())
        var cursor = 0
        while (true) {
            val frame = nextFrame() ?: break
            if (frame.isEmpty() || frame.size > bytes.size - cursor) throw IOException()
            frame.copyInto(bytes, destinationOffset = cursor)
            cursor += frame.size
        }
        if (cursor != bytes.size) throw IOException()
        return bytes.decodeToString(throwOnInvalidSequence = true)
    } catch (_: Exception) {
        // Propagate cancellation of this tab, but never expose peer metadata,
        // the remote path or a parser's input in a user-visible exception.
        currentCoroutineContext().ensureActive()
        throw IOException("Couldn’t read the HTML file from the Mac.")
    }
}
