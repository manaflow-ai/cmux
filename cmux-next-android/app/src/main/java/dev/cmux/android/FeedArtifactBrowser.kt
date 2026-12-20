package dev.cmux.android

import android.net.Uri
import androidx.activity.compose.BackHandler
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.*
import androidx.compose.foundation.gestures.detectHorizontalDragGestures
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.grid.GridCells
import androidx.compose.foundation.lazy.grid.LazyVerticalGrid
import androidx.compose.foundation.lazy.grid.items
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.graphics.luminance
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalClipboardManager
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.core.content.FileProvider
import java.io.File
import java.util.UUID
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.withContext

private const val DEMO_IMAGE = -2

@Composable
internal fun FeedArtifacts(
    start: String,
    back: () -> Unit,
    surface: FeedArtifactSurface = FeedArtifactSurface.Feed,
    references: List<FeedArtifact>? = null,
) {
    val demo = LocalDemo.current
    val live = LocalLive.current
    val mac by live.macId.collectAsState()
    val palette = MaterialTheme.colorScheme
    val context = LocalContext.current.applicationContext
    val resolver = context.contentResolver
    val surfacePlan = feedArtifactSurfacePlan(surface)
    var grid by rememberSaveable(start, surface) { mutableStateOf(surfacePlan.showGrid && start.endsWith("-grid")) }
    var folderPath by rememberSaveable(start, mac) { mutableStateOf<String?>(null) }
    val directory = folderPath != null
    var scene by rememberSaveable(start) { mutableStateOf(if (demo) start else "feed-artifacts") }
    var preview by rememberSaveable(start, mac) {
        mutableIntStateOf(when {
            !demo -> -1
            start.endsWith("-preview") -> 0
            start.endsWith("-markdown") -> 1
            start.endsWith("-code") -> 2
            start.endsWith("-image") -> DEMO_IMAGE
            else -> -1
        })
    }
    var filter by rememberSaveable(directory, start) { mutableStateOf(FeedArtifactFilter.All) }
    var local by remember { mutableStateOf(emptyList<FeedArtifact>()) }
    var selected by remember { mutableStateOf(emptyList<Uri>()) }
    var pickerError by remember { mutableStateOf(false) }
    val picker = rememberLauncherForActivityResult(ActivityResultContracts.OpenMultipleDocuments()) { items ->
        if (items.isNotEmpty()) {
            pickerError = false
            selected = (selected + items.filter { it.scheme == "content" }).distinct()
            filter = FeedArtifactFilter.All
        }
    }
    LaunchedEffect(selected) {
        local = withContext(Dispatchers.IO) {
            selected.mapNotNull { file ->
                runCatching { resolver.feedArtifact(file) }.getOrNull()
            }
        }
        if (local.size != selected.size) pickerError = true
    }
    val upload = scene.endsWith("-upload")
    // Exercise the real file reader and attachment chip with the same bundled tour asset in demo.
    val dark = palette.background.luminance() < .5f
    var sample by remember(dark, scene) { mutableStateOf<FeedArtifact?>(null) }
    LaunchedEffect(demo, dark, scene, surface) {
        if (!demo || surface == FeedArtifactSurface.Agent || scene.endsWith("-empty") ||
            scene.endsWith("-loading")) return@LaunchedEffect
        val folder = File(context.cacheDir, "previews/${UUID.randomUUID()}")
        try {
            sample = withContext(Dispatchers.IO) {
                pruneFeedArtifactCopies(context)
                val imageName = if (surface == FeedArtifactSurface.Terminal) "terminal.png" else "terminal.jpg"
                val file = File(folder, imageName)
                if (!folder.mkdirs()) throw java.io.IOException()
                val image = if (dark) R.drawable.onboarding_terminal_dark else R.drawable.onboarding_terminal_light
                context.resources.openRawResource(image).use { input ->
                    file.outputStream().use { output -> input.copyTo(output) }
                }
                val uri = FileProvider.getUriForFile(context, context.packageName + ".files", file)
                resolver.feedArtifact(uri).copy(
                    reference = if (surface == FeedArtifactSurface.Terminal) "screenshots/terminal.png" else "screenshots/terminal.jpg",
                )
            }
            if (upload) sample?.uri?.let { selected = listOf(it) }
            awaitCancellation()
        } catch (_: java.io.IOException) {
            pickerError = true
        } finally {
            withContext(NonCancellable + Dispatchers.IO) { folder.deleteRecursively() }
        }
    }
    val uploads = rememberFeedArtifactUploads(if (upload) selected else emptyList())
    val base = remember(demo, scene, folderPath, mac, live, sample, surface, references) {
        when {
            !demo && directory -> {
                // A directory reference can show files already named by the session.
                // The Mac's file-preview service does not enumerate its filesystem.
                val prefix = requireNotNull(folderPath).trimEnd('/') + "/"
                references.orEmpty().filter { it.reference.startsWith(prefix) && it.kind != FeedArtifactKind.Directory }
            }
            !demo -> references.orEmpty().filter { it.macId == mac }
            directory -> feedArtifactDocs
            scene.endsWith("-empty") || upload -> emptyList()
            surface == FeedArtifactSurface.Terminal -> {
                references?.takeIf { it.isNotEmpty() } ?: feedArtifactTerminalSamples.map { item ->
                    sample?.takeIf { it.reference == item.reference } ?: item
                }
            }
            surface == FeedArtifactSurface.Agent -> {
                references?.takeIf { it.isNotEmpty() } ?: feedArtifactAgentSamples
            }
            else -> references?.takeIf { it.isNotEmpty() } ?: (feedArtifactSamples + listOfNotNull(sample))
        }
    }
    val items = if (directory) base else local + base
    val filtered = items.filter { filter.accepts(it.kind) }
    val files = filtered.filterNot { it.kind == FeedArtifactKind.Directory }
    val close: () -> Unit = {
        when {
            preview >= 0 || preview == DEMO_IMAGE -> preview = -1
            directory -> folderPath = null
            else -> back()
        }
    }
    BackHandler { close() }
    // Resolve the requested image after its FileProvider copy is ready. Its list
    // index changes when new fixtures are added or a conversation supplies files.
    if (preview == DEMO_IMAGE) {
        if (pickerError) ArtifactMessage("Can’t open this file", "Couldn’t prepare the image.")
        else if (sample == null) Box(Modifier.fillMaxSize(), contentAlignment = Alignment.Center) { CmuxSpinner(role = "page") }
        else FeedArtifactPager(listOfNotNull(sample), 0) { preview = -1 }
        return
    }
    if (preview in files.indices) {
        FeedArtifactPager(files, preview) { preview = -1 }
        return
    }
    val choose: (FeedArtifact) -> Unit = { file ->
        if (file.kind == FeedArtifactKind.Directory) folderPath = file.reference else preview = files.indexOf(file)
    }
    Column(Modifier.fillMaxSize().background(palette.background)) {
        Row(Modifier.fillMaxWidth().padding(horizontal = 10.dp, vertical = 4.dp), verticalAlignment = Alignment.CenterVertically) {
            if (directory) IconButton({ folderPath = null }) { Icon(Icons.Outlined.ArrowBack, "Back") }
            if (surfacePlan.showGrid && !directory) {
                IconButton({ grid = !grid }, Modifier.testTag("artifacts.layout")) {
                    Icon(if (grid) Icons.Outlined.FormatListBulleted else Icons.Outlined.GridView, if (grid) "List" else "Grid")
                }
            }
            val title = if (directory) folderPath.orEmpty().trimEnd('/').substringAfterLast('/')
                else if (upload) "Attachments" else feedArtifactSurfacePlan(surface, directory).title
            Text(title, Modifier.weight(1f), maxLines = 1, overflow = TextOverflow.Ellipsis, textAlign = TextAlign.Center,
                fontSize = 17.sp, fontWeight = FontWeight.SemiBold)
            if (!directory && (surfacePlan.showPicker || upload)) IconButton({
                try { picker.launch(arrayOf("*/*")) } catch (_: android.content.ActivityNotFoundException) { pickerError = true }
            }) { Icon(Icons.Outlined.Add, "Choose files") }
            IconButton(back) { Icon(Icons.Outlined.Check, "Done", tint = palette.primary) }
        }
        if (pickerError) Text("Couldn’t open this selection.", Modifier.padding(horizontal = 20.dp), color = palette.error)
        if (upload) FeedArtifactStrip(uploads) { uri -> selected = selected - uri }
        when {
            scene.endsWith("-loading") -> {
                Box(Modifier.fillMaxSize(), contentAlignment = Alignment.Center) { CmuxSpinner(role = "page") }
                return@Column
            }
            scene.endsWith("-error") || scene.endsWith("-unavailable") -> {
                ArtifactMessage(
                    "Can’t open this file",
                    if (scene.endsWith("-error")) "Couldn’t read this file from your Mac." else "Connect to your Mac to preview this.",
                ) {
                    TextButton({ scene = "feed-artifacts" }, Modifier.testTag("artifact.retry")) { Text("Try Again") }
                }
                return@Column
            }
        }
        Row(Modifier.horizontalScroll(rememberScrollState()).padding(horizontal = 20.dp, vertical = 4.dp),
            horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            feedArtifactSurfacePlan(surface, directory).filters.forEach { option ->
                if (option == FeedArtifactFilter.All || items.any { option.accepts(it.kind) }) {
                    val chosen = option == filter
                    Box(
                        Modifier.heightIn(min = 44.dp).clip(CircleShape)
                            .testTag("artifacts.filter.$option")
                            .selectable(chosen, role = Role.Tab) { filter = option },
                        contentAlignment = Alignment.Center,
                    ) {
                        Text(
                            if (option == FeedArtifactFilter.All) "All ${items.size}" else option.name,
                            Modifier.clip(CircleShape).background(palette.onBackground.copy(alpha = if (chosen) .16f else .06f))
                                .padding(horizontal = 14.dp, vertical = 7.dp),
                            fontSize = 15.sp, fontWeight = FontWeight.Medium,
                        )
                    }
                }
            }
        }
        when {
            directory && filtered.isEmpty() -> ArtifactMessage("Open a file inside this folder.", folderPath.orEmpty())
            filtered.isEmpty() -> ArtifactMessage("Nothing referenced",
                if (upload) "Add files to prepare an attachment." else "Files and links from this session appear here.")
            grid && surfacePlan.showGrid -> LazyVerticalGrid(
                GridCells.Adaptive(160.dp), modifier = Modifier.testTag("artifacts.grid"),
                contentPadding = PaddingValues(horizontal = 20.dp, vertical = 8.dp),
                horizontalArrangement = Arrangement.spacedBy(8.dp), verticalArrangement = Arrangement.spacedBy(12.dp),
            ) {
                items(filtered) { item -> ArtifactCell(item, true) { choose(item) } }
            }
            else -> LazyColumn(Modifier.testTag("artifacts.list")) {
                items(filtered) { item ->
                    ArtifactCell(item, false) { choose(item) }
                    HorizontalDivider(Modifier.padding(start = 60.dp), thickness = .5.dp)
                }
            }
        }
    }
}

