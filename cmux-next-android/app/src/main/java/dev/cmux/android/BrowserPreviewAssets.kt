package dev.cmux.android

import android.os.Looper
import android.webkit.WebResourceRequest
import android.webkit.WebResourceResponse
import java.io.ByteArrayInputStream
import java.net.URI
import java.util.UUID
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.async
import kotlinx.coroutines.cancel
import kotlinx.coroutines.isActive
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.sync.Semaphore
import kotlinx.coroutines.sync.withPermit

internal enum class BrowserAssetType(val mime: String) {
    CSS("text/css"),
    PNG("image/png"),
    JPEG("image/jpeg"),
    WEBP("image/webp"),
    GIF("image/gif"),
    WOFF("font/woff"),
    WOFF2("font/woff2");

    companion object {
        // Only origin-relative, ASCII static paths. No query string, encoded
        // separators, dot segments, path parameters, or ambiguous authorities.
        private val pathPattern = Regex("/[A-Za-z0-9_~./-]+")
        fun forPath(path: String): BrowserAssetType? {
            if (path.length !in 2..2048 || !pathPattern.matches(path)) return null
            if (path.drop(1).split('/').any { it.isBlank() || it.startsWith('.') }) return null
            return when (path.substringAfterLast('.', "").lowercase()) {
                "css" -> CSS
                "png" -> PNG
                "jpg", "jpeg" -> JPEG
                "webp" -> WEBP
                "gif" -> GIF
                "woff" -> WOFF
                "woff2" -> WOFF2
                else -> null
            }
        }
    }
}

/** The synthetic origin is local to this one consent grant. It is never used
 * as a network address and never appears in a request sent to the Mac. */
internal class BrowserAssetGrant(private val page: BrowserPreview) {
    private val host = "preview-${UUID.randomUUID()}.invalid"
    val baseUrl = "https://$host${page.directory}"
    private var requests = 0
    private var remaining = 16 * 1024 * 1024

    @Synchronized
    fun resolve(url: String, method: String, mainFrame: Boolean, redirect: Boolean): BrowserPreview? {
        if (mainFrame || redirect || method != "GET" || url.length > 2300 || requests >= 64 || remaining <= 0) return null
        val uri = runCatching { URI(url) }.getOrNull() ?: return null
        if (uri.scheme != "https" || uri.rawAuthority != host || uri.rawQuery != null || uri.rawFragment != null) return null
        val asset = page.assetAt(uri.rawPath ?: return null) ?: return null
        requests++
        return asset
    }

    @Synchronized
    fun acceptFrame(count: Int): Boolean {
        if (count !in 1..remaining) {
            remaining = 0
            return false
        }
        remaining -= count
        return true
    }
}

private const val PREVIEW_CSP = "default-src 'none'; base-uri 'none'; form-action 'none'; " +
    "script-src 'none'; connect-src 'none'; frame-src 'none'; object-src 'none'; " +
    "style-src 'self' 'unsafe-inline'; img-src 'self'; font-src 'self'"

internal fun protectedPreviewHtml(html: String): String =
    "<!doctype html><meta charset=\"utf-8\"><meta name=\"referrer\" content=\"no-referrer\">" +
        "<meta http-equiv=\"x-dns-prefetch-control\" content=\"off\">" +
        "<meta http-equiv=\"Content-Security-Policy\" content=\"$PREVIEW_CSP\">" + html

/**
 * One preview, one paired Mac and one port. The WebView stays network-blocked.
 * No credentials, response headers or WebView request headers cross the link.
 */
internal class BrowserPreviewAssets(
    private val live: LiveSession,
    private val mac: String,
    page: BrowserPreview,
) {
    private val team = live.teamId.value
    private val grant = BrowserAssetGrant(page)
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private val slots = Semaphore(3)

    val baseUrl: String get() = grant.baseUrl

    fun protect(html: String): String = protectedPreviewHtml(html)

    fun close() = scope.cancel()

    private fun valid() = scope.isActive && !team.isNullOrBlank() && live.teamId.value == team && mac.isNotBlank()

    // WebView calls shouldInterceptRequest synchronously on a worker thread.
    // No call escapes to the system network stack, including on cancellation.
    fun intercept(request: WebResourceRequest): WebResourceResponse {
        if (Looper.myLooper() == Looper.getMainLooper() || !valid()) return denied()
        val asset = grant.resolve(request.url.toString(), request.method, request.isForMainFrame, request.isRedirect)
            ?: return denied()
        val result = scope.async {
            slots.withPermit {
                if (!valid()) return@withPermit null
                live.readBrowserPreview(mac, asset, grant::acceptFrame)
            }
        }
        val response = try {
            runBlocking { result.await() }
        } catch (_: Exception) {
            result.cancel()
            return denied()
        } ?: return denied()
        if (!valid()) return denied()
        return WebResourceResponse(
            response.mime, if (asset.asset == BrowserAssetType.CSS) "UTF-8" else null,
            200, "OK", mapOf(
                "Content-Security-Policy" to PREVIEW_CSP, "X-Content-Type-Options" to "nosniff",
                "Referrer-Policy" to "no-referrer", "Cache-Control" to "no-store",
                "Cross-Origin-Resource-Policy" to "same-origin",
            ), ByteArrayInputStream(response.bytes),
        )
    }

    private fun denied() = WebResourceResponse(
        "text/plain", "UTF-8", 403, "Forbidden", emptyMap(), ByteArrayInputStream(ByteArray(0)),
    )
}
