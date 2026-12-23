package dev.cmux.android

import java.net.URI
import org.json.JSONArray
import org.json.JSONObject
import org.webrtc.PeerConnection

/** Consume only the ICE servers supplied by this authenticated hub session. */
internal fun streamRtcIce(ticket: JSONObject): List<PeerConnection.IceServer> {
    val servers = ticket.optJSONArray("ice") ?: return emptyList()
    return buildList {
        for (i in 0 until servers.length()) {
            val item = servers.optJSONObject(i) ?: continue
            val urls = when (val raw = item.opt("urls")) {
                is JSONArray -> raw
                is String -> JSONArray().put(raw)
                else -> continue
            }
            val relay = mutableListOf<String>()
            val stun = mutableListOf<String>()
            for (j in 0 until urls.length()) {
                val url = urls.opt(j) as? String ?: continue
                if (!validRtcUrl(url)) continue
                if (url.startsWith("stun:") || url.startsWith("stuns:")) stun.add(url) else relay.add(url)
            }
            if (stun.isNotEmpty()) add(PeerConnection.IceServer.builder(stun).createIceServer())
            if (relay.isEmpty()) continue
            val username = (item.opt("username") as? String)?.takeIf(::validRtcCredential) ?: continue
            val password = (item.opt("credential") as? String)?.takeIf(::validRtcCredential) ?: continue
            add(PeerConnection.IceServer.builder(relay).setUsername(username)
                .setPassword(password).createIceServer())
        }
    }
}

private fun validRtcCredential(value: String) =
    value.isNotBlank() && value.length <= 4096 && value.none { it.isISOControl() }

private fun validRtcUrl(url: String): Boolean {
    if (url.length > 512 || url.any { it !in '!'..'~' || it in "/@%#\\" }) return false
    val scheme = url.substringBefore(':')
    if (scheme !in setOf("stun", "stuns", "turn", "turns")) return false
    val uri = try {
        URI("https://" + url.substringAfter(':', ""))
    } catch (_: java.net.URISyntaxException) {
        return false
    }
    if (uri.host.isNullOrBlank() || uri.rawUserInfo != null || uri.rawPath.isNotEmpty() ||
        uri.rawFragment != null || uri.rawAuthority.endsWith(':') ||
        (uri.port != -1 && uri.port !in 1..65535)) return false
    return when (uri.rawQuery) {
        null -> true
        "transport=tcp" -> scheme == "turn" || scheme == "turns"
        "transport=udp" -> scheme == "turn"
        else -> false
    }
}
