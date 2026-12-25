package dev.cmux.android

import android.os.Build
import java.io.IOException
import java.util.Base64
import java.util.concurrent.TimeUnit
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import okhttp3.Call
import okhttp3.Callback
import okhttp3.HttpUrl
import okhttp3.HttpUrl.Companion.toHttpUrl
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import okhttp3.Response
import org.json.JSONException
import org.json.JSONObject

internal class StreamHubError(val code: String) : Exception("Screen sharing request failed")

/** DeviceHubClient's Android transport. Keep the one-hour hub bearer in memory, tied
 * to this sign-in. Session sockets use their single-use ticket and no bearer. */
internal class StreamHubIdentity(private val identity: IdentityService) {
    private val gate = Mutex()
    private val origin = if (BuildConfig.DEBUG) {
        "https://cmux-device-hub-dev.debussy.workers.dev"
    } else {
        "https://cmux-device-hub.debussy.workers.dev"
    }
    val client get() = transport
    private var accountSession: String? = null
    private var bearer: String? = null
    private var expiry: Long = 0
    @Volatile private var keys: StreamHubIdentityKeys? = null
    val deviceId: String get() = credentials().id

    private fun credentials() = keys ?: throw StreamHubError("identity")

    /** The public signing API accepts only the viewer proof from screen_ticket_signing_message. */
    fun sign(message: ByteArray): String {
        if (!StreamHubIdentityWire.viewerProof(message)) throw StreamHubError("invalid_response")
        return signature(message)
    }

    private fun signature(message: ByteArray) = try {
        Base64.getEncoder().encodeToString(PairProof.sign(credentials().signing, message))
    } catch (_: Exception) {
        throw StreamHubError("identity")
    }

    private suspend fun <T> locked(block: suspend () -> T): T = withContext(Dispatchers.IO) {
        gate.withLock {
            try {
                block()
            } catch (e: CancellationException) {
                throw e
            } catch (e: StreamHubError) {
                throw e
            } catch (_: IdentityError) {
                throw StreamHubError("sign_in")
            } catch (_: JSONException) {
                throw StreamHubError("invalid_response")
            } catch (_: IOException) {
                throw StreamHubError("network")
            } catch (_: Exception) {
                // Never expose a request URL, signaling ticket, token or key provider detail.
                throw StreamHubError("identity")
            }
        }
    }

    private suspend fun active(): JSONObject {
        val account = identity.session()
        if (account.getString("sessionId") != accountSession) {
            bearer = null
            keys = null
            throw StreamHubError("sign_in")
        }
        return account
    }

    suspend fun register() = locked {
        val account = identity.session()
        if (accountSession == null) accountSession = account.getString("sessionId")
        active()
        val scope = StreamHubIdentityKeys.scope(account.getString("id"))
        var pair = StreamHubIdentityKeys.load(identity.vault, scope)
        for (attempt in 0..1) {
            keys = pair
            val body = JSONObject()
                .put("id", pair.id)
                .put("name", Build.MODEL.take(96).ifBlank { "Android" })
                .put("platform", "android")
                .put("appId", identity.app.packageName)
                .put("signingKey", StreamHubIdentityWire.publicKey(pair.signing.public))
                .put("agreementKey", StreamHubIdentityWire.publicKey(pair.agreement))
            try {
                val device = perform("POST", "/v1/devices", body).getJSONObject("device")
                if (device.getString("id") != pair.id || device.getString("platform") != "android" ||
                    device.getString("signingKey") != body.getString("signingKey") ||
                    device.getString("agreementKey") != body.getString("agreementKey")) {
                    throw StreamHubError("invalid_response")
                }
                active()
                StreamHubIdentityKeys.registered(identity.vault, scope, pair.id)
                break
            } catch (error: StreamHubError) {
                if (attempt != 0 || error.code !in setOf("device_removed", "device_key_mismatch")) throw error
                pair = StreamHubIdentityKeys.load(identity.vault, scope, rejectedId = pair.id)
            }
        }
        Unit
    }

    suspend fun macs(): List<JSONObject> = locked {
        val devices = perform("GET", "/v1/devices", null).getJSONArray("devices")
        StreamHubIdentityWire.macs(devices)
    }

    suspend fun call(method: String, path: String, body: JSONObject? = null): JSONObject = locked {
        perform(method, path, body)
    }

    suspend fun userSocket(): Request = locked {
        signed("GET", "$origin/v1/user/ws".toHttpUrl(), null, token())
    }

    suspend fun signalSocket(url: String): Request = locked {
        active()
        val target = StreamHubIdentityWire.signalTarget(origin, url)
        signed("GET", target, null, null)
    }

