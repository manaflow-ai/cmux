package dev.cmux.android

import android.Manifest
import android.app.Activity
import android.app.KeyguardManager
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.os.SystemClock
import android.system.Os
import android.system.OsConstants
import android.system.StructPollfd
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.ui.platform.LocalContext
import androidx.core.content.ContextCompat
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner
import java.io.File
import java.io.FileDescriptor
import java.nio.ByteBuffer
import java.security.MessageDigest
import java.util.concurrent.atomic.AtomicReference
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeout
import org.json.JSONObject

/** A one-shot run-as FIFO. No credentials in launch arguments, broadcasts or ordinary files. */
private suspend fun readReviewInput(descriptor: FileDescriptor): JSONObject = withContext(Dispatchers.IO) {
    val deadline = SystemClock.elapsedRealtime() + 30_000
    val pollfd = StructPollfd().apply { fd = descriptor; events = OsConstants.POLLIN.toShort() }
    suspend fun read(buffer: ByteArray) {
        var offset = 0
        while (offset < buffer.size) {
            currentCoroutineContext().ensureActive()
            check(SystemClock.elapsedRealtime() < deadline)
            if (Os.poll(arrayOf(pollfd), 250) == 0) continue
            val count = Os.read(descriptor, buffer, offset, buffer.size - offset)
            check(count > 0)
            offset += count
        }
    }
    val size = ByteBuffer.wrap(ByteArray(4).also { read(it) }).int
    check(size in 1..65_536)
    val bytes = ByteArray(size)
    try {
        read(bytes)
        JSONObject(bytes.toString(Charsets.UTF_8))
    } finally {
        bytes.fill(0)
    }
}

private fun digest(text: String) =
    MessageDigest.getInstance("SHA-256").digest(text.toByteArray()).joinToString("") { "%02x".format(it) }

private suspend fun IdentityService.reviewLink(
    input: JSONObject,
    first: Boolean,
    waiting: (String) -> Unit,
): Pair<LaunchAccount, String> {
    check(input.keys().asSequence().toSet() == setOf("macId", "accountSha256"))
    val macId = input.getString("macId")
    val expected = session()
    check(!expected.optBoolean("demo"))
    check(digest(expected.getString("email").trim().lowercase()) == input.getString("accountSha256"))
    // Only the active account and selected team. Never switch the user's team,
    // approve on the Mac or write pairing state.
    val team = teams().single { it.selected }.id
    check(macs(team).any { it.id == macId && it.online })
    requireCurrentLogin(expected)
    val phone = phoneId(expected)
    if (first) check(!wasPaired(macId))
    requireCurrentLogin(expected)
    connect(macId) { asked -> if (first && asked) waiting(digest(phone)) }
    check(isPairedSession(macId, expected.getString("sessionId")) && probeLink(macId))
    val account = checkNotNull(launchAccount())
    requireCurrentLogin(expected)
    check(account.current && isPairedSession(macId, expected.getString("sessionId")))
    check(teams().single { it.selected }.id == team)
    requireCurrentLogin(expected)
    check(account.current && isPairedSession(macId, expected.getString("sessionId")))
    account.preferences.edit().putString("live.mac.$team", macId).putBoolean("setupFinished", true).apply()
    return account to ("linked-" + digest(phone))
}

/** Observe only the login and link restored by the normal startup path. Never
 * connect, approve, select a team, or replace credentials to manufacture proof. */
private suspend fun IdentityService.reviewProof(input: JSONObject): String {
    val challenge = input.getString("challenge")
    check(challenge.matches(Regex("[a-f0-9]{64}")))
    val paired = input.has("macId")
    val keys = if (paired) setOf("challenge", "macId", "accountSha256") else setOf("challenge")
    check(input.keys().asSequence().toSet() == keys)
    val expected = session()
    check(!expected.optBoolean("demo"))
    val login = expected.getString("sessionId")
    check(login.isNotBlank())
    val team = if (paired) teams().single { it.selected }.id else ""
    val fingerprint = digest(listOf(challenge, expected.getString("id"), login, team).joinToString("\u0000"))
    if (!paired) {
        requireCurrentLogin(expected)
        return "proof-$fingerprint-none-none-none"
    }
    val macId = input.getString("macId")
    check(digest(expected.getString("email").trim().lowercase()) == input.getString("accountSha256"))
    check(macs(team).any { it.id == macId && it.online })
    // Allow normal reconnect a bounded window after cold start.
    withTimeout(45_000) {
        while (!isPairedSession(macId, login)) {
            requireCurrentLogin(expected)
            kotlinx.coroutines.delay(300)
        }
    }
    check(probeLink(macId))
    val phone = digest(phoneId(expected))
    check(teams().single { it.selected }.id == team)
    requireCurrentLogin(expected)
    check(isPairedSession(macId, login))
    val path = when (linkPath(macId)) {
        "DIRECT" -> "direct"
        "TURN" -> "turn"
        "TURN_TLS" -> "turntls"
        "HTTPS_RELAY" -> "httpsrelay"
        else -> error("No active route")
    }
    val peer = linkPeerScope(macId)?.takeIf { it in setOf("lan", "tailnet", "wan") } ?: "unknown"
    check(isPairedSession(macId, login))
    return "proof-$fingerprint-$phone-$path-$peer"
}

