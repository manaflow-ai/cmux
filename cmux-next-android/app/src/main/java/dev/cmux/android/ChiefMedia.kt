package dev.cmux.android

import android.content.ContentResolver
import android.graphics.Bitmap
import android.graphics.ImageDecoder
import android.net.Uri
import android.media.MediaMetadataRetriever
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.graphics.luminance
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.geometry.Rect
import androidx.compose.ui.layout.onGloballyPositioned
import androidx.compose.ui.layout.positionOnScreen
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.toSize
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import androidx.core.content.FileProvider
import java.io.File
import java.util.UUID
import kotlinx.coroutines.*
import org.json.JSONObject

private fun Uri?.pickedDocument(): String? =
    this?.takeIf { it.scheme == ContentResolver.SCHEME_CONTENT && !it.authority.isNullOrBlank() }?.toString()

@Composable
internal fun ChiefMediaPicker(pick: Boolean, onPick: (String?) -> Unit) {
    // Activity-result callbacks can outlive the composition that launched them.
    // Keep the latest consumer so a rotation or a fast reopen never delivers to
    // the old draft state.
    val deliver by rememberUpdatedState(onPick)
    val picker = rememberFeedMediaPicker(limit = 1, failure = { deliver(null) }) { uris ->
        deliver(uris.firstOrNull().pickedDocument())
    }
    LaunchedEffect(pick) { if (pick) picker() }
}

/** Multi-select counterpart used by the Chief composer. The system picker
 * owns the confirmation checkmark, and returns only after the user confirms.
 * Keep this separate from the legacy single-file callback so notification and
 * file-picker callers retain their existing contracts. */
@Composable
internal fun ChiefMediaPickerMultiple(pick: Boolean, limit: Int = 10, onPick: (List<String>) -> Unit) {
    val deliver by rememberUpdatedState(onPick)
    val picker = rememberFeedMediaPicker(limit = limit, failure = { deliver(emptyList()) }) { uris ->
        deliver(uris.mapNotNull { it.pickedDocument() })
    }
    LaunchedEffect(pick) { if (pick) picker() }
}

@Composable
internal fun ChiefFilePicker(pick: Boolean, onPick: (String?) -> Unit) {
    val deliver by rememberUpdatedState(onPick)
    val picker = rememberLauncherForActivityResult(ActivityResultContracts.OpenDocument()) {
        deliver(it.pickedDocument())
    }
    LaunchedEffect(pick) {
        if (pick) runCatching { picker.launch(arrayOf("*/*")) }.onFailure { onPick(null) }
    }
}

