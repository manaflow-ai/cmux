package dev.cmux.android

import android.os.Build
import android.os.Debug
import android.os.PowerManager
import android.os.Process
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlin.math.round

/** Main-confined state. The sample returns immediately, including on the first read.
 * The owner cancels the scope on opt-out. Only a later sample sees the capacity. */
internal class TelemetryResourceProbe(
    private val includesDiskSpace: Boolean,
    private val readBytes: () -> Long,
) {
    private var lastRead: Long? = null
    private var freeBytes: Long? = null
    var diskRead: Job? = null
        private set

    fun sample(scope: CoroutineScope, nowMs: Long): Long? {
        if (!includesDiskSpace) return null
        val cached = freeBytes
        val previous = lastRead
        if (previous == null || nowMs - previous >= 300_000L) {
            lastRead = nowMs
            diskRead = scope.launch {
                val next = withContext(Dispatchers.IO) {
                    try {
                        readBytes().takeIf { it >= 0 }
                    } catch (_: SecurityException) {
                        null
                    }
                }
                if (lastRead == nowMs) freeBytes = next
            }
        }
        return cached
    }
}

internal class TelemetryResourceWindow(private val startMs: Long) {
    private val startCpuMs = Process.getElapsedCpuTime()
    private val footprints = mutableListOf<Double>()
    private var lowPower = false
    private var thermal: Int? = null
    private var headroom = Long.MAX_VALUE

    fun sample(power: PowerManager?) {
        val runtime = Runtime.getRuntime()
        val used = runtime.totalMemory() - runtime.freeMemory()
        footprints += (used + Debug.getNativeHeapAllocatedSize()) / 1_048_576.0
        headroom = minOf(headroom, runtime.maxMemory() - used)
        lowPower = lowPower || power?.isPowerSaveMode == true
        if (Build.VERSION.SDK_INT >= 29 && power != null) {
            thermal = maxOf(thermal ?: 0, power.currentThermalStatus)
        }
    }

    fun record(nowMs: Long, atMs: Long, freeBytes: Long?): TelemetryRecord? {
        val duration = (nowMs - startMs).coerceAtMost(86_400_000L)
        if (duration < 10_000 || footprints.isEmpty()) return null
        footprints.sort()
        val cpu = (Process.getElapsedCpuTime() - startCpuMs).coerceAtLeast(0L)
        val fields = mutableMapOf<String, TelemetryValue>(
            "foreground_ms" to TelemetryValue.Number(duration.toDouble()),
            "footprint_mb_max" to TelemetryValue.Number(footprints.last()),
            "footprint_mb_p50" to TelemetryValue.Number(footprints[(footprints.size - 1) / 2]),
            "avail_mb_min" to TelemetryValue.Number(headroom.coerceAtLeast(0) / 1_048_576.0),
            "low_power" to TelemetryValue.Flag(lowPower),
            "cpu_pct_avg" to TelemetryValue.Number(minOf(1_000.0, 100.0 * cpu / duration)),
        )
        if (freeBytes != null) fields["disk_free_mb"] = TelemetryValue.Number(round(freeBytes / 1_048_576.0))
        thermal?.let {
            fields["thermal_worst"] = TelemetryValue.Code(when (it) {
                0 -> "nominal"
                1 -> "fair"
                2, 3 -> "serious"
                else -> "critical"
            })
        }
        return TelemetryRecord("resource_window", atMs, fields, duration)
    }
}
