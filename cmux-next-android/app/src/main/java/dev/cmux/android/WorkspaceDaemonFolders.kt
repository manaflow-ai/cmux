package dev.cmux.android

import android.os.Build
import java.io.ByteArrayOutputStream
import java.io.IOException
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import org.json.JSONObject

/** Only show known folder errors. The channel's reason may contain paths or other private text. */
internal class WorkspaceFolderError(val code: String) : IOException(when (code) {
    "off" -> "Turn on folder browsing in cmux Settings > Mobile on your Mac."
    "unknown_service" -> "Update cmux on your Mac to browse its folders."
    "not_granted" -> "Allow folder access in Settings > Folders on Macs."
    "privacy" -> "Give cmux Full Disk Access on your Mac to open this folder."
    "not_found" -> "This folder is no longer on your Mac."
    "not_a_folder" -> "This isn’t a folder."
    "unreadable" -> "cmux can’t read this folder on your Mac."
    "too_large" -> "This folder is too large to list."
    "timeout" -> MAC_RETRY_NOTICE
    "offline" -> "Connect to your Mac to browse folders."
    else -> "Couldn’t read the folders your Mac sent."
})

private const val MAX_FOLDER_BYTES = 8 * 1024 * 1024

/** hostd folders v1 returns one JSON object terminated by EOF. Read on the
 * paired Mac's channel and release the handle on refusal, timeout or navigation. */
private suspend fun LiveSession.folderRequest(
    mac: String,
    args: JSONObject,
    service: String = "folders",
): JSONObject = try {
    withTimeoutOrNull(20_000L) {
        val channel = channel(service, args, macId = mac)
        try {
            val frame = ByteArrayOutputStream()
            while (true) {
                val bytes = channel.recv() ?: break
                if (bytes.size > MAX_FOLDER_BYTES - frame.size()) throw WorkspaceFolderError("too_large")
                frame.write(bytes)
            }
            JSONObject(frame.toByteArray().decodeToString(throwOnInvalidSequence = true))
        } finally {
            channel.close()
        }
    } ?: throw WorkspaceFolderError("timeout")
} catch (e: CancellationException) {
    throw e
} catch (e: WorkspaceFolderError) {
    throw e
} catch (e: LinkFailure) {
    throw WorkspaceFolderError(e.folderCode ?: "offline")
} catch (_: LiveError) {
    throw WorkspaceFolderError("offline")
} catch (_: Exception) {
    throw WorkspaceFolderError("protocol")
}


internal suspend fun workspaceFolderOffered(live: LiveSession, macId: String): Boolean = withContext(Dispatchers.IO) {
    try {
        val version = live.folderRequest(macId, JSONObject(), service = "version")
        val features = version.optJSONArray("capabilities") ?: return@withContext false
        (0 until features.length()).any { features.optString(it) in setOf("folders-v1", "folders-switch-v1") }
    } catch (e: CancellationException) {
        throw e
    } catch (_: Exception) {
        false
    }
}

/** Rich representation of one `folders` service listing, matching iOS MacFolderListing. */
internal data class WorkspaceFolderListing(
    val path: String,
    val home: String,
    val entries: List<WorkspaceFolderEntry>,
    val truncated: Boolean = false,
    /** The Mac's parent path, null at `/`, carried for parity with MacFolderListing. */
    val parent: String? = null,
    /** Whether cmux on the Mac has Full Disk Access for protected folders. */
    val fullDisk: Boolean = false,
)

internal data class WorkspaceFolderEntry(
    val name: String,
    val kind: String,
    val size: Long? = null,
    val modifiedMs: Long? = null,
    val hidden: Boolean = false,
    val locked: Boolean = false,
)

/** Read the paired Mac's explicit home only with existing folder access.
 * Opening a tilde link must never grant access on its own. */
