package dev.cmux.android

import java.io.File
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

/** Resource sampling stays off the main thread like SystemResourceProbe.swift. It only returns
 * aggregate capacity and never reads filenames, paths below the supplied root, or file contents. */
internal object TelemetryResourceProbe {
    suspend fun freeBytes(root: File = File("/"), sampled: (Long) -> Unit = {}): Long =
        withContext(Dispatchers.IO) {
            val bytes = root.usableSpace.coerceAtLeast(0L)
            sampled(bytes)
            bytes
        }
}
