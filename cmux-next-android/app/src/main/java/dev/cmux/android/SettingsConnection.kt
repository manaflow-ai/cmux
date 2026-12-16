package dev.cmux.android

import androidx.compose.foundation.layout.Box
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.platform.testTag
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.findViewTreeLifecycleOwner
import androidx.lifecycle.repeatOnLifecycle
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive
import kotlinx.coroutines.withContext
import uniffi.cmux_mobile_link_ffi.LinkReport
import java.text.NumberFormat

/** Values are already computed by the same Rust link report used by iOS. No active probe. */
internal data class SettingsLink(
    val mac: String,
    val path: String,
    val candidates: String,
    val rtt: String,
    val echo: String,
    val more: List<Pair<String, String>> = emptyList(),
    val diagnostics: LinkDiagnosticsSample? = null,
) {
    val routeLabel get() = when (path) {
        "direct-lan" -> "Direct LAN"
        "direct-internet" -> "Direct internet"
        "direct-tailnet" -> "Tailnet"
        "turn" -> "TURN relay"
        "turn-tls" -> "TURN over TLS"
        "https-relay" -> "HTTPS relay"
        else -> "No path"
    }
}

internal fun settingsTiming(last: UInt?, median: UInt?): String = when {
    last != null && median != null -> "$last ms (median $median ms)"
    last != null || median != null -> "${last ?: median} ms"
    else -> "Measuring…"
}

private fun settingsAge(ageMs: Long): String = when {
    ageMs < 1_000L -> "just now"
    ageMs < 60_000L -> "${ageMs / 1_000L}s ago"
    else -> "${ageMs / 60_000L}m ago"
}

private fun settingsRate(bytes: ULong): String {
    var amount = bytes.toDouble()
    val units = listOf("B", "KB", "MB", "GB", "TB")
    var unit = 0
    while (amount >= 1024 && unit < units.lastIndex) {
        unit++
        amount /= 1024
    }
    val formatter = NumberFormat.getNumberInstance().apply { maximumFractionDigits = 1 }
    return formatter.format(amount) + " " + units[unit] + "/s"
}

private fun candidateName(raw: String?) = when (raw) {
    "SERVER_REFLEXIVE" -> "srflx"
    "PEER_REFLEXIVE" -> "prflx"
    else -> raw?.lowercase() ?: "?"
}

internal fun LinkReport.display(name: String, diagnostics: LinkDiagnosticsSample? = null): SettingsLink {
    val mode = when (transport.name) {
        "WEB_RTC" -> "WebRTC"
        "TAILNET" -> "Tailnet"
        else -> "Built-in"
    }
    val pair = if (localCandidate == null && remoteCandidate == null) mode else
        "$mode · ${candidateName(localCandidate?.name)} → ${candidateName(remoteCandidate?.name)}"
    val details = buildList<Pair<String, String>> {
        with(proof) {
            if (ackSamples > 0uL) add("Input round trip" to settingsTiming(ackMillis, ackP50Millis))
            if (busyRttSamples > 0uL) add("Round trip under load" to settingsTiming(busyRttMillis, busyRttP50Millis))
            if (movedSamples > 0uL) add("After a network change" to settingsTiming(movedMillis, movedP50Millis))
            if (probes > 0uL) add("Link checks" to "$probes · $probesLate slow · $probesLane on input · $probesFailed failed")
            uploadBusyBytesPerSecond?.let { add("Upload when backed up" to settingsRate(it)) }
            if (peakSendBytesPerSecond > 0uL || peakReceiveBytesPerSecond > 0uL) {
                add("Peak rate" to "${settingsRate(peakSendBytesPerSecond)} up · ${settingsRate(peakReceiveBytesPerSecond)} down")
            }
            val turns = repairTurnOns
            val rebuilt = repairRebuilt
            if (turns != null && rebuilt != null && (turns > 0uL || rebuilt > 0uL)) {
                add("Loss repair" to "Turned on $turns · Rebuilt $rebuilt")
            }
        }
        diagnostics?.receivedAgoMs?.let { add("Last received" to settingsAge(it)) }
        diagnostics?.trafficAgoMs?.let { add("Last traffic" to settingsAge(it)) }
        diagnostics?.bandwidth?.let { window ->
            val moved = settingsRate(window.bytesOut) + " out · " + settingsRate(window.bytesIn) + " in"
            add("Bandwidth" to (window.verdict.replace('_', ' ') + " · " + moved))
        }
    }
    return SettingsLink(
        name, path.name.lowercase().replace('_', '-'), pair, settingsTiming(rttMillis, rttP50Millis),
        if (echoSamples > 0uL) settingsTiming(echoMillis, echoP50Millis) else "No keystrokes yet",
        details, diagnostics,
    )
}

