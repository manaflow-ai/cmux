package dev.cmux.android

import android.content.ContentResolver
import android.content.Context
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.media.MediaMetadataRetriever
import android.net.Uri
import java.io.ByteArrayOutputStream
import java.io.IOException
import java.io.InputStream
import java.security.MessageDigest
import java.util.Base64
import kotlinx.coroutines.*
import org.json.JSONObject

private const val UPLOAD_COMMAND = "conversation-attachment-upload"
private const val PIECE_BYTES = 2 * 1024 * 1024

// Local failures are permanent. Only a link IOException should enter the reconnect outbox.
private inline fun <T> pickerIo(block: () -> T): T = try {
    block()
} catch (_: IOException) {
    throw IllegalStateException("Choose this attachment again.")
}

internal data class ChiefMediaProperties(
    val width: Int? = null,
    val height: Int? = null,
    val duration: Long? = null,
    val poster: ByteArray? = null,
)

internal suspend fun uploadChiefMedia(
    request: suspend (String, JSONObject) -> JSONObject,
    context: Context,
    conversationId: String,
    uri: String,
): JSONObject = withContext(Dispatchers.IO) {
    val source = Uri.parse(uri)
    require(source.scheme == ContentResolver.SCHEME_CONTENT && !source.authority.isNullOrBlank())
    val resolver = context.contentResolver
    val file = pickerIo { resolver.feedArtifact(source) }
    val mime = chiefUploadType(file.mime, file.kind)
    val metadata = when {
        mime.startsWith("image/") -> {
            val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
            pickerIo { resolver.openInputStream(source)?.use { BitmapFactory.decodeStream(it, null, bounds) } }
            ChiefMediaProperties(bounds.outWidth, bounds.outHeight)
        }
        mime.startsWith("video/") -> videoProperties(context, source)
        else -> ChiefMediaProperties()
    }
    sendChiefMedia(request, conversationId, file.name, mime, metadata) {
        checkNotNull(resolver.openInputStream(source))
    }
}

internal fun chiefUploadType(type: String?, kind: FeedArtifactKind): String =
    when (val mime = type?.substringBefore(';')?.trim()?.lowercase()) {
        "image/jpeg", "image/png", "image/gif", "image/webp", "image/heic",
        "video/mp4", "video/quicktime", "audio/mp4", "audio/mpeg", "audio/aac", "audio/wav",
        "text/plain", "text/markdown", "text/csv", "application/json", "application/zip", "application/pdf" -> requireNotNull(mime)
        "image/heif" -> "image/heic"
        "image/jpg" -> "image/jpeg"
        else -> if (mime?.startsWith("text/") == true || kind == FeedArtifactKind.Code ||
            kind == FeedArtifactKind.Markdown || kind == FeedArtifactKind.Text
        ) "text/plain" else "application/octet-stream"
    }

private fun videoProperties(context: Context, source: Uri): ChiefMediaProperties {
    val media = MediaMetadataRetriever()
    return try {
        media.setDataSource(context, source)
        val width = media.extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_WIDTH)?.toIntOrNull()
        val height = media.extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_HEIGHT)?.toIntOrNull()
        val rotated = media.extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_ROTATION) in setOf("90", "270")
        val duration = media.extractMetadata(MediaMetadataRetriever.METADATA_KEY_DURATION)?.toLongOrNull()
        val frame = media.getScaledFrameAtTime(0L, MediaMetadataRetriever.OPTION_CLOSEST_SYNC, 960, 960)
        val poster = frame?.let {
            try {
                val out = ByteArrayOutputStream()
                if (it.compress(Bitmap.CompressFormat.JPEG, 82, out) && out.size() in 1..2_000_000) out.toByteArray()
                else null
            } finally {
                it.recycle()
            }
        }
        if (rotated) ChiefMediaProperties(height, width, duration, poster)
        else ChiefMediaProperties(width, height, duration, poster)
    } catch (_: Exception) {
        // Unsupported codecs still transfer the original without a generated poster.
        ChiefMediaProperties()
    } finally {
        runCatching { media.release() }
    }
}

