package dev.cmux.android

import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.content.ContentResolver
import android.net.Uri
import android.webkit.MimeTypeMap
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import org.json.JSONObject
import java.io.ByteArrayOutputStream
import java.util.UUID

/**
 * Explicit, user-triggered paste into a shared Mac screen.
 *
 * Clipboard reads are deliberately performed only by [read], which callers invoke from a Paste
 * action. The helper never watches the clipboard and never keeps its contents after it has made
 * the bounded wire messages.
 */
internal object StreamPaste {
    /** Rust's screen paste assembler accepts at most 20 MiB before base64 encoding. */
    const val MAXIMUM_BYTES: Int = 20 shl 20
    /** The Rust bridge emits 12 KiB raw chunks, about 16 KiB as base64. */
    const val CHUNK_BYTES: Int = 12 shl 10
    /** Keep one text event below the data-channel message limit. */
    const val MAXIMUM_TEXT_BYTES: Int = 64 shl 10
    const val MAXIMUM_PACKET_BYTES: Int = 64 shl 10

    private val imageTypes = mapOf(
        "image/png" to "public.png",
        "image/jpeg" to "public.jpeg",
        "image/jpg" to "public.jpeg",
        "image/heic" to "public.heic",
        "image/heif" to "public.heic",
        "image/tiff" to "public.tiff",
    )

    /**
     * Reads the current primary clip after an explicit user action. The first item is used, as on
     * iOS's general pasteboard. With [images] false, image URIs are ignored and text is preferred.
     * Errors, empty values and values over the protocol limit produce an empty list.
     */
    suspend fun read(context: Context, images: Boolean): List<JSONObject> = withContext(Dispatchers.IO) {
        val clipboard = context.applicationContext
            .getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager ?: return@withContext emptyList()
        val clip = runCatching { clipboard.primaryClip }.getOrNull() ?: return@withContext emptyList()
        itemPackets(context.applicationContext, clip, images)
    }

    /** Reads and packetizes an image selected explicitly with Android's Photo Picker. */
    suspend fun image(context: Context, uri: Uri): List<JSONObject> = withContext(Dispatchers.IO) {
        imagePackets(context.applicationContext, uri, null)
    }

    /** Package-private for deterministic protocol tests and callers with an already-read clip. */
    internal fun itemPackets(context: Context, clip: ClipData, images: Boolean): List<JSONObject> {
        if (clip.itemCount == 0) return emptyList()
        val item = clip.getItemAt(0)
        if (images && item.uri != null) {
            val packets = imagePackets(context, item.uri, clip.description)
            if (packets.isNotEmpty()) return packets
        }
        val text = runCatching { item.text?.toString() }.getOrNull().orEmpty()
        return textPacket(text)?.let(::listOf).orEmpty()
    }

    /** Packetize raw image bytes through the shared Rust chunking implementation. */
    internal fun imagePackets(context: Context, uri: Uri, description: android.content.ClipDescription?): List<JSONObject> {
        // A clipboard can carry arbitrary URI schemes. Only a provider-backed content URI is
        // eligible, keeping an explicit paste from turning into an arbitrary local file read.
        if (uri.scheme != ContentResolver.SCHEME_CONTENT || uri.authority.isNullOrBlank()) return emptyList()
        val type = imageType(context, uri, description) ?: return emptyList()
        val bytes = readBounded(context, uri) ?: return emptyList()
        if (bytes.isEmpty()) return emptyList()
        val id = UUID.randomUUID().toString()
        val request = JSONObject()
            .put("data", android.util.Base64.encodeToString(bytes, android.util.Base64.NO_WRAP))
            .put("type", type)
            .put("id", id)
        val texts = runCatching { screenRule("paste_chunks", request).optJSONArray("texts") }.getOrNull()
            ?: return emptyList()
        val output = ArrayList<JSONObject>(texts.length())
        for (index in 0 until texts.length()) {
            val encoded = texts.optString(index, "")
            if (encoded.isEmpty()) return emptyList()
            val packet = runCatching { JSONObject(encoded) }.getOrNull() ?: return emptyList()
            if (packet.optString("t") != "paste-image" ||
                packet.optString("id") != id || packet.optString("f") != type ||
                packet.optInt("i", -1) != index || packet.optInt("n", -1) != texts.length() ||
                packet.toString().toByteArray(Charsets.UTF_8).size > MAXIMUM_PACKET_BYTES) return emptyList()
            output += packet
        }
        return output
    }

    /** Builds the normal text ScreenInput packet, with the same wire-size bound as images. */
    internal fun textPacket(text: String): JSONObject? {
        if (text.isEmpty() || text.toByteArray(Charsets.UTF_8).size > MAXIMUM_TEXT_BYTES) return null
        val packet = JSONObject().put("t", "text").put("s", text)
        return packet.takeIf { it.toString().toByteArray(Charsets.UTF_8).size <= MAXIMUM_PACKET_BYTES }
    }

    /** Raw bounded read kept separate so tests can exercise its limits without a real clipboard. */
    internal fun readBounded(context: Context, uri: Uri): ByteArray? {
        return runCatching {
            val resolver = context.contentResolver
            resolver.openInputStream(uri)?.use { input ->
                val output = ByteArrayOutputStream(minOf(64 * 1024, MAXIMUM_BYTES))
                val buffer = ByteArray(16 * 1024)
                var total = 0
                while (true) {
                    val count = input.read(buffer)
                    if (count < 0) break
                    if (count == 0) continue
                    total += count
                    if (total > MAXIMUM_BYTES) return null
                    output.write(buffer, 0, count)
                }
                output.toByteArray()
            }
        }.getOrNull()
    }

    internal fun imageType(context: Context, uri: Uri, description: android.content.ClipDescription?): String? {
        val mime = runCatching { context.contentResolver.getType(uri) }.getOrNull()
            ?.substringBefore(';')?.trim()?.lowercase()
            ?: description?.let { desc ->
                (0 until desc.mimeTypeCount).asSequence()
                    .map { desc.getMimeType(it).substringBefore(';').trim().lowercase() }
                    .firstOrNull { imageTypes.containsKey(it) }
            }
            ?: MimeTypeMap.getFileExtensionFromUrl(uri.toString())
                .lowercase().let { MimeTypeMap.getSingleton().getMimeTypeFromExtension(it) }
        return imageTypes[mime]
    }
}
