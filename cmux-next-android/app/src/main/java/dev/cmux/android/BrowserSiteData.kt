package dev.cmux.android

import android.webkit.WebView
import androidx.webkit.WebViewCompat
import androidx.webkit.WebViewFeature
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.suspendCancellableCoroutine
import okhttp3.Cookie
import okhttp3.HttpUrl
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull
import org.json.JSONArray
import org.json.JSONObject
import kotlin.coroutines.resume

private const val SITE_DATA_LIMIT = 2 * 1024 * 1024

/** A receipt for one consented page, never a browser-wide profile. Strictly
 * bind both the site reported by hostd and the exact page before touching the
 * destination store. A failed response leaves the page on Android.
 */
internal class BrowserSiteData private constructor(
    private val page: HttpUrl,
    private val cookies: List<String>,
    private val storage: JSONArray,
) {
    val cookieCount get() = cookies.size
    val itemCount get() = storage.length()

    override fun toString() = "BrowserSiteData(cookies=$cookieCount, items=$itemCount)"

    /** Called only on the UI thread. No global CookieManager and no JavaScript
     * bridge. Lift the document-start handler after the first committed page.
     */
    suspend fun applyTo(web: WebView, state: BrowserState, current: () -> Boolean) {
        if (!current() || !browserProfileActive(web)) return
        val destination = WebViewCompat.getProfile(web).cookieManager
        for (cookie in cookies) {
            currentCoroutineContext().ensureActive()
            if (!current() || !browserProfileActive(web)) return
            suspendCancellableCoroutine<Unit> { continuation ->
                destination.setCookie(page.toString(), cookie) {
                    if (continuation.isActive) continuation.resume(Unit)
                }
            }
        }
        if (!current() || !browserProfileActive(web) || itemCount == 0 ||
            !WebViewFeature.isFeatureSupported(WebViewFeature.DOCUMENT_START_SCRIPT)
        ) return
        val origin = page.newBuilder().encodedPath("/").query(null).fragment(null).build().toString().removeSuffix("/")
        // Only the top-level page may initialize missing keys. Serialize pairs
        // as data, never executable source or interpolated names/values.
        val items = JSONObject.quote(storage.toString()).replace("\u2028", "\\u2028").replace("\u2029", "\\u2029")
        val script = """
            (() => {
                if (window.top !== window || location.origin !== ${JSONObject.quote(origin)}) return;
                try {
                    for (const [key, value] of JSON.parse($items)) {
                        if (localStorage.getItem(key) === null) localStorage.setItem(key, value);
                    }
                } catch (_) {}
            })();
        """.trimIndent()
        state.endSiteImport()
        val handler = WebViewCompat.addDocumentStartJavaScript(web, script, setOf(origin))
        state.siteImport = { handler.remove() }
    }

    companion object {
        fun decode(frame: ByteArray, expected: String, nowMs: Long): BrowserSiteData? {
            if (frame.size !in 1..(2 * SITE_DATA_LIMIT) || !BrowserUrlPolicy.isAllowed(expected)) return null
            val page = expected.toHttpUrlOrNull() ?: return null
            val site = page.topPrivateDomain() ?: return null
            return try {
                val data = JSONObject(frame.decodeToString(throwOnInvalidSequence = true))
                if (data.get("v") != 1 || data.get("site") != site || data.get("url") != expected) return null
                val cookies = mutableListOf<String>()
                var bytes = 0
                val records = data.optJSONArray("cookies") ?: JSONArray()
                for (i in 0 until records.length()) {
                    val item = records.getJSONObject(i)
                    val name = item.get("name") as String
                    val value = item.get("value") as String
                    val domain = item.get("domain") as String
                    val path = if (item.has("path")) item.get("path") as String else "/"
                    bytes += utf8(name, value, domain, path)
                    if (bytes > SITE_DATA_LIMIT) return null
                    val header = setCookie(item, name, value, domain, path, site, page, nowMs) ?: continue
                    cookies.add(header)
                }
                val storage = JSONArray()
                val areas = data.optJSONArray("local_storage") ?: JSONArray()
                for (i in 0 until areas.length()) {
                    val area = areas.getJSONObject(i)
                    val url = (area.get("origin") as String).toHttpUrlOrNull() ?: continue
                    if (url.scheme != page.scheme || url.host != page.host || url.port != page.port ||
                        url.encodedPath != "/" || url.query != null || url.fragment != null ||
                        url.username.isNotEmpty() || url.password.isNotEmpty()) continue
                    val items = area.getJSONArray("items")
                    for (index in 0 until items.length()) {
                        val pair = items.getJSONArray(index)
                        if (pair.length() != 2) continue
                        val key = pair.get(0) as String
                        val value = pair.get(1) as String
                        bytes += utf8(key, value)
                        if (bytes > SITE_DATA_LIMIT) return null
                        storage.put(pair)
                    }
                }
                if (cookies.isEmpty() && storage.length() == 0) null
                else BrowserSiteData(page, cookies, storage)
            } catch (_: Exception) {
                // A parser can include a frame's private contents in its error.
                null
            }
        }

        private fun utf8(vararg values: String) = values.sumOf { it.encodeToByteArray().size }

        private val token = Regex("[!#$%&'*+.^_`|~0-9A-Za-z-]+")
        private fun setCookie(
            item: JSONObject, name: String, value: String, domain: String, path: String,
            site: String, page: HttpUrl, nowMs: Long,
        ): String? {
            val host = domain.lowercase().removePrefix(".")
            if (host != site && !host.endsWith(".$site")) return null
            if (host != page.host && !(domain.startsWith('.') && page.host.endsWith(".$host"))) return null
            if (!token.matches(name) || value.any { it.code !in 33..126 || it in "\";,\\" } ||
                !path.startsWith('/') || path.any { it.code !in 32..126 || it == ';' }
            ) return null
            val secure = if (item.has("secure")) item.get("secure") as Boolean else false
            val httpOnly = if (item.has("http_only")) item.get("http_only") as Boolean else false
            val expiry = when (val ms = item.opt("expires_ms")) {
                null, JSONObject.NULL -> null
                is Long -> ms
                is Int -> ms.toLong()
                else -> return null
            }
            if (expiry != null && expiry <= nowMs) return null
            val policy = when ((item.opt("same_site") as? String)?.lowercase()) {
                "strict" -> "; SameSite=Strict"
                "lax" -> "; SameSite=Lax"
                "none" -> if (secure) "; SameSite=None" else return null
                null, "" -> ""
                else -> return null
            }
            val builder = Cookie.Builder().name(name).value(value).path(path)
            if (domain.startsWith('.')) builder.domain(host) else builder.hostOnlyDomain(host)
            if (expiry != null) builder.expiresAt(expiry)
            if (secure) builder.secure()
            if (httpOnly) builder.httpOnly()
            return builder.build().toString() + policy
        }
    }
}