/** Keep the iOS two-MiB chunks below the line budget after base64. No whole-file allocations. */
internal suspend fun sendChiefMedia(
    request: suspend (String, JSONObject) -> JSONObject,
    conversationId: String,
    name: String,
    mime: String,
    metadata: ChiefMediaProperties,
    open: () -> InputStream,
): JSONObject {
    require(conversationId.isNotBlank())
    val fingerprint = pickerIo { open().use { feedFingerprint(it) } }
    check(fingerprint.length > 0)
    val label = safeFeedArtifactName(name.replace('\u2028', ' ').replace('\u2029', ' '))
    val begin = JSONObject().put("op", "begin").put("conversation", conversationId)
        .put("name", label).put("mime_type", mime).put("sha256", fingerprint.digest)
        .put("byte_count", fingerprint.length)
    metadata.width?.takeIf { it in 1..100_000 }?.let { begin.put("width", it) }
    metadata.height?.takeIf { it in 1..100_000 }?.let { begin.put("height", it) }
    metadata.duration?.takeIf { it in 1L..86_400_000L }?.let { begin.put("duration_ms", it) }
    val poster = metadata.poster
    if (poster != null) {
        val stamp = feedFingerprint(poster.inputStream())
        begin.put("poster", JSONObject().put("sha256", stamp.digest)
            .put("byte_count", stamp.length).put("mime_type", "image/jpeg"))
    }
    currentCoroutineContext().ensureActive()
    val start = request(UPLOAD_COMMAND, begin)
    val upload = start.text("upload")
    val stored = if (upload == null) start.getJSONObject("stored") else {
        fun operation(step: String) = JSONObject().put("op", step).put("upload", upload)
        try {
            val needs = start.optJSONArray("needs")
            require(needs == null || needs.length() <= 2)
            val names = if (needs == null) listOf("original") else List(needs.length()) { needs.getString(it) }
            require(names.distinct().size == names.size)
            for (piece in names) {
                val source = when (piece) {
                    "original" -> pickerIo { open() }
                    "poster" -> requireNotNull(poster).inputStream()
                    else -> error("Unknown attachment piece")
                }
                val expected = if (piece == "original") fingerprint.length else requireNotNull(poster).size.toLong()
                try {
                    val buffer = ByteArray(minOf(expected, PIECE_BYTES.toLong()).toInt())
                    val sent = MessageDigest.getInstance("SHA-256")
                    var offset = 0L
                    while (offset < expected) {
                        currentCoroutineContext().ensureActive()
                        val count = minOf(buffer.size.toLong(), expected - offset).toInt()
                        var read = 0
                        while (read < count) {
                            currentCoroutineContext().ensureActive()
                            val added = pickerIo { source.read(buffer, read, count - read) }
                            check(added > 0)
                            read += added
                        }
                        val bytes = if (count == buffer.size) buffer else buffer.copyOf(count)
                        sent.update(bytes)
                        val chunk = operation("chunk").put("piece", piece).put("offset", offset)
                            .put("data", Base64.getEncoder().encodeToString(bytes))
                        val reply = request(UPLOAD_COMMAND, chunk)
                        offset += count
                        check(reply.getLong("received") == offset)
                    }
                    check(pickerIo { source.read() } == -1)
                    val hash = sent.digest().joinToString("") { (it.toInt() and 255).toString(16).padStart(2, '0') }
                    val declaration = if (piece == "original") begin else begin.getJSONObject("poster")
                    check(hash == declaration.getString("sha256"))
                } finally {
                    runCatching { source.close() }
                }
            }
            currentCoroutineContext().ensureActive()
            request(UPLOAD_COMMAND, operation("commit")).getJSONObject("stored")
        } catch (failure: Exception) {
            withContext(NonCancellable) {
                withTimeoutOrNull(2_000) { runCatching { request(UPLOAD_COMMAND, operation("cancel")) } }
            }
            throw failure
        }
    }
    // The owner keeps the first upload's representation of this hash, including derived images.
    check(stored.getString("hash") == fingerprint.digest && stored.getLong("byte_count") == fingerprint.length)
    val part = JSONObject().put("type", "attachment").put("name", label)
        .put("hash", fingerprint.digest).put("mime_type", stored.getString("mime_type"))
        .put("byte_count", fingerprint.length)
    for (field in listOf("width", "height", "duration_ms")) if (begin.has(field)) part.put(field, begin.get(field))
    for (field in listOf("poster", "preview")) stored.optJSONObject(field)?.let { part.put(field, it) }
    return part
}
