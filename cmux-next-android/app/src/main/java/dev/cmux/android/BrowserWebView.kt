package dev.cmux.android

import android.annotation.SuppressLint
import android.graphics.Bitmap
import android.view.MotionEvent
import android.view.ViewGroup
import android.webkit.*
import androidx.compose.runtime.*
import java.io.ByteArrayInputStream
import kotlin.math.abs
import kotlin.math.hypot

internal enum class BrowserProblem(val detail: String, val retryable: Boolean = true) {
    MacOnly("This page runs on the Mac itself. Mirror its browser to view it.", false),
    Insecure("Only secure HTTPS pages open on Android. View this page from your Mac instead.", false),
    Unsafe("This page was blocked by Safe Browsing.", false),
    Offline("Check your connection or try opening the page on your Mac."),
    Profile("Update Android System WebView to open separate browser sessions for each Mac."),
    Localhost("Check that the development server is running on the Mac, or mirror its browser for a full interactive page."),
    File("The Mac couldn’t provide this HTML file. Check the file and your connection."),
    Renderer("The web page stopped responding."),
    Demo("External pages are unavailable in the offline demo.", false),
}

internal class BrowserState(initial: String) {
    var url by mutableStateOf(initial)
    var panel by mutableStateOf<String?>(null)
    var progress by mutableIntStateOf(0)
    var canBack by mutableStateOf(false)
    var canForward by mutableStateOf(false)
    var download by mutableStateOf<String?>(null)
    var error by mutableStateOf<BrowserProblem?>(null)
    var findText by mutableStateOf("")
    var matches by mutableStateOf("")
    var notice by mutableStateOf<String?>(null)
    @Volatile var assets: BrowserPreviewAssets? = null
    var siteImport: (() -> Unit)? = null

    fun endSiteImport() {
        val end = siteImport
        siteImport = null
        runCatching { end?.invoke() }
    }

    fun closePreview() {
        assets?.close()
        assets = null
    }

    fun onPageChange(web: WebView, address: String?) {
        canBack = web.canGoBack()
        canForward = web.canGoForward()
        if (address != null && BrowserUrlPolicy.isAllowed(address)) url = address
    }
}

@SuppressLint("SetJavaScriptEnabled")
internal fun WebView.enableWebScripts() {
    // Needed by web applications. The WebView has no JavaScript bridge to cmux.
    settings.javaScriptEnabled = true
}

