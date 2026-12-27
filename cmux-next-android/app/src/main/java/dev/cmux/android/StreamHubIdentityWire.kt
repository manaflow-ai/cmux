package dev.cmux.android

import java.security.MessageDigest
import java.security.PublicKey
import java.security.interfaces.ECPublicKey
import java.util.Base64
import okhttp3.HttpUrl
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull
import org.json.JSONArray
import org.json.JSONObject

/** Match the encoded target and exact body bytes in DeviceRequestSigner.swift. */
internal object StreamHubIdentityWire {
    private const val UUID = "[a-f0-9]{8}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{12}"
    private val deviceId = Regex(UUID)
    private val sessionAction = Regex("/v1/sessions/$UUID/(reattach|end|ice)")
    private val signOut = Regex("/v1/devices/$UUID/sign-out")
    private val permission = Regex("/v1/permissions[?]host=$UUID")
    private val sessionSocket = Regex("/v1/sessions/$UUID/ws[?]ticket=[A-Za-z0-9_-]+[.][A-Za-z0-9_-]+[.][A-Za-z0-9_-]+")
    private val fingerprint = Regex("$UUID[|]viewer[|][^|\\r\\n]{1,8192}")

    fun viewerProof(message: ByteArray): Boolean =
        message.size <= 8300 && fingerprint.matches(message.toString(Charsets.UTF_8))

    fun endpoint(origin: String, path: String): HttpUrl {
        if (path != "/v1/devices" && path != "/v1/sessions" && !sessionAction.matches(path) &&
            !permission.matches(path) && !signOut.matches(path)) throw StreamHubError("invalid_response")
        return (origin + path).toHttpUrlOrNull() ?: throw StreamHubError("invalid_response")
    }

    /** Only accept an upgrade on the configured hub. Never sign arbitrary ticket URLs. */
    fun signalTarget(origin: String, url: String): HttpUrl {
        val prefix = "wss://" + origin.removePrefix("https://")
        if (!url.startsWith(prefix) || !sessionSocket.matches(url.removePrefix(prefix))) {
            throw StreamHubError("invalid_response")
        }
        return ("https://" + url.removePrefix("wss://")).toHttpUrlOrNull()
            ?: throw StreamHubError("invalid_response")
    }

    fun canonical(method: String, target: HttpUrl, timestamp: Long, body: ByteArray?): ByteArray {
        val path = target.encodedPath + (target.encodedQuery?.let { "?$it" } ?: "")
        val digest = if (body == null || body.isEmpty()) "" else
            PairProof.hex(MessageDigest.getInstance("SHA-256").digest(body))
        return "${method.uppercase()}\n$path\n$timestamp\n$digest".toByteArray()
    }

    fun publicKey(key: PublicKey): String {
        val point = (key as ECPublicKey).w
        val bytes = ByteArray(65)
        bytes[0] = 4
        listOf(point.affineX, point.affineY).forEachIndexed { index, value ->
            require(value.signum() >= 0 && value.bitLength() <= 256)
            val scalar = value.toByteArray()
            val length = minOf(32, scalar.size)
            scalar.copyInto(bytes, 1 + 32 * (index + 1) - length, scalar.size - length)
        }
        return Base64.getEncoder().encodeToString(bytes)
    }

    fun macs(devices: JSONArray): List<JSONObject> = buildList {
        for (n in 0 until devices.length()) {
            val row = devices.optJSONObject(n) ?: continue
            if (row.opt("platform") != "macos" || !deviceId.matches(row.optString("id"))) continue
            if (row.text("name") == null) continue
            add(row)
        }
    }.sortedWith(compareBy<JSONObject>(
        { it.opt("online") != true },
        { it.opt("online") == true && it.opt("macScreenShared") != true },
        { it.getString("name").lowercase() },
        { it.getString("id") },
    ))

    fun failure(method: String, path: String, status: Int, error: JSONObject?): String {
        val code = error?.text("code")
        if (method == "POST" && path == "/v1/devices" && status == 400 && code == "bad_request" &&
            error?.optString("message")?.startsWith("platform must be") == true) return "unsupported_viewer"
        if (code != null && code.matches(Regex("[a-z][a-z_.]{0,63}"))) return code
        return if (status == 401) "unauthorized" else "invalid_response"
    }
}
