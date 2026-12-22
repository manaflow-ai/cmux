package dev.cmux.android

import java.io.IOException
import java.net.URI
import java.nio.charset.StandardCharsets
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import org.json.JSONObject

/** A document preview from the tab's authenticated Mac. A public web page
 * cannot call this code, request a second port or read the response.
 */
internal class BrowserPreview private constructor(
    val port: Int,
    private val target: String,
    val asset: BrowserAssetType? = null,
) {
    // Resolve relative links at the original directory, without carrying over
    // the document query or granting access to any other server.
    val directory get() = target.substringBefore('?').substringBeforeLast('/') + "/"

    fun assetAt(path: String): BrowserPreview? {
        val type = BrowserAssetType.forPath(path) ?: return null
        return BrowserPreview(port, path, type)
    }

    fun request(): ByteArray = buildString {
        append("GET ").append(target).append(" HTTP/1.1\r\n")
        append("Host: localhost:").append(port).append("\r\n")
        append("Accept: ").append(asset?.mime ?: "text/html, text/plain").append("\r\n")
        append("Accept-Encoding: identity\r\n")
        append("Connection: close\r\n\r\n")
    }.toByteArray(StandardCharsets.US_ASCII)

    companion object {
        fun parse(url: String): BrowserPreview? {
            if (url.length > 8192) return null
            val uri = runCatching { URI(url) }.getOrNull() ?: return null
            if (!uri.scheme.equals("http", true) || uri.host?.lowercase() !in setOf("localhost", "127.0.0.1", "[::1]") ||
                uri.rawUserInfo != null || uri.port !in 1..65535 || uri.rawAuthority.contains('%')
            ) return null
            val ascii = URI(uri.toASCIIString())
            val target = ascii.rawPath.orEmpty().ifEmpty { "/" } + (ascii.rawQuery?.let { "?$it" } ?: "")
            if (!target.startsWith('/') || target.startsWith("//") || target.any { it.code !in 33..126 }) return null
            return BrowserPreview(uri.port, target)
        }
    }
}

internal suspend fun LiveSession.readBrowserPreview(
    mac: String,
    page: BrowserPreview,
    acceptFrame: (Int) -> Boolean = { true },
): BrowserHttpResponse = withContext(Dispatchers.IO) {
    require(mac.isNotBlank())
    withTimeoutOrNull(20_000) {
        val channel = channel("localhost", JSONObject().put("port", page.port), macId = mac)
        try {
            channel.send(page.request())
            readBrowserResponse(page.asset) {
                channel.recv()?.also { if (!acceptFrame(it.size)) throw IOException() }
            }
        } finally {
            withContext(NonCancellable) { channel.close() }
        }
    } ?: throw IOException("Preview timed out")
}

internal suspend fun LiveSession.previewBrowserPage(mac: String, page: BrowserPreview): String =
    withContext(Dispatchers.IO) {
        val response = readBrowserPreview(mac, page)
        val body = response.bytes.toString(StandardCharsets.UTF_8)
        when (response.mime) {
            "text/html" -> body
            "text/plain" -> "<pre>" + body.replace("&", "&amp;")
                .replace("<", "&lt;").replace(">", "&gt;") + "</pre>"
            else -> throw IOException("Unsupported content type")
        }
    }
