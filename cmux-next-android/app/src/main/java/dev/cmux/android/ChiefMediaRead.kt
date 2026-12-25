package dev.cmux.android

import java.io.File
import java.io.FileOutputStream
import java.io.IOException
import java.util.Base64
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import org.json.JSONObject

private const val CHIEF_READ_CHUNK = 256 * 1024
private val chiefReadSlots = Array(8) { Mutex() }
private val digestPattern = Regex("[a-f0-9]{64}")

/** The preview cache is revoked by sign-out. No display names, account IDs
 * or untrusted paths are ever used as a filename. Partials count towards
 * the same cache budget and may only become visible after verification. */
internal suspend fun readChiefMedia(
    request: suspend (String, JSONObject) -> JSONObject,
    root: File,
    owner: String,
    mac: String,
    conversationId: String,
    part: JSONObject,
    poster: Boolean = false,
    transientDir: File? = null,
): File = withContext(Dispatchers.IO) {
    require(owner.isNotBlank() && mac.isNotBlank() && conversationId.isNotBlank())
    val original = part.getString("hash")
    val variant = if (poster) part.getJSONObject("poster") else part
    val digest = variant.getString("hash")
    val size = variant.getLong("byte_count")
    require(original.matches(digestPattern) && digest.matches(digestPattern))
    require(size > 0 && (!poster || size <= 2_000_000L))
    val scope = feedArtifactOwnerKey(feedArtifactOwnerKey(owner, mac), conversationId)
    // An original can exceed the retained cache budget. Keep such files
    // only while the viewer is open and retain no partial on dismissal.
    val scratch = if (size > FEED_ARTIFACT_CACHE_BYTES) requireNotNull(transientDir) else null
    val target = File(scratch ?: File(root, scope), digest)
    val partial = if (scratch != null) File(scratch, "$digest.part")
        else File(File(root, feedArtifactOwnerKey(scope, "partial")), digest)
    suspend fun File.verified(): Boolean {
        if (!isFile || length() != size) return false
        val actual = inputStream().use { feedFingerprint(it) }
        return actual.digest == digest && actual.length == size
    }
    chiefReadSlots[digest.first().digitToInt(16) % chiefReadSlots.size].withLock {
        if (target.verified()) {
            target.setLastModified(System.currentTimeMillis())
            return@withLock target
        }
        target.parentFile?.mkdirs()
        partial.parentFile?.mkdirs()
        if (partial.length() >= size) partial.delete()
        var offset = partial.length()
        require(feedArtifactFits(root.usableSpace, size - offset))
        try {
            FileOutputStream(partial, true).use { output ->
                do {
                    currentCoroutineContext().ensureActive()
                    val params = JSONObject().put("conversation", conversationId).put("hash", original)
                        .put("offset", offset).put("length", CHIEF_READ_CHUNK)
                    if (poster) params.put("variant", "poster")
                    val reply = request("conversation-attachment-read", params)
                    require(reply.getLong("offset") == offset && reply.getLong("byte_count") == size)
                    require(reply.getString("hash") == digest)
                    val encoded = reply.getString("data")
                    require(encoded.length <= (CHIEF_READ_CHUNK + 2) / 3 * 4)
                    val bytes = Base64.getDecoder().decode(encoded)
                    val end = offset + bytes.size
                    require(bytes.size <= CHIEF_READ_CHUNK && end <= size)
                    require(bytes.isNotEmpty())
                    require(reply.getBoolean("eof") == (end == size))
                    if (!feedArtifactFits(root.usableSpace, size - offset)) throw IOException()
                    output.write(bytes)
                    offset = end
                } while (offset < size)
            }
            currentCoroutineContext().ensureActive()
            if (!partial.verified()) {
                partial.delete()
                throw IOException("Could not verify this attachment")
            }
            if (!partial.renameTo(target)) throw IOException()
            target
        } finally {
            if (scratch == null) trimFeedArtifactCache(root) else partial.delete()
        }
    }
}