@Composable
internal fun DeveloperReviewCommands(
    identity: IdentityService,
    demo: Boolean,
    ready: Boolean,
    signedIn: Boolean,
    onLogin: (LaunchAccount) -> Unit,
) {
    if (androidPairingBundleId() == null) return
    val context = LocalContext.current
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    val scope = rememberCoroutineScope()
    val state by rememberUpdatedState(when {
        demo -> "demo"
        !ready -> "loading"
        signedIn -> "signed-in"
        else -> "signed-out"
    })
    val enter by rememberUpdatedState(onLogin)
    DisposableEffect(context, lifecycle, identity) {
        val action = context.packageName + ".DEBUG_REVIEW"
        var nonce: String? = null
        var result = "refused"
        val asked = AtomicReference<String?>(null)
        var active: Job? = null
        fun unlocked() = lifecycle.currentState.isAtLeast(Lifecycle.State.RESUMED) &&
            context.getSystemService(KeyguardManager::class.java)?.isDeviceLocked == false
        val receiver = object : BroadcastReceiver() {
            override fun onReceive(context: Context, intent: Intent) {
                if (!isOrderedBroadcast || intent.action != action || intent.getPackage() != context.packageName ||
                    !unlocked()) return
                fun reply(value: String) = setResult(Activity.RESULT_OK, "cmux.review.v1:$value", null)
                val command = intent.getStringExtra("command")
                if (command == "status") return reply(state)
                if (command == "backend") return reply("backend-" + digest(DeveloperBackend.overrideOrigin.orEmpty()))
                if (command == "dial-mode") return reply(if (DeveloperBackend.relayOnly) "relay" else "normal")
                val id = intent.getStringExtra("nonce") ?: return
                if (!id.matches(Regex("[a-f0-9]{32}"))) return
                if (command == "result") {
                    if (id != nonce) return reply("refused")
                    val pending = asked.get()
                    return reply(if (result == "pending" && pending != null) "waiting-$pending" else result)
                }
                if (active?.isActive == true) return reply("busy")
                if (nonce == id || when (command) {
                        "login" -> state != "signed-out"
                        "pair", "pair-first", "proof", "clear-auth" -> state != "signed-in"
                        else -> true
                    }) return reply("refused")
                val pipe = File(context.cacheDir, "cmux-review-$id")
                // Never follow a symlink, replace an existing file, or block
                // the activity while waiting for the explicitly requested handoff.
                try {
                    Os.mkfifo(pipe.path, 0x180) // 0600
                } catch (_: Exception) {
                    return reply("refused")
                }
                val descriptor = try {
                    Os.open(pipe.path, OsConstants.O_RDWR or OsConstants.O_NONBLOCK or
                        OsConstants.O_NOFOLLOW or OsConstants.O_CLOEXEC, 0)
                } catch (_: Exception) {
                    pipe.delete()
                    return reply("refused")
                }
                nonce = id
                result = "pending"
                asked.set(null)
                active = scope.launch(start = CoroutineStart.UNDISPATCHED) {
                    try {
                        val input = try {
                            readReviewInput(descriptor)
                        } finally {
                            pipe.delete()
                            Os.close(descriptor)
                        }
                        check(unlocked())
                        withTimeout(if (command == "pair-first") 600_000L else 110_000L) {
                            if (command == "login") {
                                check(state == "signed-out")
                                check(input.keys().asSequence().toSet() == setOf("accessToken", "refreshToken"))
                                identity.acceptDevelopmentSession(input.getString("accessToken"), input.getString("refreshToken"))
                                val account = checkNotNull(identity.launchAccount())
                                check(account.current && !account.session.review && unlocked())
                                enter(account)
                                result = "signed-in"
                            } else if (command == "clear-auth") {
                                // A launch, status check or --no-auth must never
                                // sign a user out. Require the explicit FIFO proof.
                                check(state == "signed-in" && input.length() == 1)
                                check(input.getString("signOutPackage") == context.packageName)
                                identity.signOut()
                                check(unlocked() && identity.launchAccount() == null)
                                result = "signed-out"
                            } else if (command == "proof") {
                                check(state == "signed-in")
                                val proof = identity.reviewProof(input)
                                check(unlocked() && state == "signed-in")
                                result = proof
                            } else {
                                check(state == "signed-in")
                                val (account, verdict) = identity.reviewLink(input, command == "pair-first") { asked.set(it) }
                                check(account.current && unlocked())
                                enter(account)
                                result = verdict
                            }
                        }
                    } catch (e: CancellationException) {
                        result = "failed"
                        throw e
                    } catch (_: Exception) {
                        result = "failed"
                    }
                }
                reply("ready")
            }
        }
        val observer = LifecycleEventObserver { _, event ->
            if (event == Lifecycle.Event.ON_PAUSE) active?.cancel()
        }
        lifecycle.addObserver(observer)
        ContextCompat.registerReceiver(
            context, receiver, IntentFilter(action), Manifest.permission.DUMP, null, ContextCompat.RECEIVER_EXPORTED,
        )
        onDispose {
            active?.cancel()
            context.unregisterReceiver(receiver)
            lifecycle.removeObserver(observer)
        }
    }
}
