package dev.cmux.android

import android.net.Uri
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import java.io.IOException
import kotlinx.coroutines.*
import kotlinx.coroutines.sync.Semaphore
import kotlinx.coroutines.sync.withPermit
import kotlin.random.Random

internal enum class FeedArtifactPhase { WAITING, PREPARING, UPLOADING, READY, CANCELLED, FAILED }

internal data class FeedArtifactUpload(
    val uri: Uri,
    val name: String = "Attachment",
    val phase: FeedArtifactPhase = FeedArtifactPhase.WAITING,
    val percent: Int? = null,
    val path: String? = null,
    val hash: String? = null,
    val error: String? = null,
)

internal class FeedArtifactUploads(
    internal val entries: List<FeedArtifactUpload>,
    internal val cancel: (Uri) -> Unit,
    internal val retry: (Uri) -> Unit,
) {
    val blocksSend get() = entries.any { it.phase != FeedArtifactPhase.READY }
    val paths get() = entries.mapNotNull { it.path }
    val fingerprints get() = entries.mapNotNull { it.hash }
}

internal fun feedArtifactProgress(done: Long, total: Long?): Int? = when {
    total == null || total < 0 -> null
    total == 0L || done >= total -> 100
    else -> (done.toDouble() / total * 100).toInt().coerceIn(0, 99)
}

internal fun feedRetryDelay(attempt: Int, jitter: Double): Long {
    val base = (500L shl attempt.coerceIn(0, 4)).coerceAtMost(8_000L)
    return (base * (0.75 + 0.5 * jitter.coerceIn(0.0, 1.0))).toLong()
}

/** Each picker result owns a job. Removing it disposes the job, including any in-flight channel. */
@Composable
internal fun rememberFeedArtifactUploads(
    attachments: List<Uri>,
    prepareOnly: Boolean = false,
    macId: String? = LocalLive.current.macId.collectAsState().value,
): FeedArtifactUploads {
    val context = LocalContext.current.applicationContext
    val demo = LocalDemo.current
    val identity = LocalIdentity.current
    val live = LocalLive.current
    val selected by live.macId.collectAsState()
    val queued = attachments.distinct()
    val slots = remember { Semaphore(3) }
    val controls = remember { mutableStateMapOf<Uri, Int>() }
    val rows = queued.map { uri ->
        key(uri, demo, live, prepareOnly) {
            // Never redirect an already selected file to another Mac after a switch.
            val destination = remember { macId }
            val generation = controls[uri] ?: 0
            var label by remember { mutableStateOf("Attachment") }
            var state by remember(generation, selected, macId) { mutableStateOf(FeedArtifactUpload(uri, label)) }
            DisposableEffect(uri) { onDispose { controls.remove(uri) } }
            LaunchedEffect(generation, selected, macId) {
                if (generation < 0) {
                    state = state.copy(phase = FeedArtifactPhase.CANCELLED)
                    return@LaunchedEffect
                }
                val needsMac = !demo && !prepareOnly
                if (needsMac && (destination == null || destination != selected || destination != macId)) {
                    state = state.copy(phase = FeedArtifactPhase.FAILED, error = "Connect to the original Mac or choose the file again.")
                    return@LaunchedEffect
                }
                fun report(phase: FeedArtifactPhase, done: Long, total: Long?) {
                    val fraction = feedArtifactProgress(done, total)
                    if (state.phase == FeedArtifactPhase.FAILED) return
                    if (phase != state.phase || fraction != state.percent) {
                        state = state.copy(phase = phase, percent = fraction, error = null)
                    }
                }
                try {
                    val file = withContext(Dispatchers.IO) { context.contentResolver.feedArtifact(uri) }
                    label = file.name
                    state = state.copy(name = label)
                    val owner = if (demo) null else identity.session().getString("id")
                    val fingerprint = slots.withPermit {
                        withContext(Dispatchers.IO) {
                            fingerprintFeedArtifact(context, owner, destination, file) { bytes ->
                                report(FeedArtifactPhase.PREPARING, bytes, file.size)
                            }
                        }
                    }
                    val path = if (!needsMac) null else {
                        var attempt = 0
                        var saved: String? = null
                        var failingSince: Long? = null
                        val uploadId = java.util.UUID.randomUUID().toString()
                        while (saved == null) {
                            try {
                                saved = slots.withPermit {
                                    withContext(Dispatchers.IO) {
                                        ensureActive()
                                        feedArtifactTransfer(
                                            file, fingerprint.digest, fingerprint.length,
                                            stream = {
                                                fingerprint.open {
                                                    context.contentResolver.openInputStream(uri) ?: throw IOException()
                                                }
                                            },
                                            progress = { done, total -> report(FeedArtifactPhase.UPLOADING, done, total) },
                                            uploadId = uploadId,
                                            open = { service, args ->
                                                check(destination != null && destination == live.macId.value)
                                                check(owner == identity.session().getString("id"))
                                                live.channel(service, args, "body", destination)
                                            },
                                        )
                                    }
                                }
                                require(!saved.isNullOrBlank())
                            } catch (error: IOException) {
                                ensureActive()
                                // A slow but healthy upload does not spend its retry budget.
                                val now = android.os.SystemClock.elapsedRealtime()
                                val firstFailure = failingSince ?: now
                                failingSince = firstFailure
                                val elapsed = now - firstFailure
                                if (elapsed >= 120_000 || error is LinkFailure && error.unauthorized ||
                                    error is LiveError && error.code == "unpaired") throw error
                                state = if (elapsed < 10_000) state.copy(phase = FeedArtifactPhase.WAITING)
                                else state.copy(phase = FeedArtifactPhase.FAILED, error = "Couldn’t send. Retrying…")
                                delay(feedRetryDelay(attempt++, Random.nextDouble()))
                            }
                        }
                        saved
                    }
                    ensureActive()
                    state = state.copy(phase = FeedArtifactPhase.READY, path = path, hash = fingerprint.digest, error = null)
                } catch (error: Exception) {
                    ensureActive()
                    state = state.copy(phase = FeedArtifactPhase.FAILED, error = "Couldn’t prepare or send this file.")
                }
            }
            state
        }
    }
    return FeedArtifactUploads(
        rows,
        cancel = { controls[it] = -1 },
        retry = { controls[it] = (controls[it] ?: 0).coerceAtLeast(0) + 1 },
    )
}

