package dev.cmux.android

import android.net.Uri
import com.sun.jna.Library
import com.sun.jna.Native
import com.sun.jna.Pointer
import com.sun.jna.ptr.LongByReference
import com.sun.jna.ptr.PointerByReference
import org.json.JSONObject
import java.net.URI
import java.net.URISyntaxException

/** cmux-action-catalog/include/cmux_action_catalog.h in the shared mobile link library.
 * Both packaged ABIs have a 64-bit size_t. Each successful call owns exactly one Rust slice.
 */
internal interface LinkCatalog : Library {
    fun cmux_deep_link_call(
        request: ByteArray, requestLength: Long, reply: PointerByReference, length: LongByReference,
    ): Int

    fun cmux_deep_link_free(reply: Pointer, length: Long)
}

private val catalog by lazy {
    check(Native.SIZE_T_SIZE == Long.SIZE_BYTES)
    Native.load("cmux_mobile_link_ffi", LinkCatalog::class.java)
}

private fun readTarget(operation: String, url: String): JSONObject? {
    val request = JSONObject().put("op", operation).put("scheme", "cmux").put("url", url)
        .toString().toByteArray(Charsets.UTF_8)
    val reply = PointerByReference()
    val length = LongByReference()
    if (catalog.cmux_deep_link_call(request, request.size.toLong(), reply, length) != 0) return null
    val bytes = reply.value ?: return null
    val size = length.value
    try {
        if (size !in 1L..65536L) return null
        val json = String(bytes.getByteArray(0L, size.toInt()), Charsets.UTF_8)
        if (json == "null") return null
        return JSONObject(json).optJSONObject("target")
    } finally {
        catalog.cmux_deep_link_free(bytes, size)
    }
}

internal fun destinationForLink(uri: Uri): String? = try {
    mobileLink(uri.toString(), ::readTarget)
} catch (_: LinkageError) {
    // If the OS cannot load the library, refuse navigation instead of trusting the input.
    null
}

/**
 * The mobile shell accepts a narrower set of origins than the desktop app. Adapt the
 * mobile-only https wrappers to the catalog's native address. Rust validates identifiers,
 * fragments and query parameters. Only an existing resource can be selected by a link.
 */
internal fun mobileLink(text: String, target: (String, String) -> JSONObject?): String? {
    if (text.length !in 1..16384) return null
    val uri = try {
        URI(text)
    } catch (_: URISyntaxException) {
        return null
    }
    val scheme = uri.scheme?.lowercase() ?: return null
    // Reject userinfo, escaped authorities and explicit ports, including empty ports.
    val authority = uri.rawAuthority?.lowercase() ?: return null
    if (authority.isEmpty() || authority.any { it in "@:%" }) return null
    val path = uri.rawPath.split('/').filter(String::isNotEmpty)
    if (path.isEmpty()) return null
    if (scheme == "https") {
        if (path.first() == "g") {
            return destination(target("groupWeb", text.substringBefore('?').substringBefore('#')))
        }
        if (authority != "cmux.com" && authority != "www.cmux.com") return null
        val parts = if (path.first().matches(Regex("[a-z]{2}(-[A-Z]{2})?"))) path.drop(1) else path
        if (parts == listOf("deeplink", "agent")) return destination(target("agentWeb", text.substringBefore('#')))
        if (parts.size < 3 || parts.first() != "link") return null
        return nativeDestination(parts[1], parts.drop(2), null, target)
    }
    if (scheme !in setOf("cmux", "cmux-nightly", "cmux-rc", "cmux-dev") && !scheme.startsWith("cmux-dev-")) {
        return null
    }
    return nativeDestination(authority, path, uri.rawFragment, target)
}

private fun nativeDestination(
    kind: String,
    parts: List<String>,
    fragment: String?,
    target: (String, String) -> JSONObject?,
): String? {
    if (kind == "conversation") {
        // Home conversation and message IDs follow the same token rules as a session and turn.
        val turn = when {
            parts.size == 1 -> ""
            parts.size == 3 && parts[1] == "message" -> "#turn-" + parts[2]
            else -> return null
        }
        val session = target("parse", "cmux://session/" + parts.first() + turn)
            ?.optJSONObject("session") ?: return null
        return "conversation:" + session.getString("_0")
    }
    if (kind == "feed") {
        // Sealed terminal-agent pushes may have no sessionId or tabId. Their
        // event ID is still signed and bounded. Feed resolves it after the
        // authenticated link is available.
        if (parts.size != 1 || !parts[0].matches(Regex("[A-Za-z0-9._:-]{1,512}"))) return null
        // Decision links are private PendingIntent capabilities, never
        // externally navigable cmux links. FeedActionActivity forwards a
        // process-local one-shot token after authenticating the tap.
        if (parts[0].startsWith("feed-action-") || parts[0].startsWith("feed-answer-")) return null
        return parts[0].takeIf { it.startsWith("feed-") } ?: "feed-" + parts[0]
    }
    if (kind !in setOf("workspace", "pane", "tab", "session", "chief", "agent", "group")) return null
    val suffix = fragment?.let { "#" + it }.orEmpty()
    // The phone selects by public ID. Desktop host and machine hints cannot change the destination.
    return destination(target("parse", "cmux://$kind/" + parts.joinToString("/") + suffix))
}

private fun destination(target: JSONObject?): String? {
    if (target == null || target.length() != 1) return null
    val kind = target.keys().next()
    val fields = target.optJSONObject(kind) ?: return null
    val id = fields.optString("_0", "")
    return when (kind) {
        "workspace", "pane", "tab" -> if (id.isNotEmpty()) "$kind:$id" else null
        "session" -> if (id.isNotEmpty()) "agent:$id" else null
        "agent", "chiefSession" -> fields.optString("session", "").takeIf { it.isNotEmpty() }?.let { "agent:$it" }
        "group" -> if (fields.has("workspace")) "workspace:" + fields.getString("workspace") else "group:$id"
        else -> null
    }
}
