package dev.cmux.android

import android.annotation.SuppressLint
import android.content.Context
import android.os.Build
import android.os.SystemClock
import android.view.MotionEvent
import android.view.ViewConfiguration
import android.webkit.JavascriptInterface
import android.webkit.WebResourceRequest
import android.webkit.WebResourceResponse
import android.webkit.WebView
import android.webkit.WebViewClient
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import com.cmuxterm.mobile.ffi.TerminalSizingState
import java.io.ByteArrayInputStream
import java.util.Base64
import kotlin.coroutines.resume
import kotlinx.coroutines.*
import org.json.JSONArray
import org.json.JSONObject
import uniffi.cmux_mobile_link_ffi.TerminalPrediction

/** Only the first chunk may replace the mirror. A resized hybrid keyframe
 * carries cells but the daemon leaves the input modes with the viewer. */
internal fun TerminalEvent.Bytes.writeScript(offset: Int, end: Int, demoResize: TerminalGrid? = null): String {
    val payload = Base64.getEncoder().encodeToString(data.copyOfRange(offset, end))
    val grid = reset ?: resize
    val begin = grid != null && offset == 0
    val preserveModes = begin && resize != null
    // A demo's redraw uses cursor positions in the *new* grid. Submit both
    // operations in one WebView call so no frame can paint at the old size.
    val resizeFirst = if (offset == 0 && demoResize != null)
        "localResize(${demoResize.cols},${demoResize.rows});" else ""
    return resizeFirst + "write('$payload'," + (grid?.cols ?: 0) + "," + (grid?.rows ?: 0) +
        ",$begin," + (end == data.size) + ",$preserveModes)"
}

/** The daemon's Rust reducer already picked a grid and its owners. Forward
 * only the label and dimensions needed to annotate the matching replay. */
internal fun terminalHostContext(claim: TerminalGrid?, state: TerminalSizingState?, self: String?): JSONObject {
    val context = JSONObject().put("claim", claim?.let { "${it.cols}×${it.rows}" }.orEmpty())
    if (state == null) return context
    val owns = self != null && self in state.owners
    context.put("grid", "${state.cols}×${state.rows}").put("self", owns)
    if (!owns) {
        val first = state.owners.firstOrNull()
        val device = state.participants.firstOrNull { it.participant.id == first }?.participant
        val name = device?.deviceName?.takeIf { it.isNotBlank() } ?: device?.displayName
        if (!name.isNullOrBlank()) context.put("owner", name.filterNot(Char::isISOControl).take(128))
    }
    return context
}

internal enum class TerminalSelection { NONE, TOUCH, COPY }

/** A callback from JavaScript alone cannot launch an activity. Allow exactly
 * one navigation after a short, unobscured tap on this terminal's WebView. */
internal class TerminalLinkTap(private val slop: Int, private val longPressMs: Int) {
    private var down: Long? = null
    private var released: Long? = null
    private var startX = 0f
    private var startY = 0f

    fun observe(action: Int, x: Float, y: Float, at: Long, obscured: Boolean) {
        released = null
        if (obscured) {
            down = null
            return
        }
        when (action) {
            MotionEvent.ACTION_DOWN -> {
                down = at
                startX = x
                startY = y
            }
            MotionEvent.ACTION_UP, MotionEvent.ACTION_MOVE -> {
                val start = down ?: return
                val dx = x - startX
                val dy = y - startY
                if (dx * dx + dy * dy > slop * slop || at - start !in 0L until longPressMs.toLong()) {
                    down = null
                } else if (action == MotionEvent.ACTION_UP) {
                    down = null
                    released = at
                }
            }
            else -> down = null
        }
    }

    fun consume(now: Long): Boolean {
        val at = released ?: return false
        released = null
        return now - at in 0L..500L
    }
}

internal fun cleanTerminalSelection(text: String) = text.split('\n')
    .joinToString("\n") { it.trimEnd(' ', '\r') }.trimEnd('\n')