/** Keep the editor reachable, even with a full picker selection and an open IME. */
@Composable
internal fun ChiefDraftStrip(files: List<String>, remove: (String) -> Unit) {
    if (files.isEmpty()) return
    val previews = rememberChiefArtifacts(files)
    Row(
        modifier = Modifier.fillMaxWidth().testTag("chief.media.strip")
            .horizontalScroll(rememberScrollState()).padding(horizontal = 16.dp, vertical = 4.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(4.dp),
    ) {
        for (uri in files) key(uri) { ChiefMediaTile(previews[uri]) { remove(uri) } }
    }
}

@Composable
internal fun ChiefMediaPreview(uri: String, onClear: (() -> Unit)?) {
    key(uri) { ChiefMediaTile(rememberChiefArtifacts(listOf(uri))[uri], onClear) }
}

/** Resolve a picker confirmation in order, independent of the lifetime of the
 * individual tiles. Removing one item keeps the previews of its siblings. */
@Composable
private fun rememberChiefArtifacts(files: List<String>): Map<String, Result<FeedArtifact>> {
    val resolver = LocalContext.current.contentResolver
    val previews by produceState<Map<String, Result<FeedArtifact>>>(emptyMap(), files, resolver) {
        val previous = value
        value = withContext(Dispatchers.IO) {
            files.associateWith { uri ->
                ensureActive()
                previous[uri] ?: runCatching { resolver.feedArtifact(Uri.parse(uri)) }
            }
        }
    }
    return previews
}

@Composable
private fun ChiefMediaTile(result: Result<FeedArtifact>?, onClear: (() -> Unit)?) {
    val file = result?.getOrNull()
    var showing by remember { mutableStateOf(false) }
    Row(verticalAlignment = Alignment.CenterVertically) {
        if (file != null) {
            ChiefAttachmentCard(file, file.uri, compact = onClear != null,
                showing = showing, close = { showing = false }) { showing = true }
        } else if (result == null) {
            CmuxSpinner(Modifier.size(20.dp), strokeWidth = 2.dp)
        } else {
            Text("Attachment unavailable", color = MaterialTheme.colorScheme.onSurfaceVariant)
        }
        if (onClear != null) IconButton(onClear) { Icon(Icons.Outlined.Close, "Remove attachment") }
    }
}

@Composable
private fun ChiefPreviewSheet(file: FeedArtifact, close: () -> Unit) {
    Dialog(onDismissRequest = close, properties = DialogProperties(usePlatformDefaultWidth = false)) {
        Surface(Modifier.fillMaxSize(), color = MaterialTheme.colorScheme.background) {
            FeedArtifactPager(listOf(file), 0, close)
        }
    }
}

internal fun chiefDecodeImage(resolver: ContentResolver, uri: Uri, limit: Int): Bitmap =
    ImageDecoder.decodeBitmap(ImageDecoder.createSource(resolver, uri)) { decoder, info, _ ->
        val largest = maxOf(info.size.width, info.size.height)
        if (largest > limit) {
            fun scale(px: Int) = (px.toLong() * limit / largest).toInt().coerceAtLeast(1)
            decoder.setTargetSize(scale(info.size.width), scale(info.size.height))
        }
    }

/** Display a fixed tile while bytes arrive. Never use a content provider's label as a path. */
@Composable
internal fun ChiefAttachmentCard(
    file: FeedArtifact,
    poster: Uri?,
    compact: Boolean = false,
    showing: Boolean = false,
    loading: Boolean = false,
    width: Int = 0,
    height: Int = 0,
    close: () -> Unit = {},
    open: () -> Unit,
) {
    val image = file.kind == FeedArtifactKind.Image
    val video = file.kind == FeedArtifactKind.Video
    if (!image && !video) {
        Row(verticalAlignment = Alignment.CenterVertically, modifier = Modifier.widthIn(max = 235.dp)
            .clip(RoundedCornerShape(18.dp)).background(MaterialTheme.colorScheme.surface)
            .testTag("chief.media.file")
            .semantics { contentDescription = file.name }
            .clickable(onClick = open).padding(11.dp)) {
            Icon(Icons.Outlined.InsertDriveFile, null, tint = MaterialTheme.colorScheme.primary)
            Spacer(Modifier.width(8.dp))
            Text(file.name, maxLines = 2, fontSize = 15.sp, overflow = TextOverflow.Ellipsis)
        }
        if (showing) ChiefPreviewSheet(file, close)
        return
    }
    val context = LocalContext.current.applicationContext
    val movie = video && poster != null && poster == file.uri
    val result by key(poster, movie) {
        produceState<Result<Bitmap>?>(null) {
            if (poster == null) return@produceState
            value = withContext(Dispatchers.IO) {
                runCatching {
                    if (movie) {
                        val media = MediaMetadataRetriever()
                        try {
                            media.setDataSource(context, poster)
                            requireNotNull(media.getScaledFrameAtTime(
                                -1L, MediaMetadataRetriever.OPTION_CLOSEST_SYNC, 580, 580))
                        } finally {
                            media.release()
                        }
                    } else chiefDecodeImage(context.contentResolver, poster, 580)
                }
            }
        }
    }
    val thumb = result?.getOrNull()
    val aspect = when {
        width > 0 && height > 0 -> width.toFloat() / height
        video -> 16f / 9f
        else -> 4f / 3f
    }.coerceIn(.5f, 2f)
    val maxWidth = if (compact) 188f else 235f
    val maxHeight = if (compact) 72f else 275f
    val tileWidth = minOf(maxWidth, maxHeight * aspect)
    var anchor by remember { mutableStateOf(Rect.Zero) }
    val visible = showing && file.uri != null && !anchor.isEmpty
    Box(
        Modifier.width(tileWidth.dp).aspectRatio(aspect)
            .onGloballyPositioned { anchor = Rect(it.positionOnScreen(), it.size.toSize()) }
            .clip(RoundedCornerShape(18.dp)).testTag(if (compact) "chief.media.draft" else "chief.media.bubble")
            .clickable(enabled = !visible, onClick = open),
        contentAlignment = Alignment.Center,
    ) {
        // Remove the original image for the whole flight, retaining its place in the transcript.
        if (!visible) {
            if (thumb != null) {
                Image(thumb.asImageBitmap(), file.name,
                    if (compact) Modifier.fillMaxSize().testTag("chief.media.thumbnail") else Modifier.fillMaxSize(),
                    contentScale = ContentScale.Crop)
            } else if (loading || (poster != null && result == null)) {
                ChiefLoadingTile()
            } else {
                Box(Modifier.fillMaxSize().background(MaterialTheme.colorScheme.surfaceVariant),
                    contentAlignment = Alignment.Center) {
                    if (image) Icon(Icons.Outlined.Image, "Photo unavailable", Modifier.size(34.dp))
                }
            }
            if (video) ChiefPlayButton()
        }
    }
    if (visible) ChiefMediaViewer(file, anchor, thumb, close)
}

@Composable
internal fun ChiefRemoteAttachment(session: ChiefSession, file: JSONObject) {
    val context = LocalContext.current.applicationContext
    val identity = LocalIdentity.current
    val live = LocalLive.current
    val currentMac by live.macId.collectAsState()
    val mac = session.macId
    val id = session.conversationId
    val name = safeFeedArtifactName(file.text("name") ?: "Attachment")
    val mime = file.text("mime_type")
    val kind = when {
        mime?.startsWith("video/") == true -> FeedArtifactKind.Video
        mime?.startsWith("image/") == true -> FeedArtifactKind.Image
        else -> feedArtifactKind(name, mime)
    }
    if (session.demo || LocalDemo.current || id == null || mac == null || mac != currentMac) {
        Text(name, color = MaterialTheme.colorScheme.onSurfaceVariant)
        return
    }

    key(session, id, file.text("hash"), mac) {
        val video = kind == FeedArtifactKind.Video
        val image = kind == FeedArtifactKind.Image
        val hasPoster = video && file.optJSONObject("poster") != null
        val autoLoad = image && file.optLong("byte_count") in 1L..(32L shl 20)
        val scratch = remember { File(context.cacheDir, "previews/${UUID.randomUUID()}") }
        DisposableEffect(scratch) {
            onDispose { if (scratch.exists()) scratch.deleteRecursively() }
        }
        var preview by remember { mutableStateOf(false) }
        var retry by remember { mutableIntStateOf(0) }
        var full by remember { mutableStateOf<Uri?>(null) }
        var poster by remember { mutableStateOf<Uri?>(null) }
        var failed by remember { mutableStateOf(false) }
        var loading by remember { mutableStateOf(false) }
        // Fetch stills and posters as their rows become visible. A video or
        // arbitrary file is fetched only when the person opens it.
        LaunchedEffect(preview, retry) {
            if (full != null || (!preview && !autoLoad && (!hasPoster || poster != null))) return@LaunchedEffect
            val small = !preview && hasPoster
            loading = true
            failed = false
            try {
                val owner = identity.session().getString("id")
                val copy = readChiefMedia(session.media::request, File(context.cacheDir, "previews"),
                    owner, mac, id, file, poster = small, transientDir = scratch)
                currentCoroutineContext().ensureActive()
                check(owner == identity.session().getString("id") && mac == live.macId.value)
                val uri = FileProvider.getUriForFile(context, context.packageName + ".files", copy)
                if (small) poster = uri else full = uri
            } catch (cancel: CancellationException) {
                throw cancel
            } catch (_: Exception) {
                failed = true
            } finally {
                loading = false
            }
        }
        val artifact = FeedArtifact(name, kind, uri = full, mime = mime, size = file.optLong("byte_count"))
        Column {
            ChiefAttachmentCard(artifact, if (video) poster ?: full else full,
                showing = preview && full != null, loading = loading,
                width = file.optInt("width"), height = file.optInt("height"), close = {
                    preview = false
                    if (scratch.exists()) {
                        full = null
                        scratch.deleteRecursively()
                    }
                }) {
                preview = true
                if (failed) retry++
            }
            if (loading) {
                LinearProgressIndicator(Modifier.width(164.dp))
                if (preview) TextButton(onClick = { preview = false }) { Text(stringResource(R.string.ios_settings_mobile_signout_confirm_cancel)) }
            } else if (failed) {
                TextButton(onClick = { retry++ }) { Text("Couldn’t load attachment. Retry") }
            }
        }

    }
}

/** Exercises the same content resolver, thumbnail and playback sheet as a picked attachment. */
@Composable
internal fun ChiefDraftMediaDemo(attach: (String) -> Unit) {
    if (!LocalDemo.current) return
    val context = LocalContext.current.applicationContext
    val dark = MaterialTheme.colorScheme.background.luminance() < .5f
    val callback by rememberUpdatedState(attach)
    LaunchedEffect(Unit) {
        val folder = File(context.cacheDir, "previews/${UUID.randomUUID()}")
        try {
            val uri = withContext(Dispatchers.IO) {
                val file = File(folder, "terminal.jpg")
                if (!folder.mkdirs()) return@withContext null
                val image = if (dark) R.drawable.onboarding_terminal_dark else R.drawable.onboarding_terminal_light
                context.resources.openRawResource(image).use { input ->
                    file.outputStream().use { output -> input.copyTo(output) }
                }
                FileProvider.getUriForFile(context, context.packageName + ".files", file)
            }
            if (uri != null) {
                callback(uri.toString())
                awaitCancellation()
            }
        } catch (_: java.io.IOException) {
            // Leave the regular photo picker available when the cache is full.
        } finally {
            withContext(NonCancellable + Dispatchers.IO) { folder.deleteRecursively() }
        }
    }
}

/** Deterministic two-item fixture for the real composer multi-selection path.
 * It uses FileProvider content URIs exactly like a system picker result, while
 * keeping instrumentation independent of the user's media library. */
@Composable
internal fun ChiefDraftMediaMultiDemo(attach: (List<String>) -> Unit) {
    if (!LocalDemo.current) return
    val context = LocalContext.current.applicationContext
    val dark = MaterialTheme.colorScheme.background.luminance() < .5f
    val callback by rememberUpdatedState(attach)
    LaunchedEffect(Unit) {
        val folder = File(context.cacheDir, "previews/${UUID.randomUUID()}")
        try {
            val uris = withContext(Dispatchers.IO) {
                if (!folder.mkdirs()) return@withContext emptyList<String>()
                listOf("terminal.jpg", "terminal-copy.jpg").mapIndexedNotNull { index, name ->
                    val file = File(folder, name)
                    val image = if (dark xor (index == 1)) R.drawable.onboarding_terminal_dark else R.drawable.onboarding_terminal_light
                    context.resources.openRawResource(image).use { input ->
                        file.outputStream().use { output -> input.copyTo(output) }
                    }
                    runCatching { FileProvider.getUriForFile(context, context.packageName + ".files", file).toString() }.getOrNull()
                }
            }
            if (uris.isNotEmpty()) {
                callback(uris)
                awaitCancellation()
            }
        } catch (_: java.io.IOException) {
            // Keep the regular photo picker available when the cache is full.
        } finally {
            withContext(NonCancellable + Dispatchers.IO) { folder.deleteRecursively() }
        }
    }
}
