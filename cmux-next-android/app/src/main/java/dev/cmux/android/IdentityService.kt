package dev.cmux.android

import android.app.Activity
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.SystemClock
import java.io.IOException
import java.util.UUID
import kotlin.random.Random
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import org.json.JSONArray
import org.json.JSONException
import org.json.JSONObject

internal fun JSONObject.text(key: String) = (opt(key) as? String)?.takeIf { it.isNotBlank() }

internal suspend fun <T> identityIO(operation: suspend () -> T): T = withContext(Dispatchers.IO) {
    try {
        operation()
    } catch (e: CancellationException) {
        throw e
    } catch (e: IdentityError) {
        throw e
    } catch (e: LinkFailure) {
        if (e.unpaired) throw IdentityError("The Mac didn’t allow this phone to connect.", IdentityIssue.DECLINED)
        if (e.unauthorized) throw IdentityError("Sign in again.", IdentityIssue.SIGNED_OUT)
        throw IdentityError(e.message ?: "Couldn’t reach the Mac.", IdentityIssue.OFFLINE)
    } catch (_: IOException) {
        throw IdentityError("Couldn’t reach the service. Check your connection and try again.", IdentityIssue.OFFLINE)
    } catch (_: Exception) {
        // SDK exceptions can include request URLs, headers or pieces of a malformed response.
        throw IdentityError("Couldn’t complete this request securely. Please try again.")
    }
}

/** Native authentication and account-scoped data. The vault never stores the entered code. */
internal class IdentityService(context: Context) {
    internal val app = context.applicationContext
    internal val vault = IdentityVault(app)
    internal val diagnosticRelay = DiagnosticRelay()

    init {
        // Resolve a tagged debug handoff before any identity or Cloud request is made.
        // The resolver caches the result for this process and the release stub is a no-op.
        DeveloperBackend.initialize(app)
    }
    val sessionExpired = expired.asStateFlow()

    private companion object {
        // Activities may overlap during rotation or browser handoff.
        val gate = Mutex()
        val refreshGate = Mutex()
        val expired = MutableStateFlow(false)
        val tokenScope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
        val callbacks = IdentityCallbacks(tokenScope)
        var accounts: AccountPreferences? = null
        var backgroundRead: Job? = null
        const val SESSION = "session"
        const val PENDING = "pending"
        const val FEED = "feed"
        const val CHIEF = "chief"
        const val TERMINAL_CHATS = "terminal_chats"
        const val AGENT_CHATS = "agent_chats"
        const val AGENT_CATALOGS = "agent_catalogs"
        const val AGENT_HISTORY = "agent_history"
        val sessionRecords = arrayOf(PENDING, FEED, CHIEF, TERMINAL_CHATS, AGENT_CHATS, AGENT_CATALOGS, AGENT_HISTORY,
            "push.active", "push.fcm", "push.replay")
        val refreshLead = Random.nextInt(60, 121)
        var blockedUntil = 0L
        var rateLimitStreak = 0
        val client get() = BuildConfig.IDENTITY_PUBLIC_KEY.ifBlank { "__stack_public_client__" }
    }

    // All access to the active lease and the encrypted archive is serialized by gate.
    private fun preferences() = accounts ?: AccountPreferences(
        app.getSharedPreferences("cmux", Context.MODE_PRIVATE),
    ).also { accounts = it }

    private fun owner(active: JSONObject) = LaunchSession(
        active.text("id") ?: throw signedOut(), active.optBoolean("demo"),
        active.text("sessionId") ?: throw signedOut(),
    )

    private suspend fun bind(active: JSONObject, newLogin: Boolean = false): LaunchAccount {
        val account = owner(active)
        val request = active.text("sessionId") ?: throw signedOut()
        val settings = preferences()
        if (!newLogin) {
            settings.migrateFolds(account, request) { team, change ->
                WorkspaceTabMemory(app, account.ownerId, team).saveHistory(listOf(change))
            }
        }
        return settings.activate(account, request, newLogin, vault::get)
    }

    // A process death after the vault commit can interrupt the rest of sign-out.
    // The persisted marker is removed last so the next launch finishes cleanup.
    private suspend fun settleSignedOut() {
        val settings = preferences()
        if (settings.needsCleanup()) {
            withContext(Dispatchers.Main.immediate) {
                clearFeedArtifactCopies(app)
                clearFeedNotifications(app)
            }
            clearAllBrowserSignIns(app)
            settings.signedOut()
        }
    }

