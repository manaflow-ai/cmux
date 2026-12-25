package dev.cmux.android

import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.os.SystemClock
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.*
import androidx.compose.ui.platform.LocalContext
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LocalLifecycleOwner
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.collect
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.flow
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch

private fun ConnectivityManager.validated(network: Network): Boolean =
    activeNetwork == network && getNetworkCapabilities(network)
        ?.hasCapability(NetworkCapabilities.NET_CAPABILITY_VALIDATED) == true

@Composable
internal fun ServiceDiagnosticControls() {
    if (LocalDemo.current) return
    val lease = LocalLaunchPrefs.current as? AccountPreferenceLease ?: return
    val session = LocalLive.current
    val recording by session.telemetry.enabled.collectAsState()
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    val phase by lifecycle.currentStateFlow.collectAsState()
    if (!recording || !lease.current || phase != Lifecycle.State.RESUMED) return
    val identity = LocalIdentity.current
    val teamId by session.teamId.collectAsState()
    val team = teamId ?: return
    val macId by session.macId.collectAsState()
    val mac = macId
    val path by LinkTransport.network.collectAsState()
    val network = path ?: return
    val manager = LocalContext.current.getSystemService(ConnectivityManager::class.java) ?: return
    key(session, lease, team, mac, network) {
        val scope = rememberCoroutineScope()
        var checking by remember { mutableStateOf(false) }
        var checks by remember { mutableStateOf<ServiceChecks?>(null) }
        var message by remember { mutableStateOf<String?>(null) }
        var incident by remember { mutableStateOf<ResolvedConnectivityIncident?>(null) }
        var confirm by remember { mutableStateOf<ResolvedConnectivityIncident?>(null) }
        val current = {
            lifecycle.currentStateFlow.value == Lifecycle.State.RESUMED && session.telemetry.enabled.value &&
                session.teamId.value == team && session.macId.value == mac && LinkTransport.network.value == network
        }
        val watch = checks?.serviceReachable != null && mac != null
        // No background reporting or network polling. Watch only after a tap,
        // while this page is visible, using the existing Rust link's status.
        LaunchedEffect(watch) {
            if (!watch || mac == null) return@LaunchedEffect
            var tracker: ConnectivityIncidentWatch? = null
            val clock = flow {
                while (currentCoroutineContext().isActive) {
                    emit(Unit)
                    delay(5_000)
                }
            }
            combine(clock, session.macs, session.status) { _, macs, statuses ->
                val online = macs.any { it.id == mac && it.teamId == team && it.online }
                online to (statuses[mac] ?: LiveStatus.OFFLINE)
            }.collect { (online, status) ->
                if (!current() || !session.ownsFeedMac(team, mac) || !manager.validated(network)) {
                    tracker = null
                    incident = null
                    confirm = null
                } else {
                    val now = SystemClock.elapsedRealtime()
                    val active = tracker ?: ConnectivityIncidentWatch(now).also { tracker = it }
                    active.observe(now, System.currentTimeMillis(), online, status)?.let {
                        incident = it
                        confirm = null
                        message = null
                    }
                }
            }
        }
        SettingsGroup("Service diagnostics", message) {
            SettingsItem("Check mobile service", if (checking) "Working…" else null,
                detail = "Checks whether local diagnostics can record bandwidth. For cmux team accounts, also checks service health and watches the selected Mac while Help is open. Sends no report.",
                onClick = if (checking) null else (start@{
                    if (checking) return@start
                    checking = true
                    message = null
                    scope.launch {
                        try {
                            val result = identity.withServiceDiagnostics(lease, team, current) { runChecks(it) }
                            if (current()) {
                                session.telemetry.setTimelineGrant(result.timelineGranted)
                                checks = result
                            }
                        } catch (_: IdentityError) {
                            session.telemetry.setTimelineGrant(null)
                            checks = null
                            incident = null
                            message = "Couldn’t complete the checks. Try again."
                        } finally {
                            checking = false
                        }
                    }
                }))
            checks?.let { result ->
                result.serviceReachable?.let { SettingsItem("Service health", if (it) "Reachable" else "Unreachable") }
                SettingsItem("Relay at startup", when (result.relayAvailable) {
                    true -> "Available"
                    false -> "Unavailable"
                    null -> "Unknown"
                })
                SettingsItem("Timeline access", when (result.timelineGranted) {
                    true -> "Granted"
                    false -> "Off"
                    null -> "Unknown"
                })
            }
            val resolved = incident
            if (watch && resolved != null) {
                SettingsItem("Review connection report",
                    detail = if (resolved.drops == null) "Mac reconnected after ${resolved.durationMs / 1000} seconds."
                    else "Link stabilized after ${resolved.drops} drops.",
                    onClick = if (checking) null else ({ confirm = resolved }))
            }
        }
        val selected = confirm
        if (selected != null && selected === incident && mac != null && watch) AlertDialog(
            onDismissRequest = { confirm = null },
            title = { Text("Send this connection report?") },
            text = {
                Text("The cmux team may receive a notification with your account email, Mac ID, incident type, timing and drops, app and Android versions, emulator status and network simulation settings. No messages, files, terminal content or logs are included.")
            },
            dismissButton = { TextButton(onClick = { confirm = null }) { Text("Cancel") } },
            confirmButton = {
                TextButton(onClick = {
                    if (checking || selected !== confirm) return@TextButton
                    confirm = null
                    checking = true
                    scope.launch {
                        try {
                            val notified = identity.withServiceDiagnostics(lease, team, {
                                current() && session.linkedForFeed(team, mac) && manager.validated(network) &&
                                    session.status.value[mac] == LiveStatus.CONNECTED && selected === incident
                            }) {
                                report(true, selected, mac, DiagnosticBuild.current(lease))
                            }
                            incident = null
                            message = if (notified) "Report accepted." else "Report accepted without a new notification."
                        } catch (_: IdentityError) {
                            message = "Couldn’t confirm delivery. Check the connection before retrying."
                        } finally {
                            checking = false
                        }
                    }
                }) { Text("Send report") }
            },
        )
    }
}