@Suppress("DEPRECATION") // WebView.canZoomOut reports the page-specific minimum scale.
@SuppressLint("ClickableViewAccessibility")
internal fun WebView.prepareBrowser(state: BrowserState, demo: Boolean, preview: Boolean, overview: () -> Unit = {}) {
    layoutParams = ViewGroup.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT)
    settings.apply {
        allowFileAccess = false
        allowContentAccess = false
        javaScriptCanOpenWindowsAutomatically = false
        setSupportMultipleWindows(false)
        safeBrowsingEnabled = true
        mixedContentMode = WebSettings.MIXED_CONTENT_NEVER_ALLOW
        domStorageEnabled = !demo && !preview
        blockNetworkLoads = demo || preview
        mediaPlaybackRequiresUserGesture = true
        setSupportZoom(true)
        builtInZoomControls = true
        displayZoomControls = false
        useWideViewPort = true
        loadWithOverviewMode = true
    }
    webViewClient = object : WebViewClient() {
        override fun shouldOverrideUrlLoading(view: WebView, request: WebResourceRequest): Boolean {
            if (!demo && !preview && BrowserUrlPolicy.isAllowed(request.url.toString())) return false
            if (request.isForMainFrame) {
                state.progress = 0
                state.error = when {
                    demo -> BrowserProblem.Demo
                    request.url.scheme == "http" -> BrowserProblem.Insecure
                    else -> BrowserProblem.MacOnly
                }
            }
            return true
        }

        override fun shouldInterceptRequest(view: WebView, request: WebResourceRequest): WebResourceResponse? {
            if (preview) state.assets?.let { return it.intercept(request) }
            // loadDataWithBaseURL can use a data: main frame for the offline Find
            // page. Navigation and subresources stay blocked in the demo.
            if (demo && request.isForMainFrame && request.url.scheme == "data") return null
            val address = request.url.toString()
            if (address == "about:blank" || (!demo && !preview && BrowserUrlPolicy.isAllowed(address))) return null
            return WebResourceResponse("text/plain", "UTF-8", 403, "Forbidden", emptyMap(), ByteArrayInputStream(ByteArray(0)))
        }

        override fun onPageStarted(view: WebView, url: String?, favicon: Bitmap?) {
            state.progress = 1
            state.onPageChange(view, url)
        }

        override fun doUpdateVisitedHistory(view: WebView, url: String?, isReload: Boolean) {
            state.onPageChange(view, url)
        }

        override fun onPageFinished(view: WebView, url: String?) {
            state.endSiteImport()
            state.progress = 0
            state.onPageChange(view, url)
            // The user can type into the Find bar before WebView has finished loading.
            if (state.panel == "find" && state.findText.isNotEmpty()) view.findAllAsync(state.findText)
        }

        override fun onReceivedError(view: WebView, request: WebResourceRequest, error: WebResourceError) {
            if (request.isForMainFrame) {
                state.progress = 0
                if (state.error == null) state.error = BrowserProblem.Offline
            }
        }

        override fun onSafeBrowsingHit(view: WebView, request: WebResourceRequest, threatType: Int, callback: SafeBrowsingResponse) {
            callback.backToSafety(false)
            if (request.isForMainFrame) {
                state.progress = 0
                state.error = BrowserProblem.Unsafe
            }
        }

        override fun onRenderProcessGone(view: WebView, detail: RenderProcessGoneDetail): Boolean {
            state.siteImport = null
            state.closePreview()
            state.progress = 0
            state.error = BrowserProblem.Renderer
            return true
        }
    }
    webChromeClient = object : WebChromeClient() {
        override fun onProgressChanged(view: WebView, newProgress: Int) {
            state.progress = if (state.error == null && newProgress in 1..99) newProgress else 0
        }

        // Page scripts may print sensitive values. Do not forward them to logcat.
        override fun onConsoleMessage(consoleMessage: ConsoleMessage?) = true
    }
    setFindListener { index, total, done ->
        if (done) state.matches = if (total == 0) "0" else "${index + 1}/$total"
    }
    setDownloadListener { url, _, _, _, _ ->
        if (!demo && !preview && BrowserUrlPolicy.isAllowed(url)) state.download = url
    }

    // Observe, don't consume, so text selection, site controls and pinch-to-zoom
    // stay owned by the WebView. A horizontal swipe must begin at a history edge.
    val density = resources.displayMetrics.density
    var downX = 0f
    var downY = 0f
    val pinch = BrowserPinch()
    fun MotionEvent.span() = hypot(getX(0) - getX(1), getY(0) - getY(1))
    var direction = 0
    setOnTouchListener { _, event ->
        when (event.actionMasked) {
            MotionEvent.ACTION_DOWN -> {
                pinch.reset()
                downX = event.x
                downY = event.y
                direction = when {
                    downX <= 22 * density && canGoBack() && !canScrollHorizontally(-1) -> -1
                    downX >= width - 22 * density && canGoForward() && !canScrollHorizontally(1) -> 1
                    else -> 0
                }
            }
            MotionEvent.ACTION_POINTER_DOWN -> {
                direction = 0
                if (event.pointerCount == 2) pinch.begin(event.span(), canZoomOut()) else pinch.cancel()
            }
            MotionEvent.ACTION_POINTER_UP, MotionEvent.ACTION_CANCEL -> {
                pinch.cancel()
                direction = 0
            }
            MotionEvent.ACTION_MOVE -> {
                if (abs(event.y - downY) > 40 * density) direction = 0
                if (event.pointerCount == 2 && pinch.opensOverview(event.span())) overview()
            }
            MotionEvent.ACTION_UP -> {
                if ((downX - event.x) * direction > 64 * density && canGoBackOrForward(direction)) {
                    state.error = null
                    goBackOrForward(direction)
                }
                direction = 0
            }
        }
        false
    }
}