    suspend fun sendEmail(email: String) = identityIO {
        val address = email.trim()
        if (!IdentityProtocol.validEmail(address)) {
            throw IdentityError("Enter a valid email address.")
        }
        val request = begin()
        val callback = if (BuildConfig.DEBUG) "http://localhost:3000/auth/callback" else "https://cmux.com/auth/callback"
        val result = IdentityHttp.call(
            IdentityServer.STACK, "/auth/otp/send-sign-in-code", "POST",
            body = JSONObject().put("email", address).put("callback_url", callback)
        ).value("Couldn’t send a sign-in code. Please try again.")
        val nonce = result.text("nonce") ?: throw IdentityError("Request another sign-in code.")
        gate.withLock {
            currentCoroutineContext().ensureActive()
            checkRequest(request)
            vault.put(PENDING, JSONObject().put("email", address).put("nonce", nonce).put("request", request))
        }
    }

    suspend fun verifyEmail(email: String, code: String) = identityIO {
        val pending = gate.withLock { vault.get(PENDING) }
        if (pending == null || !email.trim().equals(pending.text("email"), ignoreCase = true)) {
            throw IdentityError("Request a new sign-in code for this email address.")
        }
        val fullCode = IdentityProtocol.emailCode(code.trim(), pending.getString("nonce"))
        val response = IdentityHttp.call(
            IdentityServer.STACK, "/auth/otp/sign-in", "POST",
            body = JSONObject().put("code", fullCode)
        )
        finish(response.value("That code is invalid or expired. Check the code or request a new one."), pending.getString("request"))
    }

