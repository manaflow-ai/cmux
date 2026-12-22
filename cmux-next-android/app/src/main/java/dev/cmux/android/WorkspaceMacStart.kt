package dev.cmux.android

import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.AccountCircle
import androidx.compose.material.icons.filled.Bedtime
import androidx.compose.material.icons.filled.ErrorOutline
import androidx.compose.material.icons.filled.PhoneDisabled
import androidx.compose.material.icons.filled.PowerSettingsNew
import androidx.compose.material.icons.filled.WebAssetOff
import androidx.compose.runtime.mutableStateMapOf
import androidx.compose.ui.graphics.vector.ImageVector
import kotlin.math.roundToLong
import kotlin.random.Random
import kotlinx.coroutines.delay

internal data class WorkspaceMacMessage(
    val title: String,
    val text: String,
    val detail: String,
    private val reason: String?,
) {
    val icon: ImageVector get() = when (reason) {
        "quit" -> Icons.Default.WebAssetOff
        "connections_off" -> Icons.Default.PhoneDisabled
        "signed_out" -> Icons.Default.AccountCircle
        "standby" -> Icons.Default.PowerSettingsNew
        "failure" -> Icons.Default.ErrorOutline
        else -> Icons.Default.Bedtime
    }
}

/** Only an explicit sleep reason warrants saying the Mac is asleep. */
internal fun workspaceMacReason(name: String, reason: String?): WorkspaceMacMessage = when (reason) {
    "quit" -> WorkspaceMacMessage(
        "cmux isn't open on $name", "Open cmux on $name to use it from here.", "cmux isn't open", reason,
    )
    "sleep" -> WorkspaceMacMessage("$name is asleep", "Wake it to use it.", "Asleep", reason)
    "connections_off" -> WorkspaceMacMessage(
        "iPhone connections are off on $name",
        "Turn on Settings > Mobile > Allow iPhone Connections on $name.",
        "iPhone connections off", reason,
    )
    "signed_out" -> WorkspaceMacMessage(
        "$name is signed out of cmux", "Sign in on $name.", "Signed out", reason,
    )
    else -> WorkspaceMacMessage("$name is offline", "Open cmux on it to see its workspaces.", "Offline", null)
}

internal enum class MacWakeFailure(val retryable: Boolean = false) {
    NOT_PAIRED, APP_MISSING, LAUNCH_FAILED, RATE_LIMITED(true), REFUSED, UNAVAILABLE, UNREACHABLE(true), TIMED_OUT(true);

    fun explanation(name: String): String = when (this) {
        NOT_PAIRED -> "$name doesn't allow this phone to start cmux. Open cmux on the Mac and pair again."
        APP_MISSING -> "cmux isn't installed where it was on $name."
        LAUNCH_FAILED -> "$name couldn't open cmux. Open it on the Mac."
        RATE_LIMITED -> "$name was asked to start cmux too often. Wait a minute before you start it again."
        REFUSED -> "$name refused the request. Open cmux on the Mac."
        UNAVAILABLE -> "$name can't be reached. It may be asleep or off."
        UNREACHABLE -> "The request didn't get through. Check your connection."
        TIMED_OUT -> "It may still be starting. If it doesn't open, open cmux on the Mac."
    }
}

internal sealed interface MacWakePhase {
    data object Available : MacWakePhase
    data object Starting : MacWakePhase
    data class Failed(val failure: MacWakeFailure) : MacWakePhase

    val canStart: Boolean get() = this == Available || this is Failed && failure.retryable

    fun message(name: String): WorkspaceMacMessage = when (this) {
        Available -> WorkspaceMacMessage(
            "cmux isn't open on $name", "Start it from here. It opens in the background on your Mac.", "", "standby",
        )
        Starting -> WorkspaceMacMessage("Starting cmux on $name…", "This can take a few seconds.", "", "standby")
        is Failed -> WorkspaceMacMessage("cmux didn't start on $name", failure.explanation(name), "", "failure")
    }
}

/** A team owns this state. A late response cannot replace a fresh listing or a subsequent attempt. */
internal class WorkspaceMacStarts {
    private val standby = mutableStateMapOf<String, Boolean>()
    private val attempts = mutableStateMapOf<String, MacWakePhase>()
    private val current = mutableMapOf<String, Any>()

