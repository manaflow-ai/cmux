package dev.cmux.android

import java.io.ByteArrayOutputStream
import java.io.IOException
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive

private const val MAX_BODY = 8 * 1024 * 1024
private const val MAX_HEADERS = 32 * 1024

internal class BrowserHttpResponse(val status: Int, val mime: String, val bytes: ByteArray)

/** A single, bounded document read. Do not pass through redirects, response
 * metadata (including cookies), content encodings or active protocol upgrades.
 */
internal suspend fun readBrowserResponse(
    asset: BrowserAssetType? = null,
    receive: suspend () -> ByteArray?,
): BrowserHttpResponse {
    val input = PreviewInput(receive)
    val statusLine = input.line()
    if (!statusLine.matches(Regex("HTTP/1\\.[01] 200(?: [^\\r\\n]*)?"))) throw IOException()
    val headers = mutableMapOf<String, String>()
    while (true) {
        val line = input.line()
        if (line.isEmpty()) break
        val name = line.substringBefore(':').lowercase()
        if (':' !in line || name.isBlank() || name.any { !it.isLetterOrDigit() && it != '-' }) throw IOException()
        if (name in setOf("content-type", "content-length", "transfer-encoding", "content-encoding", "upgrade")) {
            if (headers.put(name, line.substringAfter(':').trim()) != null) throw IOException()
        }
    }
    if ("upgrade" in headers || headers["content-encoding"]?.lowercase() !in setOf(null, "identity")) throw IOException()
    val mime = headers["content-type"]?.substringBefore(';')?.trim()?.lowercase() ?: throw IOException()
    // An asset response must match its requested extension exactly. Even
    // HTML is refused here, so a sign-in page cannot become a stylesheet.
    if (asset == null) {
        if (mime !in setOf("text/html", "text/plain")) throw IOException()
    } else if (mime != asset.mime) throw IOException()
    val body = ByteArrayOutputStream()
    val size = headers["content-length"]
    val transfer = headers["transfer-encoding"]?.lowercase()
    when {
        transfer != null -> {
            if (size != null || transfer != "chunked") throw IOException()
            while (true) {
                val hex = input.line()
                if (!hex.matches(Regex("[0-9a-fA-F]{1,8}"))) throw IOException()
                val count = hex.toIntOrNull(16) ?: throw IOException()
                input.copy(body, count)
                if (input.line() != "") throw IOException()
                if (count == 0) break
            }
        }
        size != null -> {
            if (size.any { it !in '0'..'9' }) throw IOException()
            input.copy(body, size.toIntOrNull() ?: throw IOException())
        }
        else -> input.copy(body, null)
    }
    return BrowserHttpResponse(200, mime, body.toByteArray())
}

private class PreviewInput(val receive: suspend () -> ByteArray?) {
    private var bytes = ByteArray(0)
    private var offset = 0
    private var headerBytes = 0

    private suspend fun available(): Boolean {
        if (offset < bytes.size) return true
        currentCoroutineContext().ensureActive()
        bytes = receive() ?: return false
        if (bytes.isEmpty() || bytes.size > MAX_HEADERS + MAX_BODY) throw IOException()
        offset = 0
        return true
    }

    suspend fun line(): String {
        val line = StringBuilder()
        while (available()) {
            if (++headerBytes > MAX_HEADERS) throw IOException()
            val n = bytes[offset++].toInt() and 255
            if (n == 13) {
                if (!available() || bytes[offset++].toInt() != 10 || ++headerBytes > MAX_HEADERS) throw IOException()
                return line.toString()
            }
            if (n !in 32..126 && n != 9) throw IOException()
            line.append(n.toChar())
        }
        throw IOException()
    }

    suspend fun copy(body: ByteArrayOutputStream, count: Int?) {
        if (count != null && count !in 0..(MAX_BODY - body.size())) throw IOException()
        var remaining = count ?: Int.MAX_VALUE
        while (remaining > 0 && available()) {
            val take = minOf(remaining, bytes.size - offset)
            if (take > MAX_BODY - body.size()) throw IOException()
            body.write(bytes, offset, take)
            offset += take
            remaining -= take
        }
        if (count != null && remaining != 0) throw IOException()
    }
}