@Composable
private fun ArtifactMessage(title: String, description: String, action: @Composable () -> Unit = {}) {
    Column(Modifier.fillMaxSize().padding(28.dp), verticalArrangement = Arrangement.Center,
        horizontalAlignment = Alignment.CenterHorizontally) {
        Icon(Icons.Outlined.FindInPage, null, Modifier.size(46.dp), tint = MaterialTheme.colorScheme.onSurfaceVariant)
        Spacer(Modifier.height(12.dp))
        Text(title, fontSize = 20.sp, fontWeight = FontWeight.SemiBold, textAlign = TextAlign.Center)
        Text(description, Modifier.padding(vertical = 8.dp), textAlign = TextAlign.Center, color = MaterialTheme.colorScheme.onSurfaceVariant)
        action()
    }
}

private fun FeedArtifact.icon(): ImageVector = when (kind) {
    FeedArtifactKind.Directory -> Icons.Outlined.Folder
    FeedArtifactKind.Image -> Icons.Outlined.Photo
    FeedArtifactKind.Video -> Icons.Outlined.PlayCircle
    FeedArtifactKind.Audio -> Icons.Outlined.GraphicEq
    FeedArtifactKind.Html -> Icons.Outlined.Language
    FeedArtifactKind.Code -> Icons.Outlined.Code
    FeedArtifactKind.Link -> Icons.Outlined.Link
    FeedArtifactKind.Pdf -> Icons.Outlined.PictureAsPdf
    else -> Icons.Outlined.Description
}

