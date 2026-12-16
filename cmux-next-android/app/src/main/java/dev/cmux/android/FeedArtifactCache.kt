package dev.cmux.android

import android.content.Context
import androidx.compose.runtime.*
import androidx.compose.ui.platform.LocalContext
import androidx.core.content.FileProvider
import java.io.File
import java.io.IOException
import java.io.InputStream
import java.security.MessageDigest
import java.util.UUID
import java.util.concurrent.atomic.AtomicBoolean
import java.util.WeakHashMap
import kotlinx.coroutines.*

/** Never restore a path from an external launch, a stale route or a different session. */
private val references = WeakHashMap<LiveSession, List<FeedArtifact>>()

@Composable
internal fun rememberFeedArtifactBrowser(
    open: (String) -> Unit,
    surface: FeedArtifactSurface = FeedArtifactSurface.Agent,
): (String, String?) -> Unit {
    val live = LocalLive.current
    val demo = LocalDemo.current
    val scope = rememberCoroutineScope()
    return { text, cwd ->
        val id = if (demo) "demo-mac" else live.macId.value
        scope.launch {
            val found = if (id == null) emptyList() else withContext(Dispatchers.Default) {
                feedArtifactReferences(text, cwd, id)
            }
            // A late read from a previous Mac must never replace the selected Mac's rows.
            if (!demo && id != live.macId.value) return@launch
            references[live] = found
            open("artifacts")
        }
    }
}

internal fun LiveSession.feedArtifacts(macOverride: String? = null): List<FeedArtifact> =
    references[this].orEmpty().filter { it.macId != null && it.macId == (macOverride ?: macId.value) }

private const val RESERVE = 64L shl 20
internal const val FEED_ARTIFACT_CACHE_BYTES = 512L shl 20

internal fun feedArtifactFits(free: Long, remaining: Long) = remaining >= 0 && free >= RESERVE && remaining <= free - RESERVE

private fun ByteArray.hex() = joinToString("") { (it.toInt() and 255).toString(16).padStart(2, '0') }

internal fun feedArtifactOwnerKey(owner: String, mac: String) =
    MessageDigest.getInstance("SHA-256").digest("${owner.length}:$owner|${mac.length}:$mac".toByteArray()).hex()

internal data class FeedFingerprint(val digest: String, val length: Long, val retained: File? = null)

internal fun FeedFingerprint.open(fallback: () -> InputStream): InputStream {
    val cached = retained ?: return fallback()
    if (!cached.isFile || cached.length() != length || cached.name != digest) return fallback()
    return try {
        cached.inputStream().also { cached.setLastModified(System.currentTimeMillis()) }
    } catch (_: IOException) {
        fallback()
    }
}

/** File size from a picker is advisory. Hash the actual stream, without loading it whole. */
internal suspend fun feedFingerprint(
    input: InputStream,
    consume: (ByteArray, Int, Long) -> Unit = { _, _, _ -> },
): FeedFingerprint {
    val buffer = ByteArray(192 * 1024)
    val sha = MessageDigest.getInstance("SHA-256")
    var size = 0L
    while (true) {
        currentCoroutineContext().ensureActive()
        val count = input.read(buffer)
        if (count < 0) break
        if (count == 0) throw IOException()
        sha.update(buffer, 0, count)
        size += count
        consume(buffer, count, size)
    }
    return FeedFingerprint(sha.digest().hex(), size)
}

/** Staging is optional. The 512 MiB limit bounds retained copies, never what the Mac can receive. */
internal suspend fun fingerprintFeedArtifact(
    context: Context,
    owner: String?,
    mac: String?,
    selected: FeedArtifact,
    progress: (Long) -> Unit,
): FeedFingerprint {
    val uri = requireNotNull(selected.uri)
    pruneFeedArtifactCopies(context)
    val root = File(context.cacheDir, "previews")
    val staging = if (!owner.isNullOrBlank() && !mac.isNullOrBlank() &&
        selected.size != null && selected.size in 1L..FEED_ARTIFACT_CACHE_BYTES &&
        feedArtifactFits(context.cacheDir.usableSpace, selected.size)
    ) File(root, feedArtifactOwnerKey(owner, mac)).apply { mkdirs() } else null
    val part = staging?.let { File(it, "${UUID.randomUUID()}.part") }
    var target = try { part?.outputStream() } catch (_: IOException) { null }
    try {
        val fingerprint = context.contentResolver.openInputStream(uri)?.use { input ->
            feedFingerprint(input) { bytes, count, total ->
                if (target != null) {
                    try {
                        if (total > FEED_ARTIFACT_CACHE_BYTES || !feedArtifactFits(root.usableSpace, count.toLong())) {
                            throw IOException()
                        }
                        target?.write(bytes, 0, count)
                    } catch (_: IOException) {
                        runCatching { target?.close() }
                        target = null
                    }
                }
                progress(total)
            }
        } ?: throw IOException()
        if (target != null && part != null && staging != null && runCatching { target?.close() }.isSuccess) {
            currentCoroutineContext().ensureActive()
            val published = File(staging, fingerprint.digest)
            if (part.length() == fingerprint.length && part.renameTo(published)) {
                trimFeedArtifactCache(root)
                return fingerprint.copy(retained = published)
            }
        }
        return fingerprint
    } finally {
        runCatching { target?.close() }
        part?.delete()
    }
}

