package dev.cmux.android

import java.io.File
import java.io.IOException
import java.nio.file.Files
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeout
import org.json.JSONObject

internal class FeedArtifactReader(
    val receive: suspend () -> ByteArray?,
    val close: suspend () -> Unit,
)

internal class FeedStorageFull : IOException()

private const val LARGEST_RETAINED_PREVIEW = 128L shl 20

private data class PreviewHeader(val size: Long, val tag: String?) {
    fun cached(directory: File): File? = tag?.takeIf { it.isNotBlank() && size <= LARGEST_RETAINED_PREVIEW }
        ?.let { File(directory, feedArtifactOwnerKey(it, size.toString())) }
}

/** A timeout applies to each frame, never to the total time to open a large attachment. */
private suspend fun FeedArtifactReader.header(): PreviewHeader {
    val frame = withTimeout(30_000L) { receive() } ?: throw IOException()
    require(frame.size in 1..1024)
    val metadata = JSONObject(frame.decodeToString(throwOnInvalidSequence = true))
    val size = metadata.get("size")
    require(size is Number)
    val bytes = size.toString().toLongOrNull()
    require(bytes != null && bytes >= 0)
    return PreviewHeader(bytes, metadata.opt("tag") as? String)
}

private suspend fun FeedArtifactReader.finish() {
    withContext(NonCancellable) {
        try { close() } catch (_: IOException) { /* Preserve the original result. */ }
    }
}

/** A hard link keeps an open viewer independent of later eviction. The app grants
 * read-only access to the temporary name. Volumes without link support just stream. */
private fun File.reuseAs(target: File): Boolean = try {
    Files.createLink(target.toPath(), toPath())
    setLastModified(System.currentTimeMillis())
    true
} catch (_: IOException) {
    false
} catch (_: UnsupportedOperationException) {
    false
}

/** As in LinkFileArtifactSource, ask the Mac for its current tag before serving a
 * kept copy. Never show cached bytes while offline or across different owners. */
internal suspend fun downloadFeedArtifact(
    root: File,
    target: File,
    owner: String,
    mac: String,
    path: String,
    open: suspend (JSONObject) -> FeedArtifactReader,
): Long {
    require(owner.isNotBlank() && mac.isNotBlank() && path.startsWith('/') && !target.exists())
    val scope = feedArtifactOwnerKey(owner, mac)
    val directory = File(root, feedArtifactOwnerKey(scope, "preview:$path"))
    if (directory.list()?.isNotEmpty() == true) {
        val current = try {
            val probe = open(JSONObject().put("path", path).put("length", "0"))
            try { probe.header() } finally { probe.finish() }
        } catch (_: Exception) {
            currentCoroutineContext().ensureActive()
            null
        }
        currentCoroutineContext().ensureActive()
        val kept = current?.cached(directory)
        if (current != null && kept != null && kept.isFile && kept.length() == current.size && kept.reuseAs(target)) {
            return current.size
        }
    }

    val channel = open(JSONObject().put("path", path))
    try {
        val header = channel.header()
        var remaining = header.size
        if (!feedArtifactFits(root.usableSpace, remaining)) throw FeedStorageFull()
        target.outputStream().use { output ->
            while (true) {
                val bytes = withTimeout(30_000L) { channel.receive() } ?: break
                require(bytes.isNotEmpty() && bytes.size.toLong() <= remaining)
                if (!feedArtifactFits(root.usableSpace, remaining)) throw FeedStorageFull()
                output.write(bytes)
                remaining -= bytes.size
            }
        }
        require(remaining == 0L)
        currentCoroutineContext().ensureActive()
        val keep = header.cached(directory)
        if (keep != null && (directory.isDirectory || directory.mkdirs())) {
            if (keep.isFile && keep.length() != header.size) keep.delete()
            if (target.reuseAs(keep)) {
                directory.listFiles().orEmpty().filter { it != keep }.forEach { it.delete() }
                trimFeedArtifactCache(root)
            }
        }
        return header.size
    } catch (failure: Exception) {
        target.delete()
        throw failure
    } finally {
        channel.finish()
    }
}