internal class TerminalDisplay(
    val light: Boolean,
    val font: String,
    val size: Float,
    private val backgroundArgb: Int,
    private var hostTheme: TerminalHostTheme? = null,
) {
    private var web: WebView? = null
    // Accessed on Main. A checkpoint only lives as long as its exact mirror.
    val checkpoint = TerminalHybridCheckpoint()
    var viewport by mutableStateOf<TerminalGrid?>(null)
    var away by mutableStateOf(false)
    var alternate by mutableStateOf(false)
    var failed by mutableStateOf(false)
    var presented by mutableStateOf(false)
    var selection by mutableStateOf(TerminalSelection.NONE)
        private set
    var onTap: () -> Unit = {}
    var onLink: (String, Boolean) -> Unit = { _, _ -> }
    var onInput: (ByteArray) -> Unit = {}
    var onOlder: () -> Unit = {}
    private var sink: TerminalPrediction? = null
    private var overlay = ""
    private var expiration: Job? = null
    private var cursor = 0
    private var columns = 0
    private val lifetime = CoroutineScope(Dispatchers.Main.immediate + SupervisorJob())

    private fun clock() = (System.nanoTime() / 1000L).toULong()

    /** Let the pager take over only after a wide grid reaches its edge.
     * A text handle stays with its range even when it starts at that edge. */
    fun keepsHorizontalDrag(dx: Float, atLeadingEdge: Boolean): Boolean =
        selection != TerminalSelection.NONE || (!atLeadingEdge && dx != 0f &&
            web?.canScrollHorizontally(if (dx < 0f) 1 else -1) == true)

    fun enablePrediction(enabled: Boolean) {
        if (enabled && sink == null) sink = TerminalPrediction(true, true)
        sink?.set(enabled, true)
        sink?.seedAlternateScreen(alternate)
        predict()
    }

    fun sent(bytes: ByteArray) {
        if (sink?.sent(bytes, clock()) == true) predict()
    }

    private fun predict() {
        val engine = sink ?: return
        val now = clock()
        // Input can arrive after Rust has read an erase but before the WebView
        // presents it. Keep the overlay aligned to the visible cells until that
        // frame arrives or the shared confirmation deadline expires.
        engine.tick(now)
        expiration?.cancel()
        expiration = engine.nextExpiryUs()?.let { expiry ->
            lifetime.launch {
                delay(((expiry.toLong() - now.toLong()) / 1000L).coerceAtLeast(1L))
                predict()
            }
        }
        if (engine.holdsLayout()) return
        val layout = if (columns > 0) engine.layout(now, cursor, columns) else null
        val value = layout?.let {
            JSONObject().put("caret", it.caretOffset ?: -1).put("glyphs", JSONArray().apply {
                it.glyphs.forEach { glyph ->
                    put(JSONArray().put(glyph.offset).put(glyph.character.toInt()).put(glyph.standing.toInt()))
                }
            }).toString()
        } ?: "null"
        if (overlay != value) {
            script("predict($value)")
            overlay = value
        }
    }

    fun script(code: String) {
        val target = web ?: return
        // Queue every command through WebView's Looper. Pointer input can be
        // delivered from a Compose dispatcher while accessibility callbacks
        // arrive on the UI thread. A single queue preserves ordering for both.
        target.post { if (web === target) target.evaluateJavascript(code, null) }
    }

    fun applyHostTheme(theme: TerminalHostTheme?) {
        if (hostTheme == theme) return
        hostTheme = theme
        web?.setBackgroundColor(theme?.backgroundArgb ?: backgroundArgb)
        script("applyHostTheme(${theme?.json() ?: "null"})")
    }

    suspend fun write(event: TerminalEvent.Bytes, source: TerminalPlace? = null) =
        writeFrame(event, source, null)

    suspend fun resizeDemo(grid: TerminalGrid, redraw: ByteArray) =
        writeFrame(TerminalEvent.Bytes(redraw), null, grid)

    private suspend fun writeFrame(
        event: TerminalEvent.Bytes, source: TerminalPlace?, demoResize: TerminalGrid?,
    ) = withContext(Dispatchers.Main.immediate) {
        // A cancellation, partial write or lost WebView invalidates the previous base.
        // An event waiting in the reader queue is not yet part of the visible mirror.
        checkpoint.clear()
        if (event.reset != null || event.resize != null) sink?.missedOutput(clock())
        sink?.output(event.data, clock())
        // This acknowledgment bounds the amount of PTY data waiting in the WebView.
        // Each chunk is well below Android's Binder transaction size.
        var offset = 0
        do {
            val end = minOf(event.data.size, offset + 128 * 1024)
            val call = event.writeScript(offset, end, demoResize)
            val viewer = web ?: return@withContext
            val ok = withTimeoutOrNull(15_000) {
                suspendCancellableCoroutine<Boolean> { waiting ->
                    viewer.evaluateJavascript(call) { value ->
                        if (waiting.isActive) waiting.resume(value == "true")
                    }
                }
            }
            if (ok != true) {
                failed = true
                return@withContext
            }
            offset = end
        } while (offset < event.data.size)
        if (source != null && event.hybridCursor != null && !failed) checkpoint.commit(source, event.hybridCursor)
        Unit
    }

    var contentRevision by mutableStateOf(0L)
        private set

    fun readSearch(callback: (List<TerminalSearchRow>) -> Unit) {
        web?.evaluateJavascript("searchRows()") { json ->
            val data = runCatching { JSONArray(json) }.getOrNull() ?: return@evaluateJavascript
            callback(List(data.length()) { i ->
                val row = data.getJSONArray(i)
                TerminalSearchRow(row.getString(0), row.getBoolean(1))
            })
        }
    }

    fun readLines(callback: (List<String>) -> Unit) {
        web?.evaluateJavascript("lines()") { json ->
            val list = runCatching { JSONArray(json) }.getOrNull() ?: return@evaluateJavascript
            callback(List(list.length()) { list.optString(it) })
        }
    }

    fun copySelection(callback: (String) -> Unit) {
        web?.evaluateJavascript("[terminalSelection.text()]") { encoded ->
            val text = runCatching { JSONArray(encoded).getString(0) }.getOrNull() ?: return@evaluateJavascript
            callback(cleanTerminalSelection(text))
        }
    }

    /** No general JavaScript execution is exposed to the document. */
    private inner class Callbacks(private val tapGate: TerminalLinkTap) {
        @JavascriptInterface fun selection(active: Boolean, copy: Boolean) {
            lifetime.launch {
                this@TerminalDisplay.selection = when {
                    !active -> TerminalSelection.NONE
                    copy -> TerminalSelection.COPY
                    else -> TerminalSelection.TOUCH
                }
            }
        }
        @JavascriptInterface fun changed() { lifetime.launch { contentRevision++ } }
        @JavascriptInterface fun failed() { lifetime.launch { failed = true } }
        @JavascriptInterface fun keys(encoded: String) {
            if (encoded.length > 2 * 1024 * 1024) return
            val bytes = runCatching { Base64.getDecoder().decode(encoded) }.getOrNull() ?: return
            lifetime.launch { onInput(bytes) }
        }
        @JavascriptInterface fun tap() { lifetime.launch { onTap() } }
        @JavascriptInterface fun link(url: String, tapped: Boolean) {
            if (url.length in 1..8192 && url.none(Char::isISOControl)) lifetime.launch {
                val direct = tapGate.consume(SystemClock.uptimeMillis()) && tapped
                val view = web ?: return@launch
                if (view.isShown && view.hasWindowFocus()) onLink(url, direct)
            }
        }
        @JavascriptInterface fun older() { lifetime.launch { onOlder() } }
        @JavascriptInterface fun size(cols: Int, rows: Int) {
            val next = runCatching { TerminalGrid(cols, rows) }.getOrNull() ?: return
            lifetime.launch {
                if (viewport != next) sink?.layoutChanged(clock())
                viewport = next
            }
        }
        @JavascriptInterface fun scrolled(value: Boolean) { lifetime.launch { away = value } }
        @JavascriptInterface fun alternate(value: Boolean) { lifetime.launch { alternate = value } }
        @JavascriptInterface fun frame(x: Int, width: Int) {
            lifetime.launch {
                presented = true
                cursor = x
                columns = width
                sink?.presentedFrame(clock())
                predict()
            }
        }
    }

    // The observer never consumes touch events. WebView owns performClick.
    @SuppressLint("SetJavaScriptEnabled", "ClickableViewAccessibility")
    fun create(context: Context): WebView = WebView(context).apply {
        web = this
        isVerticalScrollBarEnabled = false
        isHorizontalScrollBarEnabled = false
        setBackgroundColor(hostTheme?.backgroundArgb ?: backgroundArgb)
        // Android WebView can include a wide host row in the document's
        // viewport. Supply the actual view bounds without changing the VT.
        fun reportBounds() {
            if (width <= 0 || height <= 0 || web !== this) return
            evaluateJavascript("window.phoneBounds?.($width,$height)", null)
        }
        addOnLayoutChangeListener { _, left, top, right, bottom, oldLeft, oldTop, oldRight, oldBottom ->
            if (right - left != oldRight - oldLeft || bottom - top != oldBottom - oldTop) reportBounds()
        }
        settings.apply {
            javaScriptEnabled = true
            blockNetworkLoads = true
            allowFileAccess = false
            allowContentAccess = false
            domStorageEnabled = false
            textZoom = 100
            setSupportMultipleWindows(false)
        }
        isSaveEnabled = false
        importantForAutofill = android.view.View.IMPORTANT_FOR_AUTOFILL_NO_EXCLUDE_DESCENDANTS
        // The painted grid has its own handles and menu. Let ordinary taps and
        // scrolling pass through while suppressing the competing WebView menu.
        setOnLongClickListener { true }
        val tapGate = TerminalLinkTap(ViewConfiguration.get(context).scaledTouchSlop, ViewConfiguration.getLongPressTimeout())
        setOnTouchListener { _, event ->
            val obscured = event.flags and MotionEvent.FLAG_WINDOW_IS_OBSCURED != 0 ||
                (Build.VERSION.SDK_INT >= 29 && event.flags and MotionEvent.FLAG_WINDOW_IS_PARTIALLY_OBSCURED != 0)
            tapGate.observe(event.actionMasked, event.x, event.y, event.eventTime, obscured)
            false
        }
        addJavascriptInterface(Callbacks(tapGate), "Phone")
        webViewClient = object : WebViewClient() {
            override fun shouldOverrideUrlLoading(view: WebView, request: WebResourceRequest) = true
            override fun shouldInterceptRequest(view: WebView, request: WebResourceRequest): WebResourceResponse? {
                if (request.isForMainFrame && request.url.scheme in listOf("about", "data")) return null
                return WebResourceResponse("text/plain", "UTF-8", ByteArrayInputStream(byteArrayOf()))
            }

            override fun onPageFinished(view: WebView, url: String) {
                lifetime.launch {
                    val wasm = try {
                        withContext(Dispatchers.IO) {
                            context.assets.open("ghostty-vt.wasm").use { Base64.getEncoder().encodeToString(it.readBytes()) }
                        }
                    } catch (_: java.io.IOException) {
                        failed = true
                        return@launch
                    }
                    val face = when (font) {
                        "sans-serif-monospace", "serif-monospace" -> font
                        else -> "monospace"
                    }
                    script("window.vtSource=''")
                    wasm.chunked(100_000).forEach { script("window.vtSource+='$it';void 0") }
                    val rgb = (backgroundArgb and 0xffffff).toString(16).padStart(6, '0')
                    reportBounds()
                    script("init(window.vtSource,$size,$light,'$face','#$rgb',${hostTheme?.json() ?: "null"}); delete window.vtSource")
                }
            }
        }
        // The document is built exclusively from source constants, with no untrusted origin.
        val page = terminalGhosttyPage.replace(
            "</script>", "\n$terminalColorsJS\n$terminalSelectionJS\n$terminalKeyboardJS\n</script>",
        )
        loadDataWithBaseURL(null, page, "text/html", "utf-8", null)
    }

    fun dispose() {
        checkpoint.clear()
        lifetime.cancel()
        sink?.close()
        sink = null
        web?.removeJavascriptInterface("Phone")
        web?.destroy()
        web = null
    }
}
