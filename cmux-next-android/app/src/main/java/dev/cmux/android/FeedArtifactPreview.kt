package dev.cmux.android

import android.content.ContentResolver
import android.content.Context
import android.content.Intent
import android.graphics.Bitmap
import android.graphics.ImageDecoder
import android.graphics.pdf.PdfRenderer
import android.net.Uri
import android.webkit.WebResourceRequest
import android.webkit.WebResourceResponse
import android.webkit.WebView
import android.webkit.WebViewClient
import android.widget.MediaController
import android.widget.VideoView
import androidx.activity.compose.BackHandler
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.*
import androidx.compose.foundation.gestures.*
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.pager.HorizontalPager
import androidx.compose.foundation.pager.rememberPagerState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.clipToBounds
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.graphics.luminance
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.layout.onSizeChanged
import androidx.compose.ui.platform.LocalClipboardManager
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.CustomAccessibilityAction
import androidx.compose.ui.semantics.customActions
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.buildAnnotatedString
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.IntSize
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.viewinterop.AndroidView
import java.io.ByteArrayOutputStream
import java.io.IOException
import java.io.InputStream
import java.net.URI
import kotlin.math.max
import kotlin.math.min
import kotlin.math.roundToInt
import kotlinx.coroutines.*

internal fun artifactPreviewUrl(value: String): String? {
    if (value.any { it.isISOControl() }) return null
    val uri = runCatching { URI(value) }.getOrNull() ?: return null
    return value.takeIf {
        uri.scheme?.lowercase() in setOf("http", "https") && !uri.host.isNullOrBlank() && uri.rawUserInfo == null
    }
}

/** A provider's size can be absent or stale. Stop at the first byte over the limit. */
internal fun artifactPreviewText(input: InputStream, limit: Int): String? {
    require(limit >= 0)
    val bytes = ByteArrayOutputStream()
    val buffer = ByteArray(8192)
    while (bytes.size() < limit) {
        val count = input.read(buffer, 0, min(buffer.size, limit - bytes.size()))
        if (count < 0) break
        if (count == 0 || (0 until count).any { buffer[it] == 0.toByte() }) return null
        bytes.write(buffer, 0, count)
    }
    if (bytes.size() == limit && input.read() != -1) return null
    return try {
        bytes.toByteArray().decodeToString(throwOnInvalidSequence = true).removePrefix("\uFEFF")
    } catch (_: java.nio.charset.CharacterCodingException) {
        null
    }
}

internal fun artifactPreviewScale(scale: Float, zoom: Float) = (scale * zoom).coerceIn(1f, 4f)
internal fun artifactPreviewDismiss(scale: Float, downDp: Float) = scale <= 1.01f && downDp > 120f

@Composable
internal fun FeedArtifactPreview(files: List<Uri>, initialIndex: Int, back: () -> Unit) {
    val resolver = LocalContext.current.contentResolver
    var attempt by remember { mutableIntStateOf(0) }
    key(files, attempt) {
        val result by produceState<Result<List<FeedArtifact>>?>(null) {
            value = withContext(Dispatchers.IO) {
                runCatching { files.map { resolver.feedArtifact(it) } }
            }
        }
        val items = result?.getOrNull()
        if (items == null) {
            BackHandler(onBack = back)
            Column(Modifier.fillMaxSize()) {
                IconButton(back) { Icon(Icons.Outlined.Close, "Close") }
                if (result == null) PreviewLoading()
                else PreviewNotice("Can’t open this selection.") { attempt++ }
            }
        } else FeedArtifactPager(items, initialIndex, back)
    }
}

