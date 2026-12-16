package dev.cmux.android

import java.io.ByteArrayOutputStream
import java.net.URL
import java.util.UUID
import javax.net.ssl.HttpsURLConnection
import org.json.JSONObject

internal enum class IdentityServer(val base: String) {
    STACK(IdentityProtocol.STACK),
    MOBILE(if (BuildConfig.DEBUG) "https://cmux-mobile-api-dev.debussy.workers.dev" else "https://mobile-api.cmux.dev"),
    CLOUD(if (BuildConfig.DEBUG) "https://cloud-api-staging.cmux.dev" else "https://cloud-api.cmux.dev"),
    ACCOUNT(if (BuildConfig.DEBUG) "https://account-api-staging.cmux.dev" else "https://account-api.cmux.dev"),
    TEAMS("https://cmux.com"),
}

internal class IdentityReply(val status: Int, val json: JSONObject, val retryAfter: String?) {
    fun value(message: String = "The service didn’t accept this request. Try again."): JSONObject {
        if (status !in 200..299) {
            throw IdentityError(
                when (status) {
                    429 -> "Too many attempts. Wait a moment, then try again."
                    in 500..599 -> "The service is temporarily unavailable. Try again."
                    else -> message
                }
            )
        }
        return json
    }
}

/** Never forward credentials across redirects or attach the refresh token to a Mac or Cloud request. */
internal object IdentityHttp {
    val buildSpace: String? get() = if (BuildConfig.DEBUG) "dev:android-parity" else null

    fun call(
        server: IdentityServer,
        path: String,
        method: String = "GET",
        session: JSONObject? = null,
        body: JSONObject? = null,
        form: String? = null,
        timeout: Int = 30_000,
    ): IdentityReply {
        require(path.startsWith("/") && !path.startsWith("//") && !path.contains('\\'))
        val connection = URL(server.base + path).openConnection() as HttpsURLConnection
        try {
            connection.apply {
                connectTimeout = timeout
                readTimeout = timeout
                instanceFollowRedirects = false
                useCaches = false
                requestMethod = method
                setRequestProperty("Accept", "application/json")
                if (server == IdentityServer.STACK) {
                    setRequestProperty("x-hexclave-project-id", BuildConfig.IDENTITY_PROJECT)
                    setRequestProperty("x-hexclave-access-type", "client")
                    setRequestProperty("x-hexclave-random-nonce", UUID.randomUUID().toString())
                    if (BuildConfig.IDENTITY_PUBLIC_KEY.isNotEmpty()) {
                        setRequestProperty("x-hexclave-publishable-client-key", BuildConfig.IDENTITY_PUBLIC_KEY)
                    }
                    if (session != null) {
                        setRequestProperty("x-hexclave-access-token", session.getString("access"))
                        setRequestProperty("x-hexclave-refresh-token", session.getString("refresh"))
                    }
                } else {
                    requireNotNull(session)
                    setRequestProperty("Authorization", "Bearer " + session.getString("access"))
                    if (server == IdentityServer.ACCOUNT || server == IdentityServer.TEAMS) {
                        setRequestProperty("X-Stack-Refresh-Token", session.getString("refresh"))
                    } else {
                        buildSpace?.let { setRequestProperty("X-Cmux-Build-Space", it) }
                    }
                }
                val data = form ?: body?.toString()
                if (data != null) {
                    val bytes = data.toByteArray()
                    doOutput = true
                    setFixedLengthStreamingMode(bytes.size)
                    setRequestProperty("Content-Type", if (form != null) "application/x-www-form-urlencoded" else "application/json")
                    outputStream.use { it.write(bytes) }
                }
            }
            val http = connection.responseCode
            val actual = if (server == IdentityServer.STACK) {
                connection.getHeaderField("x-hexclave-actual-status")?.toIntOrNull() ?: http
            } else http
            val stream = if (http in 200..299) connection.inputStream else connection.errorStream
            val bytes = ByteArrayOutputStream()
            stream?.use {
                val buffer = ByteArray(8192)
                val limit = if (server == IdentityServer.CLOUD) 16 * 1024 * 1024 else 1024 * 1024
                while (true) {
                    val count = it.read(buffer)
                    if (count < 0) break
                    if (bytes.size() + count > limit) throw IdentityError("The reply was too large.")
                    bytes.write(buffer, 0, count)
                }
            }
            val json = if (bytes.size() == 0) JSONObject() else {
                val decoded = bytes.toString("UTF-8")
                if (decoded.isBlank() || decoded.trim() == "null") JSONObject()
                else if (actual in 200..299) JSONObject(decoded)
                else runCatching { JSONObject(decoded) }.getOrDefault(JSONObject())
            }
            return IdentityReply(actual, json, connection.getHeaderField("Retry-After"))
        } finally {
            connection.disconnect()
        }
    }
}
