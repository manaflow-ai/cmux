package dev.cmux.android

import java.io.ByteArrayOutputStream
import java.io.IOException
import java.io.InputStream
import java.security.MessageDigest
import java.util.UUID
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import org.json.JSONObject

/** Same body services as LinkUpload.swift. The Rust link owns framing and backpressure. */
internal suspend fun feedArtifactTransfer(
    file: FeedArtifact,
    sha256: String,
    length: Long,
    stream: () -> InputStream,
    progress: (Long, Long) -> Unit,
    uploadId: String = UUID.randomUUID().toString(),
    open: suspend (service: String, args: JSONObject) -> MacChannel,
): String = transferToMac(file.name, sha256, length, stream, progress, uploadId) { service, args ->
    val channel = open(service, args)
    FeedUploadPipe(channel::send, channel::recv, channel::close)
}

internal class FeedUploadPipe(
    val send: suspend (ByteArray) -> Unit,
    val receive: suspend () -> ByteArray?,
    val close: suspend () -> Unit,
)

private const val RESUME_MINIMUM = 256 * 1024L
private const val CHUNK = 192 * 1024
private const val MAX_REPLY = 64 * 1024

/** Connection failures and busy writers go to the composer's backoff. Reopening the same
 * id asks the Mac where to continue, even when we lost the receipt for a completed upload.
 * Never retry a permanent refusal or switch services after sending a byte. */
internal suspend fun transferToMac(
    name: String,
    sha256: String,
    length: Long,
    stream: () -> InputStream,
    progress: (Long, Long) -> Unit,
    uploadId: String,
    open: suspend (String, JSONObject) -> FeedUploadPipe,
): String {
    require(length >= 0 && sha256.matches(Regex("[a-fA-F0-9]{64}")))
    require(uploadId.matches(Regex("[a-zA-Z0-9-]{8,64}")))
    var resume = length >= RESUME_MINIMUM
    var retriedMismatch = false
    while (true) {
        currentCoroutineContext().ensureActive()
        val args = JSONObject().put("name", safeFeedArtifactName(name)).put("size", length.toString())
        if (resume) args.put("id", uploadId).put("sha256", sha256.lowercase())
        var awaitingOffset = resume
        try {
            val channel = open(if (resume) "upload-resume" else "upload", args)
            try {
                val offset = if (resume) {
                    val frame = channel.nextFrame() ?: throw IOException()
                    check(frame.size <= MAX_REPLY)
                    val header = JSONObject(frame.toString(Charsets.UTF_8))
                    if (header.optString("error") == "unknown_service") throw LinkFailure("unknown_service")
                    header.checkUploadError()
                    val start = header.get("offset").toString().toLongOrNull()
                    check(start != null && start in 0L..length)
                    start
                } else 0L
                awaitingOffset = false
                progress(offset, length)
                if (offset < length) {
                    stream().use { input ->
                        input.sendFile(channel, offset, length, if (resume) null else sha256, progress)
                    }
                }
                val response = channel.reply()
                currentCoroutineContext().ensureActive()
                if (resume && !retriedMismatch && response.optString("error") == "hash_mismatch") {
                    // The Mac discarded its partial file. Re-open once, from its new offset.
                    retriedMismatch = true
                    continue
                }
                response.checkUploadError()
                val path = response.get("path")
                check(path is String && path.startsWith('/') && path.length > 1 && '\u0000' !in path)
                check(response.get("size").toString().toLongOrNull() == length)
                return path
            } finally {
                withContext(NonCancellable) {
                    try { channel.close() } catch (_: IOException) { /* Preserve the actual receipt or failure. */ }
                }
            }
        } catch (failure: LinkFailure) {
            if (!awaitingOffset || !failure.unknownService) throw failure
            resume = false
        }
    }
}

private fun JSONObject.checkUploadError() {
    when (optString("error")) {
        "" -> Unit
        "busy", "interrupted" -> throw IOException()
        else -> error("The Mac refused this attachment.")
    }
}

// Timeout only stalled frames. Large attachments can stream for as long as they need.
private suspend fun FeedUploadPipe.nextFrame(): ByteArray? {
    var frame: ByteArray? = null
    withTimeoutOrNull(60_000L) { frame = receive() } ?: throw IOException()
    return frame
}

private suspend fun FeedUploadPipe.reply(): JSONObject {
    val bytes = ByteArrayOutputStream()
    while (true) {
        val frame = try {
            nextFrame()
        } catch (closed: IOException) {
            // Refusals are followed by an error close. Preserve the structured response.
            if (bytes.size() == 0) throw closed
            break
        } ?: break
        check(frame.isNotEmpty() && frame.size <= MAX_REPLY - bytes.size())
        bytes.write(frame)
    }
    if (bytes.size() == 0) throw IOException()
    return JSONObject(bytes.toString("UTF-8"))
}

private suspend fun InputStream.sendFile(
    channel: FeedUploadPipe,
    offset: Long,
    length: Long,
    plainDigest: String?,
    progress: (Long, Long) -> Unit,
) {
    val buffer = ByteArray(CHUNK)
    var skipped = 0L
    while (skipped < offset) {
        currentCoroutineContext().ensureActive()
        val n = skip(offset - skipped)
        // A document provider's stream need not implement seeking.
        skipped += if (n > 0) n else {
            val count = read(buffer, 0, minOf(offset - skipped, CHUNK.toLong()).toInt())
            check(count > 0)
            count.toLong()
        }
    }
    check(skipped == offset)
    // Resumable uploads are checked by the Mac. For older peers, don't commit a picked
    // file that changed between the original fingerprint and this second read.
    val digest = plainDigest?.let { MessageDigest.getInstance("SHA-256") }
    var sent = offset
    while (sent < length) {
        currentCoroutineContext().ensureActive()
        val count = read(buffer, 0, minOf(length - sent, CHUNK.toLong()).toInt())
        check(count > 0)
        digest?.update(buffer, 0, count)
        if (sent + count == length && digest != null) {
            val hash = digest.digest().joinToString("") { (it.toInt() and 255).toString(16).padStart(2, '0') }
            check(hash.equals(plainDigest, ignoreCase = true))
        }
        val chunk = if (count == CHUNK) buffer else buffer.copyOf(count)
        withTimeoutOrNull(60_000L) { channel.send(chunk) } ?: throw IOException()
        sent += count
        progress(sent, length)
    }
}
