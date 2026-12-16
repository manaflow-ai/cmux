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
    "timeout" -> "Your Mac didn’t answer in time."
    "offline" -> "Connect to your Mac to browse folders."
    else -> "Couldn’t read the folders your Mac sent."
})

private const val MAX_FOLDER_BYTES = 8 * 1024 * 1024

/** hostd folders v1 returns one JSON object terminated by EOF. Read on the
 * paired Mac's channel and release the handle on refusal, timeout or navigation. */
private suspend fun LiveSession.folderRequest(mac: String, args: JSONObject): JSONObject = try {
    withTimeoutOrNull(20_000L) {
        val channel = channel("folders", args, macId = mac)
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

internal suspend fun workspaceDirectories(
    live: LiveSession,
    path: String,
    macId: String,
): List<String> = withContext(Dispatchers.IO) {
    browseWorkspaceDirectories(path, Build.MODEL.take(64).ifBlank { "Android" }, trigger = {
        // Read the current preference at every boundary. Neither a standing
        // grant on the Mac nor a stale response overrides a local revocation.
        when {
            live.folderMode(macId) != "allow" -> null
            live.folderAllowedUpFront(macId) -> "allowed_up_front"
            else -> "allowed_on_iphone" // v1 wire spelling for the per-device choice
        }
    }) { live.folderRequest(macId, it) }
}

internal suspend fun browseWorkspaceDirectories(
    path: String,
    device: String,
    trigger: () -> String?,
    request: suspend (JSONObject) -> JSONObject,
): List<String> {
    fun permission() = trigger() ?: throw WorkspaceFolderError("not_granted")
    suspend fun grant() {
        val reply = request(JSONObject().put("op", "grant").put("trigger", permission()).put("name", device))
        if (reply.opt("granted") != true) throw WorkspaceFolderError("not_granted")
    }
    suspend fun list(): JSONObject {
        permission()
        return request(JSONObject().put("op", "list").put("path", path.ifEmpty { "~" }).put("hidden", "0"))
    }

    permission()
    when (request(JSONObject().put("op", "status")).opt("granted")) {
        true -> Unit
        false -> grant()
        else -> throw WorkspaceFolderError("protocol")
    }
    val listing = try {
        list()
    } catch (failure: WorkspaceFolderError) {
        // The Mac may have lost its grant between status and list. Retry
        // once, and only when the person still allows access on this phone.
        if (failure.code != "not_granted") throw failure
        grant()
        list()
    }
    permission()
    val root = (listing.opt("path") as? String)?.takeIf { it.startsWith('/') }
        ?: throw WorkspaceFolderError("protocol")
    val entries = listing.optJSONArray("entries") ?: throw WorkspaceFolderError("protocol")
    val children = buildList {
        for (index in 0 until entries.length()) {
            val item = entries.optJSONObject(index) ?: throw WorkspaceFolderError("protocol")
            if (item.opt("kind") != "folder" || item.opt("locked") == "privacy") continue
            val name = item.opt("name") as? String ?: throw WorkspaceFolderError("protocol")
            if (name.isEmpty() || name == "." || name == ".." || '/' in name || '\u0000' in name) continue
            add(root.trimEnd('/') + "/" + name)
        }
    }
    permission()
    return children
}
