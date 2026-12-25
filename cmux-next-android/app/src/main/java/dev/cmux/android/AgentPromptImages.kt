package dev.cmux.android

import java.security.MessageDigest
import java.util.Base64
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import org.json.JSONObject

/** The index identifies a tile, while the digest identifies the bytes, even for duplicate images. */
internal data class AgentRecordedImage(val index: Int, val id: String, val name: String) {
    override fun toString() = "AgentRecordedImage(index=$index)"
}

private val digestID = Regex("[a-f0-9]{64}")
private val videoFrame = Regex("""(?i)\.(mov|mp4|m4v) frame at \d+(:\d{2}){1,2}\.\d$""")

internal fun JSONObject.recordedPromptImages(): List<AgentRecordedImage> {
    val images = optJSONArray("images") ?: return emptyList()
    return buildList {
        // Match the 1024 display parts supported by acpmux. Only three tiles are composed.
        for (index in 0 until minOf(images.length(), 1024)) {
            val item = images.optJSONObject(index) ?: continue
            val id = item.opt("id") as? String ?: continue
            if (!digestID.matches(id)) continue
            val name = (item.opt("name") as? String)?.takeIf { it.length <= 512 && it.isNotBlank() }
                ?.substringAfterLast('/')?.substringAfterLast('\\')?.filterNot { it.isISOControl() }
                ?.takeIf { it.isNotBlank() } ?: "Photo"
            if (!videoFrame.containsMatchIn(name)) add(AgentRecordedImage(index, id, name))
        }
    }
}

private const val maxEncodedPhoto = 8 * 1024 * 1024
internal const val agentPhotoPacketLimit = maxEncodedPhoto + 4096
private val photoTypes = setOf("image/png", "image/jpeg", "image/gif", "image/webp", "image/bmp",
    "image/heic", "image/heif", "image/avif")

private class RecordedPhotoBytes(val bytes: ByteArray, val mime: String)

private fun verifiedPhoto(id: String, result: JSONObject): RecordedPhotoBytes? {
    val mime = result.opt("mimeType") as? String ?: return null
    val data = result.opt("data") as? String ?: return null
    if (mime !in photoTypes || data.length !in 4..maxEncodedPhoto || data.length % 4 != 0) return null
    val bytes = try { Base64.getDecoder().decode(data) } catch (_: IllegalArgumentException) { return null }
    if (bytes.isEmpty() || PairProof.hex(MessageDigest.getInstance("SHA-256").digest(bytes)) != id) return null
    return RecordedPhotoBytes(bytes, mime)
}

/**
 * One live attachment of one chat. Reads run in their requesting row's coroutine. The lock
 * bounds peak memory and lets simultaneous thumbnails and previews reuse a successful read.
 * Neither compressed bytes nor decoded pixels enter the transcript or its offline archive.
 */
internal class AgentPromptImages(
    private val session: String,
    private val mac: String,
    private val current: (AgentRow) -> Boolean,
    private val request: suspend (String, JSONObject, String) -> JSONObject,
) {
    private val reads = Mutex()
    private val photos = LinkedHashMap<String, RecordedPhotoBytes>(24, .75f, true)
    private var resident = 0L

    suspend fun <T : Any> read(
        row: AgentRow, image: AgentRecordedImage, decode: (ByteArray, String) -> T?,
    ): T? {
        if (session.isBlank() || mac.isBlank() || row.kind != AgentRowKind.PROMPT ||
            image !in row.recordedImages || !digestID.matches(image.id) || !current(row)) return null
        return try {
            reads.withLock {
                currentCoroutineContext().ensureActive()
                if (!current(row)) return@withLock null
                val cached = photos[image.id]
                val photo = cached ?: run {
                    val params = JSONObject().put("sessionId", session).put("id", image.id)
                    val reply = withTimeoutOrNull(30_000L) { request("_acpmux/attachment", params, mac) }
                        ?: return@withLock null
                    currentCoroutineContext().ensureActive()
                    if (!current(row)) return@withLock null
                    withContext(Dispatchers.Default) { verifiedPhoto(image.id, reply) } ?: return@withLock null
                }
                val result = withContext(Dispatchers.Default) { decode(photo.bytes, photo.mime) } ?: return@withLock null
                currentCoroutineContext().ensureActive()
                if (!current(row)) return@withLock null
                if (cached == null) {
                    photos[image.id] = photo
                    resident += photo.bytes.size
                    while (photos.size > 24 || resident > 16L * 1024 * 1024) {
                        resident -= photos.remove(photos.keys.first())!!.bytes.size
                    }
                }
                result
            }
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Exception) {
            // A dropped link, refusal or malformed payload can be retried without surfacing peer text.
            null
        }
    }
}
