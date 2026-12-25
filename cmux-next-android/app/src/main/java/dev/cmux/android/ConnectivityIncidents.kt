package dev.cmux.android

import android.os.Build
import java.time.Instant
import java.util.UUID
import org.json.JSONArray
import org.json.JSONObject

internal class DiagnosticBuild(
    val version: String,
    val build: Int,
    val api: Int,
    val debug: Boolean,
    val emulator: Boolean,
    val relayOnly: Boolean,
    val blockUdp: Boolean,
) {
    companion object {
        fun current(lease: AccountPreferenceLease) = DiagnosticBuild(
            BuildConfig.VERSION_NAME, BuildConfig.VERSION_CODE, Build.VERSION.SDK_INT, BuildConfig.DEBUG,
            Build.HARDWARE in setOf("goldfish", "ranchu", "cuttlefish") ||
                Build.PRODUCT.startsWith("sdk") || Build.PRODUCT.startsWith("aosp_cf"),
            DeveloperBackend.relayOnly || lease.getBoolean("relayOnly", false),
            lease.getBoolean("blockUDP", false),
        )
    }
}

/** Only a completed incident can be shared. The random id is stable across
 * user-initiated retries. Never include raw errors, names, paths or logs. */
internal class ResolvedConnectivityIncident(
    val observedAt: Long, val durationMs: Long, val drops: Int? = null,
) {
    private val id = UUID.randomUUID().toString()
    val kind = if (drops == null) "mac_unreachable" else "link_unstable"

    fun body(mac: String, app: DiagnosticBuild): JSONObject {
        if (!mac.matches(Regex("[A-Za-z0-9_-]{1,64}")) ||
            durationMs < 30_000L || (drops != null && (drops < 3 || durationMs < 600_000L))
        ) throw IdentityError("This report is unavailable.")
        val simulations = JSONArray().apply {
            if (app.relayOnly) put("relay_only")
            if (app.blockUdp) put("block_udp")
        }
        return JSONObject()
            .put("id", id).put("kind", kind).put("state", "resolved")
            .put("startedAt", Instant.ofEpochMilli(observedAt - durationMs).toString())
            .put("observedAt", Instant.ofEpochMilli(observedAt).toString())
            .put("durationMs", durationMs)
            .put("mac", JSONObject().put("id", mac))
            .put("app", JSONObject().put("version", app.version).put("build", app.build.toString())
                .put("config", if (app.debug) "Debug" else "Production").put("simulator", app.emulator))
            .put("device", JSONObject().put("model", "Android").put("os", "API ${app.api}"))
            .also {
                if (drops != null) it.put("drops", drops)
                if (simulations.length() > 0) it.put("simulations", simulations)
            }
    }
}

/** Foreground, one approved Mac, one validated network. Reset this watcher on
 * consent, account, target, lifecycle or path changes. Use elapsed time for
 * thresholds, and wall time only to date the completed report. */
internal class ConnectivityIncidentWatch(private val started: Long) {
    private var connected = false
    private var down: Long? = null
    private var pendingDrop: Long? = null
    private var offline: Long? = null
    private val recent = ArrayDeque<Long>()
    private var unstable: Long? = null
    private var lastDrop = 0L
    private var lastUnstable: Long? = null
    private var count = 0

    fun observe(now: Long, wall: Long, online: Boolean, state: LiveStatus): ResolvedConnectivityIncident? {
        val away = offline
        if (away != null && now - away >= 60_000) {
            recent.clear()
            unstable = null
        }
        if (!online || state == LiveStatus.OFFLINE) {
            if (offline == null) offline = now
            connected = false
            pendingDrop = null
            down = null
            return null
        }
        offline = null
        if (state != LiveStatus.CONNECTED) {
            if (down == null) down = now
            if (connected && now - started >= 10_000) pendingDrop = now
            connected = false
            return null
        }
        connected = true
        val since = down
        val drop = pendingDrop
        pendingDrop = null
        down = null
        if (since != null && now - since >= 30_000) {
            recent.clear()
            unstable = null
            return ResolvedConnectivityIncident(wall, now - since)
        }
        if (drop != null && now - drop <= 20_000) {
            while (recent.isNotEmpty() && now - recent.first() > 300_000) recent.removeFirst()
            recent.addLast(drop)
            lastDrop = drop
            if (recent.size >= 3 && unstable == null && lastUnstable?.let { now - it < 1_800_000 } != true) {
                unstable = recent.first()
                lastUnstable = now
                count = recent.size
            }
        }
        val first = unstable ?: return null
        if (now - lastDrop < 600_000) return null
        unstable = null
        recent.clear()
        return ResolvedConnectivityIncident(wall, now - first, count)
    }
}