@Synchronized
internal fun trimFeedArtifactCache(root: File) {
    val files = root.walkTopDown().filter {
        it.isFile && it.parentFile?.name?.length == 64 && it.name.length == 64
    }
        .sortedByDescending { it.lastModified() }
    var kept = 0L
    files.forEach {
        kept += it.length()
        if (kept > FEED_ARTIFACT_CACHE_BYTES) it.delete()
    }
}

private val prunedPreviews = AtomicBoolean()

/** The previous process may have been killed with a preview or unfinished upload open. */
internal fun pruneFeedArtifactCopies(context: Context) {
    if (!prunedPreviews.compareAndSet(false, true)) return
    val cache = context.cacheDir
    val root = File(cache, "previews")
    val cutoff = System.currentTimeMillis() - 24 * 60 * 60 * 1000L
    cache.listFiles().orEmpty().filter { it.name.startsWith("expired-previews-") }.forEach { it.deleteRecursively() }
    for (folder in root.listFiles().orEmpty()) {
        if (folder.name.length == 36 && folder.lastModified() < cutoff) folder.deleteRecursively()
        else if (folder.name.length == 64) folder.listFiles().orEmpty()
            .filter { it.name.endsWith(".part") && it.lastModified() < cutoff }.forEach { it.delete() }
    }
    trimFeedArtifactCache(root)
}

internal fun clearFeedArtifactCopies(context: Context) {
    references.clear()
    val root = File(context.cacheDir, "previews")
    val expired = File(context.cacheDir, "expired-previews-${UUID.randomUUID()}")
    // Revoke old content paths at sign-out before another account can become active.
    if (root.renameTo(expired)) {
        CoroutineScope(Dispatchers.IO).launch { expired.deleteRecursively() }
    }
}

/** Deliberate preview only. A path from the transcript must never trigger speculative Mac reads. */
@Composable
internal fun rememberResolvedArtifact(item: FeedArtifact, attempt: Int): State<Result<FeedArtifact>?> {
    val live = LocalLive.current
    val mac by live.macId.collectAsState()
    val context = LocalContext.current.applicationContext
    val demo = LocalDemo.current
    val identity = LocalIdentity.current
    return key(item, attempt, mac, live, identity) {
        produceState<Result<FeedArtifact>?>(null) {
            if (item.uri != null || item.text != null || item.kind == FeedArtifactKind.Link) {
                value = Result.success(item)
                return@produceState
            }
            if (demo || item.pathOnMac == null || mac == null || item.macId != mac) {
                value = Result.failure(IOException("Connect to your Mac to open this file."))
                return@produceState
            }
            val folder = File(context.cacheDir, "previews/${UUID.randomUUID()}")
            try {
                val resolved = withContext(Dispatchers.IO) {
                    pruneFeedArtifactCopies(context)
                    if (!folder.mkdirs()) throw IOException()
                    val owner = identity.session().getString("id")
                    val file = File(folder, safeFeedArtifactName(item.name))
                    val macId = requireNotNull(item.macId)
                    val size = downloadFeedArtifact(
                        requireNotNull(folder.parentFile), file, owner, macId, item.pathOnMac,
                    ) { args ->
                        check(macId == live.macId.value)
                        val channel = live.channel("file-preview", args, "body", macId)
                        FeedArtifactReader(channel::recv, channel::close)
                    }
                    check(macId == live.macId.value && owner == identity.session().getString("id"))
                    val uri = FileProvider.getUriForFile(context, context.packageName + ".files", file)
                    item.copy(uri = uri, size = size, mime = context.contentResolver.getType(uri))
                }
                value = Result.success(resolved)
                awaitCancellation()
            } catch (error: Exception) {
                currentCoroutineContext().ensureActive()
                val message = if (error is FeedStorageFull) "Not enough free space to preview this file."
                    else "Couldn’t read this file from your Mac."
                value = Result.failure(IOException(message))
            } finally {
                withContext(NonCancellable + Dispatchers.IO) { folder.deleteRecursively() }
            }
        }
    }
}