    private suspend fun token(): String {
        val account = active()
        bearer?.let { if (expiry > System.currentTimeMillis() + 60_000L) return it }
        val answer = try {
            exchange(account)
        } catch (error: StreamHubError) {
            if (error.code != "unauthorized") throw error
            // Refresh the rejected Stack token only within the original login.
            exchange(identity.refreshed(account))
        }
        active()
        expiry = answer.getLong("expiresAt")
        return (answer.text("session") ?: throw StreamHubError("invalid_response")).also { bearer = it }
    }

    private suspend fun exchange(account: JSONObject): JSONObject {
        val data = JSONObject().put("token", account.getString("access")).toString().toByteArray()
        val answer = execute(base("$origin/v1/auth/stack".toHttpUrl()).post(data.toRequestBody(jsonType)).build())
        if (answer.getString("projectId") != BuildConfig.IDENTITY_PROJECT ||
            answer.getString("stackUserId") != account.getString("id")) throw StreamHubError("sign_in")
        return answer
    }

    private suspend fun perform(method: String, path: String, body: JSONObject?): JSONObject {
        val target = StreamHubIdentityWire.endpoint(origin, path)
        val bytes = body?.toString()?.toByteArray()
        val request = signed(method, target, bytes, token())
        val answer = try {
            execute(request)
        } catch (error: StreamHubError) {
            if (error.code != "unauthorized") throw error
            bearer = null
            execute(signed(method, target, bytes, token()))
        }
        active()
        return answer
    }

    private fun base(target: HttpUrl): Request.Builder =
        Request.Builder().url(target).header("Accept", "application/json").apply {
            IdentityHttp.buildSpace?.let { header("X-Cmux-Build-Space", it) }
        }

    private fun signed(method: String, target: HttpUrl, bytes: ByteArray?, token: String?): Request {
        val timestamp = System.currentTimeMillis() / 1000L
        val proof = StreamHubIdentityWire.canonical(method, target, timestamp, bytes)
        return base(target)
            .method(method, bytes?.toRequestBody(jsonType))
            .header("X-Device-Id", deviceId)
            .header("X-Device-Ts", timestamp.toString())
            .header("X-Device-Sig", signature(proof))
            .apply { token?.let { header("Authorization", "Bearer $it") } }
            .build()
    }

    // The shared reconnect policy and sign-out both have shorter deadlines than
    // the general HTTP timeout. Propagate cancellation through a stalled read.
    private suspend fun execute(request: Request): JSONObject = suspendCancellableCoroutine { pending ->
        val call = client.newCall(request)
        pending.invokeOnCancellation { call.cancel() }
        call.enqueue(object : Callback {
            override fun onFailure(call: Call, e: IOException) {
                pending.resumeWith(Result.failure(StreamHubError("network")))
            }

            override fun onResponse(call: Call, response: Response) {
                pending.resumeWith(runCatching { response.use { decode(request, it) } })
            }
        })
    }

    private fun decode(request: Request, response: Response): JSONObject {
        val stream = response.body?.source() ?: throw StreamHubError("invalid_response")
        if (stream.request(1_048_577L)) throw StreamHubError("invalid_response")
        val data = stream.readUtf8()
        if (!response.isSuccessful) {
            val error = runCatching { JSONObject(data).optJSONObject("error") }.getOrNull()
            throw StreamHubError(StreamHubIdentityWire.failure(
                request.method, request.url.encodedPath, response.code, error
            ))
        }
        return if (data.isBlank()) JSONObject() else JSONObject(data)
    }

    companion object {
        private val jsonType = "application/json".toMediaType()
        private val transport by lazy {
            OkHttpClient.Builder()
                .followRedirects(false).followSslRedirects(false).retryOnConnectionFailure(false)
                .callTimeout(30, TimeUnit.SECONDS).build()
        }

        /** Called with the removed session. No hub registration or new device on sign-out. */
        suspend fun signOut(identity: IdentityService, account: JSONObject) {
            try {
                // The session is already gone locally. Never refresh it or read a later sign-in.
                withTimeoutOrNull(2500L) {
                    val hub = StreamHubIdentity(identity)
                    hub.locked {
                        val scope = StreamHubIdentityKeys.scope(account.getString("id"))
                        hub.keys = StreamHubIdentityKeys.existing(identity.vault, scope) ?: return@locked
                        val token = hub.exchange(account).getString("session")
                        val target = StreamHubIdentityWire.endpoint(hub.origin, "/v1/devices/${hub.deviceId}/sign-out")
                        hub.execute(hub.signed("POST", target, "{}".toByteArray(), token))
                    }
                }
            } catch (e: CancellationException) {
                throw e
            } catch (_: StreamHubError) {
                // A missing network must not prevent local sign-out.
            }
        }
    }
}
