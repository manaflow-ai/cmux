package dev.cmux.android

import java.io.IOException
import java.util.concurrent.TimeUnit
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.suspendCancellableCoroutine
import okhttp3.Call
import okhttp3.Callback
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.Response
import org.json.JSONObject

/** Only the authenticated provider's primary email can qualify. The service
 * independently verifies current membership and routes test builds. */
internal fun diagnosticTeamAccount(user: JSONObject): Boolean {
    if (user.opt("primary_email_verified") != true || reviewContentForVerifiedAccount(user) ||
        user.optBoolean("is_anonymous") || user.optBoolean("is_restricted")) return false
    val email = user.text("primary_email") ?: return false
    if (!IdentityProtocol.validEmail(email)) return false
    val domain = email.substringAfter('@').lowercase()
    if (domain.split('.').any { !it.matches(Regex("[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?")) }) return false
    return listOf("manaflow.ai", "cmux.com", "manaflow.com").any { domain == it || domain.endsWith(".$it") }
}

/** Never keep the ICE response or any credentials. A new login, including the
 * same user signing back in, cannot read its predecessor's launch result. */
internal class DiagnosticRelay {
    private var marker: String? = null
    private var team: String? = null
    private var available: Boolean? = null

    @Synchronized
    fun record(account: JSONObject, teamId: String, turn: Boolean?) {
        clear()
        if (turn == null || account.optBoolean("demo")) return
        marker = AccountPreferencePolicy.marker(account.text("id") ?: return, false, account.text("sessionId") ?: return)
        team = teamId
        available = turn
    }

    @Synchronized
    fun read(account: JSONObject, teamId: String): Boolean? =
        available.takeIf { teamId == team && matchesLiveLogin(account, marker) }

    @Synchronized
    fun clear() {
        marker = null
        team = null
        available = null
    }
}

internal data class ServiceChecks(
    val timelineGranted: Boolean?,
    val relayAvailable: Boolean?,
    /** Null outside the verified team's incident audience. */
    val serviceReachable: Boolean?,
)

/** Anonymous GET. No cookies, developer headers, redirects, retries, cache or
 * body processing. The authenticated mobile client must never supply a bearer. */
private val healthClient by lazy {
    OkHttpClient.Builder().followRedirects(false).followSslRedirects(false)
        .retryOnConnectionFailure(false).callTimeout(6, TimeUnit.SECONDS).build()
}

internal fun diagnosticHealthRequest(base: String): Request =
    Request.Builder().url("$base/v1/health").header("Cache-Control", "no-store").get().build()

private suspend fun diagnosticHealth() = suspendCancellableCoroutine<Boolean> { waiting ->
    val call = healthClient.newCall(diagnosticHealthRequest(IdentityServer.MOBILE.base))
    waiting.invokeOnCancellation { call.cancel() }
    call.enqueue(object : Callback {
        override fun onFailure(call: Call, e: IOException) = waiting.resumeWith(Result.success(false))
        override fun onResponse(call: Call, response: Response) {
            val healthy = response.use { it.code == 200 }
            waiting.resumeWith(Result.success(healthy))
        }
    })
}

/** A single explicit action in Help. Do not retain an access token while the
 * screen is idle. Guards are evaluated again after every network suspension. */
internal class ServiceDiagnostics(
    private val account: JSONObject,
    private val marker: String,
    private val current: suspend () -> Boolean,
    private val health: suspend () -> Boolean,
    private val mobile: suspend (String, JSONObject?) -> IdentityReply,
) {
    private val team get() = account.opt("diagnosticTeam") == true

    private suspend fun guard() {
        currentCoroutineContext().ensureActive()
        if (!matchesLiveLogin(account, marker) || !current()) throw IdentityError("Check your connection again.")
    }

    suspend fun runChecks(relay: Boolean?): ServiceChecks {
        guard()
        val reachable = if (team) health() else null
        guard()
        // Unknown is distinct from a refused grant. A grant alone never turns
        // on recording, starts an upload or grants incident-report access.
        val grant = try {
            val reply = mobile("/v1/diagnostics/timeline", null)
            if (reply.status == 200) reply.json.opt("granted") as? Boolean else null
        } catch (_: IOException) {
            null
        }
        guard()
        return ServiceChecks(grant, relay, reachable)
    }

    suspend fun report(
        confirmed: Boolean, incident: ResolvedConnectivityIncident, macId: String, build: DiagnosticBuild,
    ): Boolean {
        if (!confirmed || !team) throw IdentityError("This report is unavailable.")
        val body = incident.body(macId, build)
        guard()
        val reply = mobile("/v1/diagnostics/connectivity-incidents", body)
        guard()
        if (reply.status != 202 || reply.json.opt("accepted") != true ||
            reply.json.text("route") !in setOf("team", "test")) throw IdentityError("Couldn’t confirm delivery.")
        // The service can accept a report while suppressing a team notification.
        return !reply.json.has("note")
    }
}

internal suspend fun <T> IdentityService.withServiceDiagnostics(
    lease: AccountPreferenceLease,
    teamId: String,
    current: () -> Boolean,
    action: suspend ServiceDiagnostics.(Boolean?) -> T,
): T = identityIO {
    // A stale action cannot trigger even a token refresh for a newer login.
    if (!lease.current || !lease.getBoolean("diagnostics.local", false) || !current() ||
        cachedSession()?.let { matchesLiveLogin(it, lease.marker) } != true
    ) throw IdentityError("Check your connection again.")
    val account = session()
    ServiceDiagnostics(
        account, lease.marker,
        current = {
            requireCurrentLogin(account)
            lease.current && lease.getBoolean("diagnostics.local", false) && current()
        },
        health = ::diagnosticHealth,
        mobile = { path, body ->
            if (body == null) request(account, IdentityServer.MOBILE, path, timeout = 6_000)
            // No outbox or automatic retries for a user-confirmed report.
            else IdentityHttp.call(IdentityServer.MOBILE, path, "POST", account, body, timeout = 6_000)
        },
    ).action(diagnosticRelay.read(account, teamId))
}
