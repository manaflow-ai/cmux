package dev.cmux.android

import java.io.ByteArrayOutputStream
import java.net.URL
import java.util.UUID
import java.util.concurrent.TimeUnit
import javax.net.ssl.HttpsURLConnection
import kotlinx.coroutines.suspendCancellableCoroutine
import okhttp3.Call
import okhttp3.Callback
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.Response
import org.json.JSONObject

internal enum class IdentityServer(private val defaultBase: String) {
    STACK(IdentityProtocol.STACK),
    MOBILE(if (BuildConfig.DEBUG) "https://cmux-mobile-api-dev.debussy.workers.dev" else "https://mobile-api.cmux.dev"),
    CLOUD(if (BuildConfig.DEBUG) "https://cloud-api-staging.cmux.dev" else "https://cloud-api.cmux.dev"),
    ACCOUNT(if (BuildConfig.DEBUG) "https://account-api-staging.cmux.dev" else "https://account-api.cmux.dev"),
    TEAMS("https://cmux.com");

    val base: String
        get() = when (this) {
            CLOUD -> DeveloperBackend.overrideOrigin ?: defaultBase
            MOBILE -> DeveloperBackend.mobileOrigin ?: defaultBase
            else -> defaultBase
        }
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
    val buildSpace: String? get() = BuildConfig.CMUX_BUILD_SPACE

    private fun stackHeaders(session: JSONObject?, header: (String, String) -> Unit) {
        header("x-hexclave-project-id", BuildConfig.IDENTITY_PROJECT)
        header("x-hexclave-access-type", "client")
        header("x-hexclave-random-nonce", UUID.randomUUID().toString())
        if (BuildConfig.IDENTITY_PUBLIC_KEY.isNotEmpty()) {
            header("x-hexclave-publishable-client-key", BuildConfig.IDENTITY_PUBLIC_KEY)
        }
        if (session != null) {
            header("x-hexclave-access-token", session.getString("access"))
            header("x-hexclave-refresh-token", session.getString("refresh"))
        }
    }

    // A per-read timeout alone cannot bound the lifetime of a removed bearer.
    private val revocations by lazy {
        OkHttpClient.Builder()
            .followRedirects(false).followSslRedirects(false).retryOnConnectionFailure(false)
            .callTimeout(3, TimeUnit.SECONDS).build()
    }

    suspend fun revoke(removed: JSONObject) = suspendCancellableCoroutine<Unit> { pending ->
        val request = Request.Builder().url(IdentityServer.STACK.base + "/auth/sessions/current")
            .delete().header("Accept", "application/json")
        stackHeaders(removed) { name, value -> request.header(name, value) }
        val call = revocations.newCall(request.build())
        pending.invokeOnCancellation { call.cancel() }
        call.enqueue(object : Callback {
            // Best effort, with no retries, token refresh, response body or user diagnostics.
            override fun onFailure(call: Call, e: java.io.IOException) = pending.resumeWith(Result.success(Unit))
            override fun onResponse(call: Call, response: Response) {
                response.close()
                pending.resumeWith(Result.success(Unit))
            }
        })
    }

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
                    stackHeaders(session) { name, value -> setRequestProperty(name, value) }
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