    fun listed(macs: List<IdentityMac>) {
        val remaining = macs.mapTo(mutableSetOf()) { it.id }
        for (id in standby.keys.toList()) if (id !in remaining) {
            standby.remove(id)
            attempts.remove(id)
            current.remove(id)
        }
        for (mac in macs) {
            val previouslyAvailable = standby[mac.id] == true
            standby[mac.id] = !mac.online && mac.standby
            val unavailable = attempts[mac.id] == MacWakePhase.Failed(MacWakeFailure.UNAVAILABLE)
            if (mac.online || unavailable && mac.standby && !previouslyAvailable) {
                current.remove(mac.id)
                attempts.remove(mac.id)
            }
        }
    }

    fun phase(id: String): MacWakePhase? =
        attempts[id] ?: MacWakePhase.Available.takeIf { standby[id] == true }

    suspend fun start(
        id: String,
        send: suspend () -> MacWakeFailure?,
        pause: suspend (Long) -> Unit = { delay(it) },
        jitter: () -> Double = { Random.nextDouble(.5, 1.5) },
    ) {
        if (phase(id)?.canStart != true) return
        val request = Any()
        current[id] = request
        attempts[id] = MacWakePhase.Starting
        try {
            var attempt = 0
            while (current[id] === request) {
                val failure = send()
                if (current[id] !== request) return
                if (failure == null) {
                    // Acknowledgement by the helper does not itself mean cmux is online.
                    pause(90_000)
                    if (current[id] === request) attempts[id] = MacWakePhase.Failed(MacWakeFailure.TIMED_OUT)
                    return
                }
                // Only transport failures get automatic retries. Re-sign every send.
                if (failure == MacWakeFailure.UNREACHABLE && attempt < 2) {
                    val base = if (attempt++ == 0) 1000 else 3000
                    pause((base * jitter().coerceIn(.5, 1.5)).roundToLong())
                    continue
                }
                if (failure == MacWakeFailure.UNAVAILABLE) standby[id] = false
                attempts[id] = MacWakePhase.Failed(failure)
                return
            }
        } finally {
            if (current[id] === request) {
                current.remove(id)
                if (attempts[id] == MacWakePhase.Starting) attempts.remove(id)
            }
        }
    }
}

internal fun workspaceStartingCaption(
    name: String, step: String?, elapsedMs: Long,
): String? = when {
    elapsedMs < WORKSPACE_UPDATE_DELAY -> null
    step == "restoring" -> "Restoring workspaces on $name…"
    step == "starting" -> "Starting cmux on $name…"
    else -> null
}

internal data class MacOfflineNote(
    val message: WorkspaceMacMessage,
    val aboveRows: Boolean,
    val target: WsMac?,
    val phase: MacWakePhase?,
)

/** One page owns one offline notice. Any kept rows follow it, with the retry banner above it. */
internal fun workspaceOfflineNote(
    macs: List<WsMac>,
    keptRows: Boolean,
    preferred: String?,
    phase: (String) -> MacWakePhase?,
): MacOfflineNote? {
    if (macs.isEmpty() || macs.any { it.online }) return null
    val candidates = macs.filter { phase(it.id) != null }
    val target = candidates.firstOrNull { it.id == preferred } ?: candidates.firstOrNull()
    val progress = target?.let { phase(it.id) }
    val only = macs.singleOrNull()
    val action = if (keptRows) "open" else "see"
    val message = when {
        progress != null && target != null && (!keptRows || progress != MacWakePhase.Available) ->
            progress.message(target.name)
        only?.offlineReason != null -> workspaceMacReason(only.name, only.offlineReason)
        else -> WorkspaceMacMessage(
            "Your Macs are offline",
            "Open cmux on a Mac and make sure it's awake and online to $action its workspaces.",
            "Offline", null,
        )
    }
    return MacOfflineNote(message, keptRows, target, progress)
}

internal fun workspaceMacSeen(seen: String?, now: Long): String? {
    val timestamp = seen?.let { runCatching { java.time.Instant.parse(it).toEpochMilli() }.getOrNull() }
        ?: return null
    val minutes = ((now - timestamp).coerceAtLeast(0L) / 60_000)
    return when {
        minutes < 1 -> "Last seen just now"
        minutes < 60 -> "Last seen ${minutes}m ago"
        minutes < 1440 -> "Last seen ${minutes / 60}h ago"
        minutes < 10080 -> "Last seen ${minutes / 1440}d ago"
        else -> "Last seen " + java.text.DateFormat.getDateInstance(java.text.DateFormat.SHORT)
            .format(java.util.Date(timestamp))
    }
}

internal fun workspaceMacPresence(name: String, reason: String?, seen: String?, now: Long): String {
    val last = workspaceMacSeen(seen, now)
    val detail = workspaceMacReason(name, reason).detail
    return when {
        last == null -> detail
        detail == "Offline" -> last
        else -> "$detail · $last"
    }
}