@Composable
internal fun FeedArtifactStrip(uploads: FeedArtifactUploads, remove: (Uri) -> Unit) {
    if (uploads.entries.isEmpty()) return
    val palette = MaterialTheme.colorScheme
    var preview by remember { mutableStateOf<Uri?>(null) }
    Row(
        Modifier.fillMaxWidth().horizontalScroll(rememberScrollState()).padding(horizontal = 12.dp, vertical = 6.dp),
        horizontalArrangement = Arrangement.spacedBy(8.dp),
    ) {
        uploads.entries.forEach { file ->
            Row(
                Modifier.clip(RoundedCornerShape(16.dp)).background(palette.surface)
                    .clickable { preview = file.uri }.padding(start = 12.dp, end = 4.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Icon(Icons.Outlined.InsertDriveFile, null, Modifier.size(20.dp), tint = palette.onSurfaceVariant)
                Spacer(Modifier.width(8.dp))
                Column(Modifier.widthIn(max = 155.dp).padding(vertical = 8.dp)) {
                    Text(file.name, fontSize = 14.sp, maxLines = 1, overflow = TextOverflow.Ellipsis)
                    val status = when (file.phase) {
                        FeedArtifactPhase.WAITING -> "Waiting…"
                        FeedArtifactPhase.PREPARING -> "Preparing"
                        FeedArtifactPhase.UPLOADING -> "Sending"
                        FeedArtifactPhase.CANCELLED -> "Cancelled"
                        FeedArtifactPhase.FAILED -> file.error.orEmpty()
                        FeedArtifactPhase.READY -> "Attached"
                    }
                    Text(status, color = if (file.phase == FeedArtifactPhase.FAILED) palette.error else palette.onSurfaceVariant,
                        fontSize = 12.sp, maxLines = 2, overflow = TextOverflow.Ellipsis)
                }
                when (file.phase) {
                    FeedArtifactPhase.CANCELLED, FeedArtifactPhase.FAILED -> IconButton({ uploads.retry(file.uri) }) {
                        Icon(Icons.Outlined.Refresh, stringResource(R.string.ios_design_recovery_retry), tint = palette.primary)
                    }
                    FeedArtifactPhase.READY -> Unit
                    else -> IconButton({ uploads.cancel(file.uri) }) {
                        Box(contentAlignment = Alignment.Center) {
                            if (file.percent == null) CmuxSpinner(Modifier.size(26.dp), strokeWidth = 2.dp, role = "button")
                            else CircularProgressIndicator(progress = { file.percent / 100f }, modifier = Modifier.size(26.dp), strokeWidth = 2.dp)
                            Icon(Icons.Outlined.Stop, stringResource(R.string.ios_settings_mobile_signout_confirm_cancel), Modifier.size(16.dp))
                        }
                    }
                }
                IconButton({ remove(file.uri) }) {
                    Icon(Icons.Outlined.Close, "Remove ${file.name}", Modifier.size(18.dp))
                }
            }
        }
    }
    val files = uploads.entries.map { it.uri }
    val index = files.indexOfFirst { it == preview }
    if (index >= 0) Dialog(onDismissRequest = { preview = null }, properties = DialogProperties(usePlatformDefaultWidth = false)) {
        Surface(Modifier.fillMaxSize(), color = palette.background) {
            FeedArtifactPreview(files, index) { preview = null }
        }
    }
}