@Composable
internal fun FeedArtifactPager(items: List<FeedArtifact>, initialIndex: Int, back: () -> Unit) {
    BackHandler(onBack = back)
    if (items.isEmpty()) {
        Column(Modifier.fillMaxSize()) {
            IconButton(back) { Icon(Icons.Outlined.Close, "Close") }
            PreviewNotice("Nothing referenced")
        }
        return
    }
    val pager = rememberPagerState(initialPage = initialIndex.coerceIn(items.indices)) { items.size }
    HorizontalPager(pager, Modifier.fillMaxSize().background(MaterialTheme.colorScheme.background)) { page ->
        val item = items[page]
        // A partially revealed neighbor must not read a path from the Mac.
        if (page == pager.settledPage) key(item) {
            var attempt by remember { mutableIntStateOf(0) }
            val result by rememberResolvedArtifact(item, attempt)
            val file = result?.getOrNull()
            Column(Modifier.fillMaxSize()) {
                if (file == null) {
                    PreviewBar(item, page, items.size, back, false)
                    if (result == null) PreviewLoading()
                    else PreviewNotice(result?.exceptionOrNull()?.message ?: "Can’t open this file.") { attempt++ }
                } else key(file, attempt) {
                    PreviewPage(file, page, items.size, back) { attempt++ }
                }
            }
        } else PreviewLoading()
    }
}

@Composable
private fun PreviewLoading() {
    Box(Modifier.fillMaxSize().testTag("artifact.loading"), contentAlignment = Alignment.Center) {
        CmuxSpinner(Modifier.size(30.dp), strokeWidth = 2.dp, role = "page")
    }
}

@Composable
private fun PreviewNotice(message: String, retry: (() -> Unit)? = null) {
    Column(
        Modifier.fillMaxSize().padding(24.dp),
        horizontalAlignment = Alignment.CenterHorizontally,
        verticalArrangement = Arrangement.Center,
    ) {
        Icon(Icons.Outlined.InsertDriveFile, null, Modifier.size(36.dp), tint = MaterialTheme.colorScheme.onSurfaceVariant)
        Text(message, Modifier.padding(top = 12.dp), textAlign = TextAlign.Center)
        if (retry != null) TextButton(retry, Modifier.testTag("artifact.retry")) { Text("Try Again") }
    }
}

private val textKinds = setOf(
    FeedArtifactKind.Text, FeedArtifactKind.Markdown, FeedArtifactKind.Code, FeedArtifactKind.Html,
)
private const val TEXT_LIMIT = 24 shl 20

@Composable
private fun PreviewPage(file: FeedArtifact, page: Int, count: Int, back: () -> Unit, retry: () -> Unit) {
    val resolver = LocalContext.current.contentResolver
    val uri = file.uri?.takeIf { it.scheme == ContentResolver.SCHEME_CONTENT }
    val needsText = file.kind in textKinds && file.text == null && file.size != 0L
    val loaded by produceState<Result<String?>?>(null) {
        if (needsText && uri != null) {
            value = withContext(Dispatchers.IO) {
                runCatching {
                    val stream = resolver.openInputStream(uri) ?: throw IOException()
                    stream.use { artifactPreviewText(it, TEXT_LIMIT) }
                }
            }
        }
    }
    val text = file.text ?: loaded?.getOrNull()
    val empty = file.size == 0L || text == ""
    val link = file.kind == FeedArtifactKind.Link
    val available = !empty && (uri != null || text != null || (link && artifactPreviewUrl(file.reference) != null))
    var source by rememberSaveable { mutableStateOf(false) }
    PreviewBar(file, page, count, back, available, text, source) { source = it }
    when {
        empty -> PreviewNotice("This file is empty")
        !available || loaded?.isFailure == true -> PreviewNotice("Can’t open this file.") { retry() }
        needsText && loaded == null -> PreviewLoading()
        text != null -> when {
            !source && file.kind == FeedArtifactKind.Html && text.length <= 1_000_000 ->
                OfflineHtml(text, file.name.endsWith(".svg", ignoreCase = true))
            !source && file.kind == FeedArtifactKind.Markdown && text.length <= 200_000 ->
                AgentMarkdown(text, Modifier.fillMaxSize().verticalScroll(rememberScrollState()).padding(16.dp))
            else -> SourcePreview(text, file)
        }
        link -> PreviewLink(file, retry, back)
        uri == null -> PreviewNotice("Can’t open this file.")
        file.kind == FeedArtifactKind.Image -> ImagePreview(uri, file.name, back, retry)
        file.kind == FeedArtifactKind.Pdf -> PdfPreview(uri, file.name, retry)
        file.kind == FeedArtifactKind.Audio || file.kind == FeedArtifactKind.Video -> MediaPreview(uri, file.name, file.kind == FeedArtifactKind.Video, retry)
        else -> PreviewNotice("Preview unavailable. Use More to open, share or save this file.")
    }
}