@OptIn(ExperimentalFoundationApi::class)
@Composable
internal fun ArtifactCell(file: FeedArtifact, grid: Boolean, open: () -> Unit) {
    // Metadata can finish loading while the person holds Copy Path. It does not change
    // the action's identity. A replacement file at the same list position must dismiss it.
    val owner = file.menuOwner()
    var menu by remember(owner) { mutableStateOf(false) }
    var copy by remember(owner) { mutableStateOf(false) }
    val clipboard = LocalClipboardManager.current
    val muted = MaterialTheme.colorScheme.onSurfaceVariant
    val copyPath = remember(owner, clipboard) {
        {
            clipboard.setText(AnnotatedString(file.reference))
            menu = false
            copy = false
        }
    }
    val action = Modifier.combinedClickable(onClick = { if (copy) copy = false else open() }, onLongClick = { menu = true })
    Box {
        if (grid) {
            Column(action) {
                ArtifactThumbnail(file)
                Row(Modifier.padding(top = 6.dp)) {
                    Icon(file.icon(), null, Modifier.size(16.dp), tint = muted)
                    Spacer(Modifier.width(5.dp))
                    Text(file.name, fontSize = 13.sp, maxLines = 2, overflow = TextOverflow.Ellipsis)
                }
                file.detail?.let { Text(it, color = muted, fontSize = 12.sp) }
            }
        } else {
            Row(
                Modifier.fillMaxWidth().pointerInput(file) {
                    var dx = 0f
                    detectHorizontalDragGestures(
                        onDragStart = { dx = 0f },
                        onDragEnd = { if (kotlin.math.abs(dx) >= 30.dp.toPx()) copy = dx < 0 },
                    ) { _, amount -> dx += amount }
                }.then(action).padding(start = 20.dp).heightIn(min = 62.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Icon(file.icon(), null, Modifier.width(28.dp))
                Spacer(Modifier.width(12.dp))
                Column(Modifier.weight(1f).padding(vertical = 8.dp)) {
                    Text(file.name, fontSize = 17.sp, maxLines = 1, overflow = TextOverflow.Ellipsis)
                    Text(listOfNotNull(file.detail, file.location).joinToString(" · "), fontSize = 13.sp,
                        maxLines = 1, color = muted, overflow = TextOverflow.Ellipsis)
                }
                if (copy) TextButton(onClick = copyPath) { Text("Copy Path") }
                else Icon(Icons.Outlined.ChevronRight, null, Modifier.padding(end = 15.dp).size(17.dp), tint = muted)
            }
        }
        ArtifactPathMenu(menu, copyPath) { menu = false }
    }
}

internal data class ArtifactMenuOwner(val mac: String?, val path: String?, val reference: String, val uri: Uri?)

internal fun FeedArtifact.menuOwner() = ArtifactMenuOwner(macId, pathOnMac, reference, uri)

@Composable
private fun ArtifactPathMenu(open: Boolean, copyPath: () -> Unit, dismiss: () -> Unit) {
    DropdownMenu(expanded = open, onDismissRequest = dismiss) {
        DropdownMenuItem(text = { Text("Copy Path") }, onClick = copyPath)
    }
}

@Composable
private fun ArtifactThumbnail(file: FeedArtifact) {
    val resolver = LocalContext.current.contentResolver
    val palette = MaterialTheme.colorScheme
    val image by produceState<android.graphics.Bitmap?>(null, file) {
        value = null
        val uri = file.uri ?: return@produceState
        if (file.kind == FeedArtifactKind.Image || file.kind == FeedArtifactKind.Video) {
            value = withContext(Dispatchers.IO) {
                runCatching {
                    if (android.os.Build.VERSION.SDK_INT >= 29) resolver.loadThumbnail(uri, android.util.Size(420, 420), null)
                    else android.graphics.ImageDecoder.decodeBitmap(android.graphics.ImageDecoder.createSource(resolver, uri)) { decoder, info, _ ->
                        decoder.setTargetSampleSize((maxOf(info.size.width, info.size.height) / 420).coerceAtLeast(1))
                    }
                }.getOrNull()
            }
        }
    }
    Box(
        Modifier.fillMaxWidth().aspectRatio(1f).clip(RoundedCornerShape(16.dp)).background(palette.surface),
        contentAlignment = Alignment.Center,
    ) {
        val bitmap = image
        when {
            bitmap != null -> Image(bitmap.asImageBitmap(), null, Modifier.fillMaxSize(), contentScale = ContentScale.Crop)
            file.text != null -> Text(file.text.lineSequence().take(12).joinToString("\n"), Modifier.align(Alignment.TopStart).padding(10.dp),
                maxLines = 12, lineHeight = 11.sp, fontSize = 8.sp, fontFamily = FontFamily.Monospace, color = palette.onSurfaceVariant)
            else -> Icon(file.icon(), null, Modifier.size(32.dp), tint = palette.onSurfaceVariant)
        }
    }
}