/** Fixed samples from MacLinkReport.demo, exclusively for explicit debug scenes. */
internal fun demoSettingsLinks(scene: String?): List<SettingsLink> {
    val mac = "Aziz’s Mac Studio"
    val lan = SettingsLink(mac, "direct-lan", "Built-in · host → host", settingsTiming(4u, 5u), settingsTiming(9u, 11u),
        listOf("Input round trip" to settingsTiming(6u, 7u), "Link checks" to "12 · 0 slow · 0 on input · 0 failed",
            "Peak rate" to "${settingsRate(4100uL)} up · ${settingsRate(310000uL)} down"))
    val turn = SettingsLink("MacBook Pro", "turn", "Built-in · relay → srflx", settingsTiming(61u, 58u), settingsTiming(72u, 70u),
        listOf("Input round trip" to settingsTiming(66u, 63u), "Round trip under load" to settingsTiming(118u, 110u),
            "After a network change" to settingsTiming(81u, 92u), "Link checks" to "24 · 3 slow · 2 on input · 1 failed",
            "Upload when backed up" to settingsRate(2267000uL),
            "Peak rate" to "${settingsRate(2300000uL)} up · ${settingsRate(9318000uL)} down",
            "Loss repair" to "Turned on 2 · Rebuilt 40"))
    return when (scene) {
        "two" -> listOf(lan, turn)
        "direct-lan" -> listOf(lan)
        "direct-internet" -> listOf(SettingsLink(mac, scene, "Built-in · srflx → srflx", settingsTiming(23u, 25u), settingsTiming(31u, 33u)))
        "direct-tailnet" -> listOf(SettingsLink(mac, scene, "Tailnet · tailnet → tailnet", settingsTiming(12u, 13u), settingsTiming(19u, 21u)))
        "turn" -> listOf(turn)
        "turn-tls" -> listOf(SettingsLink(mac, scene, "Built-in · relay → relay", settingsTiming(88u, 90u), settingsTiming(104u, 101u)))
        "https-relay" -> listOf(SettingsLink(mac, scene, "Built-in", settingsTiming(140u, 136u), settingsTiming(162u, 158u)))
        "none" -> listOf(SettingsLink(mac, scene, "Built-in", "Measuring…", "No keystrokes yet"))
        else -> emptyList()
    }
}

@Composable
internal fun SettingsConnectionStatus(scene: String?) {
    val demo = LocalDemo.current
    val identity = LocalIdentity.current
    val session = LocalLive.current
    val latestDiagnostics by session.telemetry.latestLink.collectAsState()
    val lifecycle = LocalView.current.findViewTreeLifecycleOwner()?.lifecycle
    val reports = if (demo) remember(scene) { demoSettingsLinks(scene) } else {
        var readings by remember(session) { mutableStateOf(emptyList<SettingsLink>()) }
        LaunchedEffect(session, lifecycle, latestDiagnostics) {
            lifecycle?.repeatOnLifecycle(Lifecycle.State.STARTED) {
                while (isActive) {
                    readings = withContext(Dispatchers.IO) {
                        val active = session.status.value
                        session.macs.value.asSequence().filter { active[it.id] == LiveStatus.CONNECTED }
                            .sortedBy { it.name.lowercase() }.take(8).mapNotNull { mac ->
                                identity.linkReport(mac.id)?.display(mac.name,
                                    latestDiagnostics.takeIf { mac.id == session.macId.value })
                            }.toList()
                    }
                    delay(1000)
                }
            }
        }
        readings
    }
    if (reports.isEmpty()) return
    Box(Modifier.testTag("settings.transport.status")) {
        SettingsGroup(stringResource(R.string.ios_settings_mobile_link_section), "A direct path reaches your Mac without a relay. A relay sends each keystroke through a server, which adds delay.") {
            reports.forEach { report ->
                if (reports.size > 1) SettingsItem(report.mac)
                Box(Modifier.testTag("settings.transport.connection.${report.path}")) {
                    SettingsItem(stringResource(R.string.ios_settings_mobile_link_row_path), report.routeLabel)
                }
                SettingsItem(stringResource(R.string.ios_settings_mobile_link_row_roundtrip), report.rtt)
                SettingsItem(stringResource(R.string.ios_settings_mobile_link_row_echo), report.echo)
                SettingsItem(stringResource(R.string.ios_settings_mobile_link_row_candidates), report.candidates)
                report.more.forEach { (title, metric) -> SettingsItem(title, metric) }
            }
        }
    }
}