    suspend fun openProvider(activity: Activity, provider: String) {
        val destination = identityIO {
            if (provider !in setOf("google", "github", "apple")) throw IdentityError("Choose a sign-in method.")
            val request = begin()
            val state = IdentityProtocol.nonce()
            val verifier = IdentityProtocol.nonce()
            val params = IdentityProtocol.form(
                "client_id" to BuildConfig.IDENTITY_PROJECT, "client_secret" to client,
                "redirect_uri" to IdentityProtocol.SUCCESS, "error_redirect_uri" to IdentityProtocol.ERROR,
                "scope" to "legacy", "state" to state, "grant_type" to "authorization_code",
                "code_challenge" to IdentityProtocol.challenge(verifier), "code_challenge_method" to "S256",
                "response_type" to "code", "type" to "authenticate", "stack_response_mode" to "json"
            )
            val result = IdentityHttp.call(IdentityServer.STACK, "/auth/oauth/authorize/$provider?$params")
                .value("Couldn’t start sign-in. Try again.")
            val url = IdentityProtocol.providerUrl(result.getString("location"))
            gate.withLock {
                currentCoroutineContext().ensureActive()
                checkRequest(request)
                vault.put(PENDING, JSONObject().put("state", state).put("verifier", verifier)
                    .put("time", System.currentTimeMillis()).put("request", request))
            }
            url
        }
        withContext(Dispatchers.Main) {
            try {
                activity.startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(destination)).addCategory(Intent.CATEGORY_BROWSABLE))
            } catch (_: RuntimeException) {
                throw IdentityError("Couldn’t open a browser. Try signing in by email.")
            }
        }
    }

    /** Hand the provider return to the process before the Activity discards its Intent. */
    fun startCallback(uri: Uri) {
        callbacks.start { exchangeCallback(uri) }
    }

    suspend fun awaitCallback(): Boolean = callbacks.await()

    private suspend fun exchangeCallback(uri: Uri): Boolean = identityIO {
        val exchange = gate.withLock {
            currentCoroutineContext().ensureActive()
            val pending = vault.get(PENDING) ?: return@identityIO false
            val state = pending.text("state") ?: return@identityIO false
            val ageMs = System.currentTimeMillis() - pending.getLong("time")
            val code = IdentityProtocol.callbackCode(uri.toString(), state, ageMs) {
                // Retire the verifier for success, cancellation and provider failure.
                // A successful exchange still needs the request id to commit.
                vault.put(PENDING, JSONObject().put("request", pending.getString("request")))
            } ?: return@identityIO false
            pending to code
        }
        val (request, code) = exchange
        val tokens = tokenRequest(
            "grant_type" to "authorization_code", "code" to code, "redirect_uri" to IdentityProtocol.SUCCESS,
            "code_verifier" to request.getString("verifier")
        ).value("The sign-in link expired. Sign in again.")
        finish(tokens, request.getString("request"))
        true
    }

    /** A fresh staging session from the developer's Mac still goes through
     * the same provider account check, session gate and encrypted vault as OAuth. */
    internal suspend fun acceptDevelopmentSession(access: String, refresh: String) = identityIO {
        check(BuildConfig.DEBUG && androidPairingBundleId() != null)
        require(access.isNotBlank() && refresh.isNotBlank())
        val request = begin()
        finish(JSONObject().put("access_token", access).put("refresh_token", refresh), request)
    }

    private suspend fun begin(): String = gate.withLock {
        if (vault.get(SESSION) != null) throw IdentityError("Sign out before switching accounts.")
        callbacks.reset()
        expired.value = false
        val id = UUID.randomUUID().toString()
        vault.put(PENDING, JSONObject().put("request", id))
        id
    }

    private fun checkRequest(id: String) {
        if (vault.get(PENDING)?.text("request") != id) throw IdentityError("This sign-in attempt has expired.")
    }

    private fun tokenRequest(vararg fields: Pair<String, String>) = IdentityHttp.call(
        IdentityServer.STACK, "/auth/oauth/token", "POST",
        form = IdentityProtocol.form(*fields, "client_id" to BuildConfig.IDENTITY_PROJECT, "client_secret" to client)
    )

    private suspend fun finish(tokens: JSONObject, request: String) {
        val access = tokens.text("access_token") ?: throw IdentityError("Sign-in did not complete. Please try again.")
        val refresh = tokens.text("refresh_token") ?: throw IdentityError("Sign-in did not complete. Please try again.")
        val session = JSONObject().put("access", access).put("refresh", refresh).put("sessionId", request)
        val user = IdentityHttp.call(IdentityServer.STACK, "/users/me", session = session).value("Please sign in again.")
        val id = user.text("id") ?: throw IdentityError("The service didn’t return an account.")
        if (user.optBoolean("is_anonymous") || user.optBoolean("is_restricted")) {
            throw IdentityError("This account cannot sign in to cmux.")
        }
        session.put("id", id).put("name", user.text("display_name"))
            .put("email", user.text("primary_email") ?: user.text("display_name") ?: "cmux user")
            .put("selected", user.optJSONObject("selected_team")?.text("id"))
            .put("demo", reviewContentForVerifiedAccount(user))
            .put("diagnosticTeam", diagnosticTeamAccount(user))
        gate.withLock {
            currentCoroutineContext().ensureActive()
            checkRequest(request)
            if (vault.get(SESSION) != null) throw IdentityError("Sign out before switching accounts.")
            settleSignedOut()
            val record = AccountPreferencePolicy.record(id, session.optBoolean("demo"))
            // Publish only a verified login with its own preferences. If writing the
            // session fails the previous encrypted record remains available for retry.
            try {
                bind(session, newLogin = true)
                currentCoroutineContext().ensureActive()
                vault.put(SESSION, session, *sessionRecords, record)
                runCatching { FcmActiveAccount(vault).set(session) }
            } catch (error: Exception) {
                preferences().signedOut()
                throw error
            }
            expired.value = false
        }
    }

    suspend fun launchAccount(): LaunchAccount? = identityIO {
        gate.withLock {
            val active = vault.get(SESSION)
            if (active == null) {
                settleSignedOut()
                null
            } else {
                val launched = bind(active)
                // Refresh the marker after upgrades or process death. A missing marker
                // must fail closed for FCM until the encrypted session is restored.
                runCatching { FcmActiveAccount(vault).set(active) }
                launched
            }
        }
    }

    internal suspend fun rememberedTeam(expected: JSONObject): String? = gate.withLock {
        bind(sameSession(expected)).preferences.getString("activeTeam", null)
    }

    internal suspend fun requireCurrentLogin(expected: JSONObject) {
        gate.withLock { sameSession(expected) }
    }

    /** Atomically records a provider registration only while its owner is still signed in. */
    /** A verified notification can race a logout or another login. Check the exact
     * account and replay window inside the same gate that retires those records. */
    internal suspend fun deliverFcm(expected: JSONObject, notice: VerifiedNotice, now: Long): Boolean = identityIO {
        gate.withLock {
            val active = vault.get(SESSION) ?: return@withLock false
            if (!sameLogin(active, expected) || active.optBoolean("demo") || !FcmActiveAccount(vault).permits(active)) {
                return@withLock false
            }
            val prefs = app.getSharedPreferences("cmux", Context.MODE_PRIVATE)
            if (!prefs.getBoolean("notifications.remote", false) || !allowsFeedNotices(app) ||
                !notice.fresh(now) || notice.target == null) return@withLock false
            if (!FcmReplayLedger(vault).accept(active.getString("id"), notice.mac, notice.event, now)) return@withLock false
            postVerifiedColdStart(app, prefs, notice)
            true
        }
    }

    internal suspend fun storeFcmState(expected: JSONObject, state: JSONObject) {
        gate.withLock {
            sameSession(expected)
            vault.put("push.fcm", state)
        }
    }

    suspend fun accountEmail(): String? = identityIO { gate.withLock { vault.get(SESSION)?.text("email") } }

    suspend fun accountName(): String? = identityIO { gate.withLock { vault.get(SESSION)?.text("name") } }

    /** Offline archive lookup never mints a token or exposes one to a view model. */
    internal suspend fun cachedSession(): JSONObject? = identityIO {
        gate.withLock {
            vault.get(SESSION)?.takeUnless { it.optBoolean("demo") }?.let { active ->
                JSONObject().put("id", active.getString("id")).put("sessionId", active.getString("sessionId"))
            }
        }
    }

    suspend fun isReviewDemo(): Boolean = identityIO { gate.withLock { vault.get(SESSION)?.optBoolean("demo") == true } }

    suspend fun accessToken(forceRefresh: Boolean = false): String? = identityIO {
        current(force = forceRefresh)?.getString("access")
    }

    private suspend fun current(force: Boolean = false, rejected: JSONObject? = null): JSONObject? {
        val (snapshot, read) = gate.withLock {
            val active = vault.get(SESSION) ?: return null
            if (active.optBoolean("demo")) return null
            if (rejected != null && rejected.text("sessionId") != active.text("sessionId")) throw signedOut()
            val plan = IdentityProtocol.tokenRead(
                active.getString("access"), System.currentTimeMillis() / 1000, refreshLead, force, rejected?.text("access"),
            )
            when (plan) {
                IdentityProtocol.TokenRead.RETURN -> return active
                IdentityProtocol.TokenRead.RETURN_AND_REFRESH -> {
                    // Launch the first dial without waiting for an early SDK token refresh.
                    if (backgroundRead?.isActive != true && SystemClock.elapsedRealtime() >= blockedUntil) {
                        backgroundRead = tokenScope.launch { runCatching { refresh(active, plan) } }
                    }
                    return active
                }
                else -> active to plan
            }
        }
        return refresh(snapshot, read)
    }

    private fun signedOut() = IdentityError("Sign in to continue.", IdentityIssue.SIGNED_OUT)

    private fun sameSession(expected: JSONObject): JSONObject {
        val active = vault.get(SESSION)
        if (active == null || !sameLogin(active, expected)) throw signedOut()
        return active
    }

    /** Coalesce simultaneous 401s. Sign-out never waits on the network, and
     * a late reply can only update the same login that started the exchange. */
    private suspend fun refresh(expected: JSONObject, read: IdentityProtocol.TokenRead): JSONObject = refreshGate.withLock mint@{
        fun fallback(active: JSONObject, reason: String): JSONObject {
            if (IdentityProtocol.mayReuseAfterFailure(active.getString("access"), System.currentTimeMillis() / 1000, read)) {
                return active
            }
            throw IdentityError(reason)
        }
        val token = gate.withLock {
            val active = sameSession(expected)
            if (active.text("access") != expected.text("access") &&
                IdentityProtocol.usable(active.getString("access"), System.currentTimeMillis() / 1000, 0)
            ) return@mint active
            if (SystemClock.elapsedRealtime() < blockedUntil) {
                return@mint fallback(active, "Too many attempts. Wait a moment, then try again.")
            }
            active.getString("refresh")
        }
        val reply = try {
            tokenRequest("grant_type" to "refresh_token", "refresh_token" to token)
        } catch (_: IOException) {
            null
        } catch (_: JSONException) {
            null
        }
        gate.withLock {
            val active = sameSession(expected)
            if (active.text("refresh") != token) throw signedOut()
            if (reply?.status == 429) {
                blockedUntil = SystemClock.elapsedRealtime() +
                    IdentityProtocol.refreshDelayMs(reply.retryAfter, ++rateLimitStreak)
            } else {
                blockedUntil = 0
                rateLimitStreak = 0
            }
            if (reply != null && IdentityProtocol.revoked(reply.status, reply.json.text("error"), reply.json.text("code"))) {
                clearSession()
                throw signedOut()
            }
            val renewed = reply?.takeIf { it.status == 200 }?.json?.text("access_token")
            if (renewed == null || reply == null) return@mint fallback(active, "Couldn’t refresh your session. Try again.")
            active.put("access", renewed)
            reply.json.text("refresh_token")?.let { active.put("refresh", it) }
            vault.put(SESSION, active)
            active
        }
    }

    internal suspend fun refreshed(rejected: JSONObject): JSONObject = current(rejected = rejected) ?: throw signedOut()

    internal suspend fun refusedFreshToken(rejected: JSONObject): Nothing {
        gate.withLock {
            if (sameSession(rejected).text("access") == rejected.text("access")) clearSession()
        }
        throw signedOut()
    }

    internal suspend fun session(): JSONObject = identityIO {
        current() ?: throw signedOut()
    }

    internal suspend fun updateSession(expected: JSONObject, change: (JSONObject) -> Unit) {
        gate.withLock {
            val active = vault.get(SESSION)
            if (active == null || active.text("sessionId") != expected.text("sessionId")) throw IdentityError("Sign in again.")
            change(active)
            vault.put(SESSION, active)
        }
    }

    private suspend fun storeArchive(record: String, expected: JSONObject, archive: Any) = identityIO {
        gate.withLock {
            val id = expected.getString("sessionId")
            if (vault.get(SESSION)?.text("sessionId") == id) {
                vault.put(record, JSONObject().put("sessionId", id).put("archive", archive))
            }
        }
    }

    private suspend fun readArchive(record: String, expected: JSONObject): Any? = identityIO {
        gate.withLock {
            val id = expected.getString("sessionId")
            if (vault.get(SESSION)?.text("sessionId") != id) return@withLock null
            vault.get(record)?.takeIf { it.text("sessionId") == id }?.opt("archive")
        }
    }

    internal suspend fun storeFeed(expected: JSONObject, archive: JSONArray) = storeArchive(FEED, expected, archive)

    internal suspend fun readFeed(expected: JSONObject) = readArchive(FEED, expected) as? JSONArray ?: JSONArray()

    internal suspend fun storeChief(expected: JSONObject, value: JSONObject) = storeArchive(CHIEF, expected, value)

    internal suspend fun loadChief(expected: JSONObject) = readArchive(CHIEF, expected) as? JSONObject

    internal suspend fun storeTerminalChats(expected: JSONObject, value: JSONObject) =
        storeArchive(TERMINAL_CHATS, expected, value)

    internal suspend fun loadTerminalChats(expected: JSONObject) =
        readArchive(TERMINAL_CHATS, expected) as? JSONObject

    internal suspend fun storeAgentChats(expected: JSONObject, value: JSONObject) =
        storeArchive(AGENT_CHATS, expected, value)

    internal suspend fun readAgentChats(expected: JSONObject) =
        readArchive(AGENT_CHATS, expected) as? JSONObject

    internal suspend fun storeAgentCatalogs(expected: JSONObject, value: JSONObject) =
        storeArchive(AGENT_CATALOGS, expected, value)

    internal suspend fun loadAgentCatalogs(expected: JSONObject) =
        readArchive(AGENT_CATALOGS, expected) as? JSONObject

    internal suspend fun storeAgentHistory(expected: JSONObject, value: JSONObject) =
        storeArchive(AGENT_HISTORY, expected, value)

    internal suspend fun readAgentHistory(expected: JSONObject) =
        readArchive(AGENT_HISTORY, expected) as? JSONObject

    internal suspend fun phoneId(session: JSONObject): String = phoneIds(session).link

    internal suspend fun phoneIds(session: JSONObject): IdentityPhoneIds = gate.withLock {
        sameSession(session)
        val record = "phone." + session.getString("id")
        val stored = vault.get(record)
        val ids = IdentityPhoneIds.restore(stored)
        if (stored == null || stored.text("link") != ids.link || stored.text("presence") != ids.presence) {
            vault.put(record, JSONObject().put("link", ids.link).put("presence", ids.presence))
        }
        ids
    }

    internal suspend fun request(
        account: JSONObject,
        server: IdentityServer,
        path: String,
        method: String = "GET",
        body: JSONObject? = null,
        timeout: Int = 30_000,
    ): IdentityReply {
        val first = IdentityHttp.call(server, path, method, account, body, timeout = timeout)
        if (first.status != 401) return first
        val latest = refreshed(account)
        return IdentityHttp.call(server, path, method, latest, body, timeout = timeout)
    }

    suspend fun cloudPost(path: String, body: JSONObject): JSONObject = identityIO {
        if (!path.startsWith("/v1/") || ".." in path) throw IdentityError("Unsupported Cloud request.")
        request(session(), IdentityServer.CLOUD, path, "POST", body).value("Couldn’t complete this Cloud request.")
    }

    // Caller holds the session gate. Cancelling a pending dial must not interrupt cleanup.
    private suspend fun clearSession(vararg extra: String, deleting: Boolean = false): JSONObject? = withContext(NonCancellable) {
        val previous = vault.get(SESSION)
        if (previous != null) unregisterFcmFor(previous)
        val user = previous?.let(::owner)
        val snapshot = if (previous != null && user != null) {
            preferences().retire(user, previous.getString("sessionId"))
        } else null
        if (!deleting && user != null && snapshot != null) {
            // Saving the owner's settings and dropping every bearer share a single vault commit.
            vault.put(AccountPreferencePolicy.record(user.ownerId, user.review), snapshot, SESSION, *sessionRecords, *extra)
        } else {
            vault.put(SESSION, null, *sessionRecords, *extra)
        }
        diagnosticRelay.clear()
        callbacks.reset()
        expired.value = true
        IdentityPresence.stop()
        backgroundRead?.cancel()
        backgroundRead = null
        blockedUntil = 0
        rateLimitStreak = 0
        // Retire account data while the gate still excludes the next owner. The
        // UI can be gone already and must never clear another account on resume.
        withContext(Dispatchers.Main.immediate) {
            clearFeedArtifactCopies(app)
            clearFeedNotifications(app)
        }
        closeLinks()
        clearAllBrowserSignIns(app)
        LinkTransport.resetWarmState()
        if (previous?.optBoolean("demo") == true) {
            app.getSharedPreferences("cmux.demo", Context.MODE_PRIVATE).edit().clear().apply()
        }
        preferences().signedOut()
        previous
    }

    internal suspend fun finishDeletion(account: JSONObject) = withContext(NonCancellable) {
        gate.withLock {
            val id = account.getString("id")
            val records = arrayOf(
                "chief.call.$id", AccountPreferencePolicy.record(id, false), AccountPreferencePolicy.record(id, true),
            )
            // The server confirmed deletion of the entire account. Every login of
            // that account is now invalid, even if its bearer was replaced meanwhile.
            if (vault.get(SESSION)?.text("id") == id) {
                clearSession("phone.$id", *records, deleting = true)
            } else {
                // A delayed deletion response must never retire a different owner's login.
                vault.put("phone.$id", null, *records)
            }
            WorkspaceTabMemory.forget(app, id)
            IdentityProof(app, id, "", "").forgetKeys()
            StreamHubIdentityKeys.forget(vault, StreamHubIdentityKeys.scope(id))
        }
    }

    suspend fun signOut() = retireIdentity(
        scope = tokenScope,
        clear = { identityIO { gate.withLock { clearSession() } } },
        signOutDevice = { StreamHubIdentity.signOut(this, it) },
        revoke = { IdentityHttp.revoke(it) },
    )
}
