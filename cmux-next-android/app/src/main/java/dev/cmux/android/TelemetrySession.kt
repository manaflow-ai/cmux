package dev.cmux.android

import android.content.SharedPreferences
import android.os.PowerManager
import android.os.Process
import android.os.SystemClock
import androidx.compose.runtime.*
import androidx.compose.ui.platform.LocalClipboardManager
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.AnnotatedString
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.repeatOnLifecycle
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.*
import kotlinx.coroutines.launch
import java.util.concurrent.atomic.AtomicReference

private const val consentKey = "diagnostics.local"
private const val runKey = "diagnostics.processStart"
private const val visibleKey = "diagnostics.visible"

@Composable
internal fun TelemetryControls() {
    val recorder = LocalLive.current.telemetry
    val enabled by recorder.enabled.collectAsState()
    val count by recorder.count.collectAsState()
    val clipboard = LocalClipboardManager.current
    var copied by remember(enabled) { mutableStateOf(false) }
    SettingsGroup("Local activity", "Keeps up to 256 records in memory. Turning this off clears them. Nothing uploads automatically.") {
        SettingsToggle("Record diagnostics", consentKey,
            detail = "Connection changes, resource use and time spent in features. Excludes account details and content.")
        if (enabled) {
            SettingsItem("Records", count.toString())
            if (count > 0) SettingsItem("Copy latest record", if (copied) "Copied" else null) {
                recorder.snapshot().lastOrNull()?.let {
                    clipboard.setText(AnnotatedString(it.json()))
                    copied = true
                }
            }
        }
    }
}

internal fun telemetryFeature(route: String): String? = when (route.substringBefore(':')) {
    "chief-call", "voice" -> "voice"
    "chief", "agent", "terminal-chat" -> "chat"
    "terminal" -> "terminal"
    "browser", "stream-browser" -> "browser"
    "screen-sharing", "simulator" -> "gui"
    "files", "folder" -> "files"
    else -> null
}

/** Only the fixed feature word reaches the recorder. A nested tab takes precedence. */
@Composable
internal fun TelemetryUsage(route: String) {
    if (LocalDemo.current) return
    val recorder = LocalLive.current.telemetry
    val enabled by recorder.enabled.collectAsState()
    if (!enabled) return
    val feature = telemetryFeature(route) ?: return
    DisposableEffect(recorder, feature) {
        val token = Any()
        recorder.features.update { it + (token to feature) }
        onDispose { recorder.features.update { it - token } }
    }
}

private fun linkDiagnosticsRecords(sample: LinkDiagnosticsSample, atMs: Long): List<TelemetryRecord> {
    val proof = sample.proof
    val records = mutableListOf<TelemetryRecord>()
    fun histogram(op: String, values: List<UInt>, timeouts: ULong) {
        if (values.isEmpty() && timeouts == 0uL) return
        val fields = mutableMapOf<String, TelemetryValue>(
            "surface" to TelemetryValue.Code("link_rtt"),
            "op" to TelemetryValue.Code(op),
        )
        if (values.isNotEmpty()) {
            fields["latency_ms"] = TelemetryValue.Histogram(values.map { it.toDouble() })
            fields["count"] = TelemetryValue.Number(values.size.toDouble())
        }
        if (timeouts > 0uL) fields["timeout_count"] = TelemetryValue.Number(timeouts.toDouble())
        records += TelemetryRecord("latency_window", atMs, fields)
    }
    histogram("busy", proof.busyRttMillis, proof.busyGivenUp)
    histogram("path_change", proof.movedMillis, proof.movedGivenUp)
    val quality = linkedMapOf<String, TelemetryValue>(
        "surface" to TelemetryValue.Code("link_quality"),
        "op" to TelemetryValue.Code("link"),
    )
    fun count(key: String, value: ULong) {
        if (value > 0uL) quality[key] = TelemetryValue.Number(value.toDouble())
    }
    count("probe_count", proof.probes)
    count("probe_late_count", proof.probesLate)
    count("probe_lane_count", proof.probesLane)
    count("repair_on_count", proof.repairTurnOns)
    count("repair_rebuilt_count", proof.repairRebuilt)
    count("held_ms", proof.heldMillis)
    count("held_bytes", proof.heldBytes)
    count("peak_up_bytes", proof.peakSendBytes)
    count("peak_down_bytes", proof.peakReceiveBytes)
    if (proof.closed) quality["drop_count"] = TelemetryValue.Number(1.0)
    if (proof.closedBusy) quality["drop_busy_count"] = TelemetryValue.Number(1.0)
    if (proof.closedAfterProbe) quality["drop_probe_count"] = TelemetryValue.Number(1.0)
    if (quality.size > 2) records += TelemetryRecord("latency_window", atMs, quality)
    return records
}