private fun previewReadIntent(uri: Uri, mime: String) = Intent(Intent.ACTION_VIEW)
    .setDataAndType(uri, mime).addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)

private fun Context.openPreviewIntent(intent: Intent, onFailure: () -> Unit) {
    try {
        startActivity(Intent.createChooser(intent, null))
    } catch (_: android.content.ActivityNotFoundException) {
        onFailure()
    } catch (_: SecurityException) {
        onFailure()
    }
}

/** Only the actions available at the instant More opened. Never retain the file contents
 * in menu state. A tap still requires the current file to offer that action. */
internal data class ArtifactPreviewMenu(
    val available: Boolean, val hasLink: Boolean, val hasUri: Boolean, val hasText: Boolean,
) {
    val open get() = available && (hasLink || hasUri)
    val share get() = available && (hasUri || hasLink || hasText)
    val save get() = available && (hasUri || hasText)
    val copyContents get() = available && hasText
}

@Composable
internal fun PreviewBar(
    file: FeedArtifact,
    page: Int,
    count: Int,
    back: () -> Unit,
    available: Boolean,
    text: String? = null,
    source: Boolean = false,
    setSource: (Boolean) -> Unit = {},
) {
    val color = MaterialTheme.colorScheme
    val clipboard = LocalClipboardManager.current
    val context = LocalContext.current
    val resolver = context.contentResolver
    val scope = rememberCoroutineScope()
    val uri = file.uri?.takeIf { it.scheme == ContentResolver.SCHEME_CONTENT }
    val mime = file.mime ?: if (text != null) "text/plain" else "application/octet-stream"
    val link = if (file.kind == FeedArtifactKind.Link) artifactPreviewUrl(file.reference) else null
    var error by remember { mutableStateOf<String?>(null) }
    val offered = remember(available, link != null, uri != null, text != null) {
        ArtifactPreviewMenu(available, link != null, uri != null, text != null)
    }
    var more by remember(file.menuOwner()) { mutableStateOf<ArtifactPreviewMenu?>(null) }
    val save = rememberLauncherForActivityResult(ActivityResultContracts.CreateDocument(mime)) { target ->
        if (target != null && (target.scheme != ContentResolver.SCHEME_CONTENT ||
                target.authority == context.packageName + ".files" || target == uri)) {
            error = "Choose a different location to save this file."
        } else if (target != null) {
            scope.launch {
                try {
                    withContext(Dispatchers.IO) {
                        val input = if (uri == null) requireNotNull(text).byteInputStream()
                            else resolver.openInputStream(uri) ?: throw IOException()
                        input.use {
                            val output = resolver.openOutputStream(target, "wt") ?: throw IOException()
                            output.use { out ->
                                val buffer = ByteArray(64 * 1024)
                                while (true) {
                                    ensureActive()
                                    val size = input.read(buffer)
                                    if (size < 0) break
                                    if (size == 0) throw IOException()
                                    out.write(buffer, 0, size)
                                }
                            }
                        }
                    }
                } catch (e: Exception) {
                    currentCoroutineContext().ensureActive()
                    error = "Couldn’t save this file."
                }
            }
        }
    }
    Row(
        Modifier.fillMaxWidth().padding(horizontal = 8.dp, vertical = 4.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        IconButton(back, Modifier.testTag("artifact.close")) { Icon(Icons.Outlined.Close, "Close") }
        Column(Modifier.weight(1f), horizontalAlignment = Alignment.CenterHorizontally) {
            Text(
                file.name, Modifier.semantics { heading() }, maxLines = 1, overflow = TextOverflow.Ellipsis,
                fontSize = 17.sp, fontWeight = FontWeight.SemiBold,
            )
            if (count > 1) Text(
                "${page + 1} of $count", Modifier.testTag("artifact.position"),
                color = color.onSurfaceVariant, fontSize = 12.sp,
            )
        }
        Row(Modifier.testTag("artifact.tools").clip(CircleShape).background(color.surface)) {
            if (available && text != null &&
                ((file.kind == FeedArtifactKind.Html && text.length <= 1_000_000) ||
                    (file.kind == FeedArtifactKind.Markdown && text.length <= 200_000))
            ) {
                IconButton({ setSource(false) }, Modifier.testTag("artifact.mode.preview").semantics { selected = !source }) {
                    Icon(Icons.Outlined.Visibility, "Preview", tint = if (!source) color.primary else color.onSurface)
                }
                IconButton({ setSource(true) }, Modifier.testTag("artifact.mode.source").semantics { selected = source }) {
                    Icon(Icons.Outlined.Code, "Source", tint = if (source) color.primary else color.onSurface)
                }
            }
            Box {
                IconButton({ more = offered }, Modifier.testTag("artifact.more")) {
                    Icon(Icons.Outlined.MoreHoriz, stringResource(R.string.ios_chief_mobile_chief_menu_more))
                }
                DropdownMenu(more != null, onDismissRequest = { more = null }) {
                    val shown = more ?: return@DropdownMenu
                    if (shown.open) DropdownMenuItem({ Text("Open in…") }, {
                        more = null
                        if (!offered.open) return@DropdownMenuItem
                        val intent = if (link != null) Intent(Intent.ACTION_VIEW, Uri.parse(link))
                            else previewReadIntent(requireNotNull(uri), mime)
                        context.openPreviewIntent(intent) { error = "Can’t open this file." }
                    })
                    if (shown.share) DropdownMenuItem({ Text("Share") }, {
                        more = null
                        if (!offered.share) return@DropdownMenuItem
                        if (uri == null && (link ?: text.orEmpty()).length > 250_000) {
                            error = "Too large to share as text. Use Save to Files instead."
                            return@DropdownMenuItem
                        }
                        val share = Intent(Intent.ACTION_SEND).apply {
                            if (uri != null) {
                                type = mime
                                putExtra(Intent.EXTRA_STREAM, uri)
                                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                            } else {
                                type = "text/plain"
                                putExtra(Intent.EXTRA_TEXT, link ?: text)
                            }
                        }
                        context.openPreviewIntent(share) { error = "Can’t share this file." }
                    })
                    if (shown.save) DropdownMenuItem({ Text("Save to Files") }, {
                        more = null
                        if (!offered.save) return@DropdownMenuItem
                        try {
                            save.launch(safeFeedArtifactName(file.name))
                        } catch (_: android.content.ActivityNotFoundException) {
                            error = "Can’t open the file picker."
                        }
                    })
                    DropdownMenuItem({
                        Text(if (shown.hasLink) stringResource(R.string.ios_agentchat_mobile_agentchat_menu_copylink) else "Copy Path")
                    }, {
                        more = null
                        clipboard.setText(AnnotatedString(file.reference))
                    })
                    if (shown.copyContents) DropdownMenuItem({ Text("Copy Contents") }, {
                        more = null
                        if (!available || text == null) return@DropdownMenuItem
                        // ClipboardManager sends the payload across Binder, with a 1 MiB transaction limit.
                        if (text.length > 250_000) error = "Too large to copy. Use Save to Files instead."
                        else clipboard.setText(AnnotatedString(text))
                    })
                }
            }
        }
    }
    error?.let { message ->
        AlertDialog(
            onDismissRequest = { error = null },
            text = { Text(message) },
            confirmButton = { TextButton({ error = null }) { Text("OK") } },
        )
    }
}

/** Links use the same per-Mac profile and URL checks as an Android browser tab.
 * Never load an inferred Mac localhost address on the phone or connect in demo. */
@Composable
private fun PreviewLink(file: FeedArtifact, retry: () -> Unit, back: () -> Unit) {
    val mac by LocalLive.current.macId.collectAsState()
    val initial = file.reference
    val owner = file.macId
    if (LocalDemo.current || owner == null || mac != owner || !BrowserUrlPolicy.isAllowed(initial)) {
        SelectionContainer { Text(initial, Modifier.padding(24.dp), color = MaterialTheme.colorScheme.primary) }
        return
    }
    val state = remember(initial, owner) { BrowserState(initial) }
    val problem = state.error
    if (problem != null) {
        PreviewNotice(problem.detail, if (problem.retryable) retry else null)
        return
    }
    Box(Modifier.fillMaxSize()) {
        AndroidView(
            factory = { context ->
                WebView(context).apply {
                    isSaveEnabled = false
                    if (assignBrowserProfile(this, owner, demo = false)) {
                        prepareBrowser(state, demo = false, preview = false, overview = back)
                        enableWebScripts()
                        loadUrl(initial)
                    } else {
                        state.error = BrowserProblem.Profile
                    }
                }
            },
            modifier = Modifier.fillMaxSize(),
            onReset = null,
            onRelease = { web ->
                if (state.error != BrowserProblem.Renderer) web.stopLoading()
                web.destroy()
                releaseBrowserProfile(web)
            },
        )
        if (state.progress in 1..99) LinearProgressIndicator(
            progress = { state.progress / 100f }, modifier = Modifier.fillMaxWidth(),
        )
    }
    state.download?.let { BrowserDownloadDialog(it, demo = false) { state.download = null } }
}

/** Isolated HTML document, no app origin, scripts, origin storage, navigation or resource fetches. */
@Composable
private fun OfflineHtml(text: String, svg: Boolean) {
    val dark = MaterialTheme.colorScheme.background.luminance() < 0.5f
    AndroidView(
        factory = { context ->
            WebView(context).apply {
                settings.apply {
                    javaScriptEnabled = false
                    allowFileAccess = false
                    allowContentAccess = false
                    blockNetworkLoads = true
                    domStorageEnabled = false
                    setSupportZoom(true)
                    builtInZoomControls = true
                    displayZoomControls = false
                }
                webViewClient = object : WebViewClient() {
                    override fun shouldOverrideUrlLoading(view: WebView, request: WebResourceRequest) = true
                    override fun shouldInterceptRequest(view: WebView, request: WebResourceRequest) =
                        WebResourceResponse("text/plain", "utf-8", "".byteInputStream())
                }
                val policy = """<meta http-equiv="Content-Security-Policy" content="default-src 'none'; img-src data:; style-src 'unsafe-inline'; form-action 'none'; base-uri 'none'">"""
                val mode = if (dark) "dark" else "light"
                val meta = """<meta name="viewport" content="width=device-width, initial-scale=1"><meta name="color-scheme" content="$mode">"""
                val style = if (svg) {
                    "<style>body{margin:0}svg{width:100vw;height:100vh}</style>"
                } else "<style>body{font:17px sans-serif}</style>"
                loadDataWithBaseURL(null, policy + meta + style + text, "text/html", "utf-8", null)
            }
        },
        modifier = Modifier.fillMaxSize(),
        onReset = null,
        onRelease = { it.stopLoading(); it.destroy() },
    )
}

private val sourceKeywords = (
    "func let var val if else for while return import struct class enum case switch match fn pub " +
        "use impl mut self Self static public private true false nil None Some async await try guard " +
        "in where const type def from export function new package name version edition mod crate as fun " +
        "when null internal interface suspend data object"
    ).split(' ').toSet()

// Possessive runs prevent pathological backtracking on long source lines.
private val sourceTokens = Regex("""//.*|#.*|"(?:[^"\\]++|\\.)*+"|'(?:[^'\\]++|\\.)*+'|</?[a-zA-Z]++|\w++""")

private fun highlightPreview(line: String, dark: Boolean) = buildAnnotatedString {
    append(line)
    if (line.length <= 4096) {
        for (match in sourceTokens.findAll(line)) {
            val token = match.value
            val color = when {
                token.startsWith("//") || token.startsWith("#") -> if (dark) 0xff99a5b0 else 0xff647080
                token.startsWith('"') || token.startsWith("'") -> if (dark) 0xffff8276 else 0xffad2121
                token.first().isDigit() -> if (dark) 0xffe0cb75 else 0xff865a00
                token in sourceKeywords -> if (dark) 0xfffc6ab0 else 0xffa41373
                token.first().isUpperCase() || token.startsWith("<") -> if (dark) 0xff62deef else 0xff006c7f
                else -> continue
            }
            addStyle(SpanStyle(color = Color(color)), match.range.first, match.range.last + 1)
        }
    }
}

@OptIn(ExperimentalFoundationApi::class)
@Composable
private fun SourcePreview(text: String, file: FeedArtifact) {
    val palette = MaterialTheme.colorScheme
    val dark = palette.background.luminance() < .5f
    val code = file.kind != FeedArtifactKind.Text
    // Split off-main, cap row length for minified sources, and only highlight visible rows.
    val rows by produceState<List<String>?>(null, text) {
        value = withContext(Dispatchers.Default) {
            val lines = mutableListOf<String>()
            for (line in text.lineSequence()) {
                ensureActive()
                if (lines.size >= 100_000) {
                    lines.add("Preview shortened. Save the file to read all lines.")
                    break
                }
                if (line.length <= 4096) lines.add(line)
                else lines.addAll(line.chunked(4096))
            }
            lines
        }
    }
    val lines = rows
    if (lines == null) PreviewLoading() else {
        val horizontal = rememberScrollState()
        val list = rememberLazyListState()
        val highlighted = file.line?.takeIf { it in 1..lines.size }
        LaunchedEffect(highlighted, list) {
            highlighted?.let {
                val viewport = list.layoutInfo.viewportSize.height
                list.requestScrollToItem(it - 1, -viewport / 2)
            }
        }
        var wrap by rememberSaveable { mutableStateOf(false) }
        var size by rememberSaveable { mutableFloatStateOf(13f) }
        val zoom = rememberTransformableState { change, _, _ -> size = (size * change).coerceIn(10f, 36f) }
        Column(Modifier.fillMaxSize().background(palette.surface)) {
            // SelectionContainer owns an internal layout. Reserve the footer before
            // measuring the scrollable code so the toggle retains its touch target.
            Box(Modifier.weight(1f).fillMaxWidth()) {
                SelectionContainer(Modifier.fillMaxSize()) {
                    LazyColumn(
                        state = list,
                        modifier = Modifier.fillMaxSize().transformable(state = zoom, canPan = { false })
                            .then(if (wrap) Modifier else Modifier.horizontalScroll(horizontal)),
                        contentPadding = PaddingValues(vertical = 12.dp, horizontal = 10.dp),
                    ) {
                        items(lines.size) { index ->
                            val line = lines[index]
                            val tint = if (index + 1 == highlighted) Color.Yellow.copy(alpha = .15f) else Color.Transparent
                            Row(Modifier.background(tint)) {
                                Text(
                                    (index + 1).toString().padStart(lines.size.toString().length),
                                    color = palette.onSurfaceVariant, fontFamily = FontFamily.Monospace,
                                    fontSize = size.sp, lineHeight = (size * 1.5f).sp, modifier = Modifier.padding(end = 16.dp),
                                )
                                Text(
                                    remember(line, dark, code) {
                                        if (code) highlightPreview(line, dark) else AnnotatedString(line)
                                    },
                                    fontFamily = FontFamily.Monospace, fontSize = size.sp, lineHeight = (size * 1.5f).sp,
                                    softWrap = wrap, color = palette.onSurface,
                                )
                            }
                        }
                    }
                }
            }
            Row(Modifier.fillMaxWidth().navigationBarsPadding(), horizontalArrangement = Arrangement.Center) {
                IconToggleButton(wrap, { wrap = it }, Modifier.testTag("artifact.wrap")) {
                    Icon(Icons.Outlined.WrapText, "Wrap lines")
                }
            }
        }
    }
}

@Composable
private fun ImagePreview(uri: Uri, label: String, back: () -> Unit, retry: () -> Unit) {
    val resolver = LocalContext.current.contentResolver
    val result by produceState<Result<Bitmap>?>(null, uri) {
        value = withContext(Dispatchers.IO) {
            runCatching {
                ImageDecoder.decodeBitmap(ImageDecoder.createSource(resolver, uri)) { decoder, info, _ ->
                    val size = info.size
                    val scale = min(1f, 2560f / max(size.width, size.height))
                    decoder.setTargetSize(max(1, (size.width * scale).roundToInt()), max(1, (size.height * scale).roundToInt()))
                }
            }
        }
    }
    val image = result?.getOrNull()
    when {
        result == null -> PreviewLoading()
        image == null -> PreviewNotice("Couldn’t decode this image.") { retry() }
        else -> PreviewBitmap(image, label, back)
    }
}

@OptIn(ExperimentalFoundationApi::class)
@Composable
private fun PreviewBitmap(bitmap: Bitmap, label: String, back: (() -> Unit)?) {
    var viewport by remember { mutableStateOf(IntSize.Zero) }
    var scale by remember { mutableFloatStateOf(1f) }
    var pan by remember { mutableStateOf(Offset.Zero) }
    var down by remember { mutableFloatStateOf(0f) }
    val density = LocalDensity.current.density
    fun bound(offset: Offset): Offset {
        val fit = min(viewport.width.toFloat() / bitmap.width, viewport.height.toFloat() / bitmap.height)
        val h = max(0f, (bitmap.width * fit * scale - viewport.width) / 2f)
        val v = max(0f, (bitmap.height * fit * scale - viewport.height) / 2f)
        return Offset(offset.x.coerceIn(-h, h), offset.y.coerceIn(-v, v))
    }
    val state = rememberTransformableState { zoom, drag, _ ->
        scale = artifactPreviewScale(scale, zoom)
        pan = bound(pan * zoom + drag)
    }
    val zoomed = scale > 1.01f
    Box(
        Modifier.fillMaxSize().clipToBounds().semantics(mergeDescendants = true) {
            customActions = listOf(CustomAccessibilityAction("Zoom in or fit") {
                scale = if (scale > 1.01f) 1f else 2.5f
                pan = Offset.Zero
                true
            })
        }.onSizeChanged {
            viewport = it
            pan = bound(pan)
        }.transformable(state = state, canPan = { zoomed })
            .pointerInput(viewport) {
                detectTapGestures(onDoubleTap = { point ->
                    scale = if (scale > 1.01f) 1f else 2.5f
                    pan = bound((Offset(viewport.width / 2f, viewport.height / 2f) - point) * scale)
                })
            }.then(
                if (back != null && !zoomed) Modifier.pointerInput(density, back) {
                    detectVerticalDragGestures(
                        onDragEnd = {
                            if (artifactPreviewDismiss(scale, down / density)) back()
                            down = 0f
                        },
                        onDragCancel = { down = 0f },
                    ) { _, amount -> down = max(0f, down + amount) }
                } else Modifier
            ),
    ) {
        Image(
            bitmap.asImageBitmap(), label, Modifier.fillMaxSize().graphicsLayer {
                scaleX = scale
                scaleY = scale
                translationX = pan.x
                translationY = pan.y + down
            },
        )
    }
}

/** Hold a descriptor for one page render only. No temp copy of the PDF is required. */
private fun pdfPage(resolver: ContentResolver, uri: Uri, page: Int): Pair<Bitmap, Int> {
    val handle = resolver.openFileDescriptor(uri, "r") ?: throw IOException()
    return handle.use {
        PdfRenderer(handle).use { renderer ->
            renderer.openPage(page).use { current ->
                val ratio = 2000f / max(current.width, current.height).coerceAtLeast(1)
                val bitmap = Bitmap.createBitmap(
                    (current.width * ratio).roundToInt().coerceAtLeast(1),
                    (current.height * ratio).roundToInt().coerceAtLeast(1),
                    Bitmap.Config.ARGB_8888,
                )
                bitmap.eraseColor(android.graphics.Color.WHITE)
                current.render(bitmap, null, null, PdfRenderer.Page.RENDER_MODE_FOR_DISPLAY)
                bitmap to renderer.pageCount
            }
        }
    }
}

@Composable
private fun PdfPreview(uri: Uri, name: String, retry: () -> Unit) {
    val resolver = LocalContext.current.contentResolver
    // Render only visible pages. The full document can be much larger than the Java heap.
    val first by produceState<Result<Pair<Bitmap, Int>>?>(null, uri) {
        value = withContext(Dispatchers.IO) { runCatching { pdfPage(resolver, uri, 0) } }
    }
    val count = first?.getOrNull()?.second
    when {
        first == null -> PreviewLoading()
        count == null -> PreviewNotice("Can’t display this PDF.") { retry() }
        else -> {
            val list = rememberLazyListState()
            val scope = rememberCoroutineScope()
            val page = list.firstVisibleItemIndex
            Column(Modifier.fillMaxSize()) {
                LazyColumn(
                    state = list, modifier = Modifier.weight(1f).fillMaxWidth(),
                    verticalArrangement = Arrangement.spacedBy(8.dp),
                ) {
                    items(count) { index ->
                        val result by produceState<Result<Pair<Bitmap, Int>>?>(null, uri, index) {
                            value = if (index == 0) first else withContext(Dispatchers.IO) {
                                runCatching { pdfPage(resolver, uri, index) }
                            }
                        }
                        val image = result?.getOrNull()?.first
                        val ratio = if (image == null) .77f else (image.width.toFloat() / image.height).coerceIn(.3f, 2f)
                        Box(Modifier.fillMaxWidth().aspectRatio(ratio)) {
                            when {
                                result == null -> PreviewLoading()
                                image == null -> PreviewNotice("Can’t display this page.") { retry() }
                                else -> PreviewBitmap(image, "$name, page ${index + 1}", null)
                            }
                        }
                    }
                }
                Row(
                    Modifier.fillMaxWidth().navigationBarsPadding(),
                    horizontalArrangement = Arrangement.Center,
                    verticalAlignment = Alignment.CenterVertically,
                ) {
                    IconButton({ scope.launch { list.scrollToItem(page - 1) } }, enabled = page > 0) {
                        Icon(Icons.Outlined.ChevronLeft, "Previous page")
                    }
                    Text("${page + 1} / $count")
                    IconButton({ scope.launch { list.scrollToItem(page + 1) } }, enabled = page + 1 < count) {
                        Icon(Icons.Outlined.ChevronRight, "Next page")
                    }
                }
            }
        }
    }
}

@Composable
private fun MediaPreview(uri: Uri, name: String, autoplay: Boolean, retry: () -> Unit) {
    var failed by remember { mutableStateOf(false) }
    val context = LocalContext.current
    var prepared by remember { mutableStateOf(false) }
    if (failed) {
        PreviewNotice("Can’t play this file.") { retry() }
        return
    }
    Box(Modifier.fillMaxSize(), contentAlignment = Alignment.Center) {
        val controls = remember(uri) { MediaController(context) }
        AndroidView(
            factory = { context ->
                VideoView(context).apply {
                    contentDescription = name
                    setMediaController(controls)
                    setOnPreparedListener {
                        prepared = true
                        if (autoplay) start() else seekTo(1)
                        controls.show(if (autoplay) 3000 else 0)
                    }
                    setOnErrorListener { _, _, _ -> failed = true; true }
                    setVideoURI(uri)
                }
            },
            modifier = Modifier.fillMaxSize(),
            onReset = null,
            onRelease = {
                controls.hide()
                it.setOnPreparedListener(null)
                it.setOnErrorListener(null)
                it.stopPlayback()
                it.setMediaController(null)
            },
        )
        if (!prepared) PreviewLoading()
    }
}
