package dev.cmux.android

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import org.json.JSONObject

internal enum class BrowserConsent { Once, Always, Never, Cancel }
internal enum class BrowserOffer { Ask, Allowed, Disabled, Unsupported }

/** Only a page already advertised by the chosen Mac is eligible. The address
 * field, redirects, external intents and locally constructed demo tabs cannot
 * supply the destination of this request.
 */
internal class BrowserPageSource(
    val team: String,
    val mac: String,
    private val surface: String,
    val url: String,
) {
    fun matches(tab: WsTab?) = team.isNotBlank() && mac.isNotBlank() &&
        surface.toLongOrNull()?.let { it > 0 } == true &&
        tab?.kind == "browser" && tab.surface == surface && tab.url == url &&
        BrowserUrlPolicy.isAllowed(url)

    fun connected(live: LiveSession): Boolean = live.teamId.value == team &&
        live.macs.value.any { it.id == mac && it.teamId == team && it.online } &&
        live.status.value[mac] == LiveStatus.CONNECTED

    private fun listed(live: LiveSession) = live.workspaces.value.asSequence()
        .filter { it.optString("macId") == mac }
        .mapNotNull { daemonWorkspace(it) }
        .any { row -> row.tabs.any(::matches) }

    private suspend fun <T> frame(
        live: LiveSession, service: String, args: JSONObject, decode: (ByteArray) -> T?,
    ): T? = withContext(Dispatchers.IO) {
        try {
            withTimeoutOrNull(8_000) {
                if (!connected(live) || !listed(live)) return@withTimeoutOrNull null
                val channel = live.channel(service, args, macId = mac)
                try {
                    val bytes = channel.recv() ?: return@withTimeoutOrNull null
                    try {
                        if (channel.recv() != null || !connected(live) || !listed(live)) null
                        else decode(bytes)
                    } finally {
                        bytes.fill(0)
                    }
                } finally {
                    withContext(NonCancellable) { runCatching { channel.close() } }
                }
            }
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Exception) {
            null
        }
    }

    suspend fun offer(live: LiveSession, choice: String?): BrowserOffer {
        if (choice == "deny") return BrowserOffer.Disabled
        return frame(live, "version", JSONObject()) { bytes ->
            if (bytes.size > 64 * 1024) return@frame null
            val features = JSONObject(bytes.decodeToString()).getJSONArray("capabilities")
            val names = (0 until features.length()).map { features.optString(it) }.toSet()
            browserOffer(names, choice)
        } ?: BrowserOffer.Unsupported
    }

    /** The paired link rechecks the Mac, active team and foreground state on open. */
    suspend fun receive(live: LiveSession, consent: BrowserConsent): BrowserSiteData? {
        if (consent != BrowserConsent.Once && consent != BrowserConsent.Always) return null
        val request = JSONObject().put("surface", "s$surface").put("url", url).put("trigger", "allowed_on_iphone")
        return frame(live, "site-data", request) { BrowserSiteData.decode(it, url, System.currentTimeMillis()) }
    }
}

internal fun browserOffer(features: Set<String>, choice: String?): BrowserOffer = when {
    choice == "deny" -> BrowserOffer.Disabled
    "site-data-switch-v1" !in features -> BrowserOffer.Unsupported
    "site-data-handoff-v1" !in features -> BrowserOffer.Disabled
    choice == "allow" -> BrowserOffer.Allowed
    else -> BrowserOffer.Ask
}