internal class TelemetryUsageWindow(private var start: Long) {
    private var last = start
    private var current: String? = null
    private val durations = mutableMapOf<String, Long>()
    private val sessions = mutableMapOf<String, Int>()

    fun change(now: Long, feature: String?) {
        current?.let { durations[it] = (durations[it] ?: 0L) + (now - last).coerceAtLeast(0L) }
        if (feature != null && feature != current) sessions[feature] = (sessions[feature] ?: 0) + 1
        last = now
        current = feature
    }

    fun flush(now: Long, at: Long): TelemetryRecord {
        change(now, current)
        val duration = (now - start).coerceAtLeast(0L)
        val fields = mutableMapOf<String, TelemetryValue>("foreground_s" to TelemetryValue.Number(duration / 1000.0))
        durations.forEach { (key, value) -> fields[key + "_s"] = TelemetryValue.Number(value / 1000.0) }
        sessions.forEach { (key, value) -> fields[key + "_sessions"] = TelemetryValue.Number(value.toDouble()) }
        durations.clear()
        sessions.clear()
        start = now
        return TelemetryRecord("usage_window", at, fields, duration)
    }
}

@Composable
internal fun TelemetrySession(session: LiveSession, lifecycle: Lifecycle) {
    val prefs = LocalPrefs.current
    val recorder = session.telemetry
    val context = LocalContext.current.applicationContext
    DisposableEffect(recorder, prefs) {
        fun refresh() {
            val enabled = prefs.getBoolean(consentKey, false)
            recorder.setEnabled(enabled)
            if (!enabled && prefs.contains(runKey)) prefs.edit().remove(runKey).remove(visibleKey).apply()
        }
        val listener = SharedPreferences.OnSharedPreferenceChangeListener { _, key ->
            if (key == null || key == consentKey) refresh()
        }
        prefs.registerOnSharedPreferenceChangeListener(listener)
        refresh()
        onDispose {
            prefs.unregisterOnSharedPreferenceChangeListener(listener)
            recorder.setEnabled(false)
        }
    }
    LaunchedEffect(session, prefs, lifecycle) {
        recorder.enabled.collectLatest { enabled ->
            if (!enabled) return@collectLatest
            val power = context.getSystemService(PowerManager::class.java)
            val disk = TelemetryResourceProbe(BuildConfig.DEBUG) { context.dataDir.usableSpace }
            val processStart = Process.getStartElapsedRealtime()
            val previous = prefs.getLong(runKey, -1)
            if (previous != -1L && previous != processStart) {
                recorder.submit(TelemetryRecord("app_exit", System.currentTimeMillis(), mapOf(
                    "source" to TelemetryValue.Code("sentinel"),
                    "reason" to TelemetryValue.Code("unknown_unclean"),
                    "was_foreground" to TelemetryValue.Flag(prefs.getBoolean(visibleKey, false)),
                )))
            }
            lifecycle.repeatOnLifecycle(Lifecycle.State.STARTED) {
                val start = SystemClock.elapsedRealtime()
                prefs.edit().putLong(runKey, processStart).putBoolean(visibleKey, true).apply()
                val usage = TelemetryUsageWindow(start)
                var resources = TelemetryResourceWindow(start)
                var windowStart = start
                var connection: TelemetryConnection? = null
                var linkDiagnostics: LinkDiagnosticsSession? = null
                var diagnosticsMac: String? = null
                // Samples can arrive from Rust callback threads after a selected-Mac switch.
                // A generation fence keeps those late callbacks from repopulating this window.
                val diagnosticsGeneration = AtomicReference<Any?>(null)
                // A retiring token admits only the synchronous final sample. It is cleared
                // immediately after retirement, so a callback already queued on a Rust thread
                // cannot leak into the next selected-Mac generation.
                val retiringDiagnosticsGeneration = AtomicReference<Any?>(null)
                var freeBytes = disk.sample(this, start)
                resources.sample(power)
                launch {
                    recorder.features.map { it.values.lastOrNull() }.distinctUntilChanged().collect {
                        usage.change(SystemClock.elapsedRealtime(), it)
                    }
                }
                launch {
                    session.loading.first { !it }
                    val launchMs = (SystemClock.elapsedRealtime() - start).coerceIn(0, 600_000)
                    recorder.submit(TelemetryRecord("launch", System.currentTimeMillis(), mapOf(
                        "population" to TelemetryValue.Code("foreground"),
                        "launch_ms" to TelemetryValue.Number(launchMs.toDouble()),
                        "reached_usable" to TelemetryValue.Flag(session.error.value == null),
                        "signed_in" to TelemetryValue.Flag(true),
                    )))
                }
                launch {
                    // The existing reader resets the Rust window when a grant
                    // goes away. It never opens a second link or network probe.
                    recorder.timelineOn.drop(1).collect { linkDiagnostics?.heartbeat() }
                }
                launch {
                    val ownerScope = this
                    try {
                        combine(session.macId, session.status) { id, status ->
                            id?.takeIf { status[it] == LiveStatus.CONNECTED }
                        }.distinctUntilChanged().collect { id ->
                            if (id == diagnosticsMac && linkDiagnostics?.isRetired == false) return@collect
                            val previousGeneration = diagnosticsGeneration.get()
                            retiringDiagnosticsGeneration.set(previousGeneration)
                            diagnosticsGeneration.compareAndSet(previousGeneration, null)
                            linkDiagnostics?.retire(flush = true)
                            retiringDiagnosticsGeneration.compareAndSet(previousGeneration, null)
                            linkDiagnostics = null
                            diagnosticsMac = id
                            recorder.latestLink.value = null
                            if (id != null) {
                                val generation = Any()
                                diagnosticsGeneration.set(generation)
                                linkDiagnostics = session.startLinkDiagnostics(
                                    id, ownerScope, { recorder.enabled.value && recorder.timelineOn.value },
                                    onSample = { sample ->
                                        val current = diagnosticsGeneration.get()
                                        val retiring = retiringDiagnosticsGeneration.get()
                                        if ((current === generation || retiring === generation) && recorder.enabled.value) {
                                            recorder.publishLinkSample(sample)
                                            linkDiagnosticsRecords(sample, System.currentTimeMillis())
                                                .forEach(recorder::submit)
                                        }
                                    },
                                )
                                linkDiagnostics?.heartbeat()
                            }
                        }
                    } finally {
                        val previousGeneration = diagnosticsGeneration.get()
                        retiringDiagnosticsGeneration.set(previousGeneration)
                        diagnosticsGeneration.compareAndSet(previousGeneration, null)
                        linkDiagnostics?.retire(flush = true)
                        retiringDiagnosticsGeneration.compareAndSet(previousGeneration, null)
                        linkDiagnostics = null
                        diagnosticsMac = null
                        recorder.latestLink.value = null
                    }
                }
                launch {
                    var selected: String? = null
                    var lastStatus: LiveStatus? = null
                    combine(session.macId, session.status, session.macs, LinkTransport.network) { id, status, macs, network ->
                        val online = macs.firstOrNull { it.id == id }?.online == true
                        val state = id?.let { status[it] } ?: LiveStatus.OFFLINE
                        val now = SystemClock.elapsedRealtime()
                        val at = System.currentTimeMillis()
                        if (id != selected) {
                            connection?.flush(now, at)?.forEach { recorder.submit(it) }
                            connection = id?.let { TelemetryConnection(now) }
                            selected = id
                            lastStatus = null
                        }
                        connection?.update(now, state, network != null, online)
                        if (id != null && state != lastStatus) {
                            val outcome = when (state) {
                                LiveStatus.FAILED -> "failure"
                                LiveStatus.CONNECTED -> "success"
                                else -> "info"
                            }
                            LinkEventTelemetry.record(LinkEventInput(at, "link", "state_changed", outcome,
                                fields = mapOf("state" to LinkEventField.Code(state.name.lowercase()))))
                                ?.let { recorder.submit(it) }
                            lastStatus = state
                        }
                    }.collect()
                }
                fun flush(now: Long) {
                    val at = System.currentTimeMillis()
                    if (now > windowStart) recorder.submit(usage.flush(now, at))
                    connection?.flush(now, at)?.forEach { recorder.submit(it) }
                    resources.record(now, at, freeBytes)?.let { recorder.submit(it) }
                }
                try {
                    while (true) {
                        delay(30_000)
                        val now = SystemClock.elapsedRealtime()
                        freeBytes = disk.sample(this, now)
                        resources.sample(power)
                        linkDiagnostics?.heartbeat()
                        if (now - windowStart >= 300_000) {
                            flush(now)
                            windowStart = now
                            resources = TelemetryResourceWindow(now)
                        }
                    }
                } finally {
                    if (recorder.enabled.value) {
                        prefs.edit().putBoolean(visibleKey, false).apply()
                        resources.sample(power)
                        flush(SystemClock.elapsedRealtime())
                    }
                }
            }
        }
    }
}