internal suspend fun LiveSession.workspaceHome(macId: String): String? = withContext(Dispatchers.IO) {
    if (folderMode(macId) != "allow") return@withContext null
    try {
        val listing = folderRequest(macId, JSONObject().put("op", "list").put("path", "~").put("hidden", "0"))
        (listing.opt("home") as? String)?.takeIf { folderMode(macId) == "allow" }
    } catch (_: WorkspaceFolderError) {
        null
    }
}

/** Fetch a full listing for the selected Mac. */
internal suspend fun workspaceFolderListing(
    live: LiveSession,
    path: String,
    macId: String,
    hidden: Boolean = false,
    first: Boolean = path.isEmpty() || path == "~",
): WorkspaceFolderListing = withContext(Dispatchers.IO) {
    browseWorkspaceFolderListing(
        path = path,
        device = Build.MODEL.take(64).ifBlank { "Android" },
        hidden = hidden,
        trigger = {
            when {
                live.folderMode(macId) != "allow" -> null
                live.folderAllowedUpFront(macId) -> "allowed_up_front"
                else -> "allowed_on_iphone"
            }
        },
        first = first,
    ) { live.folderRequest(macId, it) }
}

/** Transport-independent rich listing parser used by JVM tests and the live adapter. */
internal suspend fun browseWorkspaceFolderListing(
    path: String,
    device: String,
    hidden: Boolean,
    trigger: () -> String?,
    first: Boolean = path.isEmpty() || path == "~",
    request: suspend (JSONObject) -> JSONObject,
): WorkspaceFolderListing {
    fun permission() = trigger() ?: throw WorkspaceFolderError("not_granted")
    suspend fun grant() {
        val reply = request(JSONObject().put("op", "grant").put("trigger", permission()).put("name", device))
        if (reply.opt("granted") != true) throw WorkspaceFolderError("not_granted")
    }
    suspend fun list(): JSONObject {
        permission()
        return request(JSONObject().put("op", "list").put("path", path.ifEmpty { "~" }).put("hidden", if (hidden) "1" else "0"))
    }

    permission()
    if (first) {
        when (request(JSONObject().put("op", "status")).opt("granted")) {
            true -> Unit
            false -> grant()
            else -> throw WorkspaceFolderError("protocol")
        }
    }
    val listing = try {
        list()
    } catch (failure: WorkspaceFolderError) {
        if (failure.code != "not_granted") throw failure
        grant()
        list()
    }
    permission()
    val root = (listing.opt("path") as? String)?.takeIf { it.startsWith('/') && '\u0000' !in it }
        ?: throw WorkspaceFolderError("protocol")
    val entriesJson = listing.optJSONArray("entries") ?: throw WorkspaceFolderError("protocol")
    val entries = buildList {
        for (index in 0 until entriesJson.length()) {
            val item = entriesJson.optJSONObject(index) ?: throw WorkspaceFolderError("protocol")
            val name = item.optString("name", "")
            if (name.isEmpty() || name == "." || name == ".." || '/' in name || '\u0000' in name) continue
            val kind = when (val raw = item.optString("kind", "other")) {
                "folder", "file", "link" -> raw
                else -> "other"
            }
            val size = if (item.has("size") && !item.isNull("size")) item.optLong("size").takeIf { it >= 0 } else null
            val modified = if (item.has("modified_ms") && !item.isNull("modified_ms")) item.optLong("modified_ms").takeIf { it >= 0 } else null
            add(WorkspaceFolderEntry(name, kind, size, modified,
                hidden = item.optBoolean("hidden", false),
                locked = item.optString("locked", "") == "privacy"))
        }
    }
    permission()
    val parent = if (listing.has("parent") && !listing.isNull("parent")) {
        listing.optString("parent").takeIf { it.isNotEmpty() }
    } else null
    return WorkspaceFolderListing(root, listing.optString("home", ""), entries,
        listing.optBoolean("truncated", false), parent,
        listing.optBoolean("full_disk", false))
}
